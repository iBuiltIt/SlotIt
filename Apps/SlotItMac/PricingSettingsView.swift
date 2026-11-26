import SwiftUI
import SlotItDomain
import SlotItStore

struct PricingSettingsView: View {
    @Environment(\.locale) private var locale
    @State private var store: PracticeStore?
    @State private var saved: PricingDraft?
    @State private var revisionID: UUID?
    @State private var draft = PricingDraft()
    @State private var newDuration = ""
    @State private var selectedPlan: UUID?
    @State private var message: String?
    @State private var needsReload = false

    var body: some View {
        Group {
            if let saved {
                VStack(spacing: 0) {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 18) {
                            HStack(alignment: .top, spacing: 16) {
                                sessionSetup.frame(maxWidth: .infinity)
                                planSetup.frame(maxWidth: .infinity)
                            }
                            prices
                            tax
                            discounts
                        }
                        .padding(20)
                    }
                    Divider()
                    HStack {
                        if let message {
                            Text(message)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button(needsReload ? "Reload Saved Settings" : "Revert Changes", action: load)
                            .disabled(!needsReload && draft == saved && newDuration.isEmpty)
                        Button("Save Pricing", action: save)
                            .buttonStyle(.borderedProminent)
                            .disabled(draft == saved || needsReload)
                    }
                    .padding(16)
                }
            } else if let message {
                ContentUnavailableView {
                    Label("Pricing settings are unavailable", systemImage: "exclamationmark.circle")
                } description: {
                    Text(message)
                } actions: {
                    Button("Try Again", action: load)
                }
            } else {
                ProgressView("Opening pricing settings…")
            }
        }
        .frame(width: 690, height: 625)
        .task { if saved == nil { load() } }
        .onChange(of: draft) {
            if draft != saved && !needsReload { message = nil }
        }
    }

    private var sessionSetup: some View {
        GroupBox("Sessions") {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("Maximum people per session")
                    Spacer()
                    TextField("Maximum people per session", text: $draft.maximumPeople)
                        .labelsHidden()
                        .frame(width: 55)
                }
                Divider()
                ForEach(draft.durations, id: \.self) { minutes in
                    HStack {
                        Text("\(minutes) minutes")
                        Spacer()
                        Button {
                            draft.removeDuration(minutes)
                        } label: {
                            Image(systemName: "minus.circle")
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Remove \(minutes)-minute duration")
                        .help("Remove \(minutes)-minute duration")
                    }
                }
                HStack {
                    TextField("Duration in minutes", text: $newDuration, prompt: Text("Minutes"))
                        .labelsHidden()
                        .onSubmit(addDuration)
                    Button("Add Duration", action: addDuration)
                        .disabled(newDuration.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            .padding(4)
        }
    }

    private var planSetup: some View {
        GroupBox("Pricing Plans") {
            VStack(alignment: .leading, spacing: 10) {
                ForEach($draft.plans) { $plan in
                    HStack {
                        TextField("Plan name", text: $plan.name, prompt: Text("Plan name"))
                            .labelsHidden()
                        Button {
                            let id = plan.id
                            draft.plans.removeAll { $0.id == id }
                            if selectedPlan == id { selectedPlan = draft.plans.first?.id }
                        } label: {
                            Image(systemName: "minus.circle")
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Remove plan \(plan.displayName)")
                        .help("Remove plan \(plan.displayName)")
                    }
                }
                Button("Add Plan") {
                    let plan = PricingDraft.Plan()
                    draft.plans.append(plan)
                    selectedPlan = plan.id
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(4)
        }
    }

    private var prices: some View {
        GroupBox("Session Prices") {
            VStack(alignment: .leading, spacing: 10) {
                if let selectedPlan, let plan = draft.plans.first(where: { $0.id == selectedPlan }),
                   !draft.durations.isEmpty, let maximum = draft.capacity {
                    Picker("Plan", selection: $selectedPlan) {
                        ForEach(draft.plans) { option in
                            Text(option.displayName).tag(Optional(option.id))
                        }
                    }
                    .fixedSize()
                    Text("Enter the session price in \(PracticeBilling.currency). Leave a price blank to make that session unavailable for purchase.")
                        .foregroundStyle(.secondary)
                    HStack(alignment: .top, spacing: 12) {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Duration").fontWeight(.medium).frame(height: 20)
                            ForEach(draft.durations, id: \.self) { minutes in
                                Text("\(minutes) min").frame(height: 26)
                            }
                        }
                        ScrollView(.horizontal) {
                            LazyHStack(alignment: .top, spacing: 8) {
                                ForEach(1...maximum, id: \.self) { people in
                                    let headcount = people == 1 ? "1 person" : "\(people) people"
                                    VStack(alignment: .leading, spacing: 6) {
                                        Text(headcount)
                                            .fontWeight(.medium)
                                            .lineLimit(1)
                                            .frame(height: 20)
                                        ForEach(draft.durations, id: \.self) { minutes in
                                            TextField("", text: priceBinding(planID: plan.id, minutes: minutes, people: people))
                                                .accessibilityLabel("\(plan.displayName), \(minutes) minutes, \(headcount)")
                                                .multilineTextAlignment(.trailing)
                                                .frame(height: 26)
                                        }
                                    }
                                    .frame(width: 95)
                                }
                            }
                        }
                        .id(plan.id)
                    }
                    if draft.plans.contains(where: { plan in
                        plan.prices.contains { $0.key.people > maximum && !$0.value.isEmpty }
                    }) {
                        Text("Saving will remove prices above \(maximum) people.")
                            .foregroundStyle(.secondary)
                    }
                } else {
                    Text("Add a duration and a plan, and enter the maximum people per session to set prices.")
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(4)
        }
    }

    private var tax: some View {
        GroupBox("Sales Tax") {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Tax rate (%)")
                    TextField("Tax rate (%)", text: $draft.taxPercentage)
                        .labelsHidden()
                        .multilineTextAlignment(.trailing)
                        .frame(width: 72)
                    Spacer()
                }
                Toggle("Included in price", isOn: $draft.taxIncludedInPrice)
                    .toggleStyle(.checkbox)
            }
            .padding(4)
        }
    }

    private var discounts: some View {
        GroupBox("Package Discounts") {
            VStack(alignment: .leading, spacing: 8) {
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
                    GridRow {
                        Text("From").frame(width: 55, alignment: .leading)
                        Text("Through").frame(width: 90, alignment: .leading)
                        Text("Discount (%)").frame(width: 100, alignment: .leading)
                        Color.clear.frame(width: 20, height: 1)
                    }
                    .fontWeight(.medium)
                    ForEach($draft.discounts) { $band in
                        let first = draft.firstQuantity(for: band.id)
                        GridRow {
                            Text(first.map(String.init) ?? "–")
                            if band.maximum == nil {
                                Text("No limit")
                            } else {
                                TextField("Last quantity in band",
                                          text: Binding(get: { band.maximum ?? "" }, set: { band.maximum = $0 }),
                                          prompt: Text("Last quantity"))
                                    .labelsHidden()
                                    .frame(width: 90)
                            }
                            TextField("Discount percentage", text: $band.percentage)
                                .labelsHidden()
                                .frame(width: 100)
                            if draft.discounts.count > 1 {
                                Button {
                                    draft.removeBand(band.id)
                                } label: {
                                    Image(systemName: "minus.circle")
                                }
                                .buttonStyle(.borderless)
                                .accessibilityLabel("Remove discount band starting at \(first.map(String.init) ?? "unknown")")
                            }
                        }
                    }
                }
                Button("Add Discount Band") {
                    draft.addBand()
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(4)
        }
    }

    private func priceBinding(planID: UUID, minutes: Int, people: Int) -> Binding<String> {
        let slot = PricingDraft.PriceSlot(minutes: minutes, people: people)
        return Binding {
            draft.plans.first { $0.id == planID }?.prices[slot] ?? ""
        } set: { text in
            guard let index = draft.plans.firstIndex(where: { $0.id == planID }) else { return }
            draft.plans[index].prices[slot] = text.isEmpty ? nil : text
        }
    }

    private func addDuration() {
        guard let minutes = Int(newDuration.trimmingCharacters(in: .whitespaces)),
              (1...1440).contains(minutes), !draft.durations.contains(minutes) else {
            message = "Enter a duration from 1 to 1,440 minutes that you haven’t added yet."
            return
        }
        draft.durations.append(minutes)
        draft.durations.sort()
        newDuration = ""
    }

    private func load() {
        do {
            let store = try store ?? openMacPracticeStore()
            let current = try store.sessionPricing()
            self.store = store
            revisionID = current.revisionID
            let loaded = PricingDraft(current.settings, locale: locale)
            draft = loaded
            saved = loaded
            selectedPlan = loaded.plans.contains { $0.id == selectedPlan } ? selectedPlan : loaded.plans.first?.id
            newDuration = ""
            needsReload = false
            message = nil
        } catch {
            message = "SlotIt couldn’t read the saved pricing settings. Try again."
        }
    }

    private func save() {
        guard let store else { return }
        do {
            let settings = try draft.settings(locale: locale)
            revisionID = try store.saveSessionPricing(settings, expectedRevisionID: revisionID)
            // Rebuild normalized fields while keeping discount row identities and keyboard focus.
            draft.keepSavedValues(settings, locale: locale)
            saved = draft
            message = "Pricing saved."
        } catch SessionPricingError.settingsChanged {
            needsReload = true
            message = "Pricing changed while you were editing. Reload the saved settings to continue."
        } catch SessionPricingError.invalidCapacity {
            message = "Enter a whole number of people, starting at 1."
        } catch SessionPricingError.invalidPlan {
            message = "Give each pricing plan a different name."
        } catch SessionPricingError.invalidPrice {
            message = "Enter prices from 0 to 10,000,000 \(PracticeBilling.currency) with up to two decimal places."
        } catch SessionPricingError.invalidTaxRate {
            message = "Enter a tax rate from 0% to 100%, with up to two decimal places."
        } catch SessionPricingError.invalidDiscountBands {
            message = "Enter increasing whole-number limits and discounts from 0% to 100%, with up to two decimal places."
        } catch {
            message = "SlotIt couldn’t save pricing. Try again."
        }
    }
}

private struct PricingDraft: Equatable {
    struct PriceSlot: Hashable {
        let minutes: Int
        let people: Int
    }

    struct Plan: Identifiable, Equatable {
        let id: UUID
        var name = ""
        var prices: [PriceSlot: String] = [:]

        init(id: UUID = UUID(), name: String = "", prices: [PriceSlot: String] = [:]) {
            self.id = id
            self.name = name
            self.prices = prices
        }

        var displayName: String {
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? "Unnamed plan" : trimmed
        }
    }

    struct Band: Identifiable, Equatable {
        let id = UUID()
        var maximum: String?
        var percentage: String
    }

    var durations: [Int] = []
    var maximumPeople = "1"
    var taxPercentage = "0"
    var taxIncludedInPrice = true
    var plans: [Plan] = []
    var discounts = [Band(percentage: "0")]

    var capacity: Int? {
        guard let people = Int(maximumPeople.trimmingCharacters(in: .whitespaces)), people > 0 else { return nil }
        return people
    }

    init() {}

    init(_ pricing: SessionPricing, locale: Locale) {
        durations = pricing.durations
        maximumPeople = String(pricing.maximumPeople)
        taxIncludedInPrice = pricing.taxIncludedInPrice
        taxPercentage = Self.decimalText(pricing.taxBasisPoints, fractionalDigits: 0...2, locale: locale)
        plans = pricing.plans.map { plan in
            Plan(id: plan.id, name: plan.name, prices: Dictionary(uniqueKeysWithValues: plan.prices.map { price in
                (PriceSlot(minutes: price.duration, people: price.people),
                 Self.decimalText(price.cents, fractionalDigits: 2...2, locale: locale))
            }))
        }
        discounts = pricing.discounts.map { band in
            Band(maximum: band.maximumSessions.map(String.init),
                 percentage: Self.decimalText(band.basisPoints, fractionalDigits: 0...2, locale: locale))
        }
    }

    mutating func keepSavedValues(_ pricing: SessionPricing, locale: Locale) {
        let normalized = PricingDraft(pricing, locale: locale)
        plans = normalized.plans
        for index in discounts.indices {
            discounts[index].maximum = normalized.discounts[index].maximum
            discounts[index].percentage = normalized.discounts[index].percentage
        }
        maximumPeople = normalized.maximumPeople
        taxPercentage = normalized.taxPercentage
        taxIncludedInPrice = normalized.taxIncludedInPrice
    }

    mutating func removeDuration(_ minutes: Int) {
        durations.removeAll { $0 == minutes }
        for index in plans.indices {
            plans[index].prices = plans[index].prices.filter { $0.key.minutes != minutes }
        }
    }

    mutating func addBand() {
        discounts[discounts.count - 1].maximum = ""
        discounts.append(Band(percentage: "0"))
    }

    mutating func removeBand(_ id: UUID) {
        guard discounts.count > 1 else { return }
        discounts.removeAll { $0.id == id }
        discounts[discounts.count - 1].maximum = nil
    }

    func firstQuantity(for id: UUID) -> Int? {
        guard let index = discounts.firstIndex(where: { $0.id == id }) else { return nil }
        guard index > 0 else { return 0 }
        guard let upper = discounts[index - 1].maximum, let count = Int(upper.trimmingCharacters(in: .whitespaces)),
              (0..<Int.max).contains(count) else { return nil }
        return count + 1
    }

    func settings(locale: Locale) throws -> SessionPricing {
        guard let capacity else { throw SessionPricingError.invalidCapacity }
        guard let tax = fixedPointHundredths(taxPercentage, locale: locale)
        else { throw SessionPricingError.invalidTaxRate }
        let plans = try plans.map { plan in
            let prices = try plan.prices.compactMap { slot, value -> SessionPricing.Price? in
                guard slot.people <= capacity, !value.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
                guard let cents = fixedPointHundredths(value, locale: locale) else { throw SessionPricingError.invalidPrice }
                return SessionPricing.Price(duration: slot.minutes, people: slot.people, cents: cents)
            }
            .sorted { ($0.duration, $0.people) < ($1.duration, $1.people) }
            return SessionPricing.Plan(id: plan.id, name: plan.name.trimmingCharacters(in: .whitespacesAndNewlines),
                                       prices: prices)
        }
        let discounts = try discounts.map { band in
            let maximum = band.maximum.flatMap { Int($0.trimmingCharacters(in: .whitespaces)) }
            guard band.maximum == nil || maximum != nil,
                  let rate = fixedPointHundredths(band.percentage, locale: locale)
            else { throw SessionPricingError.invalidDiscountBands }
            return SessionPricing.DiscountBand(maximumSessions: maximum, basisPoints: rate)
        }
        return SessionPricing(durations: durations, maximumPeople: capacity, plans: plans, discounts: discounts,
                              taxBasisPoints: tax, taxIncludedInPrice: taxIncludedInPrice)
    }

    private static func decimalText(_ hundredths: Int, fractionalDigits: ClosedRange<Int>, locale: Locale) -> String {
        (Decimal(hundredths) / 100).formatted(.number.grouping(.never).precision(.fractionLength(fractionalDigits)).locale(locale))
    }
}
