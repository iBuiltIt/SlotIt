import Foundation

public enum LedgerProjection {
    package static func packagePurchase(_ original: GroupPurchaseRecord, revisions: [UUID: GroupPurchaseRevision],
                                        includeSettledOptions: Bool = false,
                                        preservesCredit: (GroupPackagePurchase?, GroupPackagePurchase?) -> Bool)
        -> (version: GroupPurchaseVersion, options: [PackagePurchaseConflictReview.Option]) {
        let parents = revisions.mapValues(\.predecessors)
        let graph = LedgerAncestry(parents.merging([original.id: []]) { first, _ in first })
        let pending = graph.ready.count != parents.count + 1
        let scoped = Set(revisions.compactMap { $0.value.keptScope == nil ? nil : $0.key })
        let distinctDates = Set(revisions.values.compactMap { $0.purchase?.date })
        let correctionFields = scoped.isEmpty && distinctDates.count < 2 ? nil :
            PurchaseCorrectionProjection(original: original, revisions: revisions, ancestry: graph)
        typealias Projection = (authored: GroupPackagePurchase?, version: GroupPurchaseVersion,
                                fields: PurchaseCorrectionProjection.Comparison?)
        var projected: [Set<UUID>: Projection] = [:]
        func project(_ ids: Set<UUID>) -> Projection {
            if let cached = projected[ids] { return cached }
            let heads = graph.heads(in: ids)
            guard !heads.isEmpty, heads != [original.id] else {
                return (original.purchase, .init(purchase: original.purchase, headIDs: heads, needsReview: pending), nil)
            }
            let prior = project(graph.commonAncestors(of: heads))
            let current = heads.compactMap { revisions[$0] }
            let choice: PurchaseCorrectionProjection.Comparison?
            // A partial choice keeps the other field's original writers available
            // even after that choice becomes the only receipt revision head.
            if current.allSatisfy({ $0.purchase != nil }), let fields = correctionFields?.compare(heads),
               fields.hasDateAndTermsDisputes || !scoped.isDisjoint(with: ids) {
                choice = fields
            } else {
                choice = nil
            }
            let merge = choice.map { (purchase: Optional($0.purchase), conflict: !$0.disputes.isEmpty) }
                ?? mergePurchaseCorrections(current, relativeTo: prior.authored)
            let permitted = preservesCredit(prior.version.purchase, merge.purchase)
            let version = GroupPurchaseVersion(purchase: permitted ? merge.purchase : prior.version.purchase,
                headIDs: heads, needsReview: pending || merge.conflict || !permitted)
            let result: Projection = (merge.purchase, version, choice)
            projected[ids] = result
            return result
        }
        let projectedCurrent = project(graph.ready)
        let current = projectedCurrent.version
        guard !pending, current.needsReview || includeSettledOptions else { return (current, []) }
        if let fields = projectedCurrent.fields, !fields.disputes.isEmpty, let correctionFields {
            return (current, correctionFields.options(for: fields) { preservesCredit(current.purchase, $0) })
        }
        let options = packagePurchaseOptions(revisions, graph: graph, current: current, original: original,
            prior: project(graph.commonAncestors(of: current.headIDs)).authored, preservesCredit: preservesCredit)
        return (current, options)
    }

    private static func mergePurchaseCorrections(_ revisions: [GroupPurchaseRevision], relativeTo prior: GroupPackagePurchase?)
        -> (purchase: GroupPackagePurchase?, conflict: Bool) {
        let active = revisions.compactMap(\.purchase)
        guard let first = active.first else { return (nil, false) }
        let hasDeletion = active.count != revisions.count
        // Keep the earlier receipt and its available credit until the owner
        // chooses whether that receipt still exists.
        if hasDeletion { return (prior, true) }
        if active.allSatisfy({ $0 == first }) { return (first, false) }
        guard let prior else { return (nil, true) }
        let combined = prior.mergingCorrections(active, selected: nil, explicitChoices: explicitlyKeptPurchases(revisions))
        return (combined.purchase ?? prior, combined.needsReview)
    }

    private static func explicitlyKeptPurchases(_ revisions: [GroupPurchaseRevision]) -> [GroupPackagePurchase] {
        revisions.filter { $0.keptRevisionID != nil }.compactMap(\.purchase)
    }

