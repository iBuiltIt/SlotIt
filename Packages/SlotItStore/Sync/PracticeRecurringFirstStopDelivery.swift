import Foundation
import GRDB

extension PracticeStore {
    public func pendingRecurringFirstStopSyncOperations(for binding: PracticeSyncBinding) throws -> [PracticeSyncStoredOperation] {
        try db.read { try PracticeRecurringFirstStopDelivery.pending(for: binding, zone: timeZone, in: $0) }
    }

    /// Acknowledge only exact ordinary records confirmed by the verified transport for this binding.
    public func acknowledgeRecurringFirstStopSyncReceipts(_ receipts: [PracticeSyncStoredOperation],
                                                          for binding: PracticeSyncBinding) throws {
        try db.write { try PracticeRecurringFirstStopDelivery.acknowledge(receipts, for: binding, zone: timeZone, in: $0) }
    }
}

enum PracticeRecurringFirstStopDelivery {
    private struct Candidate {
        let stop: PracticeRecurringAttendeeWire.Stop
        let entry: PracticeSyncStoredOperation
    }

    static func pending(for binding: PracticeSyncBinding, zone: TimeZone, in db: Database) throws -> [PracticeSyncStoredOperation] {
        try PracticeBookingSync.requireBinding(binding, in: db)
        guard try !PracticeBookingSync.areWritesPaused(in: db),
              try (PracticeBookingSyncEngineState.read(for: binding, in: db)?["replay_block"] as Data?) == nil
        else { return [] }
        let ids = try UUID.fetchAll(db, sql: "SELECT op_id FROM \(PracticeRecurringAttendeeOutbox.stopTable) ORDER BY op_id")
        let baseline = try PracticeRecurringBaselineMembership.read(for: binding, in: db)
        let ready = try ids.compactMap { id -> Candidate? in
            guard let candidate = try enrolled(id, for: binding, zone: zone, in: db),
                  try hasKnownContext(candidate, for: binding, baseline: baseline, zone: zone, in: db) else { return nil }
            return candidate
        }
        guard !ready.isEmpty else { return [] }
        let received = try PracticeRecurringAttendeeReplay.receivedStops(for: binding, zone: zone, in: db)
        return try ready.compactMap { candidate in
            let planID = candidate.stop.planID
            let review = try PracticeRecurringAttendeeReplay.review(planID: planID, stops: received[planID, default: []], in: db)
            let linkedHistory = review.status == .stopHistoryNeedsReview
                ? try PracticeRecurringAttendeeChanges.hasOnlyLinkedStopHistory(candidate.stop.id, for: planID, binding: binding, in: db)
                : false
            guard review.status == .installed || review.status == .competingDates || linkedHistory,
                  try isCurrentOrNeededByLocalChoice(candidate.stop, for: binding, in: db) else { return nil }
            return candidate.entry
        }
    }

    static func acknowledge(_ receipts: [PracticeSyncStoredOperation], for binding: PracticeSyncBinding, zone: TimeZone,
                            in db: Database) throws {
        try PracticeBookingSync.requireActiveBinding(binding, in: db)
        let baseline = try PracticeRecurringBaselineMembership.read(for: binding, in: db)
        var confirmed: [UUID: PracticeSyncStoredOperation] = [:]
        for receipt in receipts {
            try PracticeBookingSync.requireAddress(receipt, for: binding)
            guard receipt.operation.recordType == PracticeRecurringAttendeeWire.stopType
            else { throw PracticeSyncImportError.unsupportedStream(receipt.operation.recordType) }
            guard let candidate = try enrolled(receipt.operation.id, for: binding, zone: zone, in: db) else { continue }
            guard candidate.entry == receipt else { throw PracticeSyncError.operationIdentityCollision }
            if try hasKnownContext(candidate, for: binding, baseline: baseline, zone: zone, in: db) {
                confirmed[receipt.operation.id] = receipt
            }
        }

        // An exact in-flight receipt can prove delivery of a historical root.
        // Recording that evidence leaves the current graph and visible cutoff intact.
        for (id, entry) in confirmed {
            try PracticeBookingSync.remember(entry, asQuarantined: false, in: db)
            try PracticeRecurringStopChoices.storeRootEvidence(for: id, exactPayload: entry.operation.payloadJSON, in: db)
            try db.execute(sql: "DELETE FROM scheduled_drop_in_stop_outbox WHERE op_id = ?", arguments: [id])
        }
    }

