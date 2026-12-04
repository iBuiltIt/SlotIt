import SlotItDomain
import SlotItStore
import SwiftUI

enum PhonePaymentPurchaseSource {
    case record(VisitPaymentLine, GroupPurchaseOffer)
    case apply(VisitDropInPayment)

    var offer: GroupPurchaseOffer {
        switch self {
        case .record(_, let offer): offer
        case .apply(let payment): payment.offer
        }
    }

    var required: GroupPackage {
        switch self {
        case .record(let line, _): line.required
        case .apply(let payment): payment.required
        }
    }

    var pricingPlanID: UUID? {
        switch self {
        case .record(let line, _): line.pricingPlanID
        case .apply(let payment): payment.pricingPlanID
        }
    }

    var applying: Bool {
        if case .apply = self { return true }
        return false
    }
}

struct PhonePaymentPurchaseEditor: View {
    let practice: PhonePractice
    let appointment: Appointment
    let source: PhonePaymentPurchaseSource
    let onPurchaseEdit: (PhonePurchaseEditReceipt) -> Void
    let didSave: (String) -> Void
    let reviewChanged: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var textSize
    @Environment(\.locale) private var locale
    @State private var offer: GroupPurchaseOffer
    @State private var date: Date
    @State private var duration: Int
    @State private var people: Int
    @State private var planID: UUID?
    @State private var buyerID: UUID?
    @State private var sessions = "1"
    @State private var priceOverride = ""
    @State private var discountMode = DiscountMode.practice
    @State private var discountInput = ""
    @State private var operationID = UUID()
    @State private var saving = false
    @State private var stale = false
    @State private var updatedQuote = false
    @State private var error: String?

    private enum DiscountMode: String, CaseIterable {
        case practice = "Practice discount"
        case percentage = "Percentage"
        case amount = "Amount"
    }

    init(practice: PhonePractice, appointment: Appointment, source: PhonePaymentPurchaseSource,
         onPurchaseEdit: @escaping (PhonePurchaseEditReceipt) -> Void, didSave: @escaping (String) -> Void,
         reviewChanged: @escaping (String) -> Void) {
        self.practice = practice
        self.appointment = appointment
        self.source = source
        self.onPurchaseEdit = onPurchaseEdit
        self.didSave = didSave
        self.reviewChanged = reviewChanged
        let offer = source.offer
        _offer = State(initialValue: offer)
        _date = State(initialValue: practice.now)
        _duration = State(initialValue: source.required.duration)
        _people = State(initialValue: source.required.people)
        _planID = State(initialValue: source.pricingPlanID ?? offer.plan?.id)
        let today = AppointmentTime.dayKey(practice.now, in: practice.calendar)
        let first = offer.group?.members.first { $0.isActive(on: today) }
        _buyerID = State(initialValue: offer.buyer?.id ?? first?.id)
    }

    private var currency: BillingCurrency { offer.pricing.currency }
    private var package: GroupPackage { source.applying ? source.required : GroupPackage(duration: duration, people: people) }
    private var mayChoosePlan: Bool { offer.allowsPlanSelection && !source.applying }
    private var plan: SessionPricing.Plan? {
        if !mayChoosePlan {
            return planID.flatMap { id in offer.pricing.plans.first { $0.id == id } } ?? offer.plan
        }
        return offer.pricing.plans.first { $0.id == planID }
    }

    private var canChooseBuyer: Bool {
        if case .record(let line, _) = source, case .group = line.account { return true }
        return false
    }

    private var activeBuyers: [Client] {
        let today = AppointmentTime.dayKey(practice.now, in: practice.calendar)
        return offer.group?.members.filter { $0.isActive(on: today) } ?? []
    }

    private var billingOffer: GroupPurchaseOffer? {
        guard canChooseBuyer else { return offer }
        guard let group = offer.group, let buyer = activeBuyers.first(where: { $0.id == buyerID }) else { return nil }
        return GroupPurchaseOffer(group: group, pricing: offer.pricing, pricingPlanID: offer.plan?.id, owner: buyer)
    }