    private static func packagePurchaseOptions(_ revisions: [UUID: GroupPurchaseRevision], graph: LedgerAncestry,
                                               current: GroupPurchaseVersion, original: GroupPurchaseRecord,
                                               prior: GroupPackagePurchase?,
                                               preservesCredit: (GroupPackagePurchase?, GroupPackagePurchase?) -> Bool)
        -> [PackagePurchaseConflictReview.Option] {
        let heads = current.headIDs.sorted { $0.uuidString < $1.uuidString }
        let active = heads.compactMap { revisions[$0]?.purchase }
        let explicit = explicitlyKeptPurchases(heads.compactMap { revisions[$0] })
        let hasDeletion = active.count != heads.count
        var options: [PackagePurchaseConflictReview.Option] = []
        func add(_ id: UUID, _ purchase: GroupPackagePurchase?, valid: Bool = true) {
            guard !options.contains(where: { $0.purchase == purchase }) else { return }
            options.append(.init(id: id, purchase: purchase,
                                 canKeep: valid && preservesCredit(current.purchase, purchase)))
        }
        for id in heads {
            guard let revision = revisions[id] else { continue }
            guard let selected = revision.purchase else {
                add(id, nil)
                continue
            }
            guard let prior else {
                add(id, selected)
                continue
            }
            let combined = prior.mergingCorrections(active, selected: selected, explicitChoices: explicit)
            // A date-only edit is retained in both price alternatives. It does not
            // become a third price choice at the previous price.
            if hasDeletion || combined.selectedConflict || !combined.needsReview {
                add(id, combined.purchase ?? selected, valid: combined.purchase != nil)
            }
        }
        if options.count <= 1, let prior {
            let baseHeads = graph.heads(in: graph.commonAncestors(of: current.headIDs))
            let id = baseHeads.min { $0.uuidString < $1.uuidString } ?? original.id
            add(id, prior)
        }
        return options
    }

    public static func outcomes(_ entries: [LedgerEntry]) -> [UUID: OutcomeState] {
        outcomes(entries, headcounts: SoloPackageHeadcounts(entries))
    }

    package static func outcomes(_ entries: [LedgerEntry], headcounts: SoloPackageHeadcounts) -> [UUID: OutcomeState] {
        var groups: [UUID: [UUID: OutcomeOperation]] = [:]
        for entry in entries {
            if case .outcome(let operation) = entry.fact { groups[operation.appointmentID, default: [:]][entry.id] = operation }
        }
        return groups.mapValues { projectOutcome($0, headcounts: headcounts) }
    }

