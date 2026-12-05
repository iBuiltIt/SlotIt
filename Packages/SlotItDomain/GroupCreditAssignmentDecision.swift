import Foundation

public struct GroupCreditAssignmentConflict: Equatable, Identifiable, Sendable {
    public struct AffectedVisit: Equatable, Identifiable, Sendable {
        public let id: UUID
        public let clientID: UUID
        public let scheduled: AppointmentTime
        public let actual: AppointmentTime?

        package init(id: UUID, clientID: UUID, decision: AttendanceDecision) {
            self.init(id: id, clientID: clientID, scheduled: decision.scheduled, actual: decision.actual)
        }

        package init(id: UUID, clientID: UUID, scheduled: AppointmentTime, actual: AppointmentTime? = nil) {
            self.id = id
            self.clientID = clientID
            self.scheduled = scheduled
            self.actual = actual
        }
    }

    public struct Option: Equatable, Identifiable, Sendable {
        public let id: UUID
        public let recipientID: UUID
        public let recipientName: String
        public let sessions: Int
        public let canKeep: Bool
        public let visitsNeedingPayment: [AffectedVisit]
        public let releasedTransferCount: Int
        public let mixedPaymentVisits: [AffectedVisit]
        public let directPaymentVisitID: UUID?
        public let assignmentPaymentVisits: [AffectedVisit]
        package let releasedUses: Set<UUID>
        package let mixedScope: GroupCreditAssignmentDecision.MixedPaymentScope?
        package let contestedMixedScope: GroupCreditAssignmentDecision.ContestedMixedPaymentScope?

        package init(id: UUID, move: PackageCreditMove, canKeep: Bool, visitsNeedingPayment: [AffectedVisit],
                     releasedTransferCount: Int, releasedUses: Set<UUID>, mixedPaymentVisits: [AffectedVisit] = [],
                     mixedScope: GroupCreditAssignmentDecision.MixedPaymentScope? = nil,
                     contestedMixedScope: GroupCreditAssignmentDecision.ContestedMixedPaymentScope? = nil,
                     assignmentPaymentVisits: [AffectedVisit] = []) {
            self.id = id
            recipientID = move.recipientID
            recipientName = move.recipientName
            sessions = move.sessions
            self.canKeep = canKeep
            self.visitsNeedingPayment = visitsNeedingPayment
            self.releasedTransferCount = releasedTransferCount
            self.releasedUses = releasedUses
            self.mixedPaymentVisits = mixedPaymentVisits
            self.mixedScope = mixedScope
            self.contestedMixedScope = contestedMixedScope
            directPaymentVisitID = contestedMixedScope?.directVisitID
            self.assignmentPaymentVisits = assignmentPaymentVisits
        }
    }

    public var id: UUID { purchaseID }
    public let purchaseID: UUID
    public let groupID: UUID
    public let groupName: String
    public let purchaseDate: String
    public let package: GroupPackage
    public let options: [Option]
    public let availableSessions: Int
    public var allowsMultipleAssignments: Bool { options.count > 2 }
    package let decisionIDs: Set<UUID>
    package let useIDs: Set<UUID>
    package let remainderBaseIDs: Set<UUID>

    package init(purchaseID: UUID, purchase: GroupPackagePurchase, groupName: String, options: [Option],
                 decisionIDs: Set<UUID>, useIDs: Set<UUID>, availableSessions: Int? = nil,
                 remainderBaseIDs: Set<UUID> = []) {
        self.purchaseID = purchaseID
        groupID = purchase.groupID
        self.groupName = groupName
        purchaseDate = purchase.date
        package = purchase.package
        self.options = options
        self.availableSessions = availableSessions ?? purchase.sessions
        self.decisionIDs = decisionIDs
        self.useIDs = useIDs
        self.remainderBaseIDs = remainderBaseIDs
    }
}

public struct GroupCreditAssignmentDecision: Equatable, Codable, Sendable {
    public struct MixedPaymentSelection: Equatable, Hashable, Codable, Sendable {
        public let transferID: UUID
        public let retainedFundingID: UUID
        public let releasedFundingID: UUID
        public let keptPaymentID: UUID
        public let releasedPaymentID: UUID
    }

    public struct MixedPaymentAllocation: Equatable, Hashable, Codable, Sendable {
        public let transferID: UUID
        public let unrelatedFundingID: UUID
        public let assignedFundingID: UUID
        public let directPaymentID: UUID
        public let transferPaymentIDs: Set<UUID>
        public let unrelatedPaymentID: UUID
        public let assignedPaymentID: UUID?

