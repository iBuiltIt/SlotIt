import Foundation
import GRDB
import SlotItDomain

public enum PersonalTransferSettlementError: Error, Equatable, Sendable {
    case unsupportedConflict
    case reviewChanged
    case invalidChoice
}

public struct PersonalTransferConflictReview: Equatable, Sendable {
    public struct Claim: Equatable, Sendable {
        public let evidence: PersonalTransferSettlement.Claim
        public let clientID: UUID
        public let decision: AttendanceDecision
    }

    public let purchaseID: UUID
    public let claims: [Claim]
}

extension PracticeStore {
    /// Finds the local shared-credit review for a booked visit. Pass the
    /// displayed booking and confirmation heads to reject a stale selection.
    public func reviewPersonalTransferConflict(for visitID: UUID, expectedBookingHeads: Set<UUID>? = nil) throws
        -> PersonalTransferConflictReview? {
        try db.read { db in
            guard try !PracticeBookingSync.areWritesPaused(in: db) else { return nil }
            let entries = try LedgerRecords.entries(in: db)
            // Credit projection can suspend one charge. Its saved attendance
            // heads still identify the transfer behind the contested visit.
            let outcomes = LedgerProjection.outcomes(entries)
            guard let outcome = outcomes[visitID], !outcome.needsResolution, !outcome.hasPendingOperations,
                  outcome.headIDs.count == 1, let attendanceID = outcome.headIDs.first,
                  let transferID = outcome.decision?.packagePayment?.purchaseID,
                  let transfer = entries.first(where: { $0.id == transferID }),
                  case .packageCreditMove(let move) = transfer.fact, move.sourceGroupID == nil,
                  move.allocations.count == 1, let allocation = move.allocations.first, allocation.value == 1
            else { return nil }

            let snapshot = try ledgerSnapshot(db, entries: entries)
            do {
                let review = try personalTransferConflict(purchaseID: allocation.key, snapshot: snapshot,
                                                          recordedOutcomes: outcomes, in: db)
                guard let selected = review.claims.first(where: { $0.evidence.visitID == visitID }),
                      selected.evidence.transferID == transferID, selected.evidence.attendanceID == attendanceID,
                      expectedBookingHeads == nil || expectedBookingHeads == selected.evidence.bookingHeads
                else { return nil }
                return review
            } catch PersonalTransferSettlementError.unsupportedConflict {
                return nil
            }
        }
    }

    /// Compares two recorded direct transfers and their booked solo attendance.
    public func reviewPersonalTransferConflict(purchaseID: UUID) throws -> PersonalTransferConflictReview {
        try db.read { db in
            let snapshot = try ledgerSnapshot(db, entries: LedgerRecords.entries(in: db))
            return try personalTransferConflict(purchaseID: purchaseID, snapshot: snapshot, in: db)
        }
    }

    /// Keeps one recorded charge and releases the other's prepaid session.
    public func settlePersonalTransferConflict(_ review: PersonalTransferConflictReview, keeping visitID: UUID,
                                               id: UUID = UUID()) throws -> PersonalTransferSettlement {
        guard let kept = review.claims.first(where: { $0.evidence.visitID == visitID }),
              let released = review.claims.first(where: { $0.evidence.visitID != visitID })
        else { throw PersonalTransferSettlementError.invalidChoice }
        let settlement = PersonalTransferSettlement(purchaseID: review.purchaseID, kept: kept.evidence,
                                                    released: released.evidence, id: id)
        return try db.write { db in
            let before = try ledgerSnapshot(db, entries: LedgerRecords.entries(in: db))
            if let prior = before.byID[id] {
                guard prior.fact == .settlePersonalTransfer(settlement), prior.clientID == released.clientID,
                      settlement.matches(id: id, clientID: prior.clientID, in: before.byID)
                else { throw PracticeSyncError.operationIdentityCollision }
                return settlement
            }
            let current: PersonalTransferConflictReview
            do {
                current = try personalTransferConflict(purchaseID: review.purchaseID, snapshot: before, in: db)
            } catch PersonalTransferSettlementError.unsupportedConflict {
                throw PersonalTransferSettlementError.reviewChanged
            }
            guard current == review else { throw PersonalTransferSettlementError.reviewChanged }
            for operationID in [id, settlement.releaseID] {
                guard try !Self.containsBaselineOperationID(operationID, in: db),
                      try PracticeBookingSync.variants(for: operationID, in: db).isEmpty
                else { throw PracticeSyncError.operationIdentityCollision }
            }

            let time = now()
            let choice = LedgerEntry(id: id, clientID: released.clientID, recordedAt: time, fact: .settlePersonalTransfer(settlement))
            let release = LedgerEntry(id: settlement.releaseID, clientID: released.clientID, recordedAt: time,
                fact: .outcome(settlement.releasedPayment(from: released.decision, settlementID: id)))
            var proposed = before.byID
            proposed[id] = choice
            proposed[release.id] = release
            for entry in [choice, release] {
                try validateLedgerEntry(entry, in: db)
                try validateDependencies(entry, with: proposed)
                try LedgerRecords.append(entry, in: db)
            }
            let after = try ledgerSnapshot(db, entries: LedgerRecords.entries(in: db))
            try verifyPersonalTransferSettlement(settlement, kept: kept, released: release, before: before, after: after)
            return settlement
        }
    }

