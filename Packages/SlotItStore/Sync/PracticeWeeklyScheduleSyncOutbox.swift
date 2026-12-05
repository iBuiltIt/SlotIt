import Foundation
import GRDB
import SlotItDomain

enum PracticeWeeklyScheduleSyncOutbox {
    static let availabilityTable = "practice_sync_availability_outbox"
    static let hoursTable = "practice_sync_hours_outbox"
    static let migration = "practice-weekly-schedule-sync-outboxes"

    struct Enrollment {
        let binding: PracticeSyncBinding
        let value: PracticeWeeklyScheduleValue
        let predecessors: Set<UUID>
        let fields: Set<PracticeWeeklyScheduleField>?

        func enroll(_ id: UUID, in db: Database) throws {
            let revision = PracticeWeeklyScheduleSyncRevision(id: id, predecessors: predecessors, value: value, writing: fields)
            let entry = try revision.entry(binding: binding)
            try PracticeWeeklyScheduleSyncOutbox.enroll(entry, revision: revision, in: db)
        }
    }

    static func migrate(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE \(availabilityTable) (
                op_id TEXT PRIMARY KEY NOT NULL REFERENCES client_schedule_outbox(op_id) ON DELETE CASCADE,
                envelope BLOB NOT NULL
            );
            CREATE TABLE \(hoursTable) (
                op_id TEXT PRIMARY KEY NOT NULL REFERENCES practice_data_outbox(hours_op_id) ON DELETE CASCADE,
                envelope BLOB NOT NULL
            );
            """)
    }

    static func prepareAvailability(_ change: ClientScheduleRecords.Change, clientID: UUID, in db: Database) throws -> Enrollment? {
        guard case .setAvailability(let weekday, let window, let preference) = change,
              let binding = try acceptedBinding(in: db) else { return nil }
        let availability = try WeeklyAvailability(weekday: weekday, window: window, preference: preference)
        return try prepare(.availability(clientID: clientID, availability), binding: binding, in: db)
    }

    static func prepareHours(weekday: Int, windows: [Range<Int>], in db: Database) throws -> Enrollment? {
        guard let binding = try acceptedBinding(in: db) else { return nil }
        return try prepare(.hours(weekday: weekday, windows: windows), binding: binding, in: db)
    }

    static func acceptedBinding(in db: Database) throws -> PracticeSyncBinding? {
        guard let data = try Data.fetchOne(db, sql: "SELECT state FROM practice_sync_state WHERE id = 1") else { return nil }
        return try JSONDecoder().decode(PracticeSyncInitializationState.self, from: data).acceptedBinding
    }

    private static func prepare(_ value: PracticeWeeklyScheduleValue, binding: PracticeSyncBinding, in db: Database) throws -> Enrollment {
        try PracticeBookingSync.requireActiveBinding(binding, in: db)
        let history = try PracticeWeeklyScheduleSyncHistory(in: db)
        let subject = value.subject
        let heads = history.heads(for: subject)
        let conflicts = Set(history.conflicts(for: subject).map(\.id.field))
        let fields = subject.fields.filter { field in
            let fallback: [Range<Int>]
            if case .practiceHours(let weekday) = subject { fallback = PracticeHours().windows(on: weekday) }
            else { fallback = [] }
            let current = history.windows(for: field, of: subject) ?? fallback
            return current != value.windows(for: field)
        }
        guard conflicts.isDisjoint(with: fields) else { throw PracticeWeeklyScheduleSyncError.conflictingRevisions }
        let explicit = heads.count > 1 || !conflicts.isEmpty ? fields : nil
        return Enrollment(binding: binding, value: value, predecessors: heads, fields: explicit)
    }

    static func save(_ revision: PracticeWeeklyScheduleSyncRevision, for binding: PracticeSyncBinding?, in db: Database) throws {
        try revision.insert(keeping: revision.operation().payloadJSON, in: db)
        switch revision.subject {
        case .clientAvailability:
            try db.execute(sql: "INSERT INTO client_schedule_outbox (op_id) VALUES (?)", arguments: [revision.id])
        case .practiceHours:
            try db.execute(sql: "INSERT INTO practice_data_outbox (hours_op_id) VALUES (?)", arguments: [revision.id])
        }
        if let binding { try enroll(revision.entry(binding: binding), revision: revision, in: db) }
    }

    private static func enroll(_ entry: PracticeSyncStoredOperation, revision: PracticeWeeklyScheduleSyncRevision, in db: Database) throws {
        guard try PracticeBookingSync.variants(for: revision.id, in: db).isEmpty else { throw PracticeSyncError.operationIdentityCollision }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let table = table(for: revision.subject)
        try revision.retain(entry, in: db)
        try db.execute(sql: "INSERT INTO \(table) VALUES (?, ?)", arguments: [revision.id, try encoder.encode(entry)])
        try PracticeBookingSync.remember(entry, asQuarantined: false, in: db)
    }

    private struct Pending {
        let entry: PracticeSyncStoredOperation
        let revision: PracticeWeeklyScheduleSyncRevision
    }

    static func pending(for binding: PracticeSyncBinding, in db: Database) throws -> [PracticeSyncStoredOperation] {
        try PracticeBookingSync.requireActiveBinding(binding, in: db)
        let entries = try enrolled(for: binding, in: db)
        guard !entries.isEmpty else { return [] }
        let history = try PracticeWeeklyScheduleSyncHistory(in: db)
        let heldIDs = try Set(UUID.fetchAll(db, sql: """
            SELECT op_id FROM client_schedule_outbox legacy
            WHERE NOT EXISTS(SELECT 1 FROM \(availabilityTable) WHERE op_id = legacy.op_id)
            UNION
            SELECT hours_op_id FROM practice_data_outbox legacy
            WHERE hours_op_id IS NOT NULL AND NOT EXISTS(SELECT 1 FROM \(hoursTable) WHERE op_id = legacy.hours_op_id)
            UNION
            SELECT op_id FROM practice_sync_received WHERE quarantined = 1
            """))
        return try entries.compactMap { pending in
            guard !dependsOnHeldRevision(pending.revision.id, heldIDs: heldIDs, history: history),
                  try PracticeWeeklyScheduleSyncInbox.isSubjectReady(pending.revision.subject, forSend: true, in: db)
            else { return nil }
            return pending.entry
        }
    }

    private static func dependsOnHeldRevision(_ id: UUID, heldIDs: Set<UUID>, history: PracticeWeeklyScheduleSyncHistory) -> Bool {
        guard !heldIDs.isEmpty else { return false }
        var remaining = [id]
        var seen: Set<UUID> = []
        while let revision = remaining.popLast() {
            if heldIDs.contains(revision) { return true }
            if seen.insert(revision).inserted {
                remaining.append(contentsOf: history.revisions[revision]?.predecessors ?? [])
            }
        }
        return false
    }

    static func acknowledgeExact(_ receipts: [PracticeSyncStoredOperation], for binding: PracticeSyncBinding,
                                 in db: Database) throws {
        try PracticeBookingSync.requireActiveBinding(binding, in: db)
        guard !receipts.isEmpty else { return }
        let entries = try Dictionary(grouping: enrolled(for: binding, in: db), by: { $0.revision.id })
        for receipt in receipts {
            try PracticeBookingSync.requireAddress(receipt, for: binding)
            let id = receipt.operation.id
            guard let matches = entries[id] else { continue }
            guard matches.count == 1, let pending = matches.first, pending.entry == receipt else {
                throw PracticeSyncError.operationIdentityCollision
            }
            guard try !PracticeBookingSync.isQuarantined(id, in: db) else { continue }
            switch pending.revision.subject {
            case .clientAvailability:
                try db.execute(sql: "DELETE FROM client_schedule_outbox WHERE op_id = ?", arguments: [id])
            case .practiceHours:
                try db.execute(sql: "DELETE FROM practice_data_outbox WHERE hours_op_id = ?", arguments: [id])
            }
        }
    }

    private static func enrolled(for binding: PracticeSyncBinding, in db: Database) throws -> [Pending] {
        let rows = try Row.fetchAll(db, sql: """
            SELECT op_id, envelope, 0 AS stream, sequence
            FROM \(availabilityTable) pending JOIN client_schedule_op op ON op.id = pending.op_id
            UNION ALL
            SELECT op_id, envelope, 1 AS stream, sequence
            FROM \(hoursTable) pending JOIN practice_hours_op op ON op.id = pending.op_id
            ORDER BY stream, sequence
            """)
        return try rows.map { row in
            let id: UUID = try row.decode(forColumn: "op_id")
            let bytes: Data = try row.decode(forColumn: "envelope")
            let stream: Int = try row.decode(forColumn: "stream")
            let entry = try JSONDecoder().decode(PracticeSyncStoredOperation.self, from: bytes)
            let expected = stream == 0 ? PracticeWeeklyScheduleSyncRevision.availabilityType : PracticeWeeklyScheduleSyncRevision.hoursType
            guard entry.operation.id == id, entry.operation.recordType == expected else { throw PracticeSyncImportError.unsupportedPayload }
            try PracticeBookingSync.requireAddress(entry, for: binding)
            return try Pending(entry: entry, revision: PracticeWeeklyScheduleSyncRevision.decode(entry))
        }
    }

    private static func table(for subject: PracticeWeeklyScheduleSyncSubject) -> String {
        switch subject {
        case .clientAvailability: availabilityTable
        case .practiceHours: hoursTable
        }
    }
}

public enum PracticeWeeklyScheduleSyncError: Error, Equatable, Sendable {
    case conflictingRevisions
    case conflictChanged
}
