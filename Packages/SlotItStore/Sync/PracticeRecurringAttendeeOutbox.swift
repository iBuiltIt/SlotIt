import Foundation
import GRDB

enum PracticeRecurringAttendeeOutbox {
    static let migration = "practice-recurring-attendee-outbox"
    static let planTable = "practice_sync_recurring_plan_outbox"
    static let stopTable = "practice_sync_recurring_initial_stop_outbox"

    struct Enrollment {
        fileprivate let table: String
        fileprivate let entry: PracticeSyncStoredOperation

        func save(in db: Database) throws {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            let bytes = try encoder.encode(entry)
            try db.execute(sql: "INSERT INTO \(table) VALUES (?, ?)", arguments: [entry.operation.id, bytes])
        }
    }

    static func migrate(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE \(planTable) (
                op_id TEXT PRIMARY KEY NOT NULL REFERENCES scheduled_drop_in_outbox(op_id) ON DELETE CASCADE,
                envelope BLOB NOT NULL
            );
            CREATE TABLE \(stopTable) (
                op_id TEXT PRIMARY KEY NOT NULL REFERENCES scheduled_drop_in_stop_outbox(op_id) ON DELETE CASCADE,
                envelope BLOB NOT NULL
            );
            """)
    }

    /// Prepare only a new immutable fact before its operation ID is installed.
    static func prepare(_ wire: PracticeRecurringAttendeeWire, id: UUID, zone: TimeZone, in db: Database) throws -> Enrollment? {
        guard let state = try Data.fetchOne(db, sql: "SELECT state FROM practice_sync_state WHERE id = 1"),
              let binding = try JSONDecoder().decode(PracticeSyncInitializationState.self, from: state).acceptedBinding
        else { return nil }
        try PracticeBookingSync.requireActiveBinding(binding, in: db)
        guard id != binding.practiceID, try PracticeBookingSync.variants(for: id, in: db).isEmpty,
              try !PracticeStore.containsBaselineOperationID(id, in: db)
        else { throw PracticeSyncError.operationIdentityCollision }

        let table: String
        switch wire {
        case .plan: table = planTable
        case .stop: table = stopTable
        case .choice: throw PracticeSyncImportError.unsupportedStream(wire.recordType)
        }
        let entry = PracticeSyncStoredOperation(operation: try wire.operation(id: id),
            address: binding.address(for: id), isBaseline: false)
        _ = try PracticeRecurringAttendeeWire.decode(entry, in: zone)
        return Enrollment(table: table, entry: entry)
    }

    static func pendingPlans(for binding: PracticeSyncBinding, zone: TimeZone, in db: Database) throws -> [PracticeSyncStoredOperation] {
        let ids = try UUID.fetchAll(db, sql: "SELECT op_id FROM \(planTable) ORDER BY op_id")
        return try ids.compactMap { id in
            guard let entry = try enrolled(id, for: binding, in: db),
                  case .plan(let plan) = try PracticeRecurringAttendeeWire.decode(entry, in: zone),
                  try PracticeRecurringAttendeeWire.Plan.installed(id, in: db) == plan,
                  try !PracticeBookingSync.isQuarantined(id, in: db),
                  try PracticeRecurringAttendeeReplay.planIsReady(plan, in: db)
            else { return nil }
            return entry
        }
    }

    static func acknowledgePlans(_ receipts: [PracticeSyncStoredOperation], for binding: PracticeSyncBinding,
                                 zone: TimeZone, in db: Database) throws {
        for entry in receipts {
            let id = entry.operation.id
            try PracticeBookingSync.requireAddress(entry, for: binding)
            guard let local = try enrolled(id, for: binding, in: db) else { continue }
            guard local == entry, case .plan(let plan) = try PracticeRecurringAttendeeWire.decode(entry, in: zone),
                  try PracticeRecurringAttendeeWire.Plan.installed(id, in: db) == plan
            else { throw PracticeSyncError.operationIdentityCollision }
            guard try !PracticeBookingSync.isQuarantined(id, in: db) else { continue }
            try PracticeBookingSync.remember(entry, asQuarantined: false, in: db)
            try db.execute(sql: "DELETE FROM scheduled_drop_in_outbox WHERE op_id = ?", arguments: [id])
        }
    }

    /// Locally authored exact bytes establish identity, with no claim of remote delivery.
    static func enrolled(_ id: UUID, for binding: PracticeSyncBinding, in db: Database) throws -> PracticeSyncStoredOperation? {
        let rows = try Row.fetchAll(db, sql: """
            SELECT envelope, ? AS record_type FROM \(planTable) WHERE op_id = ?
            UNION ALL
            SELECT envelope, ? AS record_type FROM \(stopTable) WHERE op_id = ?
            """, arguments: [PracticeRecurringAttendeeWire.planType, id, PracticeRecurringAttendeeWire.stopType, id])
        guard let row = rows.first else { return nil }
        guard rows.count == 1 else { throw PracticeSyncError.operationIdentityCollision }
        let entry = try JSONDecoder().decode(PracticeSyncStoredOperation.self, from: row["envelope"])
        guard entry.operation.id == id, entry.operation.recordType == (row["record_type"] as String)
        else { throw PracticeSyncImportError.unsupportedPayload }
        try PracticeBookingSync.requireAddress(entry, for: binding)
        return entry
    }
}
