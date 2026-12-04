import Foundation
import GRDB
import SlotItDomain

extension PracticeStore {
    /// Enroll an exact choice only for the opted-in development transport.
    func settleSoloMixedAttendanceConflict(_ reviewed: PracticeSoloMixedAttendanceConflictSync.Pair, choosing selectedID: UUID,
                                            for binding: PracticeSyncBinding, id: UUID, enrollForSync: Bool = false) throws -> AttendanceDecision {
        try db.write { db in
            try requireSoloAttendanceTrialBinding(binding, in: db)
            let visit = reviewed.paid.visit
            let before = try ledgerSnapshot(db)
            let prior = before.byID[id]
            let checked = try prior == nil
                ? PracticeSoloMixedAttendanceConflictSync.exactOpenPair(for: visit, binding: binding, snapshot: before, in: self, db: db)
                : PracticeSoloMixedAttendanceConflictSync.installedPair(for: visit, binding: binding, in: self, db: db)
            guard let pair = checked, pair.matches(reviewed) else { throw AttendanceError.outcomeChanged }
            guard pair.heads.contains(selectedID) else { throw AttendanceError.invalidEntry }
            guard try PracticeSoloMixedAttendanceChoiceDelivery.hasAcknowledgedRoots(pair, in: db)
            else { throw AttendanceError.outcomeNeedsReview }

            let decision = selectedID == pair.paid.id ? pair.paid.record.decision : pair.noShow.record.decision
            let operation = OutcomeOperation(appointmentID: visit, decision: decision, predecessors: pair.heads,
                chosenOperationID: selectedID, observedBookingHeads: [pair.paid.record.proof.bookingCreateID])
            let fact = LedgerEntry.Fact.outcome(operation)

            let variants = try PracticeBookingSync.variants(for: id, in: db)
            guard id != binding.practiceID else { throw PracticeSyncError.operationIdentityCollision }
            if let prior {
                let exact = try PracticeSoloMixedAttendanceChoiceDelivery.isSavedChoice(variants, id: id, pair: pair, in: db)
                guard prior.fact == fact, prior.clientID == pair.paid.record.clientID,
                      try exact || (variants.isEmpty && Self.hasMixedAttendanceChoiceIntent(id, in: db))
                else { throw PracticeSyncError.operationIdentityCollision }
                guard try PracticeSoloMixedAttendanceConflictSync.hasOnlyLedgerIDs(pair.heads.union([id]), for: pair,
                    binding: binding, snapshot: before, in: self, db: db),
                    isAppliedMixedAttendanceChoice(id: id, decision: decision, pair: pair, snapshot: before)
                else { throw AttendanceError.outcomeChanged }
                return decision
            }

            guard variants.isEmpty, try !Self.containsBaselineOperationID(id, in: db)
            else { throw PracticeSyncError.operationIdentityCollision }
            let entry = LedgerEntry(id: id, clientID: pair.paid.record.clientID, recordedAt: now(), fact: fact)
            try validateLedgerEntry(entry, in: db)
            try validateDependencies(entry, with: before.byID)
            try LedgerRecords.append(entry, pendingUpload: false, in: db)
            try db.execute(sql: "INSERT INTO ledger_outbox VALUES (?)", arguments: [id])
            if enrollForSync { try PracticeSoloMixedAttendanceChoiceDelivery.enroll(id, pair: pair, for: binding, in: db) }
            let after = try ledgerSnapshot(db)
            guard isAppliedMixedAttendanceChoice(id: id, decision: decision, pair: pair, snapshot: after),
                  after.credits.applied == before.credits.applied, after.credits.reserved == before.credits.reserved
            else { throw AttendanceError.outcomeChanged }
            return decision
        }
    }

    static func hasMixedAttendanceChoiceIntent(_ id: UUID, in db: Database) throws -> Bool {
        if try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM ledger_outbox WHERE op_id = ?)", arguments: [id]) == true {
            return true
        }
        guard let payload = try PracticeLedgerSyncWire.stored(id, in: db)?.payload else { return false }
        return try PracticeBookingSync.variants(for: id, in: db).contains {
            $0.operation.recordType == PracticeSoloMixedAttendanceChoiceDelivery.recordType &&
                (try? PracticeSoloMixedAttendanceChoiceDelivery.decode($0).ledger.payload) == payload
        }
    }

    func isAppliedMixedAttendanceChoice(id: UUID, decision: AttendanceDecision, pair: PracticeSoloMixedAttendanceConflictSync.Pair,
                                                 snapshot: LedgerSnapshot) -> Bool {
        let visit = pair.paid.visit
        let purchaseID = pair.paid.purchase
        let debit = decision.packagePayment == .prepaid(purchaseID) ? 1 : 0
        guard let outcome = snapshot.outcomes[visit], let purchase = snapshot.credits.records[purchaseID] else { return false }
        return outcome.headIDs == [id] && outcome.decision == decision && !outcome.needsResolution &&
            !snapshot.hasPendingOutcome(visit) && snapshot.heldAttendanceReviewPurchasesByVisit[visit] == nil &&
            !snapshot.soloPackageConflicts.contains(visit) && snapshot.soloPackageClaims[purchaseID, default: 0] == debit &&
            snapshot.remainingSoloSessions(in: purchase) == 1 - debit
    }
}

extension PracticeSoloMixedAttendanceConflictSync {
    static func holdsLocalChoice(for visit: UUID, heads: Set<UUID>, paidRoots: Set<UUID>,
                                 binding: PracticeSyncBinding, in db: Database) throws -> Bool {
        guard heads.count == 1, let id = heads.first,
              let saved = try PracticeLedgerSyncWire.stored(id, in: db), case .outcome(let choice) = saved.entry.fact,
              choice.appointmentID == visit, choice.predecessors.count == 2, let selected = choice.chosenOperationID,
              choice.predecessors.contains(selected), !choice.predecessors.isDisjoint(with: paidRoots),
              try PracticeStore.hasMixedAttendanceChoiceIntent(id, in: db)
        else { return false }
        return try PracticeSoloAttendanceConflictSync.witnesses(for: binding, in: db)[visit, default: []].contains {
            $0.installed && $0.record.decision.kind == .noShow && choice.predecessors.contains($0.id)
        }
    }
}
