import Foundation

struct PurchaseCorrectionProjection {
    typealias Field = GroupPackagePurchase.CorrectionField
    typealias Value = GroupPackagePurchase.CorrectionValue
    typealias Scope = PackagePurchaseConflictReview.Scope

    private let root: GroupPurchaseRecord
    private let ancestry: LedgerAncestry
    private var fields = RevisionFieldProjection<Field, Value>(fields: Field.allCases)
    private var values: [UUID: [Field: Value]] = [:]

    init(original: GroupPurchaseRecord, revisions: [UUID: GroupPurchaseRevision], ancestry: LedgerAncestry) {
        root = original
        self.ancestry = ancestry
        values[original.id] = original.purchase.correctionValues
        fields.append(original.id, parents: [], values: original.purchase.correctionValues)
        var visited = Set([original.id])
        func append(_ id: UUID) {
            guard visited.insert(id).inserted, let revision = revisions[id] else { return }
            for parent in revision.predecessors { append(parent) }
            let saved = revision.purchase?.correctionValues ?? [:]
            let writing: Set<Field>?
            switch revision.keptScope {
            case .date:
                writing = [.date]
            case .terms:
                let frontier = fields.frontier(for: revision.predecessors)
                writing = compare(revision.predecessors)?.disputes.subtracting([.date])
                    ?? Set(Field.allCases.filter { $0 != .date && fields.alternatives(for: $0, in: frontier).count > 1 })
            case .receipt, nil:
                // A deletion writes receipt existence. Keep its authored terms available
                // if that deletion later competes with a correction or is undone.
                writing = revision.purchase == nil ? [] : nil
            }
            fields.append(id, parents: revision.predecessors, values: saved, writing: writing)
            values[id] = saved
        }
        for id in ancestry.ready { append(id) }
    }

    struct Comparison {
        let purchase: GroupPackagePurchase
        fileprivate let alternatives: [Field: [[UUID]]]
        fileprivate let settled: [Field: Value]
        fileprivate let coupled: [UUID: GroupPackagePurchase]

        var disputes: Set<Field> { Set(alternatives.keys) }
        var hasDateAndTermsDisputes: Bool { disputes.contains(.date) && disputes.count > 1 }
    }

    func compare(_ heads: Set<UUID>) -> Comparison? {
        let frontier = fields.frontier(for: heads)
        let settled = Dictionary(uniqueKeysWithValues: Field.allCases.compactMap { field -> (Field, Value)? in
            guard let value = values[fields.source(for: field, in: frontier, root: root.id)]?[field] else { return nil }
            return (field, value)
        })
        let alternatives = Dictionary(uniqueKeysWithValues: Field.allCases.compactMap { field -> (Field, [[UUID]])? in
            let groups = fields.alternatives(for: field, in: frontier)
            return groups.count > 1 ? (field, groups) : nil
        })
        if let purchase = root.purchase.applyingCorrectionValues(settled) {
            return .init(purchase: purchase, alternatives: alternatives, settled: settled, coupled: [:])
        }
        return fixedDiscountComparison(settled, alternatives: alternatives, frontier: frontier)
    }

    private func fixedDiscountComparison(_ settled: [Field: Value], alternatives: [Field: [[UUID]]],
                                         frontier: RevisionFieldProjection<Field, Value>.Frontier) -> Comparison? {
        guard case .discount(.override(.amount)) = settled[.discount] else { return nil }
        let terms: Set<Field> = [.price, .discount, .quantity]
        let writers = fields.maximalWriters(Set(terms.flatMap { frontier[$0] }))
        guard writers.count == 2 else { return nil }
        let common = ancestry.heads(in: ancestry.commonAncestors(of: writers))
        guard !common.isEmpty, let prior = compare(common)?.purchase else { return nil }
        var coupled: [UUID: GroupPackagePurchase] = [:]
        var disputed: Set<Field> = [.price, .discount]
        if alternatives[.quantity] != nil { disputed.insert(.quantity) }
        for writer in writers {
            guard let authored = values[writer], let selected = root.purchase.applyingCorrectionValues(authored) else { return nil }
            var candidate = settled
            for field in [Field.price, .quantity] where alternatives[field] != nil {
                candidate[field] = authored[field]
            }
            guard let purchase = prior.resolvingFixedDiscount(in: candidate, choosing: selected) else { return nil }
            coupled[writer] = purchase
            if purchase.correctionValues[.quantity] != settled[.quantity] { disputed.insert(.quantity) }
        }
        var held = settled
        let baseline = prior.correctionValues
        for field in disputed { held[field] = baseline[field] }
        if root.purchase.applyingCorrectionValues(held) == nil {
            disputed.insert(.quantity)
            held[.quantity] = baseline[.quantity]
        }
        guard let purchase = root.purchase.applyingCorrectionValues(held) else { return nil }
        var options = alternatives
        for field in disputed { options[field] = writers.map { [$0] } }
        return .init(purchase: purchase, alternatives: options, settled: held, coupled: coupled)
    }