    private static func projectOutcome(_ operations: [UUID: OutcomeOperation], headcounts: SoloPackageHeadcounts) -> OutcomeState {
        let history = LedgerAncestry(operations.mapValues(\.predecessors))
        func equivalent(_ left: UUID, _ right: UUID) -> Bool {
            let first = operations[left]?.decision, second = operations[right]?.decision
            return sameOutcome(first, second) &&
                headcounts.people(for: left, decision: first) == headcounts.people(for: right, decision: second)
        }
        let ordered: (UUID, UUID) -> Bool = { $0.uuidString < $1.uuidString }
        var copies: [UUID: Set<UUID>] = [:]
        var orderedEffects: [UUID] = []
        let graph = history.coalescingAttendance(orderedBy: ordered, equivalent: equivalent) { id, representative in
            if id == representative { orderedEffects.append(id) }
            copies[representative, default: []].insert(id)
        }
        let effect = graph.settledAttendanceHeads(graph.heads(in: graph.ready), equivalent: equivalent)
        let id = effect.ids.min(by: ordered)
        // A time edit or owner choice can retain an existing debit. Trace each retained
        // quarter to its first use. Equivalent records are witnesses to one use.
        var origins: [UUID: [Set<UUID>]] = [:]
        func combinedOrigins(_ heads: Set<UUID>) -> [Set<UUID>] {
            var result: [Set<UUID>] = []
            for head in heads {
                guard let evidence = origins[head] else { continue }
                if result.isEmpty { result = evidence }
                else {
                    for index in evidence.indices { result[index].formUnion(evidence[index]) }
                }
            }
            return result
        }
        if let id, (operations[id]?.decision?.legacyQuarterUnits ?? 0) > 0 {
            for node in orderedEffects {
                let units = operations[node]?.decision?.legacyQuarterUnits ?? 0
                guard units > 0 else { continue }
                let parents = graph.settledAttendanceHeads(graph.predecessors[node, default: []], equivalent: equivalent)
                let retained = combinedOrigins(parents.ids).prefix(units)
                origins[node] = Array(retained) + Array(repeating: copies[node, default: [node]], count: units - retained.count)
            }
        }
        return OutcomeState(decision: id.flatMap { operations[$0]?.decision }, settledID: id, debitOrigins: combinedOrigins(effect.ids),
                            headIDs: history.heads(in: history.ready), needsResolution: effect.conflict,
                            hasPendingOperations: history.ready.count != operations.count)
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
        public let hasPendingOperations: Bool
        package let reviewableIDs: Set<UUID>

        package static let empty = RefundState(applied: [:], headIDs: [], needsResolution: false,
                                               hasPendingOperations: false, reviewableIDs: [])

        public func forReceipt(_ id: UUID) -> Self {
            Self(applied: applied.filter { $0.value.purchaseID == id }, headIDs: headIDs,
                 needsResolution: needsResolution, hasPendingOperations: hasPendingOperations, reviewableIDs: reviewableIDs)
        }

        public var sessions: Int { applied.values.reduce(0) { $0 + $1.sessions } }
        public var amount: Int { applied.values.reduce(0) { $0 + $1.amount } }
    }

    private struct RefundCharge {
        let visit: UUID
        let units: Int
        let context: OutcomeOperation.RefundContext?
    }

    /// Projects one client's refund history, including the attendance operations named by funding snapshots.
    /// Eligible sessions are purchased sessions less settled attendance, before applying any refunds.
    public static func accountRefunds(purchases: [UUID: SessionPurchase], eligibleSessions: Int,
                                      entries: [LedgerEntry], settledChargeIDs: Set<UUID>? = nil) -> RefundState {
        let current = settledChargeIDs.map { ids in
            let visits = Set(entries.compactMap { entry -> UUID? in
                guard ids.contains(entry.id), case .outcome(let operation) = entry.fact else { return nil }
                return operation.appointmentID
            })
            return outcomes(entries).filter { visits.contains($0.key) }.map(\.value)
        }
        return accountRefunds(purchases: purchases, eligibleSessions: eligibleSessions, entries: entries, settledOutcomes: current)
    }

