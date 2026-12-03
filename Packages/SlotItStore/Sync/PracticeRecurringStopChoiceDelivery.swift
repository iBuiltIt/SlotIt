import Foundation
import GRDB

extension PracticeStore {
    public func pendingRecurringStopChoiceSyncOperations(for binding: PracticeSyncBinding) throws -> [PracticeSyncStoredOperation] {
        try db.read { try PracticeRecurringStopChoiceDelivery.pending(for: binding, zone: timeZone, in: $0) }
    }

    /// Acknowledge exact ordinary records confirmed by the verified transport for this binding.
    public func acknowledgeRecurringStopChoiceSyncReceipts(_ receipts: [PracticeSyncStoredOperation],
                                                            for binding: PracticeSyncBinding) throws {
        try db.write { try PracticeRecurringStopChoiceDelivery.acknowledge(receipts, for: binding, zone: timeZone, in: $0) }
    }
}

enum PracticeRecurringStopChoiceDelivery {
    private struct Pending {
        let entry: PracticeSyncStoredOperation
        let choice: PracticeRecurringStopChoices.Choice

        var id: UUID { entry.operation.id }
    }

    static func pending(for binding: PracticeSyncBinding, zone: TimeZone, in db: Database) throws -> [PracticeSyncStoredOperation] {
        try PracticeBookingSync.requireBinding(binding, in: db)
        guard try !PracticeBookingSync.areWritesPaused(in: db),
              try (PracticeBookingSyncEngineState.read(for: binding, in: db)?["replay_block"] as Data?) == nil
        else { return [] }
        let ids = try UUID.fetchAll(db, sql: "SELECT op_id FROM practice_sync_recurring_stop_choice_outbox ORDER BY op_id")
        let ready = try ids.compactMap { id -> Pending? in
            guard let candidate = try enrolled(id, for: binding, zone: zone, in: db),
                  try hasKnownDependencies(candidate, for: binding, zone: zone, in: db) else { return nil }
            return candidate
        }
        guard !ready.isEmpty else { return [] }

        let received = try PracticeRecurringAttendeeReplay.receivedStops(for: binding, zone: zone, in: db)
        return try ready.compactMap { candidate in
            let planID = candidate.choice.planID
            let review = try PracticeRecurringAttendeeReplay.review(planID: planID, stops: received[planID, default: []], in: db)
            guard review.status == .installed, review.visibleHeadID == candidate.id,
                  review.candidates.map(\.id) == [candidate.id] else { return nil }
            return candidate.entry
        }
    }

    static func acknowledge(_ receipts: [PracticeSyncStoredOperation], for binding: PracticeSyncBinding, zone: TimeZone,
                            in db: Database) throws {
        try PracticeBookingSync.requireActiveBinding(binding, in: db)
        var confirmed: Set<UUID> = []
        for receipt in receipts {
            try PracticeBookingSync.requireAddress(receipt, for: binding)
            guard receipt.operation.recordType == PracticeRecurringStopChoices.recordType
            else { throw PracticeSyncImportError.unsupportedStream(receipt.operation.recordType) }
            guard let candidate = try enrolled(receipt.operation.id, for: binding, zone: zone, in: db) else { continue }
            guard candidate.entry == receipt else { throw PracticeSyncError.operationIdentityCollision }
            // A verified in-flight save may have become historical. Its exact receipt
            // still proves delivery, and acknowledging it does not select a visible head.
            if try hasKnownDependencies(candidate, for: binding, zone: zone, in: db) { confirmed.insert(candidate.id) }
        }
        for id in confirmed {
            try db.execute(sql: "DELETE FROM scheduled_drop_in_stop_choice_outbox WHERE op_id = ?", arguments: [id])
        }
    }

    static func hasDeliveredChoice(_ choice: PracticeRecurringStopChoices.Choice, id: UUID, for binding: PracticeSyncBinding,
                                   in db: Database) throws -> Bool {
        let expected = try PracticeRecurringAttendeeWire.choice(choice).operation(id: id)
        guard let known = try confirmedOrdinary(id, for: binding, in: db) else { return false }
        let payload = try PracticeRecurringStopChoices.choiceEvidence(for: id, in: db)
        return known.operation == expected && payload?.utf8.elementsEqual(expected.payloadJSON.utf8) == true
    }

