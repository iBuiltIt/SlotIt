import Foundation

public enum SessionPricingField: Codable, Hashable, Sendable {
    case maximumPeople, defaultPlan, currency, taxBasisPoints, taxIncluded, discountThresholds
    case duration(Int), plan(UUID), planName(UUID), discount(Int?), price(UUID, duration: Int, people: Int)
    case rateTerms, rateDimensions, currencyTerms, discountTerms

    package var sortKey: String {
        switch self {
        case .maximumPeople: "capacity"
        case .defaultPlan: "default"
        case .currency: "currency"
        case .taxBasisPoints: "tax-rate"
        case .taxIncluded: "tax-treatment"
        case .discountThresholds: "discount-thresholds"
        case .duration(let minutes): "duration-\(minutes)"
        case .plan(let id): "plan-\(id)"
        case .planName(let id): "plan-name-\(id)"
        case .discount(let maximum): "discount-\(maximum ?? Int.max)"
        case .price(let id, let duration, let people): "price-\(id)-\(duration)-\(people)"
        case .rateTerms: "effect-rate"
        case .rateDimensions: "effect-rate-dimensions"
        case .currencyTerms: "effect-currency"
        case .discountTerms: "effect-discount"
        }
    }

    fileprivate var effect: Self? {
        switch self {
        case .currency, .maximumPeople, .duration, .defaultPlan, .price, .plan, .planName: .rateTerms
        case .discountThresholds, .discount: .discountTerms
        default: nil
        }
    }

    fileprivate var planEffect: Self? {
        switch self {
        case .plan(let id), .planName(let id), .price(let id, _, _): .plan(id)
        default: nil
        }
    }

    fileprivate func writtenFields(from inventory: Set<Self>) -> Set<Self> {
        switch self {
        case .planName(let id), .price(let id, _, _): [self, .plan(id)]
        case .plan: inventory.filter { $0.planEffect == self }
        case .rateTerms, .discountTerms: inventory.filter { $0.effect == self }
        default: [self]
        }
    }
}

public struct SessionPricingFieldSelection: Codable, Equatable, Sendable {
    public let field: SessionPricingField
    public let source: UUID

    public init(field: SessionPricingField, source: UUID) {
        self.field = field
        self.source = source
    }
}

