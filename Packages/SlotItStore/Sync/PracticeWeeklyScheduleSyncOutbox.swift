import Foundation
import GRDB
import SlotItDomain

enum PracticeWeeklyScheduleSyncOutbox {
    static let availabilityTable = "practice_sync_availability_outbox"
    static let hoursTable = "practice_sync_hours_outbox"
    static let migration = "practice-weekly-schedule-sync-outboxes"

    struct Enrollment {
        let binding: PracticeSyncBinding
        let value: PracticeWeeklyScheduleSyncRevision.Value
        let predecessorID: UUID?

        func enroll(_ id: UUID, in db: Database) throws {
            let entry = try PracticeWeeklyScheduleSyncRevision(id: id, predecessorID: predecessorID, value: value)
                .entry(binding: binding)
            guard try PracticeBookingSync.variants(for: id, in: db).isEmpty else { throw PracticeSyncError.operationIdentityCollision }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            let table = PracticeWeeklyScheduleSyncOutbox.table(for: value.subject)
            try db.execute(sql: "INSERT INTO \(table) VALUES (?, ?)", arguments: [id, try encoder.encode(entry)])
            try PracticeBookingSync.remember(entry, asQuarantined: false, in: db)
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

    private static func acceptedBinding(in db: Database) throws -> PracticeSyncBinding? {
        guard let data = try Data.fetchOne(db, sql: "SELECT state FROM practice_sync_state WHERE id = 1") else { return nil }
        return try JSONDecoder().decode(PracticeSyncInitializationState.self, from: data).acceptedBinding
    }

    private static func prepare(_ value: PracticeWeeklyScheduleSyncRevision.Value, binding: PracticeSyncBinding,
                                in db: Database) throws -> Enrollment {
        try PracticeBookingSync.requireActiveBinding(binding, in: db)
        guard try !PracticeWeeklyScheduleSyncInbox.conflictedSubjects(for: binding, in: db).contains(value.subject)
        else { throw PracticeWeeklyScheduleSyncError.conflictingRevisions }
        return try Enrollment(binding: binding, value: value,
                              predecessorID: PracticeWeeklyScheduleSyncHistory.latest(value.subject, in: db))
    }

    private struct Pending {
        let entry: PracticeSyncStoredOperation
        let revision: PracticeWeeklyScheduleSyncRevision
    }

    private struct Holds {
        let conflicts: Set<PracticeWeeklyScheduleSyncSubject>
        let history: PracticeWeeklyScheduleSyncHistory
        let heldIDs: Set<UUID>

        func holds(_ revision: PracticeWeeklyScheduleSyncRevision) -> Bool {
            if conflicts.contains(revision.subject) { return true }
            var current: UUID? = revision.id
            while let id = current {
                if heldIDs.contains(id) { return true }
                current = history.revisions[id]?.predecessorID
            }
            return false
        }
    }

    static func pending(for binding: PracticeSyncBinding, in db: Database) throws -> [PracticeSyncStoredOperation] {
        try PracticeBookingSync.requireActiveBinding(binding, in: db)
        let entries = try enrolled(for: binding, in: db)
        guard !entries.isEmpty else { return [] }
        let holds = try holds(for: binding, in: db)
        return try entries.compactMap { pending in
            guard !holds.holds(pending.revision),
                  try PracticeWeeklyScheduleSyncInbox.isSubjectReady(pending.revision.subject, forSend: true, in: db)
            else { return nil }
            return pending.entry
        }
    }

    static func acknowledge(_ addresses: [PracticeSyncRecordAddress], for binding: PracticeSyncBinding, in db: Database) throws {
        try PracticeBookingSync.requireActiveBinding(binding, in: db)
        guard !addresses.isEmpty else { return }
        let entries = try enrolled(for: binding, in: db)
        let holds = try holds(for: binding, in: db)
        var byID: [UUID: Pending] = [:]
        for pending in entries {
            guard byID.updateValue(pending, forKey: pending.revision.id) == nil else { throw PracticeSyncError.operationIdentityCollision }
        }
        for address in addresses {
            guard let id = UUID(uuidString: address.recordName), address == binding.address(for: id)
            else { throw PracticeSyncError.headChanged }
            guard let pending = byID[id], !holds.holds(pending.revision) else { continue }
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

    private static func holds(for binding: PracticeSyncBinding, in db: Database) throws -> Holds {
        let ids = try Set(UUID.fetchAll(db, sql: """
            SELECT op_id FROM client_schedule_outbox legacy
            WHERE NOT EXISTS(SELECT 1 FROM \(availabilityTable) WHERE op_id = legacy.op_id)
            UNION
            SELECT hours_op_id FROM practice_data_outbox legacy
            WHERE hours_op_id IS NOT NULL AND NOT EXISTS(SELECT 1 FROM \(hoursTable) WHERE op_id = legacy.hours_op_id)
            UNION
            SELECT op_id FROM practice_sync_received WHERE quarantined = 1
            """))
        return try Holds(conflicts: PracticeWeeklyScheduleSyncInbox.conflictedSubjects(for: binding, in: db),
                         history: PracticeWeeklyScheduleSyncHistory(in: db), heldIDs: ids)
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
}

extension PracticeStore {
    public func pendingWeeklyScheduleSyncOperations(for binding: PracticeSyncBinding) throws -> [PracticeSyncStoredOperation] {
        try db.read { try PracticeWeeklyScheduleSyncOutbox.pending(for: binding, in: $0) }
    }

    public func acknowledgeWeeklyScheduleSyncOperations(_ addresses: [PracticeSyncRecordAddress],
                                                         for binding: PracticeSyncBinding) throws {
        try db.write { try PracticeWeeklyScheduleSyncOutbox.acknowledge(addresses, for: binding, in: $0) }
    }
}
