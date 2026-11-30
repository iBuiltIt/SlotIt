import Foundation

public enum LedgerProjection {
    package static func packagePurchase(_ original: GroupPurchaseRecord, revisions: [UUID: GroupPurchaseRevision],
                                        preservesCredit: (GroupPackagePurchase?, GroupPackagePurchase?) -> Bool)
        -> GroupPurchaseVersion {
        let parents = revisions.mapValues(\.predecessors)
        let graph = LedgerAncestry(parents.merging([original.id: []]) { first, _ in first })
        let pending = graph.ready.count != parents.count + 1
        func project(_ ids: Set<UUID>) -> GroupPurchaseVersion {
            let heads = graph.heads(in: ids)
            if heads == [original.id] {
                return GroupPurchaseVersion(purchase: original.purchase, headIDs: heads, needsReview: pending)
            }
            let common = heads.reduce(ids) { $0.intersection(graph.ancestors(of: $1)) }
            let prior = project(common).purchase
            let choices = heads.compactMap { revisions[$0] }
            guard let first = choices.first, choices.allSatisfy({ $0.purchase == first.purchase }),
                  preservesCredit(prior, first.purchase) else {
                return GroupPurchaseVersion(purchase: prior, headIDs: heads, needsReview: true)
            }
            return GroupPurchaseVersion(purchase: first.purchase, headIDs: heads, needsReview: pending)
        }
        return project(graph.ready)
    }

    public static func outcomes(_ entries: [LedgerEntry]) -> [UUID: OutcomeState] {
        let outcomeEntries = entries.compactMap { entry -> (id: UUID, operation: OutcomeOperation)? in
            guard case .outcome(let operation) = entry.fact else { return nil }
            return (entry.id, operation)
        }
        return Dictionary(grouping: outcomeEntries, by: { $0.operation.appointmentID }).mapValues { group in
            let graph = LedgerAncestry(Dictionary(uniqueKeysWithValues: group.map { ($0.id, $0.operation.predecessors) }))
            let operations = Dictionary(uniqueKeysWithValues: group.map { ($0.id, $0.operation) })
            let pending = graph.ready.count != group.count
            func project(_ ids: Set<UUID>) -> OutcomeState {
                let heads = graph.heads(in: ids)
                let ordered = heads.sorted { $0.uuidString < $1.uuidString }.compactMap { operations[$0] }
                guard let first = ordered.first else {
                    return OutcomeState(decision: nil, headIDs: [], needsResolution: false, hasPendingOperations: pending)
                }
                if ordered.allSatisfy({ sameOutcome($0.decision, first.decision) }) {
                    return OutcomeState(decision: first.decision, headIDs: heads, needsResolution: false, hasPendingOperations: pending)
                }
                let prior = ordered.allSatisfy { !$0.predecessors.isEmpty }
                    ? project(ids.subtracting(heads)).decision : nil
                return OutcomeState(decision: prior, headIDs: heads, needsResolution: true, hasPendingOperations: pending)
            }
            return project(graph.ready)
        }
    }

    private static func sameOutcome(_ left: AttendanceDecision?, _ right: AttendanceDecision?) -> Bool {
        guard let left, let right else { return left == nil && right == nil }
        return left.kind == right.kind && left.scheduled == right.scheduled && left.actual == right.actual &&
            left.reportedCancellation == right.reportedCancellation && left.regularValue == right.regularValue &&
            left.guestValue == right.guestValue && left.guestUsage == right.guestUsage &&
            left.chargedMissedVisit == right.chargedMissedVisit
    }

    public struct RefundState: Equatable, Sendable {
        public let applied: [UUID: SessionRefund]
        public let headIDs: Set<UUID>
        public let needsResolution: Bool

        public var sessions: Int { applied.values.reduce(0) { $0 + $1.sessions } }
        public var amount: Int { applied.values.reduce(0) { $0 + $1.amount } }
    }

    public static func refunds(for purchaseID: UUID, purchase: SessionPurchase, entries: [LedgerEntry]) -> RefundState {
        var refunds: [UUID: SessionRefund] = [:]
        var resolutions: [UUID: RefundResolution] = [:]
        var parents: [UUID: Set<UUID>] = [:]
        for entry in entries {
            switch entry.fact {
            case .refund(let refund) where refund.purchaseID == purchaseID:
                refunds[entry.id] = refund
                parents[entry.id] = refund.predecessors
            case .resolveRefunds(let resolution) where resolution.purchaseID == purchaseID:
                resolutions[entry.id] = resolution
                parents[entry.id] = resolution.predecessors
            default:
                break
            }
        }
        let graph = LedgerAncestry(parents)
        func project(_ ids: Set<UUID>) -> RefundState {
            let heads = graph.heads(in: ids)
            let activeResolutions = graph.heads(in: ids.intersection(resolutions.keys), transitive: true)
            let resolutionChoices = activeResolutions.compactMap { resolutions[$0]?.keeping }
            let rejected = Set(activeResolutions.flatMap { id in
                graph.ancestors(of: id).subtracting(resolutions[id]!.keeping)
            })
            let applied = refunds.filter { ids.contains($0.key) && !rejected.contains($0.key) }
            let state = RefundState(applied: applied, headIDs: heads, needsResolution: false)
            let disputed = resolutionChoices.dropFirst().contains { $0 != resolutionChoices.first }
            guard disputed || state.sessions > purchase.sessions || state.amount > purchase.amount else { return state }

            // Keep the settled predecessors when the competing head claims cannot be applied together.
            let prior = project(ids.subtracting(heads))
            return RefundState(applied: prior.applied, headIDs: heads, needsResolution: true)
        }
        return project(graph.ready)
    }

    public static func billingHeads(_ revisions: [LedgerEntry]) -> [LedgerEntry] {
        let parents: [(UUID, Set<UUID>)] = revisions.compactMap { entry in
            guard case .billing(let revision) = entry.fact else { return nil }
            return (entry.id, revision.predecessors)
        }
        let graph = LedgerAncestry(Dictionary(uniqueKeysWithValues: parents))
        let heads = graph.heads(in: graph.ready)
        return revisions.filter { heads.contains($0.id) }.sorted { $0.id.uuidString < $1.id.uuidString }
    }
}

struct LedgerAncestry {
    let predecessors: [UUID: Set<UUID>]
    let ready: Set<UUID>

    init(_ predecessors: [UUID: Set<UUID>]) {
        self.predecessors = predecessors
        var available: Set<UUID> = []
        var pending = predecessors
        while !pending.isEmpty {
            let next = pending.filter { $0.value.isSubset(of: available) }
            guard !next.isEmpty else { break }
            available.formUnion(next.keys)
            for id in next.keys { pending.removeValue(forKey: id) }
        }
        ready = available
    }

    func ancestors(of id: UUID) -> Set<UUID> {
        var seen: Set<UUID> = []
        var remaining = Array(predecessors[id, default: []])
        while let previous = remaining.popLast() {
            if seen.insert(previous).inserted { remaining.append(contentsOf: predecessors[previous, default: []]) }
        }
        return seen
    }

    func heads(in ids: Set<UUID>, transitive: Bool = false) -> Set<UUID> {
        ids.subtracting(ids.flatMap { transitive ? ancestors(of: $0) : predecessors[$0, default: []] })
    }
}