        package var retainedTransferFunding: Set<UUID> {
            var funding: Set<UUID> = []
            if unrelatedPaymentID != directPaymentID { funding.insert(unrelatedFundingID) }
            if assignedPaymentID != nil { funding.insert(assignedFundingID) }
            return funding
        }

        package var reuseRoots: [UUID: Set<UUID>] {
            var roots: [UUID: Set<UUID>] = [:]
            let unrelatedSource = unrelatedPaymentID == directPaymentID ? unrelatedFundingID : transferID
            roots[unrelatedSource, default: []].insert(unrelatedPaymentID)
            if let assignedPaymentID { roots[transferID, default: []].insert(assignedPaymentID) }
            return roots
        }

        package var releasedPayments: Set<UUID> {
            var retained: Set<UUID> = [unrelatedPaymentID]
            if let assignedPaymentID { retained.insert(assignedPaymentID) }
            return transferPaymentIDs.union([directPaymentID]).subtracting(retained)
        }

        package var releasedUses: Set<UUID> {
            retainedTransferFunding.isEmpty ? releasedPayments.union([transferID]) : releasedPayments
        }
    }

    package struct MixedPaymentScope: Equatable, Sendable {
        package let transferID: UUID
        package let retainedFundingID: UUID
        package let releasedFundingID: UUID
        package let payments: [UUID: UUID]

        package func selecting(_ visitID: UUID) -> MixedPaymentSelection? {
            guard let kept = payments[visitID], let released = payments.first(where: { $0.key != visitID })?.value else { return nil }
            return .init(transferID: transferID, retainedFundingID: retainedFundingID, releasedFundingID: releasedFundingID,
                         keptPaymentID: kept, releasedPaymentID: released)
        }

        package func matches(_ choice: MixedPaymentSelection) -> Bool {
            transferID == choice.transferID && retainedFundingID == choice.retainedFundingID &&
                releasedFundingID == choice.releasedFundingID && payments.count == 2 &&
                Set(payments.values) == [choice.keptPaymentID, choice.releasedPaymentID]
        }
    }

    package struct ContestedMixedPaymentScope: Equatable, Sendable {
        package let transfer: MixedPaymentScope
        package let directVisitID: UUID
        package let directPaymentID: UUID
        package var operationIDs: Set<UUID> { Set(transfer.payments.values).union([transfer.transferID, directPaymentID]) }

        package func selecting(_ visitID: UUID, keeping assignmentID: UUID, assignedVisitID: UUID?) -> MixedPaymentAllocation? {
            let unrelated = visitID == directVisitID ? directPaymentID : transfer.payments[visitID]
            guard let unrelated else { return nil }
            let assigned: UUID?
            if assignmentID != transfer.releasedFundingID {
                guard assignedVisitID == nil else { return nil }
                assigned = nil
            } else if visitID == directVisitID {
                guard let assignedVisitID, let payment = transfer.payments[assignedVisitID] else { return nil }
                assigned = payment
            } else {
                guard assignedVisitID == nil else { return nil }
                assigned = transfer.payments.first { $0.key != visitID }?.value
            }
            return .init(transferID: transfer.transferID, unrelatedFundingID: transfer.retainedFundingID,
                         assignedFundingID: transfer.releasedFundingID, directPaymentID: directPaymentID,
                         transferPaymentIDs: Set(transfer.payments.values), unrelatedPaymentID: unrelated, assignedPaymentID: assigned)
        }

        package func matches(_ choice: MixedPaymentAllocation, keeping assignmentID: UUID) -> Bool {
            let uses = Set(transfer.payments.values)
            guard choice.transferID == transfer.transferID, choice.unrelatedFundingID == transfer.retainedFundingID,
                  choice.assignedFundingID == transfer.releasedFundingID, choice.directPaymentID == directPaymentID,
                  choice.transferPaymentIDs == uses, uses.union([directPaymentID]).contains(choice.unrelatedPaymentID)
            else { return false }
            guard assignmentID == transfer.releasedFundingID else { return choice.assignedPaymentID == nil }
            return choice.assignedPaymentID.map { uses.contains($0) && $0 != choice.unrelatedPaymentID } == true
        }
    }

    public let groupID: UUID
    public let purchaseID: UUID
    public let assignmentIDs: Set<UUID>
    public let keptAssignmentID: UUID
    private let keptAssignmentSet: [UUID]?
    private let remainderBase: [UUID]?
    package var remainderBaseIDs: Set<UUID> { Set(remainderBase ?? []) }
    public var keptAssignmentIDs: Set<UUID> { Set(keptAssignmentSet ?? [keptAssignmentID]) }
    public let predecessors: Set<UUID>
    public let observedUses: Set<UUID>
    public let releasedUses: Set<UUID>?
    public let mixedPayment: MixedPaymentSelection?
    public let mixedPaymentAllocation: MixedPaymentAllocation?

