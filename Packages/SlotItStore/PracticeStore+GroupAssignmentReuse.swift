import Foundation
import GRDB
import SlotItDomain

public struct BoundGroupAssignmentReuseConflictReview: Equatable, Sendable {
    public struct Claim: Equatable, Sendable {
        public var visitID: UUID { evidence.visitID }
        public let decision: AttendanceDecision
        let evidence: GroupAssignmentReuseSettlement.Claim
    }

    public let binding: PracticeSyncBinding
    public let clientID: UUID
    public let claims: [Claim]
    let source: GroupAssignmentReuseSettlement.Source
    let predecessorIDs: Set<UUID>
}

extension PracticeStore {
    public func reviewGroupAssignmentReuseConflict(for visitID: UUID, expectedBookingHeads: Set<UUID>? = nil,
                                                   binding: PracticeSyncBinding) throws -> BoundGroupAssignmentReuseConflictReview? {
        try db.read { db in
            try PracticeBookingSync.requireActiveBinding(binding, in: db)
            return try groupAssignmentReuseConflict(for: visitID, expectedBookingHeads: expectedBookingHeads,
                binding: binding, snapshot: ledgerSnapshot(db), in: db)
        }
    }

    @discardableResult
    public func settleGroupAssignmentReuseConflict(_ review: BoundGroupAssignmentReuseConflictReview, keeping visitID: UUID,
                                                    id: UUID = UUID()) throws -> GroupAssignmentReuseSettlement {
        try db.write { db in
            try PracticeBookingSync.requireActiveBinding(review.binding, in: db)
            guard try !PracticeBookingSync.areWritesPaused(in: db),
                  try PracticeBookingSyncEngineState.replayBlockReason(for: review.binding, in: db) == nil
            else { throw PracticeSyncError.headChanged }
            guard review.claims.count == 2, let kept = review.claims.first(where: { $0.visitID == visitID }),
                  let released = review.claims.first(where: { $0.visitID != visitID }) else { throw AttendanceError.invalidEntry }
            let settlement = GroupAssignmentReuseSettlement(source: review.source, kept: kept.evidence, released: released.evidence,
                                                            predecessors: review.predecessorIDs)
            let before = try ledgerSnapshot(db)
            let fact = LedgerEntry.Fact.settleGroupAssignmentReuse(settlement)
            if let saved = before.byID[id] {
                guard saved.clientID == review.clientID, saved.fact == fact else { throw PracticeSyncError.operationIdentityCollision }
                return settlement
            }
            guard id != review.binding.practiceID, try !Self.containsBaselineOperationID(id, in: db),
                  try PracticeBookingSync.variants(for: id, in: db).isEmpty,
                  try !settlement.dependencies.union(settlement.bookingIDs).contains(where: {
                      try PracticeBookingSync.isQuarantined($0, in: db)
                  }) else { throw PracticeSyncError.operationIdentityCollision }
            guard try groupAssignmentReuseConflict(for: visitID, expectedBookingHeads: [kept.evidence.bookingID],
                                                   binding: review.binding, snapshot: before, in: db) == review
            else { throw AttendanceError.outcomeChanged }

            let entry = LedgerEntry(id: id, clientID: review.clientID, recordedAt: now(), fact: fact)
            try validateLedgerEntry(entry, in: db)
            try validateDependencies(entry, with: before.byID)
            try LedgerRecords.append(entry, in: db)
            let after = try ledgerSnapshot(db)
            let funding = review.source.fundingID
            let related = Set(review.claims.map(\.visitID))
            guard let raw = before.byID[released.evidence.paymentID],
                  case .outcome(let paymentDue)? = GroupCreditAssignmentDecision.paymentDueReuseOutcome(raw)?.fact,
                  after.credits.applied == before.credits.applied,
                  after.soloPackageClaims[funding, default: 0] == before.soloPackageClaims[funding, default: 0] + 1,
                  after.outcomes[kept.visitID]?.decision == kept.decision,
                  after.outcomes[released.visitID]?.decision == paymentDue.decision,
                  after.releasedGroupAssignmentPayments[released.evidence.paymentID] == [funding],
                  after.outcomes.filter({ !related.contains($0.key) }) == before.outcomes.filter({ !related.contains($0.key) }),
                  after.groupAttendance.reviews == before.groupAttendance.reviews else { throw AttendanceError.outcomeChanged }
            try GroupDisbandProjection.reconcileRosters(in: db)
            return settlement
        }
    }

    private func groupAssignmentReuseConflict(for visitID: UUID, expectedBookingHeads: Set<UUID>?, binding: PracticeSyncBinding,
                                               snapshot: LedgerSnapshot, in db: Database) throws -> BoundGroupAssignmentReuseConflictReview? {
        guard try PracticeBookingSyncEngineState.replayBlockReason(for: binding, in: db) == nil,
              let contest = snapshot.groupAssignmentReuseContests.first(where: { $0.claims.contains { $0.visitID == visitID } }),
              let clientID = snapshot.byID[contest.source.fundingID]?.clientID,
              let selected = contest.claims.first(where: { $0.visitID == visitID }),
              expectedBookingHeads == nil || expectedBookingHeads == [selected.bookingID] else { return nil }
        let bookings = Dictionary(uniqueKeysWithValues: try bookingStates(in: db).map { ($0.id, $0) })
        var claims: [BoundGroupAssignmentReuseConflictReview.Claim] = []
        for claim in contest.claims {
            guard let booking = bookings[claim.visitID], booking.clientID == clientID, booking.group == nil,
                  booking.phase == .scheduled, booking.overlappingBookingIDs.isEmpty, booking.headIDs == [claim.bookingID],
                  booking.confirmationIDs.isEmpty, try !PracticeBookingSync.isQuarantined(claim.paymentID, in: db),
                  try !PracticeBookingSync.isQuarantined(claim.bookingID, in: db),
                  let decision = GroupAssignmentReuseSettlement.chargedVisit(claim, source: contest.source,
                                                                            clientID: clientID, in: snapshot.byID)
            else { return nil }
            claims.append(.init(decision: decision, evidence: claim))
        }
        return .init(binding: binding, clientID: clientID, claims: claims.sorted { $0.decision.scheduled.start < $1.decision.scheduled.start },
                     source: contest.source, predecessorIDs: contest.predecessorIDs)
    }
}
