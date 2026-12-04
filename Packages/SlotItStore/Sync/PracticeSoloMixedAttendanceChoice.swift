import Foundation
import GRDB
import SlotItDomain

extension PracticeStore {
    /// A closed local choice. The ordinary outbox cannot publish this raw intent.
    func settleSoloMixedAttendanceConflict(_ reviewed: PracticeSoloMixedAttendanceConflictSync.Pair, choosing selectedID: UUID,
                                            for binding: PracticeSyncBinding, id: UUID) throws -> AttendanceDecision {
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
            guard try Bool.fetchOne(db, sql: "SELECT NOT EXISTS(SELECT 1 FROM ledger_outbox WHERE op_id IN (?, ?))",
                                    arguments: [pair.paid.id, pair.noShow.id]) == true
            else { throw AttendanceError.outcomeNeedsReview }

            let decision = selectedID == pair.paid.id ? pair.paid.record.decision : pair.noShow.record.decision
            let operation = OutcomeOperation(appointmentID: visit, decision: decision, predecessors: pair.heads,
                chosenOperationID: selectedID, observedBookingHeads: [pair.paid.record.proof.bookingCreateID])
            let fact = LedgerEntry.Fact.outcome(operation)

            guard id != binding.practiceID, try PracticeBookingSync.variants(for: id, in: db).isEmpty
            else { throw PracticeSyncError.operationIdentityCollision }
            if let prior {
                guard prior.fact == fact, prior.clientID == pair.paid.record.clientID,
                      try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM ledger_outbox WHERE op_id = ?)", arguments: [id]) == true
                else { throw PracticeSyncError.operationIdentityCollision }
                guard try PracticeSoloMixedAttendanceConflictSync.hasOnlyLedgerIDs(pair.heads.union([id]), for: pair,
                    binding: binding, snapshot: before, in: self, db: db),
                    isAppliedMixedAttendanceChoice(id: id, decision: decision, pair: pair, snapshot: before)
                else { throw AttendanceError.outcomeChanged }
                return decision
            }

            guard try !Self.containsBaselineOperationID(id, in: db) else { throw PracticeSyncError.operationIdentityCollision }
            let entry = LedgerEntry(id: id, clientID: pair.paid.record.clientID, recordedAt: now(), fact: fact)
            try validateLedgerEntry(entry, in: db)
            try validateDependencies(entry, with: before.byID)
            try LedgerRecords.append(entry, pendingUpload: false, in: db)
            try db.execute(sql: "INSERT INTO ledger_outbox VALUES (?)", arguments: [id])
            let after = try ledgerSnapshot(db)
            guard isAppliedMixedAttendanceChoice(id: id, decision: decision, pair: pair, snapshot: after),
                  after.credits.applied == before.credits.applied, after.credits.reserved == before.credits.reserved
            else { throw AttendanceError.outcomeChanged }
            return decision
        }
    }

    private func isAppliedMixedAttendanceChoice(id: UUID, decision: AttendanceDecision, pair: PracticeSoloMixedAttendanceConflictSync.Pair,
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
              try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM ledger_outbox WHERE op_id = ?)", arguments: [id]) == true
        else { return false }
        return try PracticeSoloAttendanceConflictSync.witnesses(for: binding, in: db)[visit, default: []].contains {
            $0.installed && $0.record.decision.kind == .noShow && choice.predecessors.contains($0.id)
        }
    }
}