    private func personalTransferConflict(purchaseID: UUID, snapshot: LedgerSnapshot, recordedOutcomes: [UUID: OutcomeState]? = nil,
                                          in db: Database) throws -> PersonalTransferConflictReview {
        guard let root = snapshot.byID[purchaseID], PracticeLedgerSyncWire.isPersonalPurchase(root),
              case .groupPurchase(let purchase) = root.fact, purchase.sessions == 1,
              try snapshot.packagePurchaseVersion(id: purchaseID).headIDs == [purchaseID]
        else { throw PersonalTransferSettlementError.unsupportedConflict }

        let moves = snapshot.entries.compactMap { entry -> (id: UUID, move: PackageCreditMove)? in
            guard case .packageCreditMove(let move) = entry.fact else { return nil }
            return (entry.id, move)
        }
        let branches = moves.filter { $0.move.allocations[purchaseID] != nil }
        guard branches.count == 2, Set(branches.map { $0.move.recipientID }).count == 2
        else { throw PersonalTransferSettlementError.unsupportedConflict }
        let transferIDs = Set(branches.map(\.id))
        guard !moves.contains(where: { !transferIDs.isDisjoint(with: $0.move.allocations.keys) })
        else { throw PersonalTransferSettlementError.unsupportedConflict }

        let funding = transferIDs.union([purchaseID])
        let paid = snapshot.entries.compactMap { entry -> (id: UUID, outcome: OutcomeOperation)? in
            guard case .outcome(let outcome) = entry.fact,
                  let credit = outcome.decision?.packagePayment?.purchaseID, funding.contains(credit) else { return nil }
            return (entry.id, outcome)
        }
        let visitIDs = Set(paid.map { $0.outcome.appointmentID })
        guard paid.count == 2, visitIDs.count == 2,
              Set(paid.compactMap { $0.outcome.decision?.packagePayment?.purchaseID }) == transferIDs,
              !snapshot.entries.contains(where: { isOutsidePersonalTransferSettlement($0, purchaseID: purchaseID,
                                                                                      funding: funding, visits: visitIDs) })
        else { throw PersonalTransferSettlementError.unsupportedConflict }

        let bookings = try bookingStates(in: db)
        let outcomes = recordedOutcomes ?? LedgerProjection.outcomes(snapshot.entries)
        let claims = try paid.map { id, operation -> PersonalTransferConflictReview.Claim in
            let visitID = operation.appointmentID
            guard let transferID = operation.decision?.packagePayment?.purchaseID,
                  let current = outcomes[visitID], current.headIDs == [id], !current.needsResolution, !current.hasPendingOperations,
                  let booking = bookings.first(where: { $0.id == visitID }), booking.canEdit, booking.group == nil,
                  booking.overlappingBookingIDs.isEmpty, booking.time == current.decision?.scheduled
            else { throw PersonalTransferSettlementError.unsupportedConflict }
            let evidence = PersonalTransferSettlement.Claim(transferID: transferID, visitID: visitID,
                bookingHeads: booking.headIDs.union(booking.confirmationIDs), attendanceID: id)
            guard let charged = PersonalTransferSettlement.chargedVisit(evidence, purchaseID: purchaseID, purchase: purchase,
                                                                      in: snapshot.byID), charged.clientID == booking.clientID
            else { throw PersonalTransferSettlementError.unsupportedConflict }
            return .init(evidence: evidence, clientID: charged.clientID, decision: charged.decision)
        }
        return .init(purchaseID: purchaseID, claims: claims.sorted { $0.evidence.visitID.uuidString < $1.evidence.visitID.uuidString })
    }

    private func isOutsidePersonalTransferSettlement(_ entry: LedgerEntry, purchaseID: UUID,
                                                     funding: Set<UUID>, visits: Set<UUID>) -> Bool {
        switch entry.fact {
        case .settlePersonalTransfer(let settlement):
            return settlement.purchaseID == purchaseID
        case .groupAttendance(let attendance):
            if visits.contains(attendance.appointmentID) { return true }
            guard let decision = attendance.decision else { return false }
            if let payer = decision.purchaseID, funding.contains(payer) { return true }
            return !funding.isDisjoint(with: decision.attendeePayments.values.compactMap(\.purchaseID))
        default:
            return false
        }
    }

    private func verifyPersonalTransferSettlement(_ settlement: PersonalTransferSettlement,
                                                  kept: PersonalTransferConflictReview.Claim, released: LedgerEntry,
                                                  before: LedgerSnapshot, after: LedgerSnapshot) throws {
        let paidVisit = settlement.kept.visitID
        let unpaidVisit = settlement.released.visitID
        let contest = Set([settlement.kept.transferID, settlement.released.transferID])
        let unrelated = before.credits.applied.subtracting(contest)
        let visits = Set([paidVisit, unpaidVisit])
        guard case .outcome(let release) = released.fact,
              after.credits.applied == unrelated.union([settlement.kept.transferID]),
              after.credits.reserved[settlement.purchaseID] == 1,
              let credit = after.credits.records[settlement.kept.transferID],
              after.remainingSoloSessions(in: credit) == 0,
              after.outcomes[paidVisit]?.decision == kept.decision,
              after.outcomes[paidVisit]?.headIDs == [settlement.kept.attendanceID],
              after.outcomes[unpaidVisit]?.decision == release.decision,
              after.outcomes[unpaidVisit]?.headIDs == [released.id],
              !after.hasPendingOutcome(paidVisit), !after.hasPendingOutcome(unpaidVisit),
              after.soloPackageConflicts.isDisjoint(with: visits),
              before.outcomes.filter({ !visits.contains($0.key) }).mapValues(\.decision)
                == after.outcomes.filter({ !visits.contains($0.key) }).mapValues(\.decision),
              before.groupAttendance.reviews == after.groupAttendance.reviews
        else { throw PersonalTransferSettlementError.reviewChanged }
    }
}