    package init(_ review: GroupCreditAssignmentConflict, keeping assignmentID: UUID, keepingPaymentFor visitID: UUID? = nil,
                 keepingAssignedPaymentFor assignedVisitID: UUID? = nil) {
        groupID = review.groupID
        purchaseID = review.purchaseID
        assignmentIDs = Set(review.options.map(\.id))
        keptAssignmentID = assignmentID
        keptAssignmentSet = nil
        remainderBase = review.remainderBaseIDs.isEmpty ? nil : Self.orderedIDs(review.remainderBaseIDs)
        predecessors = review.decisionIDs
        observedUses = review.useIDs
        let option = review.options.first { $0.id == assignmentID }
        mixedPayment = visitID.flatMap { option?.mixedScope?.selecting($0) }
        mixedPaymentAllocation = visitID.flatMap {
            option?.contestedMixedScope?.selecting($0, keeping: assignmentID, assignedVisitID: assignedVisitID)
        }
        let releases = mixedPaymentAllocation?.releasedUses ?? mixedPayment.map { Set([$0.releasedPaymentID]) } ?? option?.releasedUses ?? []
        releasedUses = releases.isEmpty ? nil : releases
    }

    package init?(_ review: GroupCreditAssignmentConflict, keeping assignmentIDs: Set<UUID>) {
        let ordered = Self.orderedIDs(assignmentIDs)
        guard let first = ordered.first, review.remainderBaseIDs.isEmpty else { return nil }
        groupID = review.groupID
        purchaseID = review.purchaseID
        self.assignmentIDs = Set(review.options.map(\.id))
        keptAssignmentID = first
        keptAssignmentSet = ordered
        remainderBase = nil
        predecessors = review.decisionIDs
        observedUses = review.useIDs
        mixedPayment = nil
        mixedPaymentAllocation = nil
        let releases = Set(review.options.filter { !assignmentIDs.contains($0.id) }.flatMap(\.releasedUses))
        releasedUses = releases.isEmpty ? nil : releases
    }

    private static func orderedIDs(_ ids: Set<UUID>) -> [UUID] {
        ids.sorted { $0.uuidString < $1.uuidString }
    }

    package var dependencies: Set<UUID> {
        let ordinary = assignmentIDs.union([purchaseID]).union(predecessors).union(observedUses).union(remainderBaseIDs)
        if let allocation = mixedPaymentAllocation { return ordinary.union([allocation.unrelatedFundingID]) }
        return mixedPayment.map { ordinary.union([$0.retainedFundingID]) } ?? ordinary
    }

    package func hasValidIDs(id: UUID) -> Bool {
        guard keptAssignmentIDs.isSubset(of: assignmentIDs),
              !assignmentIDs.contains(purchaseID), !dependencies.contains(id),
              predecessors.isDisjoint(with: assignmentIDs.union([purchaseID]).union(observedUses)),
              observedUses.isDisjoint(with: assignmentIDs.union([purchaseID])),
              releasedUses.map({ !$0.isEmpty && $0.isSubset(of: observedUses) }) ?? true else { return false }
        if let keptAssignmentSet {
            return remainderBase == nil && assignmentIDs.count > 2 && keptAssignmentSet.first == keptAssignmentID &&
                keptAssignmentSet == Self.orderedIDs(keptAssignmentIDs) && mixedPayment == nil && mixedPaymentAllocation == nil
        }
        guard assignmentIDs.count == 2 else { return false }
        if let remainderBase {
            return !remainderBase.isEmpty && remainderBase == Self.orderedIDs(remainderBaseIDs) &&
                remainderBaseIDs.isDisjoint(with: assignmentIDs.union([purchaseID]).union(predecessors)) &&
                mixedPayment == nil && mixedPaymentAllocation == nil && releasedUses == nil && observedUses.isEmpty
        }
        if let allocation = mixedPaymentAllocation {
            return mixedPayment == nil && assignmentIDs.contains(allocation.assignedFundingID) &&
                allocation.transferPaymentIDs.count == 2 && !allocation.transferPaymentIDs.contains(allocation.directPaymentID) &&
                observedUses.isSuperset(of: allocation.transferPaymentIDs.union([allocation.directPaymentID, allocation.transferID])) &&
                releasedUses == allocation.releasedUses
        }
        guard let mixedPayment else { return true }
        return assignmentIDs.contains(mixedPayment.releasedFundingID) && mixedPayment.releasedFundingID != keptAssignmentID &&
            observedUses.isSuperset(of: [mixedPayment.transferID, mixedPayment.keptPaymentID, mixedPayment.releasedPaymentID]) &&
            mixedPayment.keptPaymentID != mixedPayment.releasedPaymentID && releasedUses == [mixedPayment.releasedPaymentID]
    }

