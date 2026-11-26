import Foundation

public enum SessionPricingError: Error, Equatable {
    case invalidDuration, invalidCapacity, invalidPlan, invalidPrice, invalidDiscountBands
    case invalidTaxRate, settingsChanged
}

public struct SessionPricing: Equatable, Codable, Sendable {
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
        public let cents: Int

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
    // Keep the stored rate key for older pricing revisions.
    private let includedTaxBasisPoints: Int?

    private let addsTaxToPrice: Bool?

    public var taxIncludedInPrice: Bool { addsTaxToPrice != true }
    public var taxBasisPoints: Int { includedTaxBasisPoints ?? 0 }

    public init(durations: [Int] = [], maximumPeople: Int = 1, plans: [Plan] = [],
                discounts: [DiscountBand] = [DiscountBand(maximumSessions: nil, basisPoints: 0)],
                taxBasisPoints: Int = 0, taxIncludedInPrice: Bool = true) {
        self.durations = durations
        self.maximumPeople = maximumPeople
        self.plans = plans
        self.discounts = discounts
        includedTaxBasisPoints = taxBasisPoints == 0 ? nil : taxBasisPoints
        addsTaxToPrice = taxIncludedInPrice ? nil : true
    }

    public func discountBasisPoints(for sessions: Int) -> Int? {
        guard sessions >= 0 else { return nil }
        return discounts.first { band in band.maximumSessions.map { sessions <= $0 } ?? true }?.basisPoints
    }

    public func validate() throws {
        guard (0...10_000).contains(taxBasisPoints) else { throw SessionPricingError.invalidTaxRate }
        let offeredDurations = Set(durations)
        guard offeredDurations.count == durations.count,
              durations.allSatisfy({ (1...1440).contains($0) }) else { throw SessionPricingError.invalidDuration }
        guard maximumPeople > 0 else { throw SessionPricingError.invalidCapacity }
        let names = plans.map { $0.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        guard !names.contains(""), Set(names).count == plans.count, Set(plans.map(\.id)).count == plans.count
        else { throw SessionPricingError.invalidPlan }
        for plan in plans {
            var headcountsByDuration: [Int: Set<Int>] = [:]
            for price in plan.prices {
                guard offeredDurations.contains(price.duration), (1...maximumPeople).contains(price.people),
                      (0...1_000_000_000).contains(price.cents),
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
