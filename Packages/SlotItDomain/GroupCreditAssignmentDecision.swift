import Foundation

public struct GroupCreditAssignmentConflict: Equatable, Identifiable, Sendable {
    public struct Option: Equatable, Identifiable, Sendable {
        public let id: UUID
        public let recipientID: UUID
        public let recipientName: String
        public let sessions: Int
        public let canKeep: Bool

        package init(id: UUID, move: PackageCreditMove, canKeep: Bool) {
            self.id = id
            recipientID = move.recipientID
            recipientName = move.recipientName
            sessions = move.sessions
            self.canKeep = canKeep
        }
    }

    public var id: UUID { purchaseID }
    public let purchaseID: UUID
    public let groupID: UUID
    public let groupName: String
    public let purchaseDate: String
    public let package: GroupPackage
    public let options: [Option]
    package let decisionIDs: Set<UUID>
    package let useIDs: Set<UUID>

    package init(purchaseID: UUID, purchase: GroupPackagePurchase, groupName: String, options: [Option],
                 decisionIDs: Set<UUID>, useIDs: Set<UUID>) {
        self.purchaseID = purchaseID
        groupID = purchase.groupID
        self.groupName = groupName
        purchaseDate = purchase.date
        package = purchase.package
        self.options = options
        self.decisionIDs = decisionIDs
        self.useIDs = useIDs
    }
}

public struct GroupCreditAssignmentDecision: Equatable, Codable, Sendable {
    public let groupID: UUID
    public let purchaseID: UUID
    public let assignmentIDs: Set<UUID>
    public let keptAssignmentID: UUID
    public let predecessors: Set<UUID>
    public let observedUses: Set<UUID>

    package init(_ review: GroupCreditAssignmentConflict, keeping assignmentID: UUID) {
        groupID = review.groupID
        purchaseID = review.purchaseID
        assignmentIDs = Set(review.options.map(\.id))
        keptAssignmentID = assignmentID
        predecessors = review.decisionIDs
        observedUses = review.useIDs
    }

    package var dependencies: Set<UUID> { assignmentIDs.union([purchaseID]).union(predecessors).union(observedUses) }

    package func hasValidIDs(id: UUID) -> Bool {
        assignmentIDs.count == 2 && assignmentIDs.contains(keptAssignmentID) &&
            !assignmentIDs.contains(purchaseID) && !dependencies.contains(id) &&
            predecessors.isDisjoint(with: assignmentIDs.union([purchaseID]).union(observedUses)) &&
            observedUses.isDisjoint(with: assignmentIDs.union([purchaseID]))
    }

    package func isSameContest(as other: Self) -> Bool {
        groupID == other.groupID && purchaseID == other.purchaseID && assignmentIDs == other.assignmentIDs
    }

    package func hasAssignmentWitnesses(in entries: [UUID: LedgerEntry]) -> Bool {
        assignmentIDs.allSatisfy { id in
            guard case .packageCreditMove(let move)? = entries[id]?.fact else { return true }
            return move.purchaseRevisions.values.allSatisfy { heads in heads.allSatisfy { entries[$0] != nil } }
        }
    }

    package func matches(id: UUID, in entries: [UUID: LedgerEntry]) -> Bool {
        guard hasValidIDs(id: id), let root = entries[purchaseID], root.clientID == nil,
              root.paymentApplicationID == nil, case .groupPurchase(let purchase) = root.fact, purchase.hasValidTerms,
              purchase.groupID == groupID, purchase.sharedGroupID == nil else { return false }
        let moves = assignmentIDs.compactMap { assignmentID -> PackageCreditMove? in
            guard let entry = entries[assignmentID] else { return nil }
            return Self.assignment(entry, fundedBy: purchaseID, purchase: purchase, in: entries)
        }
        guard moves.count == 2, Set(moves.map(\.recipientID)).count == 2,
              moves.reduce(0, { $0 + $1.sessions }) > purchase.sessions else { return false }

        var pending = Array(predecessors)
        var visited: Set<UUID> = []
        var superseded: Set<UUID> = []
        var previousChoices: Set<UUID> = []
        while let next = pending.popLast() {
            guard next != id else { return false }
            guard visited.insert(next).inserted else { continue }
            guard let earlier = entries[next], earlier.clientID == nil,
                  case .resolveGroupCreditAssignment(let choice) = earlier.fact, isSameContest(as: choice) else { return false }
            if predecessors.contains(next) { previousChoices.insert(choice.keptAssignmentID) }
            superseded.formUnion(choice.predecessors)
            pending.append(contentsOf: choice.predecessors)
        }
        guard predecessors.isDisjoint(with: superseded),
              predecessors.isEmpty || previousChoices.count == 2 || !observedUses.isEmpty,
              let keptEntry = entries[keptAssignmentID],
              let kept = Self.assignment(keptEntry, fundedBy: purchaseID, purchase: purchase, in: entries)
        else { return false }
        var remainder = purchase.sessions - kept.sessions
        for useID in observedUses {
            guard let entry = entries[useID] else { return false }
            if case .packageCreditMove(let move) = entry.fact, let witness = move.assignmentDecisions[purchaseID] {
                guard witness.isSubset(of: visited), move.sourceGroupID == groupID,
                      let count = move.allocations[purchaseID], count <= remainder else { return false }
                remainder -= count
            } else if Self.fundingUsed(by: entry).intersection(assignmentIDs) != [keptAssignmentID] {
                return false
            }
        }
        return true
    }

    package static func assignment(_ entry: LedgerEntry, fundedBy purchaseID: UUID, purchase: GroupPackagePurchase,
                                   in entries: [UUID: LedgerEntry]) -> PackageCreditMove? {
        guard case .packageCreditMove(let move) = entry.fact, move.isValid, move.sourceGroupID == purchase.groupID,
              move.recipientID == entry.clientID, move.package == purchase.package, move.allocations.count == 1,
              let quantity = move.allocations[purchaseID], (1...purchase.sessions).contains(quantity),
              move.assignmentDecisions.isEmpty else { return nil }
        // A reviewed rate or receipt date can change without altering the funded unit.
        guard move.purchaseRevisions[purchaseID, default: []].allSatisfy({ id in
            guard let row = entries[id], row.clientID == nil, case .reviseGroupPurchase(let revision) = row.fact,
                  revision.purchaseID == purchaseID, let observed = revision.purchase, observed.hasValidTerms,
                  observed.hasSameAccountAndTax(as: purchase) else { return false }
            return observed.package == purchase.package && observed.sessions == purchase.sessions
        }) else { return nil }
        return move
    }

    package static func fundingUsed(by entry: LedgerEntry) -> Set<UUID> {
        switch entry.fact {
        case .packageCreditMove(let move): Set(move.allocations.keys)
        case .outcome(let outcome): Set([outcome.decision?.packagePayment?.purchaseID].compactMap { $0 })
        case .groupAttendance(let attendance):
            Set((attendance.decision?.attendeePayments.values.compactMap(\.purchaseID) ?? []) +
                [attendance.decision?.purchaseID].compactMap { $0 })
        default: []
        }
    }
}