    package func isSameContest(as other: Self) -> Bool {
        groupID == other.groupID && purchaseID == other.purchaseID && assignmentIDs == other.assignmentIDs &&
            remainderBaseIDs == other.remainderBaseIDs
    }

    package func canFollow(_ earlier: Self) -> Bool {
        isSameContest(as: earlier) || (keptAssignmentSet != nil && earlier.remainderBase == nil && groupID == earlier.groupID &&
            purchaseID == earlier.purchaseID && earlier.assignmentIDs.isStrictSubset(of: assignmentIDs))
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
        let moves = assignmentIDs.compactMap { assignmentID -> (UUID, PackageCreditMove)? in
            guard let entry = entries[assignmentID] else { return nil }
            return Self.assignment(entry, fundedBy: purchaseID, purchase: purchase, in: entries,
                                   after: remainderBaseIDs).map { (assignmentID, $0) }
        }
        guard moves.count == assignmentIDs.count else { return false }
        if remainderBase == nil {
            guard moves.reduce(0, { $0 + $1.1.sessions }) > purchase.sessions else { return false }
        } else {
            guard Set(moves.map { $0.1.recipientID }).count == 2, moves.allSatisfy({ $0.1.sessions == 1 }),
                  hasOneSessionAfterBase(purchase, in: entries) else { return false }
        }

        var pending = Array(predecessors)
        var visited: Set<UUID> = []
        var superseded: Set<UUID> = []
        var previousChoices: Set<Set<UUID>> = []
        var scopeChanged = false
        while let next = pending.popLast() {
            guard next != id else { return false }
            guard visited.insert(next).inserted else { continue }
            guard let earlier = entries[next], earlier.clientID == nil,
                  case .resolveGroupCreditAssignment(let choice) = earlier.fact, canFollow(choice) else { return false }
            if predecessors.contains(next) {
                previousChoices.insert(choice.keptAssignmentIDs)
                scopeChanged = scopeChanged || !isSameContest(as: choice)
            }
            superseded.formUnion(choice.predecessors)
            pending.append(contentsOf: choice.predecessors)
        }
        guard predecessors.isDisjoint(with: superseded),
              predecessors.isEmpty || previousChoices.count >= 2 || scopeChanged || !observedUses.isEmpty else { return false }
        if remainderBase != nil { return true }
        if keptAssignmentSet != nil {
            var remaining = purchase.sessions
            for (assignmentID, move) in moves where keptAssignmentIDs.contains(assignmentID) {
                guard move.sessions <= remaining else { return false }
                remaining -= move.sessions
            }
            var branchUses: [LedgerEntry] = []
            for useID in observedUses {
                guard let entry = entries[useID] else { return false }
                if case .packageCreditMove(let move) = entry.fact, let witness = move.assignmentDecisions[purchaseID] {
                    guard witness.isSubset(of: visited), move.sourceGroupID == groupID,
                          let count = move.allocations[purchaseID], count <= remaining else { return false }
                    remaining -= count
                } else {
                    branchUses.append(entry)
                }
            }
            guard !branchUses.isEmpty else { return releasedUses == nil }
            guard moves.allSatisfy({ $0.1.sessions == 1 }), Set(moves.map { $0.1.recipientID }).count == moves.count,
                  let branches = Self.aggregateAssignmentBranches(assignmentIDs, using: Self.useIndex(branchUses), entries: entries),
                  Set(branches.values.flatMap(\.ids)) == Set(branchUses.map(\.id)) else { return false }
            let releases = Set(branches.filter { !keptAssignmentIDs.contains($0.key) }.values.flatMap(\.ids))
            return releases == (releasedUses ?? [])
        }
        guard Set(moves.map { $0.1.recipientID }).count == 2,
              let keptEntry = entries[keptAssignmentID],
              let kept = Self.assignment(keptEntry, fundedBy: purchaseID, purchase: purchase, in: entries)
        else { return false }
        var remainder = purchase.sessions - kept.sessions
        var branchUses: [LedgerEntry] = []
        for useID in observedUses {
            guard let entry = entries[useID] else { return false }
            if case .packageCreditMove(let move) = entry.fact, let witness = move.assignmentDecisions[purchaseID] {
                guard witness.isSubset(of: visited), move.sourceGroupID == groupID,
                      let count = move.allocations[purchaseID], count <= remainder else { return false }
                remainder -= count
            } else {
                branchUses.append(entry)
            }
        }
        guard let setAside = assignmentIDs.first(where: { $0 != keptAssignmentID }) else { return false }
        let index = Self.useIndex(branchUses)
        if let mixedPaymentAllocation {
            guard purchase.sessions == 1,
                  let scope = Self.contestedMixedPaymentScope(of: mixedPaymentAllocation.assignedFundingID, using: index, entries: entries)
            else { return false }
            return scope.operationIDs == observedUses && scope.matches(mixedPaymentAllocation, keeping: keptAssignmentID)
        }
        let keptUses = Self.downstream(of: keptAssignmentID, using: index, entries: entries)
        let released = Self.downstream(of: setAside, using: index, entries: entries)
        let keptMixed = Self.mixedPaymentScope(of: keptAssignmentID, using: index, entries: entries)
        let releaseMixed = Self.mixedPaymentScope(of: setAside, using: index, entries: entries)
        let keptIDs = keptUses.ids.union(keptMixed.map { Set($0.payments.values) } ?? [])
        let releasedIDs = released.ids.union(releaseMixed.map { Set($0.payments.values) } ?? [])
        guard keptIDs.isDisjoint(with: releasedIDs), keptIDs.union(releasedIDs) == Set(branchUses.map(\.id)) else { return false }
        if let mixedPayment { return releaseMixed?.matches(mixedPayment) == true }
        return released.canRelease && released.ids == (releasedUses ?? [])
    }

