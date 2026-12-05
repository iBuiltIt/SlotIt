import SlotItDomain
import SlotItStore
import SwiftUI

struct SessionPricingConflictComparison: View {
    let store: PracticeStore
    let binding: PracticeSyncBinding
    let isAvailable: () -> Bool
    let didSave: () -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var textSize
    @State private var review: SessionPricingConflictReview
    @State private var selected: UUID?
    @State private var resolutionID = UUID()
    @State private var error: String?

    init(review: SessionPricingConflictReview, store: PracticeStore, binding: PracticeSyncBinding,
         isAvailable: @escaping () -> Bool, didSave: @escaping () -> Void) {
        self.store = store
        self.binding = binding
        self.isAvailable = isAvailable
        self.didSave = didSave
        _review = State(initialValue: review)
    }

    private let title = "Review Pricing Conflict"
    private var navigationTitle: String {
        #if os(iOS)
        textSize.isAccessibilitySize ? "" : "Pricing Conflict"
        #else
        title
        #endif
    }

    var body: some View {
        let field = review.fields.first
        let eligible = isAvailable() && (try? store.canResolveSessionPricingConflict(expectedHeads: review.observedHeads,
                                                                                    for: binding, field: field?.field)) == true
        NavigationStack {
            Form {
                if textSize.isAccessibilitySize {
                    Text(title)
                        .font(.title2.bold())
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityAddTraits(.isHeader)
                        .listRowBackground(Color.clear)
                }
                if !eligible { Text("Every version needs to finish syncing before you can choose.").foregroundStyle(.secondary) }
                if let field {
                    Section(fieldLabel(field)) {
                        ForEach(field.alternatives) { version in
                            if case .plan(let id) = field.field {
                                if let plan = version.settings.plans.first(where: { $0.id == id }) {
                                    planRates(plan, currency: version.settings.currency, defaultPlan: false)
                                }
                                if field.includesDefaultPlan {
                                    LabeledContent("Default price plan", value: fieldValue(.defaultPlan, in: version.settings))
                                }
                                choice(version.id, label: fieldValue(field.field, in: version.settings))
                                    .disabled(!eligible)
                            } else if field.field == .rateDimensions || field.field == .currencyTerms {
                                if field.field == .currencyTerms {
                                    LabeledContent("Currency", value: fieldValue(.currency, in: version.settings))
                                }
                                ForEach(field.currencyPlanMemberships, id: \.self) { plan in
                                    let present = version.settings.plans.contains { $0.id == plan }
                                    LabeledContent(planName(plan, alternatives: field.alternatives), value: present ? "Keep plan" : "Leave out plan")
                                }
                                if field.includesDefaultPlan {
                                    LabeledContent("Default price plan", value: fieldValue(.defaultPlan, in: version.settings))
                                }
                                ForEach(field.groupedRateDimensions, id: \.self) { dimension in
                                    LabeledContent(rateDimensionLabel(dimension), value: fieldValue(dimension, in: version.settings))
                                }
                                affectedRates(field, in: version.settings)
                                choice(version.id, label: selected == version.id ? "Selected" : "Keep these settings")
                                    .disabled(!eligible)
                            } else if field.field == .rateTerms || field.field == .discountTerms || !field.affectedDiscountThresholds.isEmpty {
                                if field.field == .rateTerms { rates(version.settings) }
                                else { discounts(version.settings, affectedThresholds: field.affectedDiscountThresholds) }
                                choice(version.id, label: selected == version.id ? "Selected" : "Keep these settings")
                                    .disabled(!eligible)
                            } else if let replacement = field.replacementDiscountThreshold,
                                      case .discount(let original?) = field.field {
                                let maximum = version.settings.discounts.contains { $0.maximumSessions == replacement }
                                    ? replacement : original
                                LabeledContent(discountBandLabel(maximum), value: fieldValue(.discount(maximum), in: version.settings))
                                choice(version.id, label: "Keep \(maximum)-session band")
                                    .disabled(!eligible)
                            } else {
                                affectedRates(field, in: version.settings)
                                choice(version.id, label: fieldValue(field.field, in: version.settings))
                                    .disabled(!eligible)
                            }
                        }
                    }
                } else {
                    Text("Choose which saved pricing to use for future quotes.")
                    ForEach(Array(review.versions.enumerated()), id: \.element.id) { index, version in
                        Section {
                            pricing(version.settings)
                            choice(version.id, label: selected == version.id ? "Selected" : "Keep this version")
                                .accessibilityLabel("Keep version \(index + 1)")
                                .disabled(!eligible)
                        } header: {
                            Text("Version \(index + 1) · \(version.recordedAt.formatted(date: .abbreviated, time: .shortened))")
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle(navigationTitle)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Skip for Now") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save Choice", action: saveSelection).disabled(selected == nil || !eligible)
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 490, minHeight: 450)
        #endif
        .alert("Couldn’t settle pricing", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(error ?? "")
        }
    }

    private func choice(_ id: UUID, label: String) -> some View {
        Button {
            if selected != id { resolutionID = UUID() }
            selected = id
        } label: {
            Label(label, systemImage: selected == id ? "checkmark.circle.fill" : "circle")
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityAddTraits(selected == id ? .isSelected : [])
    }

    private func fieldLabel(_ review: SessionPricingConflictReview.FieldReview) -> String {
        switch review.field {
        case .maximumPeople, .duration: rateDimensionLabel(review.field)
        case .defaultPlan: "Default price plan"
        case .currency: "Currency"
        case .taxBasisPoints: "Sales tax rate"
        case .taxIncluded: "Sales tax treatment"
        case .discountThresholds: "Discount bands"
        case .rateTerms, .rateDimensions: "Prices and session sizes"
        case .currencyTerms: "Currency and rates"
        case .discountTerms: "Discount bands"
        case .plan: "Price plan"
        case .planName: "Price plan name"
        case .discount(let maximum):
            if review.affectedDiscountThresholds.contains(nil) { "Final discount bands" }
            else if let last = review.affectedDiscountThresholds.compactMap({ $0 }).max() { "Discount bands through \(last) sessions" }
            else { review.replacementDiscountThreshold == nil ? discountBandLabel(maximum) : "Discount band" }
        case .price(let plan, let duration, let count):
            priceLabel(plan, duration: duration, people: count, alternatives: review.alternatives)
        }
    }

    private func discountBandLabel(_ maximum: Int?) -> String {
        maximum.map { "Discount through \($0) sessions" } ?? "Final session discount"
    }

    private func rateDimensionLabel(_ field: SessionPricingField) -> String {
        if case .duration(let minutes) = field { return "\(minutes)-minute sessions" }
        return "Maximum people"
    }

    private func affectedRates(_ field: SessionPricingConflictReview.FieldReview, in settings: SessionPricing) -> some View {
        ForEach(field.dependentRates, id: \.self) { rate in
            if case .price(let plan, let duration, let count) = rate {
                LabeledContent(priceLabel(plan, duration: duration, people: count, alternatives: field.alternatives),
                               value: fieldValue(rate, in: settings))
            }
        }
    }

    private func priceLabel(_ id: UUID, duration: Int, people: Int,
                            alternatives: [SessionPricingConflictReview.Version]) -> String {
        let count = people == 1 ? "1 person" : "\(people) people"
        return "\(planName(id, alternatives: alternatives)) · \(duration) min · \(count)"
    }

    private func planName(_ id: UUID, alternatives: [SessionPricingConflictReview.Version]) -> String {
        alternatives.lazy.compactMap { $0.settings.plans.first { $0.id == id }?.name }.first ?? "Price plan"
    }

    private func fieldValue(_ field: SessionPricingField, in settings: SessionPricing) -> String {
        switch field {
        case .maximumPeople: settings.maximumPeople.formatted()
        case .defaultPlan: settings.plans.first { $0.id == settings.defaultPlanID }?.name ?? "No default plan"
        case .currency: settings.currency.code
        case .taxBasisPoints: percent(settings.taxBasisPoints)
        case .taxIncluded: settings.taxIncludedInPrice ? "Include tax in prices" : "Add tax to prices"
        case .discountThresholds: settings.discounts.map { percent($0.basisPoints) }.joined(separator: ", ")
        case .rateTerms, .rateDimensions, .currencyTerms, .discountTerms: "Keep these settings"
        case .duration(let minutes): settings.durations.contains(minutes) ? "Keep this session length" : "Remove this session length"
        case .plan(let id): settings.plans.first { $0.id == id }.map { "Keep \($0.name)" } ?? "Remove this plan"
        case .planName(let id): settings.plans.first { $0.id == id }?.name ?? "Remove this plan"
        case .discount(let maximum):
            settings.discounts.first { $0.maximumSessions == maximum }.map { percent($0.basisPoints) } ?? "No discount band"
        case .price(let id, let duration, let count):
            settings.plans.first { $0.id == id }?.price(duration: duration, people: count)
                .map { amount($0, currency: settings.currency) } ?? "No saved price"
        }
    }

    private func percent(_ basisPoints: Int) -> String {
        (Decimal(basisPoints) / 10_000).formatted(.percent.precision(.fractionLength(0...2)))
    }

    private func amount(_ minorUnits: Int, currency: BillingCurrency) -> String {
        currency.amount(minorUnits).formatted(.currency(code: currency.code).precision(.fractionLength(currency.fractionDigits)))
    }

    @ViewBuilder private func pricing(_ settings: SessionPricing) -> some View {
        rates(settings)
        let tax = percent(settings.taxBasisPoints)
        pricingValue("Sales tax", value: settings.taxIncludedInPrice ? "\(tax) included" : "\(tax) added")
        if !settings.discounts.allSatisfy({ $0.basisPoints == 0 }) { discounts(settings) }
    }

    @ViewBuilder private func rates(_ settings: SessionPricing) -> some View {
        pricingValue("Currency", value: settings.currency.code)
        pricingValue("Maximum people", value: settings.maximumPeople.formatted())
        if settings.durations.isEmpty {
            Text("No session lengths")
        } else {
            pricingValue("Session lengths", value: settings.durations.map { "\($0) min" }.joined(separator: ", "))
        }
        ForEach(settings.plans) { plan in
            planRates(plan, currency: settings.currency, defaultPlan: plan.id == settings.defaultPlanID)
        }
    }

    private func planRates(_ plan: SessionPricing.Plan, currency: BillingCurrency, defaultPlan: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(defaultPlan ? "\(plan.name) (default)" : plan.name).font(.headline)
            if plan.prices.isEmpty { Text("No prices saved").foregroundStyle(.secondary) }
            ForEach(Array(plan.prices.enumerated()), id: \.offset) { _, price in
                let formattedAmount = amount(price.cents, currency: currency)
                let people = price.people == 1 ? "1 person" : "\(price.people) people"
                pricingValue("\(price.duration) min · \(people)", value: formattedAmount)
            }
        }
    }

    @ViewBuilder private func discounts(_ settings: SessionPricing, affectedThresholds: Set<Int?> = []) -> some View {
        ForEach(Array(settings.discounts.enumerated()), id: \.offset) { index, band in
            if affectedThresholds.isEmpty || affectedThresholds.contains(band.maximumSessions) {
                let first = index == 0 ? 0 : (settings.discounts[index - 1].maximumSessions ?? 0) + 1
                let range = band.maximumSessions.map { "\(first)–\($0) sessions" } ?? "\(first)+ sessions"
                let discount = percent(band.basisPoints)
                pricingValue("Discount · \(range)", value: discount)
            }
        }
    }

    @ViewBuilder private func pricingValue(_ label: String, value: String) -> some View {
        if textSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 4) {
                Text(label).foregroundStyle(.secondary)
                Text(value)
            }
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityElement(children: .combine)
        } else {
            LabeledContent(label, value: value)
        }
    }

    private func saveSelection() {
        guard isAvailable(), let selected else { return }
        do {
            try store.resolveSessionPricingConflict(keeping: selected, expectedHeads: review.observedHeads, for: binding,
                                                    field: review.fields.first?.field, id: resolutionID)
            didSave()
            reload()
        } catch SessionPricingError.settingsChanged {
            error = "Pricing changed again. Review the latest choices."
            reload()
        } catch AttendanceError.billingTermsNeedReview {
            error = "Every version needs to finish syncing before you can choose."
        } catch {
            self.error = "Try opening the pricing review again."
        }
    }

    private func reload() {
        selected = nil
        resolutionID = UUID()
        do {
            if let current = try store.reviewSessionPricingConflict() { review = current }
            else { dismiss() }
        } catch {
            self.error = "Close this review and open it again to see the latest pricing."
        }
    }
}
