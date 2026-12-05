import Foundation

public struct GroupPackage: Hashable, Codable, Sendable {
    public let duration: Int
    public let people: Int

    public init(duration: Int, people: Int) {
        self.duration = duration
        self.people = people
    }

    public static func remainingSessions(duration: Int, headcount: Int, balances: [Self: Int]) -> Int {
        balances.filter { $0.key.duration == duration && $0.key.people >= headcount }.values.reduce(0, +)
    }

    public static func preferredWeeklyDuration(defaultMinutes: Int, headcount: Int, balances: [Self: Int]) -> Int {
        balances.filter { $0.key.people >= headcount && $0.value > 0 }.keys.map(\.duration).min {
            (abs($0 - defaultMinutes), $0) < (abs($1 - defaultMinutes), $1)
        } ?? defaultMinutes
    }
}

public enum PackageDiscountOverride: Equatable, Codable, Sendable {
    case percentage(basisPoints: Int)
    case amount(minorUnits: Int)
}

public struct PackagePurchaseOverrides: Equatable, Codable, Sendable {
    public let sessionPrice: Int?
    public let discount: PackageDiscountOverride?

    public init(sessionPrice: Int? = nil, discount: PackageDiscountOverride? = nil) {
        self.sessionPrice = sessionPrice
        self.discount = discount
    }
}

public struct GroupPurchaseOffer: Equatable, Sendable {
    public let group: ClientGroup?
    public let buyer: Client?
    public var soloClient: Client? { group == nil ? buyer : nil }
    public var ownerID: UUID? { buyer?.id ?? group?.id }
    public let pricing: SessionPricing
    public let defaultDuration: Int?
    public let plan: SessionPricing.Plan?

    public init(group: ClientGroup, pricing: SessionPricing, pricingPlanID: UUID?, owner: Client? = nil) {
        self.group = group
        buyer = owner
        self.pricing = pricing
        defaultDuration = group.defaults.duration
        plan = pricing.plans.first { $0.id == pricingPlanID }
    }

    public init(soloClient: Client, pricing: SessionPricing, soloPricingPlanID: UUID?, soloSessionLength: Int? = nil) {
        group = nil
        buyer = soloClient
        self.pricing = pricing
        plan = pricing.plans.first { $0.id == soloPricingPlanID }
        let sessionLength = soloSessionLength ?? pricing.durations.first
        defaultDuration = pricing.durations.first { $0 == sessionLength }
    }

    public var name: String { group?.roster.name ?? buyer?.name ?? "" }
    public var defaultPeople: Int { group?.members.count ?? 1 }
    public var allowsPlanSelection: Bool { group == nil || buyer != nil }

    public func suggestedSessionPrice(for package: GroupPackage, planID: UUID? = nil) -> Int? {
        pricedPackage(package, planID: planID)?.price
    }

    public func quote(_ package: GroupPackage, sessions: Int, date: String, planID: UUID? = nil,
                      overrides: PackagePurchaseOverrides = .init()) -> GroupPackagePurchase? {
        guard let ownerID,
              let (plan, price) = pricedPackage(package, planID: planID),
              let discount = pricing.discountBasisPoints(for: sessions)
        else { return nil }
        return GroupPackagePurchase(groupID: ownerID, date: date, package: package, sessions: sessions,
                                    planID: plan.id, planName: plan.name, sessionPrice: price,
                                    discountBasisPoints: discount, taxBasisPoints: pricing.taxBasisPoints,
                                    taxIncludedInPrice: pricing.taxIncludedInPrice, currency: pricing.currency,
                                    overrides: overrides, sharedGroupID: buyer == nil ? nil : group?.id)
    }

