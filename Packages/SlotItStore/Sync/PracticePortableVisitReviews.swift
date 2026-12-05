import Foundation
import GRDB
import SlotItDomain

/// Carries exact received alternatives into a same-build backup without retaining a CloudKit address.
enum PracticePortableVisitReviews {
    static let migration = "portable-visit-reviews"
    static let table = "portable_visit_review"
    static let baselineType = "portable-visit-review-v1"

    struct Record: Equatable {
        let operation: PracticeSyncOperation

        var id: UUID { ScheduleIdentity.version5(namespace: operation.id, name: PracticePortableVisitReviews.baselineType) }

        var isReminder: Bool { operation.recordType == PracticeSessionAttentionSyncWire.recordType }
        var recurringKind: PracticeRecurringAttendeeChanges.Kind? { .init(rawValue: operation.recordType) }

        func envelope(for binding: PracticeSyncBinding) -> PracticeSyncStoredOperation {
            .init(operation: operation, address: binding.address(for: operation.id), isBaseline: false)
        }
    }

    static func migrate(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE \(table) (
                id TEXT PRIMARY KEY NOT NULL,
                operation_id TEXT NOT NULL UNIQUE,
                record_type TEXT NOT NULL,
                payload_json TEXT NOT NULL
            )
            """)
    }

    static func capture(zone: TimeZone, in db: Database) throws -> [Record] {
        let copied = try stored(zone: zone, in: db)
        guard let binding = try PracticeSoloPrepaidAttendanceSyncInbox.acceptedBinding(in: db) else { return copied }
        let rows = try Row.fetchAll(db, sql: """
            SELECT received.envelope, received.quarantined FROM practice_sync_received received
            WHERE CASE json_extract(CAST(received.envelope AS TEXT), '$.operation.recordType')
                WHEN ? THEN received.quarantined OR NOT EXISTS(SELECT 1 FROM session_attention_op a WHERE a.id = received.op_id)
                WHEN ? THEN received.quarantined OR NOT EXISTS(SELECT 1 FROM session_note_op n WHERE n.id = received.op_id)
                WHEN ? THEN received.quarantined OR NOT EXISTS(SELECT 1 FROM session_note_op n WHERE n.id = received.op_id)
                ELSE 0 END
            """, arguments: [PracticeSessionAttentionSyncWire.recordType, PracticeSessionNoteSyncWire.recordType,
                              PracticeSessionNoteResolutionRecords.recordType])
        var records = Dictionary(uniqueKeysWithValues: copied.map { ($0.id, $0) })
        for operation in try PracticeRecurringAttendeeChanges.portableChanges(zone: zone, in: db) {
            let record = Record(operation: operation)
            if let prior = records.updateValue(record, forKey: record.id), prior != record {
                throw RecurringAttendeeReplayError.portableEvidenceRequired
            }
        }
        guard !rows.isEmpty else { return records.values.sorted { $0.id.uuidString < $1.id.uuidString } }
        let reminderKeys = try PracticeSessionAttentionSyncInbox.reviewableKeys(for: binding, zone: zone, in: db)
        var checkedVisits: Set<UUID> = []
        for row in rows {
            let bytes: Data = try row.decode(forColumn: "envelope")
            let entry = try JSONDecoder().decode(PracticeSyncStoredOperation.self, from: bytes)
            let record = Record(operation: entry.operation)
            let quarantined: Bool = try row.decode(forColumn: "quarantined")
            let held: PracticeBackupError = record.isReminder ? .reminderChangesHeld : .noteChangesHeld
            guard !quarantined else { throw held }
            try PracticeBookingSync.requireAddress(entry, for: binding)
            if record.isReminder {
                let marker = try PracticeSessionAttentionSyncWire.decode(entry, zone: zone)
                guard try reminderKeys.contains(marker.key) else { throw held }
            } else {
                let note = try PracticeSessionNoteReplayRevision.decode(entry)
                if checkedVisits.insert(note.visitID).inserted {
                    let review = try PracticeSessionNoteConflictReader(visitID: note.visitID, binding: binding).read(in: db)
                    guard case .choices = review.status else { throw held }
                }
            }
            if let prior = records.updateValue(record, forKey: record.id), prior != record { throw held }
        }
        return records.values.sorted { $0.id.uuidString < $1.id.uuidString }
    }

    static func reattach(for binding: PracticeSyncBinding, zone: TimeZone, in db: Database) throws {
        let copies = try stored(zone: zone, in: db)
        for record in copies {
            let entry = record.envelope(for: binding)
            if record.isReminder {
                try PracticeSessionAttentionSyncInbox.remember([entry], for: binding, zone: zone, in: db)
            } else if record.recurringKind != nil {
                try PracticeRecurringAttendeeChanges.remember([entry], for: binding, zone: zone, in: db)
            } else {
                try PracticeSessionNoteSyncInbox.remember([entry], for: binding, in: db)
            }
        }
        if !copies.isEmpty { try db.execute(sql: "DELETE FROM \(table)") }
    }

    static func validate(zone: TimeZone, in db: Database) throws { _ = try stored(zone: zone, in: db) }

    static func holdsNote(for visit: UUID, in db: Database) throws -> Bool {
        try Bool.fetchOne(db, sql: """
            SELECT EXISTS(SELECT 1 FROM \(table) WHERE record_type IN (?, ?)
                AND lower(json_extract(payload_json, '$.visitID')) = ?)
            """, arguments: [PracticeSessionNoteSyncWire.recordType, PracticeSessionNoteResolutionRecords.recordType, visit.uuidString.lowercased()]) == true
    }

    static func holdsReminder(_ key: SessionAttention.Key, zone: TimeZone, in db: Database) throws -> Bool {
        try stored(zone: zone, in: db).contains { copy in
            guard copy.isReminder else { return false }
            return try PracticeSessionAttentionSyncWire.decodePayload(copy.operation, zone: zone).key == key
        }
    }

    static func holdsRecurring(_ schedules: Set<UUID>, on date: String?, zone: TimeZone, in db: Database) throws -> Bool {
        let kinds = PracticeRecurringAttendeeChanges.Kind.allCases.map(\.rawValue)
        guard try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM \(table) WHERE record_type IN (?, ?))",
                               arguments: StatementArguments(kinds)) == true else { return false }
        return try stored(zone: zone, in: db).contains { copy in
            guard let kind = copy.recurringKind else { return false }
            let change = try PracticeRecurringAttendeeChanges.Change.decode(copy.operation, kind: kind, zone: zone)
            guard schedules.contains(change.schedule) else { return false }
            if let date, let cutoff = change.fromDate { return date >= cutoff }
            return true
        }
    }

    private static func stored(zone: TimeZone, in db: Database) throws -> [Record] {
        try Row.fetchAll(db, sql: "SELECT * FROM \(table) ORDER BY id").map { row in
            let operation = try PracticeSyncOperation(id: row.decode(forColumn: "operation_id"), recordType: row.decode(forColumn: "record_type"),
                                                     payloadJSON: row.decode(forColumn: "payload_json"))
            let record = Record(operation: operation)
            guard try record.id == row.decode(UUID.self, forColumn: "id") else { throw PracticeSyncImportError.unsupportedPayload }
            if record.isReminder {
                _ = try PracticeSessionAttentionSyncDependencies(PracticeSessionAttentionSyncWire.decodePayload(operation, zone: zone).key, zone: zone)
            } else if let kind = record.recurringKind {
                _ = try PracticeRecurringAttendeeChanges.Change.decode(operation, kind: kind, zone: zone)
            } else {
                _ = try PracticeSessionNoteReplayRevision.decodePayload(operation.payloadJSON, id: operation.id, recordType: operation.recordType)
            }
            return record
        }
    }
}
