import Foundation
import SlotItDomain

struct PhonePricingDraft: Equatable {
    struct Rate: Hashable, Comparable {
        let minutes: Int
        let people: Int

        static func < (lhs: Self, rhs: Self) -> Bool {
            (lhs.minutes, lhs.people) < (rhs.minutes, rhs.people)
        }
    }

    struct Plan: Equatable, Identifiable {
        let id: UUID
        var name: String
        var rates: [Rate: String]

        init(id: UUID = UUID(), name: String = "", rates: [Rate: String] = [:]) {
            self.id = id
            self.name = name
            self.rates = rates
        }

        var title: String {
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? "Unnamed plan" : trimmed
        }
    }

    struct Band: Equatable, Identifiable {
        let id = UUID()
        var maximum: String?
        var percentage: String
    }

    var durations: [Int] = []
    var capacityText = "1"
    var plans: [Plan] = []
    var defaultPlanID: UUID?
    var currency = BillingCurrency.canadianDollar
    var taxRate = "0"
    var taxIncluded = true
    var discounts = [Band(percentage: "0")]

    var capacity: Int? {
        guard let value = PhonePricingNumber.whole(capacityText), value > 0 else { return nil }
        return value
    }

    var ratesAboveCapacity: Bool {
        guard let capacity else { return false }
        return plans.contains { plan in
            plan.rates.contains { rate, text in
                rate.people > capacity && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
        }
    }

    init() {}

    init(_ settings: SessionPricing, locale: Locale) {
        durations = settings.durations
        capacityText = String(settings.maximumPeople)
        currency = settings.currency
        taxRate = Self.percentage(settings.taxBasisPoints, locale: locale)
        taxIncluded = settings.taxIncludedInPrice
        plans = settings.plans.map { plan in
            let rates = Dictionary(uniqueKeysWithValues: plan.prices.map { rate in
                let text = settings.currency.amount(rate.cents)
                    .formatted(.number.grouping(.never).precision(.fractionLength(settings.currency.fractionDigits)).locale(locale))
                return (Rate(minutes: rate.duration, people: rate.people), text)
            })
            return Plan(id: plan.id, name: plan.name, rates: rates)
        }
        defaultPlanID = settings.defaultPlanID
        discounts = settings.discounts.map {
            Band(maximum: $0.maximumSessions.map(String.init), percentage: Self.percentage($0.basisPoints, locale: locale))
        }
    }

    mutating func removeDuration(_ duration: Int) {
        durations.removeAll { $0 == duration }
        for index in plans.indices {
            plans[index].rates = plans[index].rates.filter { $0.key.minutes != duration }
        }
    }

    mutating func addPlan() -> UUID {
        let plan = Plan()
        plans.append(plan)
        if defaultPlanID == nil { defaultPlanID = plan.id }
        return plan.id
    }

    mutating func removePlan(_ id: UUID) {
        plans.removeAll { $0.id == id }
        if defaultPlanID == id { defaultPlanID = plans.first?.id }
    }

    mutating func addBand() {
        guard let last = discounts.indices.last else { return }
        discounts[last].maximum = ""
        discounts.append(Band(percentage: "0"))
    }

    mutating func removeBand(_ id: UUID) {
        guard discounts.count > 1 else { return }
        discounts.removeAll { $0.id == id }
        if let last = discounts.indices.last { discounts[last].maximum = nil }
    }

    func firstQuantity(in id: UUID) -> Int? {
        guard let index = discounts.firstIndex(where: { $0.id == id }) else { return nil }
        if index == 0 { return 0 }
        guard let previous = discounts[index - 1].maximum.flatMap(PhonePricingNumber.whole),
              previous < Int.max else { return nil }
        return previous + 1
    }

    func settings(locale: Locale) throws -> SessionPricing {
        guard let capacity else { throw SessionPricingError.invalidCapacity }
        guard let tax = PhonePricingNumber.decimal(taxRate, places: 2, locale: locale)
        else { throw SessionPricingError.invalidTaxRate }
        let plans = try plans.map { plan in
            let ordered = plan.rates.sorted { $0.key < $1.key }
            let rates = try ordered.compactMap { rate, text -> SessionPricing.Price? in
                guard rate.people <= capacity, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
                guard let amount = PhonePricingNumber.decimal(text, places: currency.fractionDigits,
                                                              locale: locale, allowsExtraZeros: true)
                else { throw SessionPricingError.invalidPrice }
                return SessionPricing.Price(duration: rate.minutes, people: rate.people, cents: amount)
            }
            return SessionPricing.Plan(id: plan.id, name: plan.name.trimmingCharacters(in: .whitespacesAndNewlines),
                                       prices: rates)
        }
        let discounts = try discounts.map { band in
            let maximum = band.maximum.flatMap(PhonePricingNumber.whole)
            guard band.maximum == nil || maximum != nil,
                  let discount = PhonePricingNumber.decimal(band.percentage, places: 2, locale: locale)
            else { throw SessionPricingError.invalidDiscountBands }
            return SessionPricing.DiscountBand(maximumSessions: maximum, basisPoints: discount)
        }
        let settings = SessionPricing(durations: durations, maximumPeople: capacity, plans: plans,
                                      defaultPlanID: defaultPlanID, discounts: discounts, taxBasisPoints: tax,
                                      taxIncludedInPrice: taxIncluded, currency: currency)
        try settings.validate()
        return settings
    }

    private static func percentage(_ basisPoints: Int, locale: Locale) -> String {
        (Decimal(basisPoints) / 100).formatted(.number.grouping(.never).precision(.fractionLength(0...2)).locale(locale))
    }
}

enum PhonePricingNumber {
    static func whole(_ text: String) -> Int? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return digits(trimmed).flatMap { Int($0) }
    }

    static func decimal(_ text: String, places: Int, locale: Locale, allowsExtraZeros: Bool = false) -> Int? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = trimmed.components(separatedBy: locale.decimalSeparator ?? ".")
        guard parts.count <= 2, parts.contains(where: { !$0.isEmpty }),
              let whole = digits(parts[0]) else { return nil }
        let rawFraction = parts.count == 2 ? parts[1] : ""
        guard let fraction = digits(rawFraction), fraction.count <= places ||
            (allowsExtraZeros && fraction.dropFirst(places).allSatisfy { $0 == "0" }) else { return nil }
        let suffix = String(fraction.prefix(places)).padding(toLength: places, withPad: "0", startingAt: 0)
        return Int((whole.isEmpty ? "0" : whole) + suffix)
    }

    private static func digits(_ text: String) -> String? {
        var result = ""
        for scalar in text.unicodeScalars {
            guard scalar.properties.numericType == .decimal, let value = Character(scalar).wholeNumberValue
            else { return nil }
            result.append(String(value))
        }
        return result
    }
}