    private func pricedPackage(_ package: GroupPackage, planID: UUID?) -> (plan: SessionPricing.Plan, price: Int)? {
        let plan = planID.flatMap { id in pricing.plans.first { $0.id == id } } ?? (planID == nil ? self.plan : nil)
        guard let plan, allowsPlanSelection || plan.id == self.plan?.id,
              package.people > 0, package.people <= pricing.maximumPeople,
              pricing.durations.contains(package.duration),
              let price = plan.price(duration: package.duration, people: package.people)
        else { return nil }
        return (plan, price)
    }
}

public struct GroupPackagePurchase: Equatable, Codable, Sendable {
    public static let sessionCounts = 1...1_000_000

    public let groupID: UUID
    public let sharedGroupID: UUID?
    public let date: String
    public let package: GroupPackage
    public let sessions: Int
    public let planID: UUID
    public let planName: String
    public let sessionPrice: Int
    public let discountBasisPoints: Int
    public let taxBasisPoints: Int
    public let subtotal: Int
    public let discount: Int
    public let charge: Int
    public let includedTax: Int
    public let beforeTax: Int
    private let addsTaxToPrice: Bool?
    private let billingCurrency: BillingCurrency?
    private let appliedOverrides: PackagePurchaseOverrides?

    public var taxIncludedInPrice: Bool { addsTaxToPrice != true }
    public var currency: BillingCurrency { billingCurrency ?? .canadianDollar }
    public var overrides: PackagePurchaseOverrides { appliedOverrides ?? .init() }