    private static func enrolled(_ id: UUID, for binding: PracticeSyncBinding, zone: TimeZone, in db: Database) throws -> Candidate? {
        guard try Bool.fetchOne(db, sql: """
            SELECT EXISTS(SELECT 1 FROM \(PracticeRecurringAttendeeOutbox.stopTable) WHERE op_id = ?)
            """, arguments: [id]) == true else { return nil }
        do {
            guard let entry = try PracticeRecurringAttendeeOutbox.enrolled(id, for: binding, in: db),
                  case .stop(let stop) = try PracticeRecurringAttendeeWire.decode(entry, in: zone),
                  try PracticeRecurringAttendeeWire.Stop.installed(withID: id, in: db) == stop
            else { throw PracticeSyncImportError.unsupportedPayload }
            return Candidate(stop: stop, entry: entry)
        } catch PracticeSyncError.headChanged {
            return nil
        }
    }

    private static func hasKnownContext(_ candidate: Candidate, for binding: PracticeSyncBinding,
                                        baseline: PracticeRecurringBaselineMembership?, zone: TimeZone, in db: Database) throws -> Bool {
        let planID = candidate.stop.planID
        let id = candidate.stop.id
        let linkedHistory = try PracticeRecurringAttendeeChanges.hasOnlyLinkedStopHistory(id, for: planID, binding: binding, in: db)
        guard try !PracticeBookingSync.isQuarantined(id, in: db),
              try PracticeRecurringStopChoiceDelivery.hasKnownVisiblePlan(planID, for: binding, baseline: baseline, zone: zone,
                                                                          includesStopHistory: linkedHistory, in: db),
              try !hasPendingPlanHistory(planID, includesLinkedStopHistory: linkedHistory, in: db) else { return false }
        let variants = try PracticeBookingSync.variants(for: id, in: db)
        guard variants.isEmpty || variants == [candidate.entry] else { return false }
        let payload = try PracticeRecurringStopChoices.rootEvidence(for: id, in: db)
        return payload.map { $0.utf8.elementsEqual(candidate.entry.operation.payloadJSON.utf8) } ?? true
    }

    private static func hasPendingPlanHistory(_ planID: UUID, includesLinkedStopHistory: Bool, in db: Database) throws -> Bool {
        try Bool.fetchOne(db, sql: """
            SELECT EXISTS(
                SELECT 1 FROM scheduled_drop_in_revision_outbox pending
                JOIN scheduled_drop_in_revision revision ON revision.id = pending.op_id WHERE revision.schedule_id = ?
                UNION ALL
                SELECT 1 FROM scheduled_drop_in_skip_outbox pending
                JOIN scheduled_drop_in_skip skip ON skip.id = pending.op_id WHERE skip.schedule_id = ?
                UNION ALL
                SELECT 1 FROM scheduled_drop_in_history_outbox pending
                JOIN scheduled_drop_in_history history ON history.id = pending.op_id WHERE history.schedule_id = ? AND NOT ?
            )
            """, arguments: [planID, planID, planID, includesLinkedStopHistory]) == true
    }

    private static func isCurrentOrNeededByLocalChoice(_ stop: PracticeRecurringAttendeeWire.Stop, for binding: PracticeSyncBinding,
                                                        in db: Database) throws -> Bool {
        let graph = try PracticeRecurringStopChoices.graph(for: stop.planID, in: db)
        if graph.heads.contains(stop.id) { return true }
        guard let visible = graph.visibleID, graph.heads == [visible],
              try PracticeRecurringStopChoices.hasPendingIntent(visible, binding: binding, in: db) else { return false }

        // A current locally approved choice needs its original immutable inputs,
        // even when the owner settles the dates before an earlier send finishes.
        var ancestors = Array(graph.parents[visible, default: []])
        var visited: Set<UUID> = []
        while let id = ancestors.popLast() {
            if id == stop.id { return true }
            if visited.insert(id).inserted { ancestors += graph.parents[id, default: []] }
        }
        return false
    }
}