    package static func accountRefunds(purchases: [UUID: SessionPurchase], eligibleSessions: Int,
                                       entries: [LedgerEntry], settledOutcomes: [OutcomeState]?) -> RefundState {
        let charges = Dictionary(uniqueKeysWithValues: entries.compactMap { entry -> (UUID, RefundCharge)? in
            guard case .outcome(let op) = entry.fact, let units = op.decision?.legacyQuarterUnits, units > 0 else { return nil }
            return (entry.id, RefundCharge(visit: op.appointmentID, units: units, context: op.refundContext))
        })
        // A delivered correction can still be waiting for its attendance predecessor.
        let outcomeParents = entries.compactMap { entry -> (UUID, Set<UUID>)? in
            guard case .outcome(let op) = entry.fact else { return nil }
            return (entry.id, op.predecessors)
        }
        let outcomeIDs = LedgerAncestry(Dictionary(uniqueKeysWithValues: outcomeParents)).ready
        let purchaseIDs = Set(purchases.keys)
        let chargeIDs = Set(charges.keys).intersection(outcomeIDs)
        let currentCharges = settledOutcomes?.flatMap { outcome in
            outcome.debitOrigins.map { origins in origins.compactMap { charges[$0] } }
        }
        var refunds: [UUID: SessionRefund] = [:]
        var resolutions: [UUID: RefundResolution] = [:]
        var parents: [UUID: Set<UUID>] = [:]
        for entry in entries {
            switch entry.fact {
            case .refund(let refund) where purchases[refund.purchaseID] != nil:
                if let releases = refund.creditReleases, !releases.isSubset(of: outcomeIDs) { continue }
                if let funding = refund.funding,
                   !funding.purchases.isSubset(of: purchaseIDs) || !funding.charges.isSubset(of: chargeIDs) { continue }
                refunds[entry.id] = refund
                parents[entry.id] = refund.predecessors
            case .resolveRefunds(let resolution) where purchases[resolution.purchaseID] != nil:
                if let funding = resolution.funding,
                   !funding.credit.purchases.isSubset(of: purchaseIDs) || !funding.credit.charges.isSubset(of: chargeIDs) ||
                   !funding.outcomes.isSubset(of: outcomeIDs) { continue }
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
            let state = RefundState(applied: applied, headIDs: heads, needsResolution: false,
                                    hasPendingOperations: false, reviewableIDs: [])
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
            let choices = resolutions.filter { activeResolutions.contains($0.key) }
            var competing = heads.count > 1 ? disputedCreditClaims(applied, common: common, graph: graph,
                resolutions: choices, purchases: purchases, charges: charges, currentCharges: currentCharges,
                eligibleSessions: eligibleSessions) : []
            // An ordinary refund can join branches that looked compatible before
            // a remote debit arrived. Only an owner choice settles those claims.
            let reviewed = Set(activeResolutions.flatMap { graph.ancestors(of: $0) })
            for (id, refund) in applied where refund.predecessors.count > 1 && !reviewed.contains(id) {
                let past = graph.ancestors(of: id)
                let priorClaims = applied.filter { past.contains($0.key) }
                let priorChoices = choices.filter { past.contains($0.key) }
                competing.formUnion(disputedCreditClaims(priorClaims, common: graph.commonAncestors(of: refund.predecessors),
                    graph: graph, resolutions: priorChoices, purchases: purchases, charges: charges,
                    currentCharges: currentCharges, eligibleSessions: eligibleSessions))
            }
            // A choice can compete with an independent visit even when no other refund
            // branch is open. Keep its raw head so the owner can supersede the choice.
            for (id, choice) in choices {
                let retained = applied.filter { choice.keeping.contains($0.key) }
                competing.formUnion(disputedCreditClaims(retained, common: [], graph: graph, resolutions: [id: choice],
                    purchases: purchases, charges: charges, currentCharges: currentCharges, eligibleSessions: eligibleSessions,
                    checkingChoice: true))
            }
            guard !competing.isEmpty || !disputedReceipts.isEmpty else { return state }

            let prior = project(heads.count > 1 ? common : graph.commonAncestors(of: heads))
            var settled = prior.applied
            for (id, refund) in applied where !disputedReceipts.contains(refund.purchaseID) && !competing.contains(id) {
                settled[id] = refund
            }
            // An earlier decision that was never contradicted stays in effect during an unrelated dispute.
            let reviewable = Set(refunds.keys).intersection(ids).subtracting(rejected.subtracting(kept))
            return RefundState(applied: settled, headIDs: heads, needsResolution: true,
                               hasPendingOperations: false, reviewableIDs: reviewable)
        }
        let settled = project(graph.ready)
        // A refund or choice can arrive before its funding. It already supersedes
        // its named predecessors, even while its effect on the balance is pending.
        let received = entries.compactMap { entry -> (id: UUID, predecessors: Set<UUID>)? in
            switch entry.fact {
            case .refund(let refund): (entry.id, refund.predecessors)
            case .resolveRefunds(let choice): (entry.id, choice.predecessors)
            default: nil
            }
        }
        guard graph.ready.count != received.count else { return settled }
        let receivedHeads = Set(received.map(\.id)).subtracting(received.flatMap(\.predecessors))
        return RefundState(applied: settled.applied, headIDs: receivedHeads,
                           needsResolution: settled.needsResolution, hasPendingOperations: true,
                           reviewableIDs: settled.reviewableIDs)
    }

    /// Independently authored refunds can compete for a shared receipt even when neither
    /// writer saw the other's complete funding pool. Evaluate unions of overlapping pools.
    private static func disputedCreditClaims(_ applied: [UUID: SessionRefund], common: Set<UUID>,
                                             graph: LedgerAncestry, resolutions: [UUID: RefundResolution],
                                             purchases: [UUID: SessionPurchase],
                                             charges: [UUID: RefundCharge], currentCharges: [[RefundCharge]]?,
                                             eligibleSessions: Int, checkingChoice: Bool = false) -> Set<UUID> {
        let claims = applied.filter { $0.value.sessions > 0 }
        // A resolution certifies the retained claims together against its reviewed credit.
        var writers: [UUID: Set<UUID>] = [:]
        var funding: [UUID: SessionRefund.Funding] = [:]
        for (id, resolution) in resolutions {
            for kept in resolution.keeping where claims[kept] != nil {
                writers[kept, default: []].insert(id)
                // Older resolutions can only be checked against the credit currently present.
                let credit = resolution.funding?.credit ?? .init(purchases: Set(purchases.keys), charges: [])
                funding[kept] = .init(purchases: (funding[kept]?.purchases ?? []).union(credit.purchases),
                                      charges: (funding[kept]?.charges ?? []).union(credit.charges))
            }
        }
        let pools = Dictionary(uniqueKeysWithValues: claims.map { id, refund in
            (id, (funding[id] ?? refund.funding)?.purchases ?? [refund.purchaseID])
        })
        func authors(of ids: Set<UUID>) -> Set<UUID> {
            graph.heads(in: Set(ids.flatMap { writers[$0] ?? [$0] }), transitive: true)
        }

        let branches = Set(claims.keys).subtracting(common)
        guard !branches.isEmpty, checkingChoice || authors(of: branches).count > 1 else { return [] }

        let totalPurchased = purchases.values.reduce(0) { $0 + $1.sessions }
        let debits = max(charges.values.reduce(0) { $0 + $1.units }, (totalPurchased - eligibleSessions) * 4)
        guard debits > 0 else { return [] }

        // Keep disjoint receipts and visits separate. The resources for a pool include
        // its observed visits, since two writers can see the same debit on different receipts.
        let legacyReceipts = Set(claims.values.compactMap { $0.funding == nil ? $0.purchaseID : nil })
        var resources: [Set<UUID>: Set<UUID>] = [:]
        for id in branches {
            let pool = pools[id]!
            let reviewed = (funding[id] ?? claims[id]?.funding)?.charges
            resources[pool, default: pool].formUnion(reviewed.map { Set($0.compactMap { charges[$0]?.visit }) } ?? legacyReceipts)
        }
        for charge in (currentCharges ?? []).joined() {
            if let pool = charge.context?.purchases, !pool.isEmpty {
                resources[pool, default: pool].insert(charge.visit)
            } else {
                for pool in Array(resources.keys) { resources[pool]?.insert(charge.visit) }
            }
        }
        if currentCharges == nil {
            let receipts = resources.keys.reduce(into: Set<UUID>()) { $0.formUnion($1) }
            resources[receipts] = receipts
        }
        var components: [(resources: Set<UUID>, pools: Set<Set<UUID>>)] = []
        for (pool, links) in resources {
            var connected = links
            var members: Set<Set<UUID>> = [pool]
            for index in components.indices.reversed() where !components[index].resources.isDisjoint(with: links) {
                let other = components.remove(at: index)
                connected.formUnion(other.resources)
                members.formUnion(other.pools)
            }
            components.append((connected, members))
        }
        var spare = purchases.mapValues { $0.sessions * 4 }
        for claim in claims.values { spare[claim.purchaseID, default: 0] -= claim.sessions * 4 }
        let overdraft = spare.values.reduce(0) { $0 + min(0, $1) }
        func couldBeShort(_ scope: Set<UUID>) -> Bool {
            scope.reduce(overdraft) { $0 + max(0, spare[$1, default: 0]) } < debits
        }

        var unresolved: Set<UUID> = []
        for component in components {
            let uncertain = component.pools.filter(couldBeShort)
            let possible = uncertain.reduce(into: Set<UUID>()) { $0.formUnion($1) }
            let candidates = Set(branches.filter { pools[$0]!.isSubset(of: possible) })
            let tips = authors(of: candidates)
            guard !tips.isEmpty, checkingChoice || tips.count > 1 else { continue }
            // Normal histories have a few concurrent pools. Keep an unusually broad
            // ambiguous component in review without enumerating exponentially many unions.
            var scopes = uncertain
            var pending = Array(scopes)
            while let scope = pending.popLast(), scopes.count <= 256 {
                for pool in uncertain where !pool.isSubset(of: scope) {
                    let combined = scope.union(pool)
                    if couldBeShort(combined), scopes.insert(combined).inserted { pending.append(combined) }
                }
            }
            if scopes.count > 256 {
                unresolved.formUnion(checkingChoice ? candidates : candidates.subtracting(graph.commonAncestors(of: tips)))
                continue
            }
            var conflicts: [Set<UUID>] = []
            for scope in scopes {
                let scoped = claims.filter { pools[$0.key]!.isSubset(of: scope) }
                let latest = authors(of: Set(scoped.keys))
                guard !latest.isEmpty, checkingChoice || latest.count > 1 else { continue }
                let competing = checkingChoice ? Set(scoped.keys) : Set(scoped.keys).subtracting(graph.commonAncestors(of: latest))
                var observed: [UUID: Int] = [:]
                for author in latest {
                    let reviewedCharges = resolutions[author]?.funding?.credit.charges ?? scoped[author]?.funding?.charges ?? []
                    for id in reviewedCharges {
                        if let charge = charges[id] {
                            observed[charge.visit] = max(observed[charge.visit, default: 0], charge.units)
                        }
                    }
                }
                let purchased = scope.reduce(0) { $0 + (purchases[$1]?.sessions ?? 0) }
                let claimedUnits = scoped.values.reduce(0) { $0 + $1.sessions * 4 }
                let usedAtWriting = observed.values.reduce(0, +)
                let availableNow: Int
                if let currentCharges {
                    // A later visit can spend fresh credit or overdraw. It cannot withdraw
                    // refunds the writer had already accepted before recording attendance.
                    let independentUnits = currentCharges.filter { witnesses in
                        witnesses.contains { charge in
                            guard let context = charge.context else { return true }
                            return !competing.isSubset(of: context.appliedRefunds) && context.purchases.isSubset(of: scope)
                        }
                    }.count
                    availableNow = purchased * 4 - independentUnits
                } else {
                    // Callers with only an account balance have no causal evidence about a debit.
                    let outside = purchases.filter { !scope.contains($0.key) }.values.reduce(0) { $0 + $1.sessions }
                    availableNow = (eligibleSessions - outside) * 4
                }
                if claimedUnits > min(purchased * 4 - usedAtWriting, availableNow) { conflicts.append(competing) }
            }
            // A larger shortfall can contain a known dispute and an independent claim.
            for group in conflicts where !conflicts.contains(where: { $0.isStrictSubset(of: group) }) {
                unresolved.formUnion(group)
            }
        }
        return unresolved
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
    func coalescingAttendance(orderedBy: (UUID, UUID) -> Bool, equivalent: (UUID, UUID) -> Bool,
                              recordCopy: (UUID, UUID) -> Void = { _, _ in }) -> Self {
        guard ready.count > 1 else {
            if let id = ready.first { recordCopy(id, id) }
            return self
        }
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
                    recordCopy(id, duplicate)
                } else {
                    representative[id] = id
                    siblings[previous, default: []].append(id)
                    parents[id] = previous
                    recordCopy(id, id)
                }
            }
            remaining.subtract(next)
        }
        return LedgerAncestry(parents)
    }

    func settledAttendance(in ids: Set<UUID>, orderedBy: (UUID, UUID) -> Bool,
                           equivalent: (UUID, UUID) -> Bool) -> (id: UUID?, conflict: Bool) {
        let effect = settledAttendanceHeads(heads(in: ids), equivalent: equivalent)
        return (effect.ids.min(by: orderedBy), effect.conflict)
    }

    func settledAttendanceHeads(_ heads: Set<UUID>, equivalent: (UUID, UUID) -> Bool) -> (ids: Set<UUID>, conflict: Bool) {
        guard let first = heads.first else { return ([], false) }
        if heads.allSatisfy({ equivalent(first, $0) }) { return (heads, false) }
        let previous = settledAttendanceHeads(self.heads(in: commonAncestors(of: heads)), equivalent: equivalent)
        return (previous.ids, true)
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
