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
        let currentBookingHeads: Set<UUID>
    }

    public let purchaseID: UUID
    public let claims: [Claim]
    public let comparedChoiceIDs: Set<UUID>
}

public struct BoundPersonalTransferConflictReview: Equatable, Sendable {
    public let binding: PracticeSyncBinding
    public let review: PersonalTransferConflictReview

    fileprivate init(binding: PracticeSyncBinding, review: PersonalTransferConflictReview) {
        self.binding = binding
        self.review = review
    }
}

extension PracticeStore {
    /// Finds the local shared-credit review for a booked visit. Pass the
    /// displayed booking and confirmation heads to reject a stale selection.
    public func reviewPersonalTransferConflict(for visitID: UUID, expectedBookingHeads: Set<UUID>? = nil) throws
        -> PersonalTransferConflictReview? {
        try locatePersonalTransferConflict(for: visitID, expectedBookingHeads: expectedBookingHeads, binding: nil)
    }

    /// Compare both visits in the accepted generation and retain that scope for Save.
    public func reviewPersonalTransferConflict(for visitID: UUID, expectedBookingHeads: Set<UUID>? = nil,
                                               binding: PracticeSyncBinding) throws -> BoundPersonalTransferConflictReview? {
        try locatePersonalTransferConflict(for: visitID, expectedBookingHeads: expectedBookingHeads, binding: binding)
            .map { BoundPersonalTransferConflictReview(binding: binding, review: $0) }
    }