    fileprivate init?(groupID: UUID, date: String, package: GroupPackage, sessions: Int, planID: UUID,
                       planName: String, sessionPrice: Int, discountBasisPoints: Int, taxBasisPoints: Int,
                       taxIncludedInPrice: Bool, currency: BillingCurrency, overrides: PackagePurchaseOverrides, sharedGroupID: UUID? = nil) {
        let appliedPrice = overrides.sessionPrice ?? sessionPrice
        guard Self.sessionCounts.contains(sessions), (1...1440).contains(package.duration), package.people > 0,
              currency.isValid, currency.isValidPrice(appliedPrice),
              (0...10_000).contains(taxBasisPoints), !planName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return nil }
        let subtotal = appliedPrice * sessions
        let discount: Int
        let rate: Int
        switch overrides.discount ?? .percentage(basisPoints: discountBasisPoints) {
        case .percentage(let basisPoints):
            guard (0...10_000).contains(basisPoints) else { return nil }
            rate = basisPoints
            discount = Self.roundedShare(of: subtotal, numerator: basisPoints, denominator: 10_000)
        case .amount(let minorUnits):
            guard (0...subtotal).contains(minorUnits) else { return nil }
            discount = minorUnits
            if subtotal == 0 {
                rate = 0
            } else {
                var fraction = Decimal(minorUnits) * 10_000 / Decimal(subtotal)
                var rounded = Decimal.zero
                NSDecimalRound(&rounded, &fraction, 0, .plain)
                rate = NSDecimalNumber(decimal: rounded).intValue
            }
        }
        self.groupID = groupID
        self.sharedGroupID = sharedGroupID
        self.date = date
        self.package = package
        self.sessions = sessions
        self.planID = planID
        self.planName = planName
        self.sessionPrice = appliedPrice
        self.discountBasisPoints = rate
        self.taxBasisPoints = taxBasisPoints
        billingCurrency = currency == .canadianDollar ? nil : currency
        appliedOverrides = overrides == .init() ? nil : overrides
        self.subtotal = subtotal
        self.discount = discount
        addsTaxToPrice = taxIncludedInPrice ? nil : true
        let discounted = subtotal - discount
        if taxIncludedInPrice {
            charge = discounted
            beforeTax = Self.roundedShare(of: charge, numerator: 10_000, denominator: 10_000 + taxBasisPoints)
            includedTax = charge - beforeTax
        } else {
            beforeTax = discounted
            includedTax = Self.roundedShare(of: beforeTax, numerator: taxBasisPoints, denominator: 10_000)
            charge = beforeTax + includedTax
        }
    }

    public var hasValidTerms: Bool {
        self == GroupPackagePurchase(groupID: groupID, date: date, package: package, sessions: sessions,
                                     planID: planID, planName: planName, sessionPrice: sessionPrice,
                                     discountBasisPoints: discountBasisPoints, taxBasisPoints: taxBasisPoints,
                                     taxIncludedInPrice: taxIncludedInPrice, currency: currency, overrides: overrides, sharedGroupID: sharedGroupID)
    }

    public func corrected(date: String, package: GroupPackage, sessions: Int, planID: UUID, planName: String,
                          suggestedPrice: Int?, overrides: PackagePurchaseOverrides) -> Self? {
        let sameSelection = planID == self.planID && package == self.package
        guard let price = overrides.sessionPrice ?? (sameSelection ? sessionPrice : suggestedPrice) else { return nil }
        let correctedOverrides = PackagePurchaseOverrides(
            sessionPrice: overrides.sessionPrice ?? (sameSelection ? self.overrides.sessionPrice : nil),
            discount: overrides.discount ?? self.overrides.discount)
        return Self(groupID: groupID, date: date, package: package, sessions: sessions, planID: planID,
                    planName: planName, sessionPrice: price, discountBasisPoints: discountBasisPoints,
                    taxBasisPoints: taxBasisPoints, taxIncludedInPrice: taxIncludedInPrice, currency: currency,
                    overrides: correctedOverrides, sharedGroupID: sharedGroupID)
    }

    package func withReceiptDate(_ date: String) -> Self? {
        Self(groupID: groupID, date: date, package: package, sessions: sessions, planID: planID, planName: planName,
             sessionPrice: sessionPrice, discountBasisPoints: discountBasisPoints, taxBasisPoints: taxBasisPoints,
             taxIncludedInPrice: taxIncludedInPrice, currency: currency, overrides: overrides, sharedGroupID: sharedGroupID)
    }

    package enum CorrectionField: CaseIterable, Hashable {
        case date, price, discount, quantity
    }

    package enum CorrectionValue: Equatable {
        case date(String)
        case price(PriceTerms)
        case discount(DiscountTerms)
        case quantity(Int)
    }

    package struct PriceTerms: Equatable {
        let package: GroupPackage
        let planID: UUID
        let planName: String
        let unitPrice: Int
        let override: Int?

        init(_ purchase: GroupPackagePurchase) {
            package = purchase.package
            planID = purchase.planID
            planName = purchase.planName
            unitPrice = purchase.sessionPrice
            override = purchase.overrides.sessionPrice
        }
    }

    package enum DiscountTerms: Equatable {
        case plan(Int)
        case override(PackageDiscountOverride)

        init(_ purchase: GroupPackagePurchase) {
            self = purchase.overrides.discount.map(Self.override) ?? .plan(purchase.discountBasisPoints)
        }

        var override: PackageDiscountOverride? {
            if case .override(let value) = self { value } else { nil }
        }

        var basisPoints: Int {
            if case .plan(let rate) = self { rate } else { 0 }
        }
    }

    package var correctionValues: [CorrectionField: CorrectionValue] {
        [.date: .date(date), .price: .price(.init(self)), .discount: .discount(.init(self)), .quantity: .quantity(sessions)]
    }

    package func applyingCorrectionValues(_ values: [CorrectionField: CorrectionValue]) -> Self? {
        guard case .date(let date) = values[.date], case .price(let price) = values[.price],
              case .discount(let discount) = values[.discount], case .quantity(let quantity) = values[.quantity]
        else { return nil }
        return Self(groupID: groupID, date: date, package: price.package, sessions: quantity,
                    planID: price.planID, planName: price.planName, sessionPrice: price.unitPrice,
                    discountBasisPoints: discount.basisPoints, taxBasisPoints: taxBasisPoints,
                    taxIncludedInPrice: taxIncludedInPrice, currency: currency,
                    overrides: .init(sessionPrice: price.override, discount: discount.override), sharedGroupID: sharedGroupID)
    }

    package func resolvingFixedDiscount(in values: [CorrectionField: CorrectionValue], choosing selected: Self) -> Self? {
        guard case .discount(.override(.amount)) = values[.discount], case .price(let price) = values[.price],
              selected.sessionPrice != sessionPrice || selected.sessions != sessions ||
                DiscountTerms(selected) != DiscountTerms(self) else { return nil }
        // Keep the exact quote with its shape, plan and unit amount when
        // selecting a fixed discount requires a different subtotal.
        var corrected = values
        let authored = selected.correctionValues
        corrected[.discount] = authored[.discount]
        if price.unitPrice != selected.sessionPrice { corrected[.price] = authored[.price] }
        if let receipt = applyingCorrectionValues(corrected) { return receipt }
        corrected[.quantity] = authored[.quantity]
        return applyingCorrectionValues(corrected)
    }

    package func mergingCorrections(_ versions: [Self], selected: Self?, explicitChoices: [Self])
        -> (purchase: Self?, needsReview: Bool, selectedConflict: Bool) {
        var needsReview = false
        var selectedConflict = false
        func field<Value: Equatable>(_ value: (Self) -> Value) -> Value {
            let base = value(self)
            let deliberate = explicitChoices.map(value)
            let conflictingDecisions = deliberate.first.map { first in deliberate.contains { $0 != first } } ?? false
            let changed = versions.map(value).filter { $0 != base }
            let first = changed.first ?? base
            guard changed.allSatisfy({ $0 == first }), !conflictingDecisions else {
                needsReview = true
                if let selected {
                    let chosen = value(selected)
                    if chosen != base || conflictingDecisions { selectedConflict = true }
                    return chosen
                }
                return base
            }
            return first
        }

        // A package or plan change comes with its unit price. Merge that quoted unit as
        // a whole, but recompute the totals from separately edited quantity and discount.
        let price = field(PriceTerms.init)
        let discount = field(DiscountTerms.init)
        let date = field { $0.date }
        let sessions = field { $0.sessions }
        let values: [CorrectionField: CorrectionValue] = [.date: .date(date), .price: .price(price),
                                                           .discount: .discount(discount), .quantity: .quantity(sessions)]
        let merged = applyingCorrectionValues(values)
        if merged == nil, case .override(.amount) = discount {
            guard let selected else { return (withReceiptDate(date), true, false) }
            let compatible = resolvingFixedDiscount(in: values, choosing: selected)
            return (compatible, true, compatible != nil || selectedConflict)
        }
        return (merged, needsReview || merged == nil, selectedConflict)
    }

    package func hasSameAccountAndTax(as original: Self) -> Bool {
        groupID == original.groupID && sharedGroupID == original.sharedGroupID && currency == original.currency &&
            taxBasisPoints == original.taxBasisPoints && taxIncludedInPrice == original.taxIncludedInPrice
    }

    package static func movedCredit(_ move: PackageCreditMove) -> Self? {
        // A credit is projected from a movement, with no new receipt or cash.
        GroupPackagePurchase(groupID: move.recipientID, date: move.date, package: move.package, sessions: move.sessions,
                             planID: move.sourceID, planName: "Transferred sessions", sessionPrice: 0,
                             discountBasisPoints: 0, taxBasisPoints: 0, taxIncludedInPrice: true,
                             currency: .canadianDollar, overrides: .init(), sharedGroupID: move.sourceGroupID)
    }

    private static func roundedShare(of amount: Int, numerator: Int, denominator: Int) -> Int {
        // Divide before multiplying to keep the full range of quotes in integer minor units.
        let (whole, remainder) = amount.quotientAndRemainder(dividingBy: denominator)
        return whole * numerator + (remainder * numerator + denominator / 2) / denominator
    }
}

