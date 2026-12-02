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
            let common = graph.commonAncestors(of: heads)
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
        outcomes(entries, headcounts: SoloPackageHeadcounts(entries))
    }

    package static func outcomes(_ entries: [LedgerEntry], headcounts: SoloPackageHeadcounts) -> [UUID: OutcomeState] {
        let outcomeEntries = entries.compactMap { entry -> (id: UUID, operation: OutcomeOperation)? in
            guard case .outcome(let operation) = entry.fact else { return nil }
            return (entry.id, operation)
        }
        return Dictionary(grouping: outcomeEntries, by: { $0.operation.appointmentID }).mapValues { group in
            let history = LedgerAncestry(Dictionary(uniqueKeysWithValues: group.map { ($0.id, $0.operation.predecessors) }))
            let operations = Dictionary(uniqueKeysWithValues: group.map { ($0.id, $0.operation) })
            func equivalent(_ left: UUID, _ right: UUID) -> Bool {
                let first = operations[left]?.decision, second = operations[right]?.decision
                return sameOutcome(first, second) &&
                    headcounts.people(for: left, decision: first) == headcounts.people(for: right, decision: second)
            }
            let ordered: (UUID, UUID) -> Bool = { $0.uuidString < $1.uuidString }
            let graph = history.coalescingAttendance(orderedBy: ordered, equivalent: equivalent)
            let effect = graph.settledAttendance(in: graph.ready, orderedBy: ordered, equivalent: equivalent)
            return OutcomeState(decision: effect.id.flatMap { operations[$0]?.decision }, settledID: effect.id,
                                headIDs: history.heads(in: history.ready), needsResolution: effect.conflict,
                                hasPendingOperations: history.ready.count != group.count)
        }
    }

    private static func sameOutcome(_ left: AttendanceDecision?, _ right: AttendanceDecision?) -> Bool {
        guard let left, let right else { return left == nil && right == nil }
        return left.kind == right.kind && left.scheduled == right.scheduled && left.actual == right.actual &&
            left.reportedCancellation == right.reportedCancellation && left.regularValue == right.regularValue &&
            left.guestValue == right.guestValue && left.guestUsage == right.guestUsage &&
            left.chargedMissedVisit == right.chargedMissedVisit &&
            left.packagePayment == right.packagePayment && (left.noCharge == true) == (right.noCharge == true)
    }

    public struct RefundState: Equatable, Sendable {
        public let applied: [UUID: SessionRefund]
        public let headIDs: Set<UUID>
        public let needsResolution: Bool

        package static let empty = RefundState(applied: [:], headIDs: [], needsResolution: false)

        public func forReceipt(_ id: UUID) -> Self {
            Self(applied: applied.filter { $0.value.purchaseID == id }, headIDs: headIDs, needsResolution: needsResolution)
        }

        public var sessions: Int { applied.values.reduce(0) { $0 + $1.sessions } }
        public var amount: Int { applied.values.reduce(0) { $0 + $1.amount } }
    }

    /// Projects one client's refund history, including the attendance operations named by funding snapshots.
    /// Eligible sessions are purchased sessions less settled attendance, before applying any refunds.
    public static func accountRefunds(purchases: [UUID: SessionPurchase], eligibleSessions: Int,
                                      entries: [LedgerEntry]) -> RefundState {
        let charges = Dictionary(uniqueKeysWithValues: entries.compactMap { entry -> (UUID, (visit: UUID, units: Int))? in
            guard case .outcome(let op) = entry.fact, let units = op.decision?.legacyQuarterUnits, units > 0 else { return nil }
            return (entry.id, (op.appointmentID, units))
        })
        let purchaseIDs = Set(purchases.keys)
        let chargeIDs = Set(charges.keys)
        var refunds: [UUID: SessionRefund] = [:]
        var resolutions: [UUID: RefundResolution] = [:]
        var parents: [UUID: Set<UUID>] = [:]
        for entry in entries {
            switch entry.fact {
            case .refund(let refund) where purchases[refund.purchaseID] != nil:
                if let funding = refund.funding,
                   !funding.purchases.isSubset(of: purchaseIDs) || !funding.charges.isSubset(of: chargeIDs) { continue }
                refunds[entry.id] = refund
                parents[entry.id] = refund.predecessors
            case .resolveRefunds(let resolution) where purchases[resolution.purchaseID] != nil:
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
            let kept = Set(activeResolutions.flatMap { resolutions[$0]!.keeping })
            let rejected = Set(activeResolutions.flatMap { id in
                graph.ancestors(of: id).subtracting(resolutions[id]!.keeping)
            })
            let applied = refunds.filter { ids.contains($0.key) && !rejected.contains($0.key) }
            let state = RefundState(applied: applied, headIDs: heads, needsResolution: false)
            let disputedIDs = kept.intersection(rejected)
            var disputedReceipts = Set(disputedIDs.compactMap { refunds[$0]?.purchaseID })
            for (receiptID, claims) in Dictionary(grouping: applied.values, by: \.purchaseID) {
                guard let receipt = purchases[receiptID] else { continue }
                if claims.reduce(0, { $0 + $1.sessions }) > receipt.sessions ||
                    claims.reduce(0, { $0 + $1.amount }) > receipt.amount {
                    disputedReceipts.insert(receiptID)
                }
            }
            let common = heads.count > 1 ? graph.commonAncestors(of: heads) : []
            let competing = heads.count > 1 ? disputedCreditClaims(applied, heads: heads, common: common, graph: graph,
                purchases: purchases, charges: charges, eligibleSessions: eligibleSessions) : []
            guard !competing.isEmpty || !disputedReceipts.isEmpty else { return state }

            let prior = project(heads.count > 1 ? common : graph.commonAncestors(of: heads))
            var settled = prior.applied
            for (id, refund) in applied where !disputedReceipts.contains(refund.purchaseID) && !competing.contains(id) {
                settled[id] = refund
            }
            return RefundState(applied: settled, headIDs: heads, needsResolution: true)
        }
        return project(graph.ready)
    }

    /// A new receipt cannot fund a dispute between claims that predate it. Check each observed
    /// pool as well as their union, in case a third branch has already seen additional receipts.
    private static func disputedCreditClaims(_ applied: [UUID: SessionRefund], heads: Set<UUID>, common: Set<UUID>,
                                             graph: LedgerAncestry, purchases: [UUID: SessionPurchase],
                                             charges: [UUID: (visit: UUID, units: Int)], eligibleSessions: Int) -> Set<UUID> {
        var competing: Set<UUID> = []
        let claims = applied.filter { $0.value.sessions > 0 }
        let pools = claims.mapValues { $0.funding?.purchases ?? [$0.purchaseID] }
        let allReceipts = pools.values.reduce(into: Set<UUID>()) { $0.formUnion($1) }
        let legacyReceipts = Set(claims.values.compactMap { $0.funding == nil ? $0.purchaseID : nil })
        let scopes = Set(pools.values).union([allReceipts, legacyReceipts])
        for scope in scopes {
            let scoped = claims.filter { pools[$0.key]!.isSubset(of: scope) }
            let newClaims = Set(scoped.keys).subtracting(common)
            let latestClaims = graph.heads(in: newClaims, transitive: true)
            guard latestClaims.count > 1 else { continue }
            let claimingHeads = heads.filter { newClaims.contains($0) || !graph.ancestors(of: $0).isDisjoint(with: newClaims) }
            guard claimingHeads.count > 1 else { continue }

            var used: [UUID: Int] = [:]
            // A common predecessor can predate a settled attendance correction. The writers
            // of the competing claims saw the newer balance when they made their decisions.
            for claim in latestClaims {
                for id in scoped[claim]?.funding?.charges ?? [] {
                    if let charge = charges[id] {
                        used[charge.visit] = max(used[charge.visit, default: 0], charge.units)
                    }
                }
            }
            let purchased = scope.reduce(0) { $0 + (purchases[$1]?.sessions ?? 0) }
            let authoredLimit = max(0, purchased * 4 - used.values.reduce(0, +)) / 4
            // An independent attendance debit may have been unknown to every refund writer.
            // Later, unobserved receipts cannot retrospectively cover that shortfall.
            let unobserved = purchases.filter { !scope.contains($0.key) }.values.reduce(0) { $0 + $1.sessions }
            let eligible = min(authoredLimit, max(0, eligibleSessions - unobserved))
            if scoped.values.reduce(0, { $0 + $1.sessions }) > eligible { competing.formUnion(newClaims) }
        }
        return competing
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

// Old solo outcomes do not name the guest revision used when attendance was recorded.
package struct SoloPackageHeadcounts {
    private var byOperation: [UUID: Set<Int>] = [:]

    package init(_ entries: [LedgerEntry]) {
        let outcomes = entries.compactMap { entry -> (LedgerEntry, OutcomeOperation)? in
            guard case .outcome(let op) = entry.fact, op.decision?.packagePayment != nil else { return nil }
            return (entry, op)
        }
        guard outcomes.contains(where: { $0.1.decision?.requiredPeople == nil }) else { return }
        let byID = Dictionary(uniqueKeysWithValues: outcomes.map { ($0.0.id, $0) })
        let guestEntries = Dictionary(grouping: entries.compactMap { entry -> (UUID, LedgerEntry)? in
            guard case .billing(let revision) = entry.fact, case .visit(let id, _) = revision.change else { return nil }
            return (id, entry)
        }, by: { $0.0 }).mapValues { $0.map(\.1) }

        for (entry, op) in outcomes {
            if let saved = op.decision?.requiredPeople {
                byOperation[entry.id] = [saved]
                continue
            }
            // A later payment or attendance correction can refer back to the same attended visit.
            var pending = [entry.id]
            var seen: Set<UUID> = []
            var counts: Set<Int> = []
            while let id = pending.popLast() {
                guard seen.insert(id).inserted, let (item, operation) = byID[id] else { continue }
                if let recorded = operation.decision?.requiredPeople {
                    counts.insert(recorded)
                    continue
                }
                let parents = operation.chosenOperationID.map { [$0] } ?? Array(operation.predecessors)
                let earlier = parents.filter { byID[$0] != nil }
                if earlier.isEmpty {
                    counts.formUnion(Self.atRecording(item.recordedAt, revisions: guestEntries[op.appointmentID] ?? []))
                } else {
                    pending.append(contentsOf: earlier)
                }
            }
            byOperation[entry.id] = counts
        }
    }

    fileprivate func people(for entry: UUID, decision: AttendanceDecision?) -> Int? {
        if let saved = decision?.requiredPeople { return saved }
        guard let counts = byOperation[entry], counts.count == 1 else { return nil }
        return counts.first
    }

    package func people(for outcome: OutcomeState) -> Int? {
        outcome.settledID.flatMap { people(for: $0, decision: outcome.decision) }
    }

    private static func atRecording(_ date: Date, revisions: [LedgerEntry]) -> Set<Int> {
        func complete(_ history: [LedgerEntry]) -> Bool {
            let ids = Set(history.map(\.id))
            return history.allSatisfy { entry in
                guard case .billing(let revision) = entry.fact else { return false }
                return revision.predecessors.isSubset(of: ids)
            }
        }
        // A missing revision may establish a guest at attendance, even if its successor arrived later.
        let prior = revisions.filter { $0.recordedAt < date }
        guard complete(revisions), complete(prior) else { return [1, 2] }
        func people(_ entry: LedgerEntry) -> Int? {
            guard case .billing(let revision) = entry.fact, case .visit(_, let guest) = revision.change else { return nil }
            return guest.attending ? 2 : 1
        }
        var counts = Set(LedgerProjection.billingHeads(prior).compactMap(people))
        if counts.isEmpty { counts.insert(1) }
        // Equally timed facts have no cross-stream ordering.
        counts.formUnion(revisions.filter { $0.recordedAt == date }.compactMap(people))
        return counts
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

    /// Concurrent copies can have different IDs at every step. Match both the effect
    /// and its causal parents so an unrelated repeat of a decision stays a separate event.
    func coalescingAttendance(orderedBy: (UUID, UUID) -> Bool, equivalent: (UUID, UUID) -> Bool) -> Self {
        guard ready.count > 1 else { return self }
        var representative: [UUID: UUID] = [:]
        var siblings: [Set<UUID>: [UUID]] = [:]
        var parents: [UUID: Set<UUID>] = [:]
        var remaining = ready
        while !remaining.isEmpty {
            let next = remaining.filter { id in
                predecessors[id, default: []].allSatisfy { representative[$0] != nil }
            }
            for id in next.sorted(by: orderedBy) {
                var previous = Set(predecessors[id, default: []].compactMap { representative[$0] })
                // A raw head can be a duplicate of an earlier decision on another branch.
                // Naming it alongside its descendant still describes the same causal past.
                if previous.count > 1 {
                    previous.subtract(previous.flatMap { Self.ancestors(of: $0, in: parents) })
                }
                if let duplicate = siblings[previous]?.first(where: { equivalent(id, $0) }) {
                    representative[id] = duplicate
                } else {
                    representative[id] = id
                    siblings[previous, default: []].append(id)
                    parents[id] = previous
                }
            }
            remaining.subtract(next)
        }
        return LedgerAncestry(parents)
    }

    func settledAttendance(in ids: Set<UUID>, orderedBy: (UUID, UUID) -> Bool,
                           equivalent: (UUID, UUID) -> Bool) -> (id: UUID?, conflict: Bool) {
        let current = heads(in: ids)
        guard let first = current.min(by: orderedBy) else { return (nil, false) }
        if current.allSatisfy({ equivalent(first, $0) }) { return (first, false) }
        let previous = settledAttendance(in: commonAncestors(of: current), orderedBy: orderedBy, equivalent: equivalent)
        return (previous.id, true)
    }

    func ancestors(of id: UUID) -> Set<UUID> {
        Self.ancestors(of: id, in: predecessors)
    }

    private static func ancestors(of id: UUID, in predecessors: [UUID: Set<UUID>]) -> Set<UUID> {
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

    func commonAncestors(of heads: Set<UUID>) -> Set<UUID> {
        guard let first = heads.first else { return [] }
        return heads.dropFirst().reduce(ancestors(of: first)) { $0.intersection(ancestors(of: $1)) }
    }
}