    private var suggestedPrice: Int? {
        billingOffer?.suggestedSessionPrice(for: package, planID: plan?.id)
    }

    private var quote: GroupPackagePurchase? {
        guard let billingOffer, let plan, let overrides, let quantity = PhonePricingNumber.whole(sessions),
              GroupPackagePurchase.sessionCounts.contains(quantity) else { return nil }
        let day = AppointmentTime.dayKey(date, in: practice.calendar)
        return billingOffer.quote(package, sessions: quantity, date: day, planID: plan.id, overrides: overrides)
    }

    private var overrides: PackagePurchaseOverrides? {
        let enteredPrice = priceOverride.trimmingCharacters(in: .whitespacesAndNewlines)
        let unit = enteredPrice.isEmpty ? nil : moneyUnits(enteredPrice)
        guard unit != nil || enteredPrice.isEmpty else { return nil }
        let discount: PackageDiscountOverride?
        switch discountMode {
        case .practice:
            discount = nil
        case .percentage:
            guard let amount = PhonePricingNumber.decimal(discountInput, places: 2, locale: locale) else { return nil }
            discount = .percentage(basisPoints: amount)
        case .amount:
            guard let amount = moneyUnits(discountInput) else { return nil }
            discount = .amount(minorUnits: amount)
        }
        return PackagePurchaseOverrides(sessionPrice: unit, discount: discount)
    }

    private var title: String { source.applying ? "Buy & Apply Sessions" : "Record Purchase" }
    private var showsTitleInForm: Bool { textSize.isAccessibilitySize }

    var body: some View {
        NavigationStack {
            Form {
                if showsTitleInForm {
                    Text(title)
                        .font(.title2.bold())
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityAddTraits(.isHeader)
                        .accessibilityIdentifier(source.applying ? "buy-apply-payment-title" : "record-payment-purchase-title")
                        .listRowBackground(Color.clear)
                }
                if let error { Text(error).foregroundStyle(.secondary) }
                if updatedQuote {
                    Text("Pricing changed. Review the updated quote before recording.").foregroundStyle(.secondary)
                }
                purchaseTerms
                if source.applying, case .apply(let payment) = source {
                    if let used = payment.used {
                        Text("Return the \(used.people)-person session and apply one of the new sessions to this visit.")
                    } else {
                        Text("Apply one of the purchased sessions to this visit.")
                    }
                }
                if suggestedPrice != nil {
                    priceTerms
                    PhonePurchaseTotals(quote: quote, currency: currency, taxRate: offer.pricing.taxBasisPoints,
                                        taxIncluded: offer.pricing.taxIncludedInPrice)
                }
                if let guidance { Text(guidance).foregroundStyle(.secondary) }
            }
            .navigationTitle(showsTitleInForm ? "" : title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(stale ? "Close" : "Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                        .disabled(saving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(source.applying ? "Buy & Apply" : "Record", action: save)
                        .keyboardShortcut("s", modifiers: .command)
                        .disabled(quote == nil || saving || stale)
                        .accessibilityIdentifier("save-payment-purchase")
                }
            }
        }
        .interactiveDismissDisabled(saving)
    }

    private var purchaseTerms: some View {
        Section {
            DatePicker("Purchase date", selection: $date, displayedComponents: .date)
                .environment(\.calendar, practice.calendar)
                .environment(\.timeZone, practice.calendar.timeZone)
            if canChooseBuyer {
                Picker("Purchased by", selection: $buyerID) {
                    Text("Choose a buyer").tag(nil as UUID?)
                    ForEach(activeBuyers) { buyer in Text(buyer.name).tag(Optional(buyer.id)) }
                }
            } else if let buyer = offer.buyer {
                LabeledContent("Purchased by", value: buyer.name)
            }
            if mayChoosePlan {
                PhonePurchasePlanPicker(plans: offer.pricing.plans, selection: $planID, selectedPlanName: plan?.name)
            } else {
                LabeledContent("Pricing plan", value: plan?.name ?? "Unavailable")
            }
            if source.applying {
                LabeledContent("Session", value: phonePurchasePackageLabel(package))
            } else {
                Picker("Duration", selection: $duration) {
                    ForEach(Set(offer.pricing.durations + [duration]).sorted(), id: \.self) { duration in
                        Text("\(duration) minutes").tag(duration)
                    }
                }
                let priced = plan?.prices.filter { $0.duration == duration }.map(\.people) ?? []
                Picker("People per session", selection: $people) {
                    ForEach(Set(priced + [people, source.required.people]).sorted(), id: \.self) { count in
                        Text(count == 1 ? "1 person" : "\(count) people").tag(count)
                    }
                }
            }
            PhonePurchaseNumberField("Sessions", text: $sessions, keyboard: .numberPad,
                                     identifier: "payment-purchase-sessions")
        }
        .disabled(stale)
    }