public struct GroupPurchaseRevision: Equatable, Codable, Sendable {
    public let purchaseID: UUID
    public let predecessors: Set<UUID>
    public let purchase: GroupPackagePurchase?
    public let keptRevisionID: UUID?
    public let keptScope: PackagePurchaseConflictReview.Scope?

    public init(purchaseID: UUID, predecessors: Set<UUID>, purchase: GroupPackagePurchase?, keptRevisionID: UUID? = nil,
                keptScope: PackagePurchaseConflictReview.Scope? = nil) {
        self.purchaseID = purchaseID
        self.predecessors = predecessors
        self.purchase = purchase
        self.keptRevisionID = keptRevisionID
        self.keptScope = keptScope
    }
}

public struct PackagePurchaseConflictReview: Equatable, Sendable {
    public enum Scope: String, CaseIterable, Codable, Hashable, Sendable {
        case receipt, date, terms
    }

    public struct Option: Equatable, Identifiable, Sendable {
        public let id: UUID
        public let purchase: GroupPackagePurchase?
        public let canKeep: Bool
        public let scope: Scope

        package init(id: UUID, purchase: GroupPackagePurchase?, canKeep: Bool, scope: Scope = .receipt) {
            self.id = id
            self.purchase = purchase
            self.canKeep = canKeep
            self.scope = scope
        }
    }

