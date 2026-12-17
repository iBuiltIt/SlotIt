import Foundation

public enum SessionPricingError: Error, Equatable {
    case invalidDuration, invalidCapacity, invalidPlan, invalidDefaultPlan, invalidPrice, invalidDiscountBands
    case invalidTaxRate, invalidCurrency, settingsChanged
}

public struct BillingCurrency: Hashable, Codable, Sendable {
    public static let availableCodes = Set(NSLocale.commonISOCurrencyCodes)
    public static let canadianDollar = BillingCurrency(code: PracticeBilling.currency, fractionDigits: 2)

    public let code: String
    public let fractionDigits: Int

    public init?(code: String) {
        guard Self.availableCodes.contains(code) else { return nil }
        let formatter = NumberFormatter()
        formatter.locale = Locale(identifier: "en_US")
        formatter.numberStyle = .currency
        formatter.currencyCode = code
        self.init(code: code, fractionDigits: formatter.maximumFractionDigits)
        guard isValid else { return nil }
    }

    private init(code: String, fractionDigits: Int) {
        self.code = code
        self.fractionDigits = fractionDigits
    }

    var isValid: Bool {
        // Validate recorded terms even if the OS no longer offers a historical currency.
        code.utf8.count == 3 && code.utf8.allSatisfy { (65...90).contains($0) } && (0...4).contains(fractionDigits)
    }

    public var unitsPerWhole: Int {
        (0..<fractionDigits).reduce(1) { units, _ in units * 10 }
    }

    func isValidPrice(_ amount: Int) -> Bool {
        (0...(10_000_000 * unitsPerWhole)).contains(amount)
    }

    public func amount(_ minorUnits: Int) -> Decimal {
        Decimal(minorUnits) / Decimal(unitsPerWhole)
    }
}

public struct SessionPricing: Equatable, Codable, Sendable {
    // Apply only to new edits. Historical revisions can have larger groups.
    public static let editableCapacity = 1...100

    public struct Plan: Identifiable, Equatable, Codable, Sendable {
        public let id: UUID
        public let name: String
        public let prices: [Price]

        public init(id: UUID = UUID(), name: String, prices: [Price] = []) {
            self.id = id
            self.name = name
            self.prices = prices
        }

        public func price(duration: Int, people: Int) -> Int? {
            prices.first { $0.duration == duration && $0.people == people }?.cents
        }
    }

    public struct Price: Equatable, Codable, Sendable {
        public let duration: Int
        public let people: Int
        public let cents: Int // Minor units in the pricing revision's currency.

        public init(duration: Int, people: Int, cents: Int) {
            self.duration = duration
            self.people = people
            self.cents = cents
        }
    }

    public struct DiscountBand: Equatable, Codable, Sendable {
        public let maximumSessions: Int?
        public let basisPoints: Int

        public init(maximumSessions: Int?, basisPoints: Int) {
            self.maximumSessions = maximumSessions
            self.basisPoints = basisPoints
        }
    }

    public let durations: [Int]
    public let maximumPeople: Int
    public let plans: [Plan]
    public let discounts: [DiscountBand]
    private let selectedDefaultPlanID: UUID?
    // Keep the stored rate key for older pricing revisions.
    private let includedTaxBasisPoints: Int?

    private let addsTaxToPrice: Bool?
    private let billingCurrency: BillingCurrency?

    public var currency: BillingCurrency { billingCurrency ?? .canadianDollar }
    public var defaultPlanID: UUID? { selectedDefaultPlanID ?? plans.first?.id }
    public var taxIncludedInPrice: Bool { addsTaxToPrice != true }
    public var taxBasisPoints: Int { includedTaxBasisPoints ?? 0 }

    public init(durations: [Int] = [], maximumPeople: Int = 1, plans: [Plan] = [], defaultPlanID: UUID? = nil,
                discounts: [DiscountBand] = [DiscountBand(maximumSessions: nil, basisPoints: 0)],
                taxBasisPoints: Int = 0, taxIncludedInPrice: Bool = true,
                currency: BillingCurrency = .canadianDollar) {
        self.durations = durations
        self.maximumPeople = maximumPeople
        self.plans = plans
        selectedDefaultPlanID = defaultPlanID
        self.discounts = discounts
        includedTaxBasisPoints = taxBasisPoints == 0 ? nil : taxBasisPoints
        addsTaxToPrice = taxIncludedInPrice ? nil : true
        billingCurrency = currency == .canadianDollar ? nil : currency
    }

    public func discountBasisPoints(for sessions: Int) -> Int? {
        guard sessions >= 0 else { return nil }
        return discounts.first { band in band.maximumSessions.map { sessions <= $0 } ?? true }?.basisPoints
    }

    public func validate() throws {
        guard currency.isValid else { throw SessionPricingError.invalidCurrency }
        guard (0...10_000).contains(taxBasisPoints) else { throw SessionPricingError.invalidTaxRate }
        let offeredDurations = Set(durations)
        guard offeredDurations.count == durations.count,
              durations.allSatisfy({ (1...1440).contains($0) }) else { throw SessionPricingError.invalidDuration }
        guard maximumPeople > 0 else { throw SessionPricingError.invalidCapacity }
        let names = plans.map { $0.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        guard !names.contains(""), Set(names).count == plans.count, Set(plans.map(\.id)).count == plans.count
        else { throw SessionPricingError.invalidPlan }
        if let selectedDefaultPlanID, !plans.contains(where: { $0.id == selectedDefaultPlanID }) {
            throw SessionPricingError.invalidDefaultPlan
        }
        for plan in plans {
            var headcountsByDuration: [Int: Set<Int>] = [:]
            for price in plan.prices {
                guard offeredDurations.contains(price.duration), (1...maximumPeople).contains(price.people),
                      currency.isValidPrice(price.cents),
                      headcountsByDuration[price.duration, default: []].insert(price.people).inserted
                else { throw SessionPricingError.invalidPrice }
            }
        }
        guard let last = discounts.last, last.maximumSessions == nil,
              discounts.allSatisfy({ (0...10_000).contains($0.basisPoints) })
        else { throw SessionPricingError.invalidDiscountBands }
        var previousMaximum = -1
        for band in discounts.dropLast() {
            guard let maximum = band.maximumSessions, maximum > previousMaximum, maximum < Int.max
            else { throw SessionPricingError.invalidDiscountBands }
            previousMaximum = maximum
        }
    }
}
