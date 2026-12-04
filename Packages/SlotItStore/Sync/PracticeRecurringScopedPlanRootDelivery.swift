import Foundation
import GRDB

enum PracticeRecurringScopedPlanRootDelivery {
    static let migration = "practice-scoped-recurring-plan-root-outbox"
    static let table = "practice_sync_scoped_recurring_plan_root_outbox"

    static func migrate(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE \(table) (
                op_id TEXT PRIMARY KEY NOT NULL REFERENCES scheduled_drop_in_outbox(op_id) ON DELETE CASCADE,
                envelope BLOB NOT NULL
            );
            """)
    }

    static func requireAuthority(_ binding: PracticeSyncBinding, in db: Database) throws {
        try PracticeBookingSync.requireActiveBinding(binding, in: db)
        guard binding.account.environment == .development,
              try PracticeBookingSyncEngineState.replayBlockReason(for: binding, in: db) == nil
        else { throw PracticeSyncError.headChanged }
    }

    static func prepare(_ plan: PracticeRecurringAttendeeWire.Plan, id: UUID, for binding: PracticeSyncBinding,
                        in store: PracticeStore, db: Database) throws -> PracticeSyncStoredOperation {
        try requireAuthority(binding, in: db)
        guard id != binding.practiceID, try !PracticeStore.containsBaselineOperationID(id, in: db),
              try PracticeBookingSync.variants(for: id, in: db).isEmpty
        else { throw PracticeSyncError.operationIdentityCollision }
        guard let scope = try PracticeRecurringBaselineMembership.read(for: binding, in: db)?.soloStandingProof(for: plan.seriesID)
        else { throw ScheduledDropInError.scheduleChanged }
        let wire = PracticeRecurringScopedPlanRootWire(plan: plan, ownerRootID: scope.ownerRootID, scopeDigest: scope.digest)
        let operation = PracticeSyncOperation(id: id, recordType: PracticeRecurringScopedPlanRootWire.recordType,
                                             payloadJSON: String(decoding: try encoder().encode(wire), as: UTF8.self))
        let entry = PracticeSyncStoredOperation(operation: operation, address: binding.address(for: id), isBaseline: false)
        _ = try PracticeRecurringScopedPlanRootWire.decode(operation, in: store.timeZone)
        guard try isReady(wire, entry: entry, for: binding, in: store, db: db)
        else { throw ScheduledDropInError.scheduleChanged }
        return entry
    }

    static func enroll(_ entry: PracticeSyncStoredOperation, zone: TimeZone, in db: Database) throws {
        try PracticeScopedRecurringPlanRootEvidence.retain(entry.operation, zone: zone, in: db)
        try PracticeBookingSync.remember(entry, asQuarantined: false, in: db)
        try db.execute(sql: "INSERT INTO \(table) VALUES (?, ?)", arguments: [entry.operation.id, try encoder().encode(entry)])
    }

    static func ownsSavedRoot(_ id: UUID, for binding: PracticeSyncBinding, zone: TimeZone, in db: Database) throws -> Bool {
        guard let operation = try PracticeScopedRecurringPlanRootEvidence.stored(id, in: db) else { return false }
        let entry = PracticeSyncStoredOperation(operation: operation, address: binding.address(for: id), isBaseline: false)
        return try hasCanonicalReceipt(entry, zone: zone, in: db)
    }

    static func pending(for binding: PracticeSyncBinding, in store: PracticeStore, db: Database) throws -> [PracticeSyncStoredOperation] {
        try PracticeBookingSync.requireBinding(binding, in: db)
        guard binding.account.environment == .development, try !PracticeBookingSync.areWritesPaused(in: db),
              try PracticeBookingSyncEngineState.replayBlockReason(for: binding, in: db) == nil else { return [] }
        let rows = try UUID.fetchAll(db, sql: "SELECT op_id FROM \(table) ORDER BY op_id")
        return try rows.compactMap { id in
            guard let entry = try enrolled(id, for: binding, in: db),
                  try hasCanonicalReceipt(entry, zone: store.timeZone, in: db)
            else { return nil }
            let wire = try PracticeRecurringScopedPlanRootWire.decode(entry.operation, in: store.timeZone)
            return try isReady(wire, entry: entry, for: binding, in: store, db: db) ? entry : nil
        }
    }

    static func acknowledge(_ receipts: [PracticeSyncStoredOperation], for binding: PracticeSyncBinding,
                            zone: TimeZone, in db: Database) throws {
        try requireAuthority(binding, in: db)
        for receipt in receipts {
            try PracticeBookingSync.requireAddress(receipt, for: binding)
            _ = try PracticeRecurringScopedPlanRootWire.decode(receipt.operation, in: zone)
            let id = receipt.operation.id
            if let local = try enrolled(id, for: binding, in: db) {
                guard local == receipt else { throw PracticeSyncError.operationIdentityCollision }
                if try hasCanonicalReceipt(local, zone: zone, in: db) {
                    try db.execute(sql: "DELETE FROM scheduled_drop_in_outbox WHERE op_id = ?", arguments: [id])
                }
            } else if let known = try PracticeScopedRecurringPlanRootEvidence.stored(id, in: db), known != receipt.operation {
                throw PracticeSyncError.operationIdentityCollision
            }
        }
    }

    private static func isReady(_ wire: PracticeRecurringScopedPlanRootWire, entry: PracticeSyncStoredOperation,
                                for binding: PracticeSyncBinding, in store: PracticeStore, db: Database) throws -> Bool {
        guard case .ready = try PracticeRecurringPlanRootReceiveChecks.readiness(of: wire, entry: entry,
                                                                                  for: binding, in: store, db: db)
        else { return false }
        let id = entry.operation.id
        return try Bool.fetchOne(db, sql: """
            SELECT NOT EXISTS(SELECT 1 FROM scheduled_drop_in WHERE series_id = ? AND id != ?)
               AND NOT EXISTS(SELECT 1 FROM scheduled_drop_in_stop WHERE schedule_id = ?)
               AND NOT EXISTS(SELECT 1 FROM scheduled_drop_in_revision WHERE schedule_id = ?)
               AND NOT EXISTS(SELECT 1 FROM scheduled_drop_in_skip WHERE schedule_id = ?)
               AND NOT EXISTS(SELECT 1 FROM scheduled_drop_in_history WHERE schedule_id = ?)
            """, arguments: [wire.plan.seriesID, id, id, id, id, id]) == true
    }

    private static func enrolled(_ id: UUID, for binding: PracticeSyncBinding, in db: Database) throws -> PracticeSyncStoredOperation? {
        guard let data = try Data.fetchOne(db, sql: "SELECT envelope FROM \(table) WHERE op_id = ?", arguments: [id])
        else { return nil }
        let entry = try JSONDecoder().decode(PracticeSyncStoredOperation.self, from: data)
        guard entry.operation.id == id else { throw PracticeSyncImportError.unsupportedPayload }
        try PracticeBookingSync.requireAddress(entry, for: binding)
        return entry
    }

    private static func hasCanonicalReceipt(_ entry: PracticeSyncStoredOperation, zone: TimeZone, in db: Database) throws -> Bool {
        let id = entry.operation.id
        return try !PracticeBookingSync.isQuarantined(id, in: db) && PracticeBookingSync.variants(for: id, in: db) == [entry] &&
            PracticeScopedRecurringPlanRootEvidence.represents(entry.operation, zone: zone, in: db)
    }

    private static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }
}
