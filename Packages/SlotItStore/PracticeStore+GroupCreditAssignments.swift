import Foundation
import GRDB
import SlotItDomain

extension PracticeStore {
    public func groupCreditAssignmentConflicts() throws -> [GroupCreditAssignmentConflict] {
        try db.read { try ledgerSnapshot($0).groupCreditAssignmentConflicts }
    }

    @discardableResult
    public func resolveGroupCreditAssignment(_ review: GroupCreditAssignmentConflict, keeping assignmentID: UUID,
                                             keepingPaymentFor visitID: UUID? = nil, keepingAssignedPaymentFor assignedVisitID: UUID? = nil,
                                             id: UUID = UUID()) throws -> GroupCreditAssignmentDecision {
        guard !review.allowsMultipleAssignments else { throw AttendanceError.invalidEntry }
        let choice = GroupCreditAssignmentDecision(review, keeping: assignmentID, keepingPaymentFor: visitID,
                                                   keepingAssignedPaymentFor: assignedVisitID)
        guard assignedVisitID == nil || choice.mixedPaymentAllocation != nil else { throw AttendanceError.invalidEntry }
        return try saveGroupCreditAssignmentChoice(review, choice: choice, visitID: visitID, id: id)
    }

    @discardableResult
    public func resolveGroupCreditAssignments(_ review: GroupCreditAssignmentConflict, keeping assignmentIDs: Set<UUID>,
                                              id: UUID = UUID()) throws -> GroupCreditAssignmentDecision {
        guard review.allowsMultipleAssignments,
              let choice = GroupCreditAssignmentDecision(review, keeping: assignmentIDs) else {
            throw AttendanceError.invalidEntry
        }
        return try saveGroupCreditAssignmentChoice(review, choice: choice, visitID: nil, id: id)
    }

    private func saveGroupCreditAssignmentChoice(_ review: GroupCreditAssignmentConflict,
                                                 choice: GroupCreditAssignmentDecision, visitID: UUID?,
                                                 id: UUID) throws -> GroupCreditAssignmentDecision {
        try db.write { db in
            guard try !PracticeBookingSync.areWritesPaused(in: db),
                  try Data.fetchOne(db, sql: "SELECT replay_block FROM practice_sync_engine WHERE id = 1") == nil
            else { throw PracticeSyncError.headChanged }
            let before = try ledgerSnapshot(db)
            let fact = LedgerEntry.Fact.resolveGroupCreditAssignment(choice)
            if let saved = before.byID[id] {
                guard saved.fact == fact, saved.clientID == nil else { throw PracticeSyncError.operationIdentityCollision }
                return choice
            }
            guard id != (try UUID.fetchOne(db, sql: "SELECT practice_id FROM backup_state WHERE id = 1")),
                  try !Self.containsBaselineOperationID(id, in: db), try PracticeBookingSync.variants(for: id, in: db).isEmpty,
                  try !choice.dependencies.contains(where: { try PracticeBookingSync.isQuarantined($0, in: db) })
            else { throw PracticeSyncError.operationIdentityCollision }
            guard before.groupCreditAssignmentConflicts.contains(review) else { throw GroupPurchaseEditError.changed }
            let options = review.options.filter { choice.keptAssignmentIDs.contains($0.id) }
            guard options.count == choice.keptAssignmentIDs.count, options.allSatisfy(\.canKeep) else {
                throw GroupPurchaseEditError.sessionsInUse
            }
            if review.allowsMultipleAssignments {
                guard options.reduce(0, { $0 + $1.sessions }) <= review.availableSessions else {
                    throw GroupPurchaseEditError.sessionsInUse
                }
            } else {
                guard let option = options.first, (visitID == nil) == option.mixedPaymentVisits.isEmpty,
                      visitID.map({ id in option.mixedPaymentVisits.contains { $0.id == id } &&
                          (choice.mixedPayment != nil || choice.mixedPaymentAllocation != nil) }) ?? true
                else { throw AttendanceError.invalidEntry }
            }
            let entry = LedgerEntry(id: id, clientID: nil, recordedAt: now(), fact: fact)
            try validateLedgerEntry(entry, in: db)
            try validateDependencies(entry, with: before.byID)
            try LedgerRecords.append(entry, in: db)
            let after = try ledgerSnapshot(db)
            guard after.credits.applied.intersection(choice.assignmentIDs) == choice.keptAssignmentIDs,
                  after.groupCreditAssignmentConflicts == before.groupCreditAssignmentConflicts.filter({ $0.purchaseID != review.purchaseID }),
                  preservesOtherAssignmentEffects(choice, before: before, after: after)
            else { throw GroupPurchaseEditError.sessionsInUse }
            try GroupDisbandProjection.reconcileRosters(in: db)
            return choice
        }
    }

