import Foundation

public struct GroupPackage: Hashable, Codable, Sendable {
    public let duration: Int
    public let people: Int

    public init(duration: Int, people: Int) {
        self.duration = duration
        self.people = people
    }

    public static func preferredWeeklyDuration(defaultMinutes: Int, headcount: Int, balances: [Self: Int]) -> Int {
        balances.filter { $0.key.people >= headcount && $0.value > 0 }.keys.map(\.duration).min {
            (abs($0 - defaultMinutes), $0) < (abs($1 - defaultMinutes), $1)
        } ?? defaultMinutes
    }
}

public struct GroupPurchaseOffer: Equatable, Sendable {
    public let group: ClientGroup?
    public let soloClient: Client?
    public let pricing: SessionPricing
    public let defaultDuration: Int?
    public let plan: SessionPricing.Plan?

    public init(group: ClientGroup, pricing: SessionPricing) {
        self.group = group
        soloClient = nil
        self.pricing = pricing
        defaultDuration = group.defaults.duration
        plan = pricing.plans.first { $0.id == group.defaults.planID }
    }

    public init(soloClient: Client, pricing: SessionPricing, soloPricingPlanID: UUID? = nil, soloSessionLength: Int? = nil) {
        group = nil
        self.soloClient = soloClient
        self.pricing = pricing
        let planID = soloPricingPlanID ?? pricing.plans.first?.id
        plan = pricing.plans.first { $0.id == planID }
        let sessionLength = soloSessionLength ?? pricing.durations.first
        defaultDuration = pricing.durations.first { $0 == sessionLength }
    }

    public var name: String { group?.roster.name ?? soloClient?.name ?? "" }
    public var defaultPeople: Int { group?.members.count ?? 1 }

    public func quote(_ package: GroupPackage, sessions: Int, date: String, planID: UUID? = nil) -> GroupPackagePurchase? {
        let plan = planID.flatMap { id in pricing.plans.first { $0.id == id } } ?? (planID == nil ? self.plan : nil)
        guard let ownerID = group?.id ?? soloClient?.id,
              group == nil || plan?.id == group?.defaults.planID else { return nil }
        guard let plan, package.people > 0, package.people <= pricing.maximumPeople,
              pricing.durations.contains(package.duration),
              let price = plan.price(duration: package.duration, people: package.people),
              let discount = pricing.discountBasisPoints(for: sessions)
        else { return nil }
        return GroupPackagePurchase(groupID: ownerID, date: date, package: package, sessions: sessions,
                                    planID: plan.id, planName: plan.name, sessionPrice: price,
                                    discountBasisPoints: discount, taxBasisPoints: pricing.taxBasisPoints,
                                    taxIncludedInPrice: pricing.taxIncludedInPrice, currency: pricing.currency)
    }
}

public struct GroupPackagePurchase: Equatable, Codable, Sendable {
    public static let sessionCounts = 1...1_000_000

    public let groupID: UUID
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

    public var taxIncludedInPrice: Bool { addsTaxToPrice != true }
    public var currency: BillingCurrency { billingCurrency ?? .canadianDollar }

    fileprivate init?(groupID: UUID, date: String, package: GroupPackage, sessions: Int, planID: UUID,
                       planName: String, sessionPrice: Int, discountBasisPoints: Int, taxBasisPoints: Int,
                       taxIncludedInPrice: Bool, currency: BillingCurrency) {
        guard Self.sessionCounts.contains(sessions), (1...1440).contains(package.duration), package.people > 0,
              currency.isValid, currency.isValidPrice(sessionPrice), (0...10_000).contains(discountBasisPoints),
              (0...10_000).contains(taxBasisPoints), !planName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return nil }
        self.groupID = groupID
        self.date = date
        self.package = package
        self.sessions = sessions
        self.planID = planID
        self.planName = planName
        self.sessionPrice = sessionPrice
        self.discountBasisPoints = discountBasisPoints
        self.taxBasisPoints = taxBasisPoints
        billingCurrency = currency == .canadianDollar ? nil : currency
        subtotal = sessionPrice * sessions
        discount = Self.roundedShare(of: subtotal, numerator: discountBasisPoints, denominator: 10_000)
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
                                     taxIncludedInPrice: taxIncludedInPrice, currency: currency)
    }

    private static func roundedShare(of amount: Int, numerator: Int, denominator: Int) -> Int {
        // Divide before multiplying to keep the full range of quotes in integer minor units.
        let (whole, remainder) = amount.quotientAndRemainder(dividingBy: denominator)
        return whole * numerator + (remainder * numerator + denominator / 2) / denominator
    }
}

public struct GroupPurchaseRecord: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let purchase: GroupPackagePurchase
    public let recordedAt: Date

    public init(id: UUID, purchase: GroupPackagePurchase, recordedAt: Date = .distantPast) {
        self.id = id
        self.purchase = purchase
        self.recordedAt = recordedAt
    }

    public static func eligiblePurchase(in purchases: [Self], ownerID: UUID, duration: Int, headcount: Int,
                                        remaining: (Self) -> Int) -> Self? {
        availablePurchase(in: purchases, ownerID: ownerID, duration: duration, headcount: headcount,
                          smaller: false, remaining: remaining)
    }

    public static func smallerPurchase(in purchases: [Self], ownerID: UUID, duration: Int, headcount: Int,
                                       remaining: (Self) -> Int) -> Self? {
        availablePurchase(in: purchases, ownerID: ownerID, duration: duration, headcount: headcount,
                          smaller: true, remaining: remaining)
    }

    private static func availablePurchase(in purchases: [Self], ownerID: UUID, duration: Int, headcount: Int,
                                          smaller: Bool, remaining: (Self) -> Int) -> Self? {
        guard headcount > 0 else { return nil }
        return purchases.filter {
            let people = $0.purchase.package.people
            return $0.purchase.groupID == ownerID && $0.purchase.package.duration == duration &&
                (smaller ? people < headcount : people >= headcount) && remaining($0) > 0
        }.min {
            let firstSize = $0.purchase.package.people
            let secondSize = $1.purchase.package.people
            if firstSize != secondSize { return smaller ? firstSize > secondSize : firstSize < secondSize }
            return ($0.purchase.date, $0.recordedAt, $0.id.uuidString) < ($1.purchase.date, $1.recordedAt, $1.id.uuidString)
        }
    }
}