    public let purchaseID: UUID
    public let options: [Option]
    package let current: GroupPurchaseVersion

    package init(purchaseID: UUID, options: [Option], current: GroupPurchaseVersion) {
        self.purchaseID = purchaseID
        self.options = options
        self.current = current
    }
}

public struct GroupPurchaseVersion: Equatable, Sendable {
    public let purchase: GroupPackagePurchase?
    public let headIDs: Set<UUID>
    public let needsReview: Bool

    public init(purchase: GroupPackagePurchase?, headIDs: Set<UUID>, needsReview: Bool = false) {
        self.purchase = purchase
        self.headIDs = headIDs
        self.needsReview = needsReview
    }
}

public struct GroupPurchaseRecord: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let purchase: GroupPackagePurchase
    public let recordedAt: Date
    public let isMovedCredit: Bool
    public let needsReview: Bool

    public init(id: UUID, purchase: GroupPackagePurchase, recordedAt: Date = .distantPast, isMovedCredit: Bool = false,
                needsReview: Bool = false) {
        self.id = id
        self.purchase = purchase
        self.recordedAt = recordedAt
        self.isMovedCredit = isMovedCredit
        self.needsReview = needsReview
    }

    public static func eligiblePurchase(in purchases: [Self], ownerID: UUID?, duration: Int, headcount: Int,
                                        remaining: (Self) -> Int) -> Self? {
        availablePurchase(in: purchases, ownerID: ownerID, duration: duration, headcount: headcount,
                          smaller: false, remaining: remaining)
    }

    public static func smallerPurchase(in purchases: [Self], ownerID: UUID?, duration: Int, headcount: Int,
                                       remaining: (Self) -> Int) -> Self? {
        availablePurchase(in: purchases, ownerID: ownerID, duration: duration, headcount: headcount,
                          smaller: true, remaining: remaining)
    }

    private static func availablePurchase(in purchases: [Self], ownerID: UUID?, duration: Int, headcount: Int,
                                          smaller: Bool, remaining: (Self) -> Int) -> Self? {
        guard headcount > 0 else { return nil }
        return purchases.filter {
            let people = $0.purchase.package.people
            return (ownerID == nil || $0.purchase.groupID == ownerID) && $0.purchase.package.duration == duration &&
                (smaller ? people < headcount : people >= headcount) && remaining($0) > 0
        }.min {
            let firstSize = $0.purchase.package.people
            let secondSize = $1.purchase.package.people
            if firstSize != secondSize { return smaller ? firstSize > secondSize : firstSize < secondSize }
            return ($0.purchase.date, $0.recordedAt, $0.id.uuidString) < ($1.purchase.date, $1.recordedAt, $1.id.uuidString)
        }
    }
}