    private func preservesOtherAssignmentEffects(_ choice: GroupCreditAssignmentDecision, before: LedgerSnapshot,
                                                  after: LedgerSnapshot) -> Bool {
        var moves = choice.assignmentIDs
        var visits: Set<UUID> = []
        var shared: Set<UUID> = []
        for useID in choice.observedUses {
            switch before.byID[useID]?.fact {
            case .packageCreditMove(let move) where move.sourceGroupID == nil:
                moves.insert(useID)
            case .outcome(let operation):
                visits.insert(operation.appointmentID)
            case .groupAttendance(let operation):
                shared.insert(operation.appointmentID)
            default:
                break
            }
        }
        let releases = choice.releasedUses ?? []
        guard after.credits.applied.isDisjoint(with: releases),
              after.credits.applied.subtracting(moves) == before.credits.applied.subtracting(moves),
              after.outcomes.filter({ !visits.contains($0.key) }) == before.outcomes.filter({ !visits.contains($0.key) }),
              after.groupAttendance.reviews.filter({ !shared.contains($0.key) }) ==
                  before.groupAttendance.reviews.filter({ !shared.contains($0.key) }) else { return false }
        if let selection = choice.mixedPayment {
            guard after.credits.applied.contains(selection.transferID),
                  after.partialGroupAssignmentTransferSessions[selection.transferID] == 1,
                  after.credits.reserved[selection.retainedFundingID] == 1 else { return false }
        }
        if let allocation = choice.mixedPaymentAllocation {
            let funding = allocation.retainedTransferFunding
            guard after.credits.applied.contains(allocation.transferID) == !funding.isEmpty,
                  after.credits.records[allocation.transferID]?.purchase.sessions ?? 0 == funding.count,
                  after.credits.reserved[allocation.unrelatedFundingID, default: 0] == (funding.contains(allocation.unrelatedFundingID) ? 1 : 0),
                  after.credits.reserved[allocation.assignedFundingID, default: 0] == (funding.contains(allocation.assignedFundingID) ? 1 : 0)
            else { return false }
        }
        if !shared.isEmpty {
            let heads = GroupCreditAssignmentDecision.uniqueGroupAttendanceHeads(before.entries)
            for appointmentID in shared {
                guard let head = heads[appointmentID], let row = before.byID[head], let review = after.groupAttendance.reviews[appointmentID],
                      !review.needsReview, review.headIDs == [head] else { return false }
                let funding = after.releasedGroupAssignmentPayments[head, default: []]
                let expected = GroupCreditAssignmentDecision.paymentDueSharedAttendance(row, releasing: funding) ?? row
                guard case .groupAttendance(let operation) = expected.fact, review.settled == operation else { return false }
            }
        }
        guard !visits.isEmpty else { return true }
        let expected = LedgerProjection.outcomes(before.entries.map { entry in
            guard releases.contains(entry.id) else { return entry }
            return GroupCreditAssignmentDecision.paymentDueOutcome(entry) ?? entry
        })
        return visits.allSatisfy { id in after.outcomes[id] == expected[id] }
    }
}
