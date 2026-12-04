import Foundation
import GRDB
import SlotItDomain

extension PracticeStore {
    static func validateDirectPrepaidHistory(ledger: [UUID: LedgerEntry], bookings: [UUID: BookingOperation]) throws {
        var settledPurchases: Set<UUID> = []
        for entry in ledger.values where entry.isDirectPrepaidSettlementEvidence {
            switch entry.fact {
            case .settleDirectPrepaid(let choice):
                guard settledPurchases.insert(choice.purchaseID).inserted,
                      choice.matches(id: entry.id, clientID: entry.clientID, in: ledger)
                else { throw PracticeBackupError.damaged }
                for claim in [choice.kept, choice.released] {
                    guard let booking = bookings[claim.bookingCreateID], booking.kind == .create,
                          booking.predecessors.isEmpty, booking.appointmentID == claim.visitID,
                          booking.clientID == entry.clientID, booking.group == nil, booking.standingSlotID == nil,
                          booking.occurrenceDate == nil, let attendance = ledger[claim.attendanceID],
                          case .outcome(let outcome) = attendance.fact, let decision = outcome.decision,
                          booking.time == decision.scheduled
                    else { throw PracticeBackupError.damaged }
                }
            case .outcome(let outcome):
                guard let id = outcome.directPrepaidSettlementID, let audit = ledger[id],
                      case .settleDirectPrepaid(let choice) = audit.fact, choice.releaseID == entry.id
                else { throw PracticeBackupError.damaged }
            default:
                break
            }
        }
    }

    /// Save the exact reviewed local choice. Ordinary delivery has no route for the pair.
    func settleDirectPrepaidConflict(_ review: BoundDirectPrepaidConflictReview, keeping visitID: UUID,
                                    id: UUID) throws -> DirectPrepaidSettlement {
        try db.write { db in
            let binding = review.binding
            try PracticeBookingSync.requireActiveBinding(binding, in: db)
            guard binding.account.environment == .development,
                  try PracticeBookingSyncEngineState.replayBlockReason(for: binding, in: db) == nil
            else { throw PracticeSyncError.headChanged }
            guard review.claims.count == 2, Set(review.claims.map(\.attendanceReceipt.operation.recordType)).count == 1,
                  let winner = review.claims.first(where: { $0.visitID == visitID }),
                  let loser = review.claims.first(where: { $0.visitID != visitID })
            else { throw AttendanceError.invalidEntry }

            let choice = DirectPrepaidSettlement(purchaseID: review.purchaseID, kept: winner.evidence,
                                                 released: loser.evidence, id: id)
            let requiredIDs = choice.fundingEntries.union([winner.bookingCreateID, loser.bookingCreateID, id, choice.releaseID])
            guard try !requiredIDs.contains(where: { try PracticeBookingSync.isQuarantined($0, in: db) })
            else { throw PracticeSyncError.operationIdentityCollision }

            let before = try ledgerSnapshot(db, entries: LedgerRecords.entries(in: db))
            if let prior = before.byID[id] {
                guard prior.fact == .settleDirectPrepaid(choice), prior.clientID == review.clientID,
                      choice.matches(id: id, clientID: prior.clientID, in: before.byID),
                      let purchase = try PracticeLedgerSyncWire.stored(choice.purchaseID, in: db),
                      try PracticeDirectPrepaidBaselineMembership.confirms(purchase, for: binding, in: db)
                else { throw PracticeSyncError.operationIdentityCollision }
                for claim in review.claims {
                    guard let original = try PracticeLedgerSyncWire.stored(claim.attendanceID, in: db),
                          try Self.directPrepaidReceipt(for: original, purchase: purchase, bookingCreate: claim.bookingReceipt,
                                                       binding: binding, in: db) == claim.attendanceReceipt,
                          try PracticeBookingSync.variants(for: claim.bookingCreateID, in: db) == [claim.bookingReceipt]
                    else { throw PracticeSyncError.operationIdentityCollision }
                }
                return choice
            }
            guard try directPrepaidConflict(for: visitID, binding: binding, snapshot: before, in: db) == review
            else { throw AttendanceError.outcomeChanged }

            for operationID in [id, choice.releaseID] {
                guard try !Self.containsBaselineOperationID(operationID, in: db),
                      try PracticeBookingSync.variants(for: operationID, in: db).isEmpty
                else { throw PracticeSyncError.operationIdentityCollision }
            }

            let time = now()
            let audit = LedgerEntry(id: id, clientID: review.clientID, recordedAt: time, fact: .settleDirectPrepaid(choice))
            let outcome = choice.releasedPayment(from: loser.decision, settlementID: id)
            let release = LedgerEntry(id: choice.releaseID, clientID: review.clientID, recordedAt: time, fact: .outcome(outcome))
            var proposed = before.byID
            proposed[id] = audit
            proposed[release.id] = release
            for entry in [audit, release] {
                try validateLedgerEntry(entry, in: db)
                try validateDependencies(entry, with: proposed)
                try LedgerRecords.append(entry, in: db)
            }

            let after = try ledgerSnapshot(db, entries: LedgerRecords.entries(in: db))
            let visits = Set([winner.visitID, loser.visitID])
            guard after.outcomes[winner.visitID]?.headIDs == [winner.attendanceID],
                  after.outcomes[winner.visitID]?.decision == winner.decision,
                  after.outcomes[loser.visitID]?.headIDs == [release.id],
                  after.outcomes[loser.visitID]?.decision == outcome.decision,
                  !after.hasPendingOutcome(winner.visitID), !after.hasPendingOutcome(loser.visitID),
                  after.soloPackageConflicts.isDisjoint(with: visits),
                  after.soloPackageClaims[review.purchaseID] == 1,
                  let purchase = after.credits.records[review.purchaseID],
                  after.remainingSoloSessions(in: purchase) == 0,
                  after.credits.applied == before.credits.applied, after.credits.reserved == before.credits.reserved,
                  after.outcomes.filter({ !visits.contains($0.key) }) == before.outcomes.filter({ !visits.contains($0.key) }),
                  after.groupAttendance.reviews == before.groupAttendance.reviews
            else { throw AttendanceError.outcomeChanged }
            return choice
        }
    }
}

private extension BoundDirectPrepaidConflictReview.Claim {
    var evidence: DirectPrepaidSettlement.Claim {
        .init(visitID: visitID, bookingCreateID: bookingCreateID, attendanceID: attendanceID)
    }
}

extension LedgerEntry {
    var isDirectPrepaidSettlementEvidence: Bool {
        switch fact {
        case .settleDirectPrepaid: true
        case .outcome(let operation): operation.directPrepaidSettlementID != nil
        default: false
        }
    }
}