/// Projects a set of observed pricing revisions without interpreting an
/// unchanged field as a new write. Multi-parent versions of the original
/// choice operation can replace all settings when their parents disagree.
package struct SessionPricingRevisionProjection {
    package struct Revision {
        let id: UUID
        let parents: Set<UUID>
        let settings: SessionPricing
        let selection: SessionPricingFieldSelection?

        package init(id: UUID, parents: Set<UUID>, settings: SessionPricing, selection: SessionPricingFieldSelection? = nil) {
            self.id = id
            self.parents = parents
            self.settings = settings
            self.selection = selection
        }
    }

    private typealias Field = SessionPricingField
    private typealias Frontier = RevisionFieldProjection<Field, Value>.Frontier

    private enum Value: Equatable {
        case integer(Int), flag(Bool), planID(UUID), currency(BillingCurrency), name(String)
        case plan(SessionPricing.Plan, BillingCurrency?)
        case price(BillingCurrency, Int)
        case thresholds([Int?])
    }

    private struct RateDimensionConflict {
        let field: Field
        let dimensions: Set<Field>
        let prices: Set<Field>
        let authors: [UUID]
        let remover: UUID

        var related: Set<Field> { dimensions.union(prices) }
    }

    private struct CurrencyConflict {
        let prices: Set<Field>
        let dimensions: Set<Field>
        let planMemberships: Set<UUID>
        let includesDefaultPlan: Bool
        let authors: [UUID]

        var related: Set<Field> {
            var fields = prices.union(dimensions).union([.currency])
            for plan in planMemberships { fields.formUnion([.plan(plan), .planName(plan)]) }
            if includesDefaultPlan { fields.insert(.defaultPlan) }
            return fields
        }
    }

    private struct DiscountMove {
        let index: Int
        let from: Int
        let to: Int
    }

    private struct DiscountRange: Equatable {
        let originalRates: Set<Field>
        let choice: Set<Field>
    }

    private struct DiscountRangeChoice {
        let field: Field
        let rates: Set<Field>
        let authors: [UUID]
    }

    private struct ThresholdEdit {
        let parent: UUID
        let ranges: [DiscountRange]
        let move: DiscountMove?
    }

    private struct DiscountMoveConflict {
        let original: Int
        let replacement: Int
        let authors: [UUID]

        var field: Field { .discount(original) }
        var related: Set<Field> { [field, .discount(replacement), .discountThresholds] }
    }

    private let fields: Set<Field>
    private let planIDs: [UUID]
    private let values: [UUID: [Field: Value]]
    private let thresholdEdits: [UUID: ThresholdEdit]
    private let graph: RevisionFieldProjection<Field, Value>
    private let firstRevision: UUID?

    package init(_ ordered: [Revision]) {
        let values = Dictionary(uniqueKeysWithValues: ordered.map { ($0.id, Self.values($0.settings)) })
        let fields = Set(values.values.flatMap(\.keys))
        self.fields = fields
        self.values = values
        let thresholdEdits = Self.orderedThresholdEdits(ordered, values: values)
        self.thresholdEdits = thresholdEdits
        firstRevision = ordered.first?.id
        var seen: Set<UUID> = []
        let planIDs = ordered.flatMap { $0.settings.plans.map(\.id) }.filter { seen.insert($0).inserted }
        self.planIDs = planIDs
        var graph = RevisionFieldProjection<Field, Value>(fields: Array(fields))
        for revision in ordered {
            let frontier = graph.frontier(for: revision.parents)
            let replacesDispute = revision.selection == nil && revision.parents.count > 1 &&
                Self.mergedValues(fields, values: values, graph: graph, frontier: frontier, thresholdEdits: thresholdEdits)
                    .flatMap { Self.pricing($0, planIDs: planIDs) } == nil
            var writes = revision.selection?.field.writtenFields(from: fields) ?? (replacesDispute ? fields : nil)
            if let selection = revision.selection,
               Self.removedDefaultPlan(values: values, graph: graph, frontier: frontier)?.field == selection.field {
                writes?.insert(.defaultPlan)
            }
            if let selection = revision.selection,
               let dimension = Self.removedRateDimensions(fields, values: values, graph: graph, frontier: frontier)
                   .first(where: { $0.field == selection.field }) {
                writes?.formUnion(dimension.related)
            }
            if revision.selection?.field == .currencyTerms,
               let currency = Self.currencyConflict(fields, values: values, graph: graph, frontier: frontier) {
                writes?.formUnion(currency.related)
                writes?.formUnion(currency.prices.compactMap(\.planEffect))
            }
            if let selection = revision.selection,
               let discount = Self.discountMoveConflict(values, graph: graph, frontier: frontier, edits: thresholdEdits),
               discount.field == selection.field {
                writes?.formUnion(discount.related)
            }
            if revision.selection?.field == .discountTerms,
               let crossing = Self.coupledDiscountFields(frontier, values: values, graph: graph, edits: thresholdEdits) {
                writes = crossing
            }
            if let selection = revision.selection,
               let range = Self.independentDiscountChoices(frontier, values: values, graph: graph, edits: thresholdEdits)?
                   .first(where: { $0.field == selection.field }) {
                writes = range.rates
            }
            graph.append(revision.id, parents: revision.parents, values: values[revision.id, default: [:]],
                         writing: writes)
        }
        self.graph = graph
    }

    package func settings(for heads: Set<UUID>) -> SessionPricing? {
        if heads.isEmpty { return SessionPricing() }
        let frontier = graph.frontier(for: heads)
        guard let merged = Self.mergedValues(fields, values: values, graph: graph, frontier: frontier, thresholdEdits: thresholdEdits)
        else { return nil }
        return Self.pricing(merged, planIDs: planIDs)
    }

    package func containsRevision(_ id: UUID) -> Bool { values[id] != nil }

    package static func restoring(_ desired: SessionPricing, expected: SessionPricing, current: SessionPricing,
                                  originalBefore: SessionPricing, originalAfter: SessionPricing,
                                  authoredBaseline: SessionPricing) -> SessionPricing? {
        let before = values(originalBefore)
        let after = values(originalAfter)
        let expectedFields = values(expected)
        let desiredFields = values(desired)
        let changed = Set(before.keys).union(after.keys).filter { reversible($0) && before[$0] != after[$0] }
        let undo = changed.allSatisfy { expectedFields[$0] == after[$0] && desiredFields[$0] == before[$0] }
        let redo = changed.allSatisfy { expectedFields[$0] == before[$0] && desiredFields[$0] == after[$0] }
        guard !changed.isEmpty, sameReversibleValues(before, values(authoredBaseline)), undo || redo else { return nil }

        var requested = expectedFields
        for field in changed { requested[field] = desiredFields[field] }
        let reversal: SessionPricing
        if sameReversibleValues(requested, desiredFields) {
            reversal = desired
        } else {
            var seen: Set<UUID> = []
            let orderedPlans = (expected.plans + desired.plans).map(\.id).filter { seen.insert($0).inserted }
            guard let settings = pricing(requested, planIDs: orderedPlans) else { return nil }
            reversal = settings
        }
        if current == expected { return reversal }
        // Treat the reversal and observed changes as edits of the same checked state.
        let base = UUID()
        let restoring = UUID()
        let observed = UUID()
        return Self([
            .init(id: base, parents: [], settings: expected),
            .init(id: restoring, parents: [base], settings: reversal),
            .init(id: observed, parents: [base], settings: current)
        ]).settings(for: [restoring, observed])
    }

    private static func reversible(_ field: Field) -> Bool {
        switch field {
        case .plan, .discountThresholds: false
        default: true
        }
    }

    private static func sameReversibleValues(_ lhs: [Field: Value], _ rhs: [Field: Value]) -> Bool {
        Set(lhs.keys).union(rhs.keys).allSatisfy { !reversible($0) || lhs[$0] == rhs[$0] }
    }

    /// An empty map is settled. A nil result requires review of the complete effect.
    package func fieldOptions(for heads: Set<UUID>) -> [SessionPricingField: [UUID]]? {
        let frontier = graph.frontier(for: heads)
        if settings(for: heads) != nil { return [:] }
        return fieldOptions(frontier, forceRateTerms: false) ?? fieldOptions(frontier, forceRateTerms: true)
    }

    package func includesDefaultPlan(in field: SessionPricingField, at heads: Set<UUID>) -> Bool {
        let frontier = graph.frontier(for: heads)
        if field == .currencyTerms {
            return Self.currencyConflict(fields, values: values, graph: graph, frontier: frontier)?.includesDefaultPlan == true
        }
        return Self.removedDefaultPlan(values: values, graph: graph, frontier: frontier)?.field == field
    }

    package func currencyPlanMemberships(at heads: Set<UUID>) -> [UUID] {
        let plans = Self.currencyConflict(fields, values: values, graph: graph, frontier: graph.frontier(for: heads))?.planMemberships ?? []
        return planIDs.filter { plans.contains($0) }
    }

    package func dependentRates(for field: SessionPricingField, at heads: Set<UUID>) -> [SessionPricingField] {
        let frontier = graph.frontier(for: heads)
        if field == .currencyTerms {
            let prices = Self.currencyConflict(fields, values: values, graph: graph, frontier: frontier)?.prices ?? []
            return prices.sorted { $0.sortKey < $1.sortKey }
        }
        guard let dimension = Self.removedRateDimensions(fields, values: values, graph: graph, frontier: frontier)
            .first(where: { $0.field == field }) else { return [] }
        return dimension.prices.sorted { $0.sortKey < $1.sortKey }
    }

    package func groupedRateDimensions(for field: SessionPricingField, at heads: Set<UUID>) -> [SessionPricingField] {
        let frontier = graph.frontier(for: heads)
        let dimensions: Set<Field>
        switch field {
        case .currencyTerms: dimensions = Self.currencyConflict(fields, values: values, graph: graph, frontier: frontier)?.dimensions ?? []
        case .rateDimensions:
            dimensions = Self.removedRateDimensions(fields, values: values, graph: graph, frontier: frontier)
                .first(where: { $0.field == field })?.dimensions ?? []
        default: return []
        }
        return dimensions.sorted { $0.sortKey < $1.sortKey }
    }

    package func replacementDiscountThreshold(for field: SessionPricingField, at heads: Set<UUID>) -> Int? {
        guard let discount = Self.discountMoveConflict(values, graph: graph, frontier: graph.frontier(for: heads), edits: thresholdEdits),
              discount.field == field else { return nil }
        return discount.replacement
    }

    package func affectedDiscountThresholds(for field: SessionPricingField, at heads: Set<UUID>) -> Set<Int?> {
        let frontier = graph.frontier(for: heads)
        let fields: Set<Field>
        if field == .discountTerms {
            fields = Self.coupledDiscountFields(frontier, values: values, graph: graph, edits: thresholdEdits) ?? []
        } else {
            fields = Self.independentDiscountChoices(frontier, values: values, graph: graph, edits: thresholdEdits)?
                .first(where: { $0.field == field })?.rates ?? []
        }
        var thresholds: Set<Int?> = []
        for case .discount(let threshold) in fields { thresholds.insert(threshold) }
        return thresholds
    }

    private func fieldOptions(_ frontier: RevisionFieldProjection<Field, Value>.Frontier,
                              forceRateTerms: Bool) -> [Field: [UUID]]? {
        var disputed: [Field: [UUID]] = [:]
        var effectGroups: Set<Field> = forceRateTerms ? [.rateTerms] : []
        let discount = Self.discountMoveConflict(values, graph: graph, frontier: frontier, edits: thresholdEdits)
        let crossing = Self.coupledDiscountFields(frontier, values: values, graph: graph, edits: thresholdEdits)
        let discountChoices = Self.independentDiscountChoices(frontier, values: values, graph: graph, edits: thresholdEdits)
        let scopedDiscountRates = Set(discountChoices?.flatMap(\.rates) ?? [])
        if Self.discountStructureDispute(frontier, values: values, graph: graph, edits: thresholdEdits) != nil {
            effectGroups.insert(.discountTerms)
        }
        let currency = Self.currencyConflict(fields, values: values, graph: graph, frontier: frontier)
        for field in fields {
            if scopedDiscountRates.contains(field) { continue }
            let options = graph.alternatives(for: field, in: frontier).compactMap(\.first)
            guard options.count > 1 else { continue }
            switch field {
            case .plan:
                if options.contains(where: { values[$0]?[field] == nil }) { disputed[field] = options }
            case .currency:
                if currency == nil { effectGroups.insert(.rateTerms) }
            case .discountThresholds:
                if discountChoices == nil &&
                    Self.pairedThresholdFields(frontier, values: values, graph: graph, edits: thresholdEdits)?.compatible != true {
                    effectGroups.insert(.discountTerms)
                }
            case .discount where options.contains(where: { values[$0]?[field] == nil }):
                if discount?.field != field { effectGroups.insert(.discountTerms) }
            default:
                disputed[field] = options
            }
        }
        if let linked = Self.removedDefaultPlan(values: values, graph: graph, frontier: frontier) {
            disputed[linked.field] = linked.options
        }
        let dimensions = Self.removedRateDimensions(fields, values: values, graph: graph, frontier: frontier)
        if let currency {
            for field in currency.related { disputed.removeValue(forKey: field) }
            disputed[.currencyTerms] = currency.authors
        } else {
            for dimension in dimensions {
                for field in dimension.related { disputed.removeValue(forKey: field) }
                disputed[dimension.field] = dimension.authors
            }
        }
        if let discount {
            for field in discount.related { disputed.removeValue(forKey: field) }
            disputed[discount.field] = discount.authors
        }
        for range in discountChoices ?? [] { disputed[range.field] = range.authors }
        if disputed.isEmpty && effectGroups.isEmpty { effectGroups.insert(.rateTerms) }
        for field in Array(disputed.keys) {
            if let plan = field.planEffect, plan != field, disputed[plan] != nil { disputed.removeValue(forKey: field) }
        }

        // A capacity choice can stay separate from a price that fits every option.
        let groupedDimensions = Set(dimensions.flatMap(\.dimensions))
        let unmatchedLengths = Set(disputed.keys.compactMap { field -> Int? in
            guard !groupedDimensions.contains(field), case .duration(let minutes) = field else { return nil }
            return minutes
        })
        let unmatchedCapacity: Int? = if disputed[.maximumPeople] != nil && !groupedDimensions.contains(.maximumPeople) {
            frontier[.maximumPeople].compactMap { id -> Int? in
                guard case .integer(let maximum) = values[id]?[.maximumPeople] else { return nil }
                return maximum
            }.min()
        } else { nil }
        if disputed.keys.contains(where: { field in
            guard case .price(_, let duration, let people) = field else { return false }
            return unmatchedLengths.contains(duration) || (unmatchedCapacity.map { people > $0 } ?? false)
        }) { effectGroups.insert(.rateTerms) }
        let names = disputed.keys.compactMap { field -> Set<String>? in
            guard case .planName = field else { return nil }
            return Set(disputed[field, default: []].compactMap { id in
                guard case .name(let name) = values[id]?[field] else { return nil }
                return name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            })
        }
        var observedNames: Set<String> = []
        for candidates in names {
            if !observedNames.isDisjoint(with: candidates) { effectGroups.insert(.rateTerms) }
            observedNames.formUnion(candidates)
        }
        for effect in effectGroups {
            let effectFields = fields.filter { $0.effect == effect }
            let related = effect == .discountTerms ? crossing ?? effectFields : effectFields
            let writers = Set(related.flatMap { frontier[$0] })
            let choices = graph.maximalWriters(writers).sorted { $0.uuidString < $1.uuidString }
            guard choices.count > 1 else { return nil }
            for field in related { disputed.removeValue(forKey: field) }
            if effect == .rateTerms {
                disputed.removeValue(forKey: .rateDimensions)
                disputed.removeValue(forKey: .currencyTerms)
            }
            disputed[effect] = choices
        }
        for (field, revisions) in disputed {
            for source in revisions {
                guard partialSettings(frontier: frontier, choosing: .init(field: field, source: source), options: disputed) != nil
                else { return nil }
            }
        }
        return disputed
    }

    package func settings(for heads: Set<UUID>, choosing selection: SessionPricingFieldSelection) -> SessionPricing? {
        guard let options = fieldOptions(for: heads), options[selection.field]?.contains(selection.source) == true else { return nil }
        return partialSettings(frontier: graph.frontier(for: heads), choosing: selection, options: options)
    }

    private func partialSettings(frontier: RevisionFieldProjection<Field, Value>.Frontier,
                                 choosing selection: SessionPricingFieldSelection, options: [Field: [UUID]]) -> SessionPricing? {
        guard let firstRevision else { return nil }
        let linkedDefault = Self.removedDefaultPlan(values: values, graph: graph, frontier: frontier)?.field
        let dimensions = Self.removedRateDimensions(fields, values: values, graph: graph, frontier: frontier)
        let discount = Self.discountMoveConflict(values, graph: graph, frontier: frontier, edits: thresholdEdits)
        let crossing = Self.coupledDiscountFields(frontier, values: values, graph: graph, edits: thresholdEdits)
        let discountChoices = Self.independentDiscountChoices(frontier, values: values, graph: graph, edits: thresholdEdits) ?? []
        let currencyFields = Self.currencyConflict(fields, values: values, graph: graph, frontier: frontier)?.related ?? []
        var merged: [Field: Value] = [:]
        for field in fields {
            let revision: UUID
            let plan = field == .defaultPlan ? linkedDefault : field.planEffect
            let linkedDimension = dimensions.first { $0.related.contains(field) }?.field
            let linkedDiscount = discount.flatMap { $0.related.contains(field) ? $0.field : nil }
            let linkedDiscountRange = discountChoices.first { $0.rates.contains(field) }?.field
            let effect = field.effect == .discountTerms && crossing?.contains(field) == false ? nil : field.effect
            let linkedCurrency: Field? = currencyFields.contains(field) ? .currencyTerms : nil
            if [field, effect, plan, linkedCurrency, linkedDimension, linkedDiscount, linkedDiscountRange].contains(selection.field) {
                revision = selection.source
            } else if let effect, let fallback = options[effect]?.first {
                revision = fallback
            } else if let plan, let fallback = options[plan]?.first {
                revision = fallback
            } else if let linkedCurrency, let fallback = options[linkedCurrency]?.first {
                revision = fallback
            } else if let linkedDimension, let fallback = options[linkedDimension]?.first {
                revision = fallback
            } else if let linkedDiscount, let fallback = options[linkedDiscount]?.first {
                revision = fallback
            } else if let linkedDiscountRange, let fallback = options[linkedDiscountRange]?.first {
                revision = fallback
            } else {
                revision = graph.source(for: field, in: frontier, root: firstRevision)
            }
            merged[field] = values[revision]?[field]
        }
        return Self.pricing(merged, planIDs: planIDs)
    }

    private static func currencyConflict(_ fields: Set<Field>, values: [UUID: [Field: Value]],
                                         graph: RevisionFieldProjection<Field, Value>, frontier: Frontier) -> CurrencyConflict? {
        let priceFields = fields.filter { if case .price = $0 { true } else { false } }
        let monetaryFields = priceFields.union([.currency])
        let currencies = monetaryFields.flatMap { field -> [BillingCurrency] in
            frontier[field].compactMap { id in
                switch values[id]?[field] {
                case .currency(let currency), .price(let currency, _): currency
                default: nil
                }
            }
        }
        guard Set(currencies).count > 1 else { return nil }
        let authors = graph.maximalWriters(Set(monetaryFields.flatMap { frontier[$0] })).sorted { $0.uuidString < $1.uuidString }
        guard authors.count == 2, let first = values[authors[0]], let second = values[authors[1]],
              first[.currency] != second[.currency] else { return nil }
        let prices = priceFields.filter { first[$0] != nil || second[$0] != nil }
        let memberships = Set(prices.compactMap(\.planEffect))
        let changedMemberships = memberships.filter { (first[$0] == nil) != (second[$0] == nil) }
        guard memberships.subtracting(changedMemberships).allSatisfy({ field in
            frontier[field].allSatisfy { (values[$0]?[field] != nil) == (first[field] != nil) }
        }) else { return nil }
        let planMemberships = Set(changedMemberships.compactMap { field -> UUID? in
            guard case .plan(let id) = field else { return nil }
            return id
        })
        let defaultSources = Set(authors).union(frontier[.defaultPlan])
        let includesDefaultPlan = defaultSources.contains { source in
            guard case .planID(let plan) = values[source]?[.defaultPlan] else { return false }
            return planMemberships.contains(plan)
        }
        let dimensions = fields.filter { field in
            guard first[field] != second[field] else { return false }
            switch field {
            case .duration(let minutes):
                return prices.contains { if case .price(_, let duration, _) = $0 { duration == minutes } else { false } }
            case .maximumPeople:
                guard case .integer(let left) = first[field], case .integer(let right) = second[field] else { return false }
                let sharedCapacity = min(left, right)
                return prices.contains { if case .price(_, _, let people) = $0 { people > sharedCapacity } else { false } }
            default: return false
            }
        }
        let conflict = CurrencyConflict(prices: prices, dimensions: dimensions, planMemberships: planMemberships,
                                        includesDefaultPlan: includesDefaultPlan, authors: authors)
        // The same two authors must cover membership, rates and dependent dimensions.
        // Keep unrelated plan names and defaults on their own revision histories.
        guard graph.maximalWriters(Set(authors).union(conflict.related.flatMap { frontier[$0] })) == Set(authors) else { return nil }
        return conflict
    }

    private static func removedRateDimensions(_ fields: Set<Field>, values: [UUID: [Field: Value]],
                                             graph: RevisionFieldProjection<Field, Value>, frontier: Frontier) -> [RateDimensionConflict] {
        let dimensions = fields.filter {
            switch $0 {
            case .duration, .maximumPeople: true
            default: false
            }
        }
        let conflicts = dimensions.compactMap { field -> RateDimensionConflict? in
            let dimensionWriters = frontier[field]
            let remover: UUID
            let dimensionPrices: Set<Field>
            switch field {
            case .duration(let removed):
                guard let source = dimensionWriters.filter({ values[$0]?[field] == nil })
                    .min(by: { $0.uuidString < $1.uuidString }) else { return nil }
                remover = source
                dimensionPrices = fields.filter { if case .price(_, let duration, _) = $0 { duration == removed } else { false } }
            case .maximumPeople:
                let limits = dimensionWriters.compactMap { id -> (id: UUID, people: Int)? in
                    guard case .integer(let limit) = values[id]?[field] else { return nil }
                    return (id, limit)
                }
                guard let narrowest = limits.min(by: { ($0.people, $0.id.uuidString) < ($1.people, $1.id.uuidString) }) else { return nil }
                remover = narrowest.id
                let maximum = narrowest.people
                dimensionPrices = fields.filter { if case .price(_, _, let people) = $0 { people > maximum } else { false } }
            default: return nil
            }
            // The other device can introduce a new rate for an unavailable size.
            // Its only writer can be the new positive price.
            guard dimensionPrices.contains(where: { price in
                frontier[price].contains { values[$0]?[price] != nil }
            }) else { return nil }
            // Both choices must account for every rate writer in this dimension.
            let affectedWriters = dimensionWriters.union(dimensionPrices.flatMap { frontier[$0] })
            let authors = graph.maximalWriters(affectedWriters).sorted { $0.uuidString < $1.uuidString }
            guard authors.count == 2, authors.contains(remover) else { return nil }
            // Keep every rate in the reviewed alternatives, including rates left
            // unchanged by one author. A later branch can add a new price key.
            let prices = dimensionPrices.filter { price in authors.contains { values[$0]?[price] != nil } }
            let plans = Set(prices.compactMap(\.planEffect))
            guard !plans.contains(where: { plan in
                let alternatives = graph.alternatives(for: plan, in: frontier)
                return alternatives.count > 1 && alternatives.contains { values[$0[0]]?[plan] == nil }
            }) else { return nil }
            return RateDimensionConflict(field: field, dimensions: [field], prices: prices,
                                         authors: authors, remover: remover)
        }
        // Duration scopes have disjoint rate keys. Only capacity can link them.
        guard let capacity = conflicts.first(where: { $0.field == .maximumPeople }) else { return conflicts }
        let linked = conflicts.filter { $0.field != .maximumPeople && !$0.prices.isDisjoint(with: capacity.prices) }
        guard !linked.isEmpty else { return conflicts }
        let separate = conflicts.filter { $0.field != .maximumPeople && $0.prices.isDisjoint(with: capacity.prices) }
        guard linked.allSatisfy({ $0.authors == capacity.authors && $0.remover == capacity.remover }) else { return [] }
        let grouped = RateDimensionConflict(field: .rateDimensions,
            dimensions: capacity.dimensions.union(linked.flatMap(\.dimensions)),
            prices: capacity.prices.union(linked.flatMap(\.prices)), authors: capacity.authors, remover: capacity.remover)
        return separate + [grouped]
    }

    private static func removedDefaultPlan(values: [UUID: [Field: Value]], graph: RevisionFieldProjection<Field, Value>,
                                           frontier: Frontier) -> (field: Field, options: [UUID])? {
        let defaults = graph.alternatives(for: .defaultPlan, in: frontier)
        guard defaults.count == 1, let source = defaults[0].first,
              case .planID(let id) = values[source]?[.defaultPlan] else { return nil }
        let field = Field.plan(id)
        let memberships = graph.alternatives(for: field, in: frontier)
        let authors = graph.maximalWriters(Set((defaults + memberships).flatMap { $0 })).sorted { $0.uuidString < $1.uuidString }
        guard authors.count == 2,
              authors.contains(where: { values[$0]?[field] == nil }),
              authors.contains(where: { values[$0]?[field] != nil && values[$0]?[.defaultPlan] == .planID(id) })
        else { return nil }
        return (field, authors)
    }

    private static func orderedThresholdEdits(_ revisions: [Revision], values: [UUID: [Field: Value]]) -> [UUID: ThresholdEdit] {
        var edits: [UUID: ThresholdEdit] = [:]
        for revision in revisions {
            guard revision.selection == nil, revision.parents.count == 1, let parent = revision.parents.first,
                  case .thresholds(let previous) = values[parent]?[.discountThresholds],
                  case .thresholds(let next) = values[revision.id]?[.discountThresholds] else { continue }
            let old = previous.compactMap { $0 }
            let new = next.compactMap { $0 }
            let removed = Set(old).subtracting(new)
            let added = Set(new).subtracting(old)
            guard !removed.isEmpty || !added.isEmpty else { continue }
            var ranges: [DiscountRange] = []
            for from in removed.sorted() {
                guard let index = old.firstIndex(of: from) else { continue }
                let rates: Set<Field> = [.discount(from), .discount(previous[index + 1])]
                recordDiscountRange(.init(originalRates: rates, choice: rates), in: &ranges)
            }
            for to in added.sorted() {
                let index = old.firstIndex(where: { to < $0 }) ?? old.endIndex
                let rate = Field.discount(previous[index])
                recordDiscountRange(.init(originalRates: [rate], choice: [rate, .discount(to)]), in: &ranges)
            }
            let move: DiscountMove?
            if removed.count == 1, added.count == 1, let from = removed.first, let to = added.first,
               let index = old.firstIndex(of: from), new.firstIndex(of: to) == index {
                move = .init(index: index, from: from, to: to)
            } else { move = nil }
            edits[revision.id] = ThresholdEdit(parent: parent, ranges: ranges, move: move)
        }
        return edits
    }

    private static func recordDiscountRange(_ range: DiscountRange, in ranges: inout [DiscountRange]) {
        let linked = ranges.filter { !$0.originalRates.isDisjoint(with: range.originalRates) }
        ranges.removeAll { !$0.originalRates.isDisjoint(with: range.originalRates) }
        ranges.append(.init(originalRates: range.originalRates.union(linked.flatMap(\.originalRates)),
                            choice: range.choice.union(linked.flatMap(\.choice))))
    }

    private static func pairedThresholdFields(_ frontier: Frontier, values: [UUID: [Field: Value]],
                                               graph: RevisionFieldProjection<Field, Value>,
                                               edits: [UUID: ThresholdEdit]) -> (fields: Set<Field>, compatible: Bool, ranges: [DiscountRange])? {
        let writers = Array(frontier[.discountThresholds])
        guard writers.count == 2, let left = edits[writers[0]], let right = edits[writers[1]],
              left.parent == right.parent,
              case .thresholds(let original) = values[left.parent]?[.discountThresholds] else { return nil }
        if let leftMove = left.move, let rightMove = right.move, leftMove.index != rightMove.index {
            var combined = original.compactMap { $0 }
            combined[leftMove.index] = leftMove.to
            combined[rightMove.index] = rightMove.to
            let fields: Set<Field> = [.discountThresholds, .discount(leftMove.from), .discount(leftMove.to),
                                      .discount(rightMove.from), .discount(rightMove.to)]
            // A shared destination or reversed order changes which visits receive each rate.
            return (fields, Set(combined).count == combined.count && combined.sorted() == combined, [])
        }

        let leftDisputes = disputedDiscountRanges(left, author: writers[0], competing: (writers[1], right.ranges),
                                                   frontier: frontier, values: values, graph: graph)
        let rightDisputes = disputedDiscountRanges(right, author: writers[1], competing: (writers[0], left.ranges),
                                                    frontier: frontier, values: values, graph: graph)
        var ranges: [DiscountRange] = []
        for range in leftDisputes + rightDisputes { recordDiscountRange(range, in: &ranges) }
        let overlapping = Set(ranges.flatMap(\.choice))
        return (overlapping.union([.discountThresholds]), overlapping.isEmpty, ranges)
    }

    private static func disputedDiscountRanges(_ edit: ThresholdEdit, author: UUID,
                                                competing: (author: UUID, ranges: [DiscountRange])?,
                                                frontier: Frontier, values: [UUID: [Field: Value]],
                                                graph: RevisionFieldProjection<Field, Value>) -> [DiscountRange] {
        edit.ranges.filter { range in
            var authors: Set<UUID> = [author]
            if let competing, let other = competing.ranges.first(where: { !$0.originalRates.isDisjoint(with: range.originalRates) }) {
                // Matching boundaries leave any conflicting rates separately editable.
                guard other == range, range.choice.allSatisfy({
                    (values[author]?[$0] == nil) == (values[competing.author]?[$0] == nil)
                }) else { return true }
                authors.insert(competing.author)
            }
            return hasUnobservedDiscountRate(range.originalRates, authors: authors, parent: edit.parent,
                                             frontier: frontier, values: values, graph: graph)
        }
    }

    private static func independentDiscountChoices(_ frontier: Frontier, values: [UUID: [Field: Value]],
                                                   graph: RevisionFieldProjection<Field, Value>,
                                                   edits: [UUID: ThresholdEdit]) -> [DiscountRangeChoice]? {
        guard let pair = pairedThresholdFields(frontier, values: values, graph: graph, edits: edits),
              pair.ranges.count > 1 else { return nil }
        let structure = frontier[.discountThresholds]
        func observedBoth(_ id: UUID) -> Bool {
            graph.maximalWriters(structure.union([id])) == [id]
        }
        var choices: [DiscountRangeChoice] = []
        for range in pair.ranges {
            // A range choice writes every rate in its scope. The original
            // threshold writers remain available for any other open ranges.
            let settled = range.choice.allSatisfy { field in
                graph.alternatives(for: field, in: frontier).count == 1 && frontier[field].contains(where: observedBoth)
            }
            if settled { continue }
            let writers = graph.maximalWriters(structure.union(range.choice.flatMap { frontier[$0] }))
            guard writers.count == 2, writers.allSatisfy({ source in
                structure.contains { graph.maximalWriters([$0, source]) == [source] }
            }) else { return nil }
            let anchor = range.originalRates.compactMap { field -> Int? in
                guard case .discount(let threshold) = field else { return nil }
                return threshold
            }.min()
            choices.append(.init(field: .discount(anchor), rates: range.choice, authors: writers.sorted { $0.uuidString < $1.uuidString }))
        }
        return choices
    }

    private static func hasUnobservedDiscountRate(_ fields: Set<Field>, authors: Set<UUID>, parent: UUID, frontier: Frontier,
                                                  values: [UUID: [Field: Value]], graph: RevisionFieldProjection<Field, Value>) -> Bool {
        // The old rate affects a different range unless its writer observed the change.
        fields.contains { field in
            frontier[field].contains { source in
                values[source]?[field] != values[parent]?[field] &&
                    !authors.contains { graph.maximalWriters([source, $0]) == [source] }
            }
        }
    }

    private static func discountStructureDispute(_ frontier: Frontier, values: [UUID: [Field: Value]],
                                                 graph: RevisionFieldProjection<Field, Value>, edits: [UUID: ThresholdEdit]) -> Set<Field>? {
        let structure = frontier[.discountThresholds]
        guard structure.count == 1, let author = structure.first, let edit = edits[author], edit.move == nil else { return nil }
        let ranges = disputedDiscountRanges(edit, author: author, competing: nil, frontier: frontier, values: values, graph: graph)
        let disputed = Set(ranges.flatMap(\.choice))
        return disputed.isEmpty ? nil : disputed.union([.discountThresholds])
    }

    private static func coupledDiscountFields(_ frontier: Frontier, values: [UUID: [Field: Value]],
                                                 graph: RevisionFieldProjection<Field, Value>, edits: [UUID: ThresholdEdit]) -> Set<Field>? {
        if let fields = discountStructureDispute(frontier, values: values, graph: graph, edits: edits),
           let remover = frontier[.discountThresholds].first, let parent = edits[remover]?.parent {
            let candidates = graph.maximalWriters(Set(fields.flatMap { frontier[$0] }))
            let unobserved = candidates.filter { graph.maximalWriters([$0, remover]) != [$0] }
            guard candidates.count == 2, unobserved.count == 1, let keeper = unobserved.first,
                  values[keeper]?[.discountThresholds] == values[parent]?[.discountThresholds] else { return nil }
            return fields
        }
        guard let pair = pairedThresholdFields(frontier, values: values, graph: graph, edits: edits), !pair.compatible else { return nil }
        let structure = frontier[.discountThresholds]
        let candidates = graph.maximalWriters(Set(pair.fields.flatMap { frontier[$0] }))
        guard candidates.count == 2, candidates.allSatisfy({ candidate in
            structure.filter { graph.maximalWriters([$0, candidate]) == [candidate] }.count == 1
        }) else { return nil }
        return pair.fields
    }

    private static func discountMoveConflict(_ values: [UUID: [Field: Value]], graph: RevisionFieldProjection<Field, Value>,
                                             frontier: Frontier, edits: [UUID: ThresholdEdit]) -> DiscountMoveConflict? {
        let thresholdWriters = frontier[.discountThresholds]
        guard thresholdWriters.count == 1, let mover = thresholdWriters.first,
              let move = edits[mover]?.move else { return nil }
        let old = Field.discount(move.from)
        let new = Field.discount(move.to)
        let competing = graph.alternatives(for: old, in: frontier)
        guard competing.count == 2, values[mover]?[old] == nil, values[mover]?[new] != nil else { return nil }
        let authors = graph.maximalWriters(thresholdWriters.union(frontier[old]).union(frontier[new]))
            .sorted { $0.uuidString < $1.uuidString }
        guard authors.count == 2, authors.contains(mover), let keeper = authors.first(where: { $0 != mover }),
              values[keeper]?[old] != nil, values[keeper]?[new] == nil else { return nil }
        return DiscountMoveConflict(original: move.from, replacement: move.to, authors: authors)
    }

    private static func mergedValues(_ fields: Set<Field>, values: [UUID: [Field: Value]],
                                     graph: RevisionFieldProjection<Field, Value>,
                                     frontier: Frontier, thresholdEdits: [UUID: ThresholdEdit]) -> [Field: Value]? {
        guard discountStructureDispute(frontier, values: values, graph: graph, edits: thresholdEdits) == nil else { return nil }
        var merged: [Field: Value] = [:]
        for field in fields {
            let options = graph.alternatives(for: field, in: frontier)
            if case .plan = field, options.count > 1 {
                // The whole plan only decides removal versus a concurrent edit.
                guard options.allSatisfy({ values[$0[0]]?[field] != nil }) else { return nil }
                continue
            }
            if field == .discountThresholds, options.count > 1 {
                if independentDiscountChoices(frontier, values: values, graph: graph, edits: thresholdEdits)?.isEmpty == true ||
                    pairedThresholdFields(frontier, values: values, graph: graph, edits: thresholdEdits)?.compatible == true { continue }
            }
            guard options.count <= 1 else { return nil }
            if let source = options.first?.first { merged[field] = values[source]?[field] }
        }
        return merged
    }

    private static func values(_ settings: SessionPricing) -> [Field: Value] {
        var values: [Field: Value] = [
            .maximumPeople: .integer(settings.maximumPeople), .currency: .currency(settings.currency),
            .taxBasisPoints: .integer(settings.taxBasisPoints), .taxIncluded: .flag(settings.taxIncludedInPrice),
            .discountThresholds: .thresholds(settings.discounts.map(\.maximumSessions))
        ]
        values[.defaultPlan] = settings.defaultPlanID.map(Value.planID)
        for duration in settings.durations { values[.duration(duration)] = .flag(true) }
        for band in settings.discounts { values[.discount(band.maximumSessions)] = .integer(band.basisPoints) }
        for plan in settings.plans {
            // A currency change edits a priced plan even when its numerals stay the same.
            values[.plan(plan.id)] = .plan(plan, plan.prices.isEmpty ? nil : settings.currency)
            values[.planName(plan.id)] = .name(plan.name)
            for price in plan.prices {
                values[.price(plan.id, duration: price.duration, people: price.people)] = .price(settings.currency, price.cents)
            }
        }
        return values
    }

    private static func pricing(_ values: [Field: Value], planIDs: [UUID]) -> SessionPricing? {
        guard case .integer(let maximumPeople) = values[.maximumPeople], case .currency(let currency) = values[.currency],
              case .integer(let taxRate) = values[.taxBasisPoints], case .flag(let taxIncluded) = values[.taxIncluded]
        else { return nil }
        let defaultPlan: UUID?
        if case .planID(let id) = values[.defaultPlan] { defaultPlan = id }
        else { defaultPlan = nil }

        var prices: [UUID: [SessionPricing.Price]] = [:]
        var durations: [Int] = []
        var discounts: [SessionPricing.DiscountBand] = []
        for (field, value) in values {
            switch (field, value) {
            case (.price(let plan, let duration, let people), .price(let priceCurrency, let cents)):
                guard priceCurrency == currency else { return nil }
                prices[plan, default: []].append(.init(duration: duration, people: people, cents: cents))
            case (.duration(let minutes), .flag(true)): durations.append(minutes)
            case (.discount(let maximum), .integer(let rate)):
                discounts.append(.init(maximumSessions: maximum, basisPoints: rate))
            default: break
            }
        }
        guard prices.keys.allSatisfy({ values[.planName($0)] != nil }) else { return nil }
        let plans: [SessionPricing.Plan] = planIDs.compactMap { id in
            guard case .name(let name) = values[.planName(id)] else { return nil }
            let rates = prices[id, default: []].sorted { ($0.duration, $0.people) < ($1.duration, $1.people) }
            return .init(id: id, name: name, prices: rates)
        }
        let settings = SessionPricing(durations: durations.sorted(), maximumPeople: maximumPeople, plans: plans,
            defaultPlanID: defaultPlan, discounts: discounts.sorted { ($0.maximumSessions ?? Int.max) < ($1.maximumSessions ?? Int.max) },
            taxBasisPoints: taxRate, taxIncludedInPrice: taxIncluded, currency: currency)
        return (try? settings.validate()) == nil ? nil : settings
    }
}