    private var priceTerms: some View {
        Section("Price and Discount") {
            if let price = suggestedPrice {
                LabeledContent("Plan price per session", value: money(price))
            }
            PhonePurchaseNumberField("Override session price (\(currency.code))", text: $priceOverride,
                                     identifier: "payment-purchase-price")
            Picker("Discount", selection: $discountMode) {
                ForEach(DiscountMode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            if discountMode != .practice {
                PhonePurchaseNumberField(discountMode == .percentage ? "Discount (%)" : "Discount amount (\(currency.code))",
                                         text: $discountInput, identifier: "payment-purchase-discount")
            }
            if let quote {
                LabeledContent("Subtotal", value: money(quote.subtotal))
                LabeledContent("Discount", value: money(quote.discount))
            }
        }
        .disabled(stale)
    }

    private var guidance: String? {
        if stale { return nil }
        if canChooseBuyer && billingOffer == nil { return "Choose an active member to buy the sessions." }
        if plan == nil { return "Choose an available pricing plan or review Pricing Settings." }
        if suggestedPrice == nil { return "Set a price for this type of session in Pricing Settings." }
        if quote == nil { return "Check the number of sessions, price and discount." }
        return nil
    }

    private func moneyUnits(_ text: String) -> Int? {
        PhonePricingNumber.decimal(text, places: currency.fractionDigits, locale: locale, allowsExtraZeros: true)
    }

    private func money(_ amount: Int) -> String {
        phonePurchaseMoney(amount, currency: currency, locale: locale)
    }

    private func save() {
        guard let quote, !stale, !saving else { return }
        saving = true
        do {
            switch source {
            case .apply(let payment):
                try practice.store.saveDropInPayment(.purchase(quote), from: payment, id: operationID)
                didSave("Purchase recorded and 1 session applied to this visit.")
            case .record(let line, _):
                let lines = try practice.store.reviewVisitPayment(for: appointment)
                guard let current = lines.first(where: { $0.id == line.id }), current.status == line.status,
                      current.required == line.required, !current.requiresPayer else {
                    throw VisitDropInPaymentError.reviewChanged
                }
                let account: PackagePurchaseAccount
                if canChooseBuyer, let buyerID, let group = offer.group {
                    account = .groupBuyer(groupID: group.id, clientID: buyerID)
                } else {
                    account = line.account
                }
                let result = try practice.store.recordPackagePurchase(quote, for: account, id: operationID)
                if case .review(let latest) = result {
                    reprice(latest)
                    return
                }
                onPurchaseEdit(PhonePurchaseEditReceipt(title: "Purchase", purchaseID: operationID,
                    before: GroupPurchaseVersion(purchase: nil, headIDs: []),
                    after: GroupPurchaseVersion(purchase: quote, headIDs: [operationID])))
                didSave("Purchase recorded. Review the available credit for this visit.")
            }
            dismiss()
        } catch {
            saving = false
            let message = phonePaymentError(error)
            self.error = message
            if phonePaymentNeedsFreshReview(error) {
                stale = true
                reviewChanged(message)
            }
        }
    }

    private func reprice(_ latest: GroupPurchaseOffer) {
        if latest.pricing.currency != currency {
            priceOverride = ""
            if discountMode == .amount {
                discountMode = .practice
                discountInput = ""
            }
        }
        offer = latest
        if plan == nil { planID = nil }
        updatedQuote = true
        saving = false
    }
}