    private func locatePersonalTransferConflict(for visitID: UUID, expectedBookingHeads: Set<UUID>?,
                                                binding: PracticeSyncBinding?) throws -> PersonalTransferConflictReview? {
        try db.read { db in
            if let binding {
                try requirePersonalTransferReviewAccess(binding, in: db)
            } else if try PracticeBookingSync.areWritesPaused(in: db) {
                return nil
            }
            let entries = try LedgerRecords.entries(in: db)
            // Credit projection can suspend one charge. Its saved attendance
            // heads still identify the transfer behind the contested visit.
            let outcomes = transferClaimOutcomes(entries)
            guard let outcome = outcomes[visitID], !outcome.needsResolution, !outcome.hasPendingOperations,
                  outcome.headIDs.count == 1, let attendanceID = outcome.headIDs.first,
                  let transferID = outcome.decision?.packagePayment?.purchaseID,
                  let funding = entries.first(where: { $0.id == transferID }),
                  let ancestry = transferAncestry(for: funding, in: Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0) }))
            else { return nil }

            let snapshot = try ledgerSnapshot(db, entries: entries)
            do {
                let review = try personalTransferConflict(purchaseID: ancestry.purchaseID, snapshot: snapshot,
                                                          recordedOutcomes: outcomes, in: db)
                guard let selected = review.claims.first(where: { $0.evidence.visitID == visitID }),
                      selected.evidence.transferID == transferID, selected.evidence.attendanceID == attendanceID,
                      expectedBookingHeads == nil || expectedBookingHeads == selected.currentBookingHeads
                else { return nil }
                if let binding {
                    try requireUndisputedPersonalTransferReview(review, in: db)
                    try requireNoPendingPersonalTransferEvidence(review, binding: binding, in: db)
                }
                return review
            } catch PersonalTransferSettlementError.unsupportedConflict {
                return nil
            }
        }
    }

    /// Compares two paid solo claims to one original receipt.
    public func reviewPersonalTransferConflict(purchaseID: UUID) throws -> PersonalTransferConflictReview {
        try db.read { db in
            let snapshot = try ledgerSnapshot(db, entries: LedgerRecords.entries(in: db))
            return try personalTransferConflict(purchaseID: purchaseID, snapshot: snapshot, in: db)
        }
    }

    /// Keeps one recorded charge and releases the other's prepaid session.
    public func settlePersonalTransferConflict(_ review: PersonalTransferConflictReview, keeping visitID: UUID,
                                               id: UUID = UUID()) throws -> PersonalTransferSettlement {
        try commitPersonalTransferConflict(review, keeping: visitID, binding: nil, id: id)
    }

    /// Save against the comparison's exact binding. Reuse the same ID after an interrupted response.
    public func settlePersonalTransferConflict(_ comparison: BoundPersonalTransferConflictReview, keeping visitID: UUID,
                                               id: UUID) throws -> PersonalTransferSettlement {
        try commitPersonalTransferConflict(comparison.review, keeping: visitID, binding: comparison.binding, id: id)
    }

    private func commitPersonalTransferConflict(_ review: PersonalTransferConflictReview, keeping visitID: UUID,
                                                binding: PracticeSyncBinding?, id: UUID) throws -> PersonalTransferSettlement {
        try db.write { db in
            if let binding {
                try requirePersonalTransferReviewAccess(binding, in: db)
                try requireUndisputedPersonalTransferReview(review, in: db)
            }
            guard let kept = review.claims.first(where: { $0.evidence.visitID == visitID }),
                  let released = review.claims.first(where: { $0.evidence.visitID != visitID })
            else { throw PersonalTransferSettlementError.invalidChoice }
            let settlement = PersonalTransferSettlement(purchaseID: review.purchaseID, kept: kept.evidence,
                released: released.evidence, id: id, comparedChoices: review.comparedChoiceIDs)
            if binding != nil {
                guard try !PracticeBookingSync.isQuarantined(id, in: db),
                      try !PracticeBookingSync.isQuarantined(settlement.releaseID, in: db)
                else { throw PracticeSyncError.operationIdentityCollision }
            }
            let before = try ledgerSnapshot(db, entries: LedgerRecords.entries(in: db))
            if let prior = before.byID[id] {
                guard prior.fact == .settlePersonalTransfer(settlement), prior.clientID == released.clientID,
                      settlement.matches(id: id, clientID: prior.clientID, in: before.byID)
                else { throw PracticeSyncError.operationIdentityCollision }
                return settlement
            }
            if let binding { try requireNoPendingPersonalTransferEvidence(review, binding: binding, in: db) }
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

    private func requirePersonalTransferReviewAccess(_ binding: PracticeSyncBinding, in db: Database) throws {
        try PracticeBookingSync.requireActiveBinding(binding, in: db)
        guard try PracticeBookingSyncEngineState.replayBlockReason(for: binding, in: db) == nil
        else { throw PracticeSyncError.headChanged }
    }

    private func requireUndisputedPersonalTransferReview(_ review: PersonalTransferConflictReview, in db: Database) throws {
        var ids = review.comparedChoiceIDs.union([review.purchaseID])
        for claim in review.claims {
            let evidence = claim.evidence
            ids.formUnion(evidence.bookingHeads)
            ids.formUnion(claim.currentBookingHeads)
            ids.formUnion(evidence.transferPath(from: review.purchaseID))
            ids.insert(evidence.attendanceID)
            ids.formUnion(try BookingRecords.operations(in: db, appointmentID: evidence.visitID).map(\.id))
        }
        guard try !ids.contains(where: { try PracticeBookingSync.isQuarantined($0, in: db) })
        else { throw PracticeSyncError.operationIdentityCollision }
    }

    private func requireNoPendingPersonalTransferEvidence(_ review: PersonalTransferConflictReview, binding: PracticeSyncBinding,
                                                          in db: Database) throws {
        if let direct = review.claims.first(where: { $0.evidence.transferID == review.purchaseID }) {
            guard try Self.hasOrdinaryTransferContestClaim(direct.evidence.attendanceID, for: binding, in: db)
            else { throw PersonalTransferSettlementError.unsupportedConflict }
        }
        let visits = Set(review.claims.map(\.evidence.visitID))
        let pendingBookings = try PracticeBookingSync.stagedOperations(for: binding, in: db)
        let heldBookings = try PracticeBookingSync.heldOperations(in: db)
        guard !(pendingBookings + heldBookings).contains(where: { visits.contains($0.appointmentID) })
        else { throw PersonalTransferSettlementError.reviewChanged }

        let funding = Set(review.claims.flatMap { $0.evidence.transferPath(from: review.purchaseID) + [$0.evidence.attendanceID] })
            .union([review.purchaseID])
        let staged = try PracticeLedgerSyncReplay.unprojectedRecords(for: binding, includingQuarantined: true, in: db)
        let hasRival = staged.contains { record in
            let entry = record.entry
            let dependencies = PracticeLedgerSyncReplay.dependencies(entry, predecessors: previousEntries(for: entry))
            if !funding.isDisjoint(with: dependencies) { return true }
            switch entry.fact {
            case .outcome(let outcome): return visits.contains(outcome.appointmentID)
            case .groupAttendance(let outcome): return visits.contains(outcome.appointmentID)
            default: return false
            }
        }
        guard !hasRival else { throw PersonalTransferSettlementError.reviewChanged }
    }

    static func hasOrdinaryTransferContestClaim(_ id: UUID, for binding: PracticeSyncBinding, in db: Database) throws -> Bool {
        guard var record = try PracticeLedgerSyncWire.stored(id, in: db), try !PracticeBookingSync.isQuarantined(id, in: db)
        else { return false }
        let receipts = try PracticeBookingSync.variants(for: id, in: db)
        if receipts.isEmpty {
            return try PracticeDirectPrepaidBaselineMembership.confirmsOrdinaryPaidClaim(record, for: binding, in: db)
        }
        record.recordType = PracticeLedgerSyncWire.ordinaryRecordType
        return receipts == [PracticeLedgerSyncWire.envelope(record, for: binding)]
    }

    private func transferAncestry(for funding: LedgerEntry, in entries: [UUID: LedgerEntry])
        -> (purchaseID: UUID, path: [UUID])? {
        var current = funding
        var path: [UUID] = []
        var visited: Set<UUID> = []
        while !PracticeLedgerSyncWire.isPersonalPurchase(current) {
            guard visited.insert(current.id).inserted, case .packageCreditMove(let move) = current.fact,
                  move.sourceGroupID == nil, move.allocations.count == 1, let allocation = move.allocations.first,
                  allocation.value == 1, let source = entries[allocation.key] else { return nil }
            path.append(current.id)
            current = source
        }
        return (current.id, Array(path.reversed()))
    }

    private func personalTransferConflict(purchaseID: UUID, snapshot: LedgerSnapshot, recordedOutcomes: [UUID: OutcomeState]? = nil,
                                          in db: Database) throws -> PersonalTransferConflictReview {
        guard let root = snapshot.byID[purchaseID], PracticeLedgerSyncWire.isPersonalPurchase(root),
              case .groupPurchase(let purchase) = root.fact, purchase.sessions == 1,
              try snapshot.packagePurchaseVersion(id: purchaseID).headIDs == [purchaseID]
        else { throw PersonalTransferSettlementError.unsupportedConflict }

        var transfersBySource: [UUID: [UUID]] = [:]
        for entry in snapshot.entries {
            guard case .packageCreditMove(let move) = entry.fact else { continue }
            for source in move.allocations.keys { transfersBySource[source, default: []].append(entry.id) }
        }
        var funding: Set<UUID> = []
        var toVisit = [purchaseID]
        while let id = toVisit.popLast() {
            if funding.insert(id).inserted { toVisit.append(contentsOf: transfersBySource[id, default: []]) }
        }
        guard funding.count > 1 else { throw PersonalTransferSettlementError.unsupportedConflict }
        let choices = PersonalTransferSettlement.currentChoices(snapshot.entries).filter { $0.choice.purchaseID == purchaseID }
        guard choices.isEmpty || Set(choices.map(\.choice.kept.attendanceID)).count > 1
        else { throw PersonalTransferSettlementError.unsupportedConflict }
        let paid = snapshot.entries.compactMap { entry -> (id: UUID, outcome: OutcomeOperation)? in
            guard case .outcome(let outcome) = entry.fact,
                  let credit = outcome.decision?.packagePayment?.purchaseID, funding.contains(credit) else { return nil }
            return (entry.id, outcome)
        }
        let visitIDs = Set(paid.map { $0.outcome.appointmentID })
        guard paid.count == 2, visitIDs.count == 2,
              Set(paid.compactMap { $0.outcome.decision?.packagePayment?.purchaseID }).count == 2,
              !snapshot.entries.contains(where: { isOutsidePersonalTransferSettlement($0, funding: funding, visits: visitIDs) })
        else { throw PersonalTransferSettlementError.unsupportedConflict }

        let bookings = try bookingStates(in: db)
        let outcomes = recordedOutcomes ?? transferClaimOutcomes(snapshot.entries)
        let claims = try paid.map { id, operation -> PersonalTransferConflictReview.Claim in
            let visitID = operation.appointmentID
            guard let transferID = operation.decision?.packagePayment?.purchaseID,
                  let transfer = snapshot.byID[transferID],
                  let ancestry = transferAncestry(for: transfer, in: snapshot.byID), ancestry.purchaseID == purchaseID,
                  let current = outcomes[visitID], current.headIDs == [id], !current.needsResolution, !current.hasPendingOperations,
                  let booking = bookings.first(where: { $0.id == visitID }), booking.group == nil,
                  booking.overlappingBookingIDs.isEmpty, supportsIndependentTransferReview(booking),
                  let paidHeads = try paidBookingHeads(for: operation, booking: booking, in: db)
            else { throw PersonalTransferSettlementError.unsupportedConflict }
            let evidence = PersonalTransferSettlement.Claim(transferID: transferID, visitID: visitID,
                bookingHeads: paidHeads, attendanceID: id, earlierTransfers: Array(ancestry.path.dropLast()))
            guard let charged = PersonalTransferSettlement.chargedVisit(evidence, purchaseID: purchaseID, purchase: purchase,
                                                                      in: snapshot.byID), charged.clientID == booking.clientID
            else { throw PersonalTransferSettlementError.unsupportedConflict }
            return .init(evidence: evidence, clientID: charged.clientID, decision: charged.decision,
                         currentBookingHeads: booking.headIDs.union(booking.confirmationIDs))
        }
        let reviewedFunding = Set(claims.flatMap { $0.evidence.transferPath(from: purchaseID) }).union([purchaseID])
        guard reviewedFunding == funding, Set(claims.map(\.clientID)).count == 2
        else { throw PersonalTransferSettlementError.unsupportedConflict }
        return .init(purchaseID: purchaseID, claims: claims.sorted { $0.evidence.visitID.uuidString < $1.evidence.visitID.uuidString },
                     comparedChoiceIDs: Set(choices.map(\.entry.id)))
    }

    private func supportsIndependentTransferReview(_ booking: BookingState) -> Bool {
        booking.canEdit || (booking.phase == .conflict && booking.heads.allSatisfy {
            $0.kind == .move || $0.kind == .resolve
        })
    }

    private func paidBookingHeads(for operation: OutcomeOperation, booking: BookingState, in db: Database) throws -> Set<UUID>? {
        guard let paidHeads = operation.observedBookingHeads else {
            guard booking.canEdit, booking.time == operation.decision?.scheduled else { return nil }
            return booking.headIDs.union(booking.confirmationIDs)
        }
        let history = try BookingRecords.operations(in: db, appointmentID: booking.id)
        let byID = Dictionary(uniqueKeysWithValues: history.map { ($0.id, $0) })
        var observed: [BookingOperation] = []
        var visited: Set<UUID> = []
        var pending = Array(paidHeads)
        while let id = pending.popLast() {
            guard visited.insert(id).inserted else { continue }
            guard let operation = byID[id] else { return nil }
            observed.append(operation)
            pending.append(contentsOf: operation.predecessors)
        }
        guard let scheduled = BookingSchedule.project(observed).first, scheduled.canEdit,
              scheduled.headIDs == paidHeads, scheduled.clientID == booking.clientID, scheduled.group == nil,
              scheduled.time == operation.decision?.scheduled else { return nil }
        return paidHeads
    }

    private func transferClaimOutcomes(_ entries: [LedgerEntry]) -> [UUID: OutcomeState] {
        LedgerProjection.outcomes(entries.filter {
            guard case .outcome(let operation) = $0.fact else { return false }
            return operation.personalTransferSettlementID == nil
        })
    }

    private func isOutsidePersonalTransferSettlement(_ entry: LedgerEntry, funding: Set<UUID>, visits: Set<UUID>) -> Bool {
        switch entry.fact {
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
        let keptPath = Set(settlement.kept.transferPath(from: settlement.purchaseID))
        let contest = keptPath.union(settlement.released.transferPath(from: settlement.purchaseID))
        let unrelated = before.credits.applied.subtracting(contest)
        let applied = unrelated.union(keptPath)
        let visits = Set([paidVisit, unpaidVisit])
        guard case .outcome(let release) = released.fact,
              after.credits.applied == applied,
              after.credits.reserved[settlement.purchaseID, default: 0] == (keptPath.isEmpty ? 0 : 1),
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