    func options(for comparison: Comparison, permits: (GroupPackagePurchase) -> Bool) -> [PackagePurchaseConflictReview.Option] {
        var options: [PackagePurchaseConflictReview.Option] = []
        for scope in [Scope.date, .terms] {
            let disputed = comparison.disputes.filter { scope == .date ? $0 == .date : $0 != .date }
            let sources = Set(disputed.flatMap { comparison.alternatives[$0, default: []].flatMap { $0 } })
            for id in sources.sorted(by: { $0.uuidString < $1.uuidString }) {
                var candidate = comparison.settled
                let selected = scope == .terms ? comparison.coupled[id]?.correctionValues ?? values[id] : values[id]
                for field in disputed { candidate[field] = selected?[field] }
                guard let purchase = root.purchase.applyingCorrectionValues(candidate),
                      !options.contains(where: { $0.scope == scope && $0.purchase == purchase }) else { continue }
                options.append(.init(id: id, purchase: purchase, canKeep: permits(purchase), scope: scope))
            }
        }
        return options
    }
}

extension LedgerProjection {
    package static func restoringPurchaseCorrection(_ target: GroupPurchaseVersion, from expected: GroupPurchaseVersion,
                                                    current: GroupPurchaseVersion, original: GroupPurchaseRecord,
                                                    edit: (before: GroupPurchaseVersion, after: GroupPurchaseVersion),
                                                    revisions: [UUID: GroupPurchaseRevision]) -> GroupPackagePurchase? {
        guard let from = edit.before.purchase, let to = edit.after.purchase,
              let desired = target.purchase, let prior = expected.purchase, let live = current.purchase,
              !edit.before.needsReview, !edit.after.needsReview, !target.needsReview, !expected.needsReview, !current.needsReview,
              edit.after.headIDs.count == 1, let authorID = edit.after.headIDs.first,
              let authored = revisions[authorID], authored.purchase == to && authored.keptRevisionID == nil,
              authored.predecessors == edit.before.headIDs,
              [from, to, desired, prior, live].allSatisfy({ $0.hasSameAccountAndTax(as: original.purchase) }) else { return nil }
        let parents = revisions.mapValues(\.predecessors).merging([original.id: []]) { first, _ in first }
        let ancestry = LedgerAncestry(parents)
        guard expected.headIDs.isSubset(of: ancestry.ready), current.headIDs.isSubset(of: ancestry.ready) else { return nil }
        let projection = PurchaseCorrectionProjection(original: original, revisions: revisions, ancestry: ancestry)
        return projection.restoring(desired, from: prior, live: live, previousHeads: expected.headIDs, currentHeads: current.headIDs,
                                    originalBefore: from, originalAfter: to)
    }
}

private extension PurchaseCorrectionProjection {
    func restoring(_ desired: GroupPackagePurchase, from expected: GroupPackagePurchase, live: GroupPackagePurchase,
                   previousHeads: Set<UUID>, currentHeads: Set<UUID>, originalBefore: GroupPackagePurchase,
                   originalAfter: GroupPackagePurchase) -> GroupPackagePurchase? {
        let before = originalBefore.correctionValues
        let after = originalAfter.correctionValues
        let scope = Field.allCases.filter { before[$0] != after[$0] }
        let desiredValues = desired.correctionValues
        let expectedValues = expected.correctionValues
        let reverses = scope.allSatisfy { desiredValues[$0] == before[$0] && expectedValues[$0] == after[$0] }
        let repeats = scope.allSatisfy { desiredValues[$0] == after[$0] && expectedValues[$0] == before[$0] }
        let expectedFrontier = fields.frontier(for: previousHeads)
        let latestFrontier = fields.frontier(for: currentHeads)
        var merged = live.correctionValues
        guard !scope.isEmpty, reverses || repeats, compare(previousHeads)?.purchase == expected,
              scope.allSatisfy({ merged[$0] == expectedValues[$0] && expectedFrontier[$0] == latestFrontier[$0] })
        else { return nil }
        for field in scope { merged[field] = desiredValues[field] }
        return live.applyingCorrectionValues(merged)
    }
}
