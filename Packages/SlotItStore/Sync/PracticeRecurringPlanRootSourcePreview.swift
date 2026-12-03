import Foundation
import GRDB

extension PracticeStore {
    /// Checks the exact source of a new unnamed solo plan against a verified
    /// download of the same generation. A successful preview is read-only.
    func previewRecurringPlanRootSource(_ id: UUID, against download: PracticeSyncDownload) throws -> PracticeSyncStoredOperation? {
        let binding = download.binding
        guard let active = download.activeHead, active.head.practiceID == binding.practiceID,
              active.head.phase == .active(binding.generation) else { throw PracticeSyncError.invalidBaseline }
        try active.verify(for: binding.account)
        try db.read { try PracticeBookingSync.requireBinding(binding, in: $0) }

        let previewTime = now()
        let scratch = try PracticeStore(inMemoryWith: .gmt, now: { previewTime })
        try scratch.importInitialSyncDownload(download)
        let zone = scratch.timeZone
        guard let expected = try PracticeRecurringPlanRootSourcePreview.settledProjection(of: scratch, download: download)
        else { return nil }
        return try db.read { db in
            try PracticeBookingSync.requireBinding(binding, in: db)
            guard try !PracticeBookingSync.areWritesPaused(in: db),
                  try PracticeBookingSyncEngineState.replayBlockReason(for: binding, in: db) == nil,
                  try PracticeRecurringPlanRootSourcePreview.hasOnlyCandidateIntent(id, in: db),
                  try PracticeRecurringPlanRootSourcePreview.receipts(in: db) == expected.receipts,
                  let entry = try PracticeRecurringAttendeeOutbox.enrolled(id, for: binding, in: db),
                  case .plan(let plan) = try PracticeRecurringAttendeeWire.decode(entry, in: zone),
                  try PracticeRecurringAttendeeWire.Plan.installed(id, in: db) == plan,
                  try PracticeRecurringAttendeeWire.plan(plan).operation(id: id) == entry.operation,
                  try PracticeRecurringPlanRootSourcePreview.hasOriginalSoloScope(for: plan, in: download.baseline, db: db)
            else { return nil }
            let current = try Self.captureInitialSyncSource(in: db)
            guard current.practiceID == binding.practiceID,
                  current.baseline.operations.filter({ $0.id != id }) == expected.baseline.operations
            else { return nil }
            return entry
        }
    }
}

private enum PracticeRecurringPlanRootSourcePreview {
    struct Projection {
        let baseline: PracticeSyncBaseline
        let receipts: [UUID: PracticeSyncStoredOperation]
    }

    static func settledProjection(of scratch: PracticeStore, download: PracticeSyncDownload) throws -> Projection? {
        try scratch.db.read { db in
            guard let received = try receipts(in: db), received.count == download.laterOperations.count,
                  download.laterOperations.allSatisfy({ received[$0.operation.id] == $0 }) else { return nil }
            // A receipt can be accepted into the journal while its projection
            // is still waiting for ancestry. That is not settled evidence.
            let projected = try PracticeStore.captureInitialSyncSource(in: db).baseline
            guard Set(projected.operations.map(\.id)).isSuperset(of: received.keys) else { return nil }
            return Projection(baseline: projected, receipts: received)
        }
    }

    static func receipts(in db: Database) throws -> [UUID: PracticeSyncStoredOperation]? {
        let rows = try Row.fetchAll(db, sql: "SELECT op_id, envelope, quarantined FROM practice_sync_received")
        var received: [UUID: PracticeSyncStoredOperation] = [:]
        for row in rows {
            guard (row["quarantined"] as Bool) == false else { return nil }
            let id: UUID = row["op_id"]
            let entry = try JSONDecoder().decode(PracticeSyncStoredOperation.self, from: row["envelope"])
            guard entry.operation.id == id, received.updateValue(entry, forKey: id) == nil else { return nil }
        }
        return received
    }

    static func hasOnlyCandidateIntent(_ id: UUID, in db: Database) throws -> Bool {
        let raw = "scheduled_drop_in_outbox"
        guard try !Table(raw).filter(Column("op_id") == id).isEmpty(db) else { return false }
        let names = try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type = 'table' AND name GLOB '*_outbox'")
        return try names.allSatisfy { name in
            let table = Table(name)
            if name == raw || name == PracticeRecurringAttendeeOutbox.planTable {
                return try table.filter(Column("op_id") != id).isEmpty(db)
            }
            return try table.all().isEmpty(db)
        }
    }

    static func hasOriginalSoloScope(for plan: PracticeRecurringAttendeeWire.Plan, in baseline: PracticeSyncBaseline,
                                     db: Database) throws -> Bool {
        guard let host = plan.soloHostID, plan.groupID == nil, plan.clientID == nil, !plan.usesOwnSessions,
              baseline.operations.contains(where: { $0.id == plan.seriesID && $0.recordType == "standing-slot-v1" }),
              try PracticeRecurringAttendeeReplay.planIsReady(plan, in: db) else { return false }
        return try Bool.fetchOne(db, sql: """
            SELECT EXISTS (
                SELECT 1 FROM standing_slot slot WHERE slot.id = ? AND slot.client_id = ? AND slot.group_id IS NULL
                AND NOT EXISTS (SELECT 1 FROM standing_slot_revision
                    WHERE series_id = slot.id OR replacement_id = slot.id)
                AND NOT EXISTS (SELECT 1 FROM standing_slot_end WHERE standing_id = slot.id)
                AND NOT EXISTS (SELECT 1 FROM standing_series_deletion WHERE series_id = slot.id)
                AND NOT EXISTS (SELECT 1 FROM client_group_schedule_handover WHERE standing_id = slot.id)
                AND NOT EXISTS (SELECT 1 FROM appointment_op WHERE standing_id = slot.id)
            )
            """, arguments: [plan.seriesID, host]) == true
    }
}
