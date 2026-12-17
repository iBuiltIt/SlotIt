import Foundation
import SlotItDomain
@testable import SlotItPresentation
import Testing

struct PricingDraftTests {
    private let locale = Locale(identifier: "fr_CA")

    @Test func localizedNumbersRoundTripWithFreeAndUnavailableRates() throws {
        var draft = PricingDraft(locale: locale)
        draft.capacityText = " ١٠٠ "
        #expect(draft.capacity == 100)
        let added = draft.addDuration("６０")
        let duplicate = draft.addDuration("60")
        #expect(added && !duplicate)
        let id = draft.addPlan()
        draft.plans[0].name = " Example "
        draft.plans[0].rates = [
            .init(minutes: 60, people: 100): "٠",
            .init(minutes: 60, people: 2): " \n",
            .init(minutes: 60, people: 1): "٨٨,٢٥٠",
        ]
        draft.taxRate = "٥,٢٥"
        draft.taxIncluded = false
        draft.addBand()
        draft.discounts[0].maximum = "９"
        draft.discounts[1].percentage = "١٢,٥"
        let rows = draft.discounts.map(\.id)
        #expect(draft.firstQuantity(in: rows[1]) == 10)

        let saved = try draft.settings()
        #expect(saved.defaultPlanID == id)
        #expect(saved.plans[0].name == "Example")
        #expect(saved.plans[0].prices == [.init(duration: 60, people: 1, cents: 8825),
                                          .init(duration: 60, people: 100, cents: 0)])
        #expect(saved.taxBasisPoints == 525 && !saved.taxIncludedInPrice)
        #expect(saved.discountBasisPoints(for: 10) == 1250)
        draft.keepSavedValues(saved)
        #expect(draft.discounts.map(\.id) == rows)
        #expect(try draft.settings() == saved)
        #expect(try PricingDraft(saved, locale: Locale(identifier: "ar_EG")).settings() == saved)
    }

    @Test(arguments: ["", "0", "101", "١٠١", "500000", "-1", "2.5", String(repeating: "9", count: 500)])
    func invalidMaximumCannotBuildPriceFieldsOrSave(_ text: String) {
        var draft = PricingDraft(locale: locale)
        draft.capacityText = text
        #expect(draft.capacity == nil)
        #expect(draft.capacityNotice == "Enter a whole number from 1 to 100.")
        #expect(throws: SessionPricingError.invalidCapacity) { try draft.settings() }
    }

    @Test func largerHistoricalPricesStayInTheDraftUntilAnExplicitReductionIsSaved() throws {
        let plan = SessionPricing.Plan(name: "Example", prices: [.init(duration: 60, people: 101, cents: 0)])
        let old = SessionPricing(durations: [60], maximumPeople: 500000, plans: [plan])
        var draft = PricingDraft(old, locale: locale)
        #expect(draft.capacityText == "500000")
        #expect(draft.capacity == nil)
        #expect(throws: SessionPricingError.invalidCapacity) { try draft.settings() }
        draft.capacityText = "100"
        #expect(draft.capacityNotice == "Saving will remove prices for more than 100 people.")
        let reduced = try draft.settings()
        #expect(reduced.plans[0].prices.isEmpty)
        #expect(draft.plans[0].rates.count == 1)
        draft.keepSavedValues(reduced)
        #expect(draft.capacityNotice == nil)
        #expect(draft.plans[0].rates.isEmpty)
    }

    @Test func reducingAndRestoringCapacityKeepsUnsavedRatesAcrossPlans() throws {
        var draft = PricingDraft(locale: locale)
        draft.durations = [45]
        draft.plans = [.init(name: "Solo"), .init(name: "Group", rates: [.init(minutes: 45, people: 2): "90"])]
        #expect(draft.capacityNotice == "Saving will remove prices for more than 1 person.")
        draft.capacityText = "2"
        #expect(draft.capacityNotice == nil)
        #expect(try draft.settings().plans[1].price(duration: 45, people: 2) == 9000)
    }

    @Test func currencyPrecisionAndDomainValidation() throws {
        var draft = PricingDraft(locale: locale)
        draft.durations = [60]
        let rate = PricingDraft.Rate(minutes: 60, people: 1)
        draft.plans = [.init(name: "Example", rates: [rate: "1,001"])]
        #expect(throws: SessionPricingError.invalidPrice) { try draft.settings() }
        draft.currency = try #require(BillingCurrency(code: "KWD"))
        #expect(try draft.settings().plans[0].prices[0].cents == 1001)
        draft.currency = try #require(BillingCurrency(code: "JPY"))
        #expect(throws: SessionPricingError.invalidPrice) { try draft.settings() }
        draft.plans[0].rates[rate] = "10,00"
        #expect(try draft.settings().plans[0].prices[0].cents == 10)
        draft.taxRate = "100,01"
        #expect(throws: SessionPricingError.invalidTaxRate) { try draft.settings() }
    }
}
