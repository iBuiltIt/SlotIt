import Foundation
import GRDB

enum PracticeScopedRecurringPlanRootEvidence {
    static let migration = "scoped-recurring-plan-root-evidence"
    static let table = "scheduled_drop_in_root_evidence"
    static let baselineRecordType = "scheduled-drop-in-scoped-plan-v2"

    static func migrate(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE \(table) (
                schedule_id TEXT PRIMARY KEY NOT NULL REFERENCES scheduled_drop_in(id) ON DELETE CASCADE,
                record_type TEXT NOT NULL,
                payload_json TEXT NOT NULL
            )
            """)
    }

    static func stored(_ id: UUID, in db: Database) throws -> PracticeSyncOperation? {
        try Row.fetchOne(db, sql: "SELECT * FROM \(table) WHERE schedule_id = ?", arguments: [id]).map(operation)
    }

    static func represents(_ operation: PracticeSyncOperation, zone: TimeZone, in db: Database) throws -> Bool {
        guard try stored(operation.id, in: db) == operation else { return false }
        try validate(operation, zone: zone, in: db)
        return true
    }

    /// The materialized plan and this historical wire operation belong in the same transaction.
    static func retain(_ operation: PracticeSyncOperation, zone: TimeZone, in db: Database) throws {
        try validate(operation, zone: zone, in: db)
        if let previous = try stored(operation.id, in: db) {
            guard previous == operation else { throw PracticeSyncError.operationIdentityCollision }
            return
        }
        try db.execute(sql: "INSERT INTO \(table) (schedule_id, record_type, payload_json) VALUES (?, ?, ?)",
                       arguments: [operation.id, operation.recordType, operation.payloadJSON])
    }

    static func validateAll(zone: TimeZone, in db: Database) throws {
        for row in try Row.fetchAll(db, sql: "SELECT * FROM \(table)") {
            try validate(operation(row), zone: zone, in: db)
        }
    }

    private static func operation(_ row: Row) throws -> PracticeSyncOperation {
        try PracticeSyncOperation(id: row.decode(forColumn: "schedule_id"), recordType: row.decode(forColumn: "record_type"),
                                  payloadJSON: row.decode(forColumn: "payload_json"))
    }

    private static func validate(_ operation: PracticeSyncOperation, zone: TimeZone, in db: Database) throws {
        guard operation.recordType == PracticeRecurringScopedPlanRootWire.recordType,
              let installed = try PracticeRecurringAttendeeWire.Plan.installed(operation.id, in: db),
              try PracticeRecurringScopedPlanRootWire.decode(operation, in: zone).plan == installed
        else { throw PracticeSyncImportError.unsupportedPayload }
    }
}
