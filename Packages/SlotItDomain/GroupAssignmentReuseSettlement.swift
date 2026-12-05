import Foundation

/// Chooses between two spends of the same returned unit after an existing
/// group assignment choice. It does not change the original allocation.
public struct GroupAssignmentReuseSettlement: Equatable, Codable, Sendable {
    package struct Source: Equatable, Hashable, Codable, Sendable {
        package let allocationID: UUID
        package let clearID: UUID
        package let fundingID: UUID

        package init(allocationID: UUID, clearID: UUID, fundingID: UUID) {
            self.allocationID = allocationID
            self.clearID = clearID
            self.fundingID = fundingID
        }

        package var dependencies: Set<UUID> { [allocationID, clearID, fundingID] }
        package var reuse: OutcomeOperation.GroupAssignmentReuse { .init(choiceID: allocationID, clearID: clearID) }
    }

    public struct Claim: Equatable, Hashable, Codable, Sendable {
        public let visitID: UUID
        public let paymentID: UUID
        public let bookingID: UUID

        package init(visitID: UUID, paymentID: UUID, bookingID: UUID) {
            self.visitID = visitID
            self.paymentID = paymentID
            self.bookingID = bookingID
        }
    }

    package let source: Source
    public let kept: Claim
    public let released: Claim
    public let predecessors: Set<UUID>

    package init(source: Source, kept: Claim, released: Claim, predecessors: Set<UUID>) {
        self.source = source
        self.kept = kept
        self.released = released
        self.predecessors = predecessors
    }

    package var claims: [Claim] { [kept, released] }
    package var bookingIDs: Set<UUID> { [kept.bookingID, released.bookingID] }
    package var dependencies: Set<UUID> { source.dependencies.union([kept.paymentID, released.paymentID]).union(predecessors) }

    package func hasValidIDs(id: UUID) -> Bool {
        let current = source.dependencies.union([kept.paymentID, kept.bookingID, kept.visitID,
                                                 released.paymentID, released.bookingID, released.visitID, id])
        return current.count == 10 && current.isDisjoint(with: predecessors)
    }

    package func isSameContest(as other: Self) -> Bool {
        source == other.source && Set(claims) == Set(other.claims)
    }

    package func matches(id: UUID, clientID: UUID?, in entries: [UUID: LedgerEntry]) -> Bool {
        guard hasValidIDs(id: id), let clientID, entries[source.fundingID]?.clientID == clientID,
              case .resolveGroupCreditAssignment(let allocation)? = entries[source.allocationID]?.fact,
              allocation.mixedPaymentAllocation?.reuseRoots[source.fundingID] != nil,
              claims.allSatisfy({ Self.chargedVisit($0, source: source, clientID: clientID, in: entries) != nil })
        else { return false }
        if predecessors.isEmpty { return true }
        var ancestry = Array(predecessors)
        var visited: Set<UUID> = []
        var superseded: Set<UUID> = []
        var alternatives: Set<UUID> = []
        while let next = ancestry.popLast() {
            guard next != id else { return false }
            guard visited.insert(next).inserted else { continue }
            guard let entry = entries[next], entry.clientID == clientID,
                  case .settleGroupAssignmentReuse(let earlier) = entry.fact, isSameContest(as: earlier) else { return false }
            if predecessors.contains(next) { alternatives.insert(earlier.kept.paymentID) }
            superseded.formUnion(earlier.predecessors)
            ancestry.append(contentsOf: earlier.predecessors)
        }
        return alternatives.count == 2 && predecessors.isDisjoint(with: superseded)
    }

    package static func chargedVisit(_ claim: Claim, source: Source, clientID: UUID,
                                     in entries: [UUID: LedgerEntry]) -> AttendanceDecision? {
        guard let entry = entries[claim.paymentID], entry.clientID == clientID, case .outcome(let operation) = entry.fact,
              operation.appointmentID == claim.visitID, operation.observedBookingHeads == [claim.bookingID],
              operation.predecessors.isEmpty, operation.groupAssignmentReuse == source.reuse,
              operation.decision?.packagePayment == .prepaid(source.fundingID),
              GroupCreditAssignmentDecision.paymentDueReuseOutcome(entry) != nil,
              GroupCreditAssignmentDecision.matchesReuse(entry, in: entries) else { return nil }
        return operation.decision
    }
}