    private func hasOneSessionAfterBase(_ purchase: GroupPackagePurchase, in entries: [UUID: LedgerEntry]) -> Bool {
        let base = remainderBaseIDs.compactMap { id -> Self? in
            guard let entry = entries[id], entry.clientID == nil, case .resolveGroupCreditAssignment(let choice) = entry.fact,
                  choice.groupID == groupID, choice.purchaseID == purchaseID,
                  choice.keptAssignmentSet != nil, choice.observedUses.isEmpty else { return nil }
            return choice
        }
        guard base.count == remainderBaseIDs.count, let first = base.first,
              base.allSatisfy({ first.isSameContest(as: $0) && first.keptAssignmentIDs == $0.keptAssignmentIDs }) else { return false }
        let kept = first.keptAssignmentIDs.compactMap { id in
            entries[id].flatMap { Self.assignment($0, fundedBy: purchaseID, purchase: purchase, in: entries) }
        }
        return kept.count == first.keptAssignmentIDs.count && kept.reduce(0, { $0 + $1.sessions }) == purchase.sessions - 1
    }

    package static func assignment(_ entry: LedgerEntry, fundedBy purchaseID: UUID, purchase: GroupPackagePurchase,
                                   in entries: [UUID: LedgerEntry], after decisions: Set<UUID> = []) -> PackageCreditMove? {
        guard case .packageCreditMove(let move) = entry.fact, move.isValid, move.sourceGroupID == purchase.groupID,
              move.recipientID == entry.clientID, move.package == purchase.package, move.allocations.count == 1,
              let quantity = move.allocations[purchaseID], (1...purchase.sessions).contains(quantity),
              move.assignmentDecisions == (decisions.isEmpty ? [:] : [purchaseID: decisions]) else { return nil }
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

    package struct DownstreamUses {
        package var ids: Set<UUID> = []
        package var transfers: Set<UUID> = []
        package var attendance: Set<UUID> = []
        package var sharedAttendance: [UUID: Set<UUID>] = [:]
        package var canRelease = true

        package init() {}
    }

    package static func useIndex(_ entries: [LedgerEntry]) -> [UUID: Set<UUID>] {
        var uses: [UUID: Set<UUID>] = [:]
        for entry in entries {
            for funding in fundingUsed(by: entry) { uses[funding, default: []].insert(entry.id) }
        }
        return uses
    }

    // Each assigned unit has a single chain of exact uses. A shared visit
    // claiming two disputed units or a transfer with other funding needs its own choice.
    package static func aggregateAssignmentBranches(_ assignments: Set<UUID>, using uses: [UUID: Set<UUID>],
                                                      entries: [UUID: LedgerEntry]) -> [UUID: DownstreamUses]? {
        var branches: [UUID: DownstreamUses] = [:]
        var operationIDs: Set<UUID> = []
        var visits: Set<UUID> = []
        for id in assignments {
            let branch = downstream(of: id, using: uses, entries: entries)
            let sources = branch.transfers.union([id])
            guard branch.canRelease, operationIDs.isDisjoint(with: branch.ids),
                  sources.allSatisfy({ uses[$0, default: []].count <= 1 }) else { return nil }
            for operationID in branch.attendance.union(branch.sharedAttendance.keys) {
                let visit: UUID
                switch entries[operationID]?.fact {
                case .outcome(let outcome): visit = outcome.appointmentID
                case .groupAttendance(let outcome): visit = outcome.appointmentID
                default: return nil
                }
                guard visits.insert(visit).inserted else { return nil }
            }
            operationIDs.formUnion(branch.ids)
            branches[id] = branch
        }
        return branches
    }

    package static func mixedPaymentScope(of assignment: UUID, using users: [UUID: Set<UUID>],
                                         entries: [UUID: LedgerEntry], reapplying: Set<UUID> = [],
                                         directPaymentID: UUID? = nil) -> MixedPaymentScope? {
        let uses = users[assignment, default: []]
        guard uses.count == 1, let transferID = uses.first, let transfer = entries[transferID],
              case .packageCreditMove(let move) = transfer.fact, move.isValid, move.sourceGroupID == nil,
              move.allocations.count == 2, move.allocations[assignment] == 1,
              move.sourceID == entries[assignment]?.clientID, transfer.clientID == move.recipientID,
              entries[assignment]?.packageRecord?.purchase.package == move.package,
              let other = move.allocations.first(where: { $0.key != assignment }), other.value == 1,
              let receipt = entries[other.key], receipt.clientID == move.sourceID, receipt.paymentApplicationID == nil,
              case .groupPurchase(let terms) = receipt.fact, terms.hasValidTerms, terms.package == move.package, terms.sessions == 1,
              users[other.key] == Set([transferID, directPaymentID].compactMap { $0 }) else { return nil }
        let paymentIDs = users[transferID, default: []].subtracting(reapplying)
        guard paymentIDs.count == 2 else { return nil }
        var payments: [UUID: UUID] = [:]
        for id in paymentIDs {
            guard let entry = entries[id], entry.clientID == transfer.clientID, case .outcome(let operation) = entry.fact,
                  operation.decision?.packagePayment == .prepaid(transferID), paymentDueOutcome(entry) != nil else { return nil }
            payments[operation.appointmentID] = id
        }
        guard payments.count == 2 else { return nil }
        return .init(transferID: transferID, retainedFundingID: other.key, releasedFundingID: assignment, payments: payments)
    }

    package static func contestedMixedPaymentScope(of assignment: UUID, using users: [UUID: Set<UUID>],
                                                  entries: [UUID: LedgerEntry]) -> ContestedMixedPaymentScope? {
        guard let transferID = users[assignment]?.first, case .packageCreditMove(let move)? = entries[transferID]?.fact,
              let unrelated = move.allocations.keys.first(where: { $0 != assignment }),
              let direct = users[unrelated]?.subtracting([transferID]).first, let payment = entries[direct],
              payment.clientID == move.sourceID, case .outcome(let directOutcome) = payment.fact,
              directOutcome.decision?.packagePayment == .prepaid(unrelated), paymentDueOutcome(payment) != nil,
              let scope = mixedPaymentScope(of: assignment, using: users, entries: entries, directPaymentID: direct),
              scope.payments[directOutcome.appointmentID] == nil else { return nil }
        return .init(transfer: scope, directVisitID: directOutcome.appointmentID, directPaymentID: direct)
    }

    package static func matchesReuse(_ entry: LedgerEntry, in entries: [UUID: LedgerEntry]) -> Bool {
        reuseOrigin(of: entry, in: entries) != nil
    }

    package static func reuseOrigin(of entry: LedgerEntry, in entries: [UUID: LedgerEntry]) -> UUID? {
        guard case .outcome(let outcome) = entry.fact, let reuse = outcome.groupAssignmentReuse,
              let decision = outcome.decision, decision.kind == .attended, let funding = decision.packagePayment?.purchaseID
        else { return nil }
        return reuseOrigin(reuse, entryID: entry.id, appointmentID: outcome.appointmentID, funding: funding,
                           clientID: entry.clientID, in: entries)
    }

    package static func matchesReuse(_ reuse: OutcomeOperation.GroupAssignmentReuse, entryID: UUID, appointmentID: UUID,
                                     funding: UUID, clientID: UUID?, in entries: [UUID: LedgerEntry]) -> Bool {
        reuseOrigin(reuse, entryID: entryID, appointmentID: appointmentID, funding: funding, clientID: clientID, in: entries) != nil
    }

    private static func reuseOrigin(_ reuse: OutcomeOperation.GroupAssignmentReuse, entryID: UUID, appointmentID: UUID,
                                    funding: UUID, clientID: UUID?, in entries: [UUID: LedgerEntry]) -> UUID? {
        guard let clientID, entries[funding]?.clientID == clientID,
              let choiceEntry = entries[reuse.choiceID], choiceEntry.clientID == nil,
              case .resolveGroupCreditAssignment(let choice) = choiceEntry.fact,
              choice.matches(id: choiceEntry.id, in: entries) else { return nil }
        let roots: Set<UUID>
        var visited: Set<UUID> = [appointmentID]
        if let allocation = choice.mixedPaymentAllocation, let retained = allocation.reuseRoots[funding] {
            let originalVisits = allocation.reuseRoots.values.flatMap { $0 }.compactMap { id -> UUID? in
                guard case .outcome(let outcome)? = entries[id]?.fact else { return nil }
                return outcome.appointmentID
            }
            guard !originalVisits.contains(appointmentID) else { return nil }
            roots = retained
        } else if let selected = choice.mixedPayment, selected.transferID == funding,
                  case .outcome(let released)? = entries[selected.releasedPaymentID]?.fact,
                  appointmentID != released.appointmentID {
            roots = [selected.keptPaymentID]
            visited.insert(released.appointmentID)
        } else {
            return nil
        }

        var link = reuse
        // The exact Clear names its preceding charge. Trace that charge back to
        // the original allocation, even when two units share a transfer ID.
        while link.dependencies.count == 2, !link.dependencies.contains(entryID),
              case .resolveGroupCreditAssignment(let ancestor)? = entries[link.choiceID]?.fact,
              ancestor.purchaseID == choice.purchaseID, ancestor.keptAssignmentID == choice.keptAssignmentID,
              ancestor.mixedPayment == choice.mixedPayment, ancestor.mixedPaymentAllocation == choice.mixedPaymentAllocation,
              let payment = paymentCleared(by: link.clearID, funding: funding, in: entries),
              visited.insert(payment.operation.appointmentID).inserted {
            if roots.contains(payment.id) { return payment.id }
            guard let earlier = payment.operation.groupAssignmentReuse else { return nil }
            link = earlier
        }
        return nil
    }

    package static func paymentCleared(by clearID: UUID, funding: UUID, in entries: [UUID: LedgerEntry])
        -> (id: UUID, operation: OutcomeOperation)? {
        guard let clearEntry = entries[clearID], let clientID = clearEntry.clientID,
              case .outcome(let clear) = clearEntry.fact, clear.predecessors.count == 1,
              clear.decision == nil, clear.chosenOperationID == nil, clear.reviewedMoveClear == nil,
              clear.reviewedPaidMove == nil, clear.terminalClearChoice == nil,
              clear.directPrepaidSettlementID == nil, clear.personalTransferSettlementID == nil,
              let paymentID = clear.predecessors.first, let payment = entries[paymentID], payment.clientID == clientID,
              entries[funding]?.clientID == clientID, case .outcome(let paid) = payment.fact,
              paid.appointmentID == clear.appointmentID, paid.decision?.kind == .attended,
              paid.decision?.packagePayment == .prepaid(funding) else { return nil }
        return (paymentID, paid)
    }

    package static func retainingMixedFunding(_ retained: UUID, in entry: LedgerEntry) -> LedgerEntry? {
        guard case .packageCreditMove(let move) = entry.fact, move.sourceGroupID == nil,
              move.allocations.count == 2, move.allocations.values.allSatisfy({ $0 == 1 }),
              move.allocations[retained] == 1 else { return nil }
        let projected = PackageCreditMove(sourceID: move.sourceID, sourceGroupID: move.sourceGroupID, recipientID: move.recipientID,
            date: move.date, package: move.package, allocations: [retained: 1], sourceName: move.sourceName,
            recipientName: move.recipientName, purchaseRevisions: move.purchaseRevisions.filter { $0.key == retained },
            assignmentDecisions: move.assignmentDecisions.filter { $0.key == retained })
        return LedgerEntry(id: entry.id, clientID: entry.clientID, recordedAt: entry.recordedAt, fact: .packageCreditMove(projected))
    }

    package static func downstream(of assignment: UUID, using users: [UUID: Set<UUID>],
                                   entries: [UUID: LedgerEntry]) -> DownstreamUses {
        var result = DownstreamUses()
        var sources = [assignment]
        var visited: Set<UUID> = []
        while let funding = sources.popLast() {
            guard visited.insert(funding).inserted else { continue }
            for id in users[funding, default: []] {
                result.ids.insert(id)
                guard let source = entries[funding], let entry = entries[id] else {
                    result.canRelease = false
                    continue
                }
                if case .packageCreditMove(let move) = entry.fact, move.sourceGroupID == nil, move.allocations.count == 1,
                   move.sourceID == source.clientID, source.packageRecord?.purchase.package == move.package,
                   entry.clientID == move.recipientID, move.isValid {
                    result.transfers.insert(id)
                    sources.append(id)
                } else if paymentDueOutcome(entry) != nil, entry.clientID == source.clientID {
                    result.attendance.insert(id)
                } else if let payer = source.clientID,
                          case .groupAttendance(let operation) = entry.fact,
                          let decision = operation.decision,
                          decision.attendeePayments[payer]?.purchaseID == funding ||
                              (decision.payerID == payer && decision.purchaseID == funding),
                          paymentDueSharedAttendance(entry, releasing: [funding]) != nil {
                    result.sharedAttendance[id, default: []].insert(funding)
                } else {
                    result.canRelease = false
                }
            }
        }
        return result
    }

    package static func paymentDueOutcome(_ entry: LedgerEntry) -> LedgerEntry? {
        paymentDueOutcome(entry, reused: false)
    }

    package static func paymentDueReuseOutcome(_ entry: LedgerEntry) -> LedgerEntry? {
        paymentDueOutcome(entry, reused: true)
    }

    private static func paymentDueOutcome(_ entry: LedgerEntry, reused: Bool) -> LedgerEntry? {
        guard case .outcome(let operation) = entry.fact, let decision = operation.decision, decision.kind == .attended,
              decision.packagePayment?.purchaseID != nil, operation.personalTransferSettlementID == nil,
              operation.directPrepaidSettlementID == nil, operation.reviewedPaidMove == nil,
              operation.reviewedMoveClear == nil, operation.terminalClearChoice == nil, operation.chosenOperationID == nil,
              (operation.groupAssignmentReuse != nil) == reused
        else { return nil }
        let projected = OutcomeOperation(appointmentID: operation.appointmentID, decision: .init(releasingPrepaid: decision),
                                         predecessors: operation.predecessors, note: operation.note, refundContext: operation.refundContext,
                                         observedBookingHeads: operation.observedBookingHeads)
        return LedgerEntry(id: entry.id, clientID: entry.clientID, recordedAt: entry.recordedAt, fact: .outcome(projected))
    }

    package static func paymentDueSharedAttendance(_ entry: LedgerEntry, releasing funding: Set<UUID>) -> LedgerEntry? {
        guard case .groupAttendance(let operation) = entry.fact, let decision = operation.decision,
              operation.soloHostID == nil, operation.reviewedMove == nil, operation.keptDropInPaymentID == nil,
              operation.dropInPaymentResolution == nil, operation.overageResolution == nil,
              operation.reassignedPayer != true, decision.upgrade == nil, decision.overage == nil else { return nil }
        let releasesHost = decision.purchaseID.map(funding.contains) == true
        guard !releasesHost || decision.payerID != nil else { return nil }
        let payments = decision.attendeePayments.mapValues { payment in
            payment.purchaseID.map(funding.contains) == true ? .needsPayment : payment
        }
        guard releasesHost || payments != decision.attendeePayments else { return nil }
        let updated = GroupAttendanceDecision(attendeeIDs: decision.attendeeIDs, purchaseID: releasesHost ? nil : decision.purchaseID,
            guestCount: decision.guestCount ?? 0, attendeePayments: payments, payerID: decision.payerID,
            noChargeGuestCount: decision.noChargeGuestCount)
        let projected = GroupAttendanceOperation(appointmentID: operation.appointmentID, roster: operation.roster,
            scheduled: operation.scheduled, bookingHeads: operation.bookingHeads, predecessors: operation.predecessors,
            decision: updated)
        return LedgerEntry(id: entry.id, clientID: entry.clientID, recordedAt: entry.recordedAt, fact: .groupAttendance(projected))
    }

    package static func uniqueGroupAttendanceHeads(_ entries: [LedgerEntry]) -> [UUID: UUID] {
        var rows: [UUID: Set<UUID>] = [:]
        var predecessors: [UUID: Set<UUID>] = [:]
        for entry in entries {
            if case .groupAttendance(let operation) = entry.fact {
                rows[operation.appointmentID, default: []].insert(entry.id)
                predecessors[operation.appointmentID, default: []].formUnion(operation.predecessors)
            }
        }
        var heads: [UUID: UUID] = [:]
        for (appointmentID, ids) in rows {
            let prior = predecessors[appointmentID, default: []]
            let candidates = ids.subtracting(prior)
            if prior.isSubset(of: ids), candidates.count == 1 { heads[appointmentID] = candidates.first }
        }
        return heads
    }
}