    private static func enrolled(_ id: UUID, for binding: PracticeSyncBinding, zone: TimeZone, in db: Database) throws -> Pending? {
        guard let row = try Row.fetchOne(db, sql: """
            SELECT pending.envelope, choice.payload_json FROM practice_sync_recurring_stop_choice_outbox pending
            JOIN scheduled_drop_in_stop_choice choice ON choice.id = pending.op_id
            WHERE pending.op_id = ?
            """, arguments: [id]) else { return nil }
        let entry = try JSONDecoder().decode(PracticeSyncStoredOperation.self, from: row["envelope"])
        guard !entry.isBaseline, entry.address == binding.address(for: id) else { return nil }
        let stored = PracticeSyncOperation(id: id, recordType: PracticeRecurringStopChoices.recordType, payloadJSON: row["payload_json"])
        guard entry.operation == stored, case .choice(let choice) = try PracticeRecurringAttendeeWire.decode(entry, in: zone)
        else { throw PracticeSyncImportError.unsupportedPayload }
        guard try !PracticeBookingSync.isQuarantined(id, in: db),
              try PracticeBookingSync.variants(for: id, in: db) == [entry] else { return nil }
        return Pending(entry: entry, choice: choice)
    }

    private static func hasKnownDependencies(_ candidate: Pending, for binding: PracticeSyncBinding, zone: TimeZone,
                                             in db: Database) throws -> Bool {
        let choice = candidate.choice
        let planID = choice.planID
        guard try Bool.fetchOne(db, sql: """
            SELECT NOT EXISTS(SELECT 1 FROM scheduled_drop_in_history WHERE schedule_id = ? AND subject = 'stop')
                AND COALESCE((SELECT visible FROM scheduled_drop_in_history WHERE schedule_id = ? AND subject = 'plan'
                              ORDER BY rowid DESC LIMIT 1), 1)
            """, arguments: [planID, planID]) == true,
              let plan = try PracticeRecurringAttendeeWire.Plan.installed(planID, in: db),
              try PracticeRecurringAttendeeReplay.planIsReady(plan, in: db),
              let known = try confirmedOrdinary(planID, for: binding, in: db),
              known.operation.recordType == PracticeRecurringAttendeeWire.planType,
              try PracticeRecurringAttendeeWire.decode(known, in: zone) == .plan(plan) else { return false }

        let graph = try PracticeRecurringStopChoices.graph(for: planID, in: db)
        guard graph.parents[candidate.id] == Set(choice.parentIDs),
              graph.dates[candidate.id] == choice.effectiveDate,
              graph.dates[choice.selectedHeadID] == choice.effectiveDate else { return false }
        var parents = choice.parentIDs
        var seen: Set<UUID> = []
        while let id = parents.popLast() {
            guard seen.insert(id).inserted else { continue }
            guard graph.dates[id] != nil, let known = try confirmedOrdinary(id, for: binding, in: db),
                  known.operation.recordType == PracticeRecurringAttendeeWire.stopType ||
                    known.operation.recordType == PracticeRecurringStopChoices.recordType else { return false }
            let payload: String?
            switch try PracticeRecurringAttendeeWire.decode(known, in: zone) {
            case .stop(let stop) where stop.planID == planID && stop.effectiveDate == graph.dates[id]:
                payload = try PracticeRecurringStopChoices.rootEvidence(for: id, in: db)
            case .choice(let parent) where parent.planID == planID && parent.effectiveDate == graph.dates[id] &&
                Set(parent.parentIDs) == graph.parents[id] && graph.dates[parent.selectedHeadID] == parent.effectiveDate:
                payload = try PracticeRecurringStopChoices.choiceEvidence(for: id, in: db)
                parents += parent.parentIDs
            default:
                return false
            }
            guard let payload, payload.utf8.elementsEqual(known.operation.payloadJSON.utf8) else { return false }
        }
        return true
    }

    private static func confirmedOrdinary(_ id: UUID, for binding: PracticeSyncBinding, in db: Database)
        throws -> PracticeSyncStoredOperation? {
        // The recurring receivers journal plans and stops only on receipt.
        // A locally authored choice also has a raw outbox until its exact acknowledgment.
        // A normalized baseline row with no receipt does not supply either proof.
        guard try !PracticeBookingSync.isQuarantined(id, in: db),
              try Bool.fetchOne(db, sql: """
                  SELECT EXISTS(SELECT op_id FROM scheduled_drop_in_outbox WHERE op_id = ?
                      UNION ALL SELECT op_id FROM scheduled_drop_in_stop_outbox WHERE op_id = ?
                      UNION ALL SELECT op_id FROM scheduled_drop_in_stop_choice_outbox WHERE op_id = ?)
                  """, arguments: [id, id, id]) == false else { return nil }
        let variants = try PracticeBookingSync.variants(for: id, in: db)
        guard variants.count == 1, let receipt = variants.first,
              !receipt.isBaseline, receipt.address == binding.address(for: id) else { return nil }
        return receipt
    }
}
