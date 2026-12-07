import SlotItDomain
import SwiftUI

struct PhonePricingPlanEditor: View {
    @Binding var plan: PhonePricingDraft.Plan
    let durations: [Int]
    let capacity: Int?
    let currency: BillingCurrency
    let canEdit: Bool
    let remove: () -> Void

    @State private var duration: Int?
    @State private var peopleText = "1"
    @FocusState private var editingRate: Bool

    private var activeDuration: Int? { duration ?? durations.first }

    private var activeRate: PhonePricingDraft.Rate? {
        guard let activeDuration, let people = PhonePricingNumber.whole(peopleText), let capacity,
              people >= 1, people <= capacity else { return nil }
        return PhonePricingDraft.Rate(minutes: activeDuration, people: people)
    }

    var body: some View {
        Form {
            if !canEdit {
                Text("Go back to reload the latest pricing.").foregroundStyle(.secondary)
            }
            Section("Plan") {
                TextField("Plan name", text: $plan.name)
                    .accessibilityIdentifier("pricing-plan-name")
            }
            .disabled(!canEdit)
            rateEditor
                .disabled(!canEdit)
            if !plan.rates.isEmpty {
                enteredRates
                    .disabled(!canEdit)
            }
            Section {
                Button("Remove Plan", role: .destructive, action: remove)
                    .disabled(!canEdit)
            }
        }
        .navigationTitle(plan.title)
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: durations) { _, available in
            if let duration, !available.contains(duration) { self.duration = available.first }
        }
    }

    private var rateEditor: some View {
        Section {
            if durations.isEmpty {
                Text("Add a session length in Pricing Settings.").foregroundStyle(.secondary)
            } else {
                Picker("Duration", selection: Binding(get: { activeDuration }, set: { duration = $0 })) {
                    ForEach(durations, id: \.self) { minutes in Text("\(minutes) minutes").tag(Optional(minutes)) }
                }
                TextField("People per session", text: $peopleText).keyboardType(.numberPad)
                    .accessibilityIdentifier("pricing-rate-people")
                if let activeRate {
                    TextField("Price (\(currency.code))", text: priceBinding(activeRate))
                        .keyboardType(.decimalPad)
                        .focused($editingRate)
                        .accessibilityLabel("Price for \(rateLabel(activeRate)) in \(currency.code)")
                        .accessibilityIdentifier("pricing-rate-amount")
                } else if let capacity {
                    Text("Enter from 1 to \(capacity.formatted()) people.").foregroundStyle(.secondary)
                } else {
                    Text("Set the maximum people per session in Pricing Settings.").foregroundStyle(.secondary)
                }
            }
        } header: {
            Text("Session Price")
        } footer: {
            if activeRate != nil {
                Text("Leave the price blank if you don’t sell this combination. Enter 0 for a free session.")
            }
        }
    }

    private var enteredRates: some View {
        Section("Entered Rates") {
            ForEach(plan.rates.keys.sorted(), id: \.self) { rate in
                let available = durations.contains(rate.minutes) && capacity.map { rate.people <= $0 } == true
                let value = plan.rates[rate] ?? ""
                Button {
                    duration = rate.minutes
                    peopleText = String(rate.people)
                    editingRate = true
                } label: {
                    LabeledContent(rateLabel(rate), value: "\(value) \(currency.code)")
                }
                .disabled(!available)
                .swipeActions {
                    Button("Clear", role: .destructive) { plan.rates.removeValue(forKey: rate) }
                }
                .accessibilityAction(named: Text("Clear price for \(rateLabel(rate))")) {
                    plan.rates.removeValue(forKey: rate)
                }
            }
        }
    }

    private func priceBinding(_ rate: PhonePricingDraft.Rate) -> Binding<String> {
        Binding {
            plan.rates[rate] ?? ""
        } set: { text in
            plan.rates[rate] = text.isEmpty ? nil : text
        }
    }

    private func rateLabel(_ rate: PhonePricingDraft.Rate) -> String {
        let people = rate.people == 1 ? "1 person" : "\(rate.people.formatted()) people"
        return "\(rate.minutes) min · \(people)"
    }
}

struct PhonePricingCurrencyPicker: View {
    @Binding var selection: BillingCurrency
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @State private var search = ""

    private struct Choice: Identifiable {
        let code: String
        let name: String
        var id: String { code }
    }

    private var matches: [Choice] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return BillingCurrency.availableCodes.compactMap { code in
            let name = locale.localizedString(forCurrencyCode: code) ?? code
            guard query.isEmpty || name.localizedStandardContains(query) || code.localizedStandardContains(query)
            else { return nil }
            return Choice(code: code, name: name)
        }.sorted {
            let comparison = $0.name.localizedStandardCompare($1.name)
            if comparison == .orderedSame { return $0.code < $1.code }
            return comparison == .orderedAscending
        }
    }

    var body: some View {
        List {
            let choices = matches
            if choices.isEmpty {
                ContentUnavailableView("No matching currencies", systemImage: "magnifyingglass")
            }
            ForEach(choices) { currency in
                let selected = currency.code == selection.code
                Button {
                    guard let selectedCurrency = BillingCurrency(code: currency.code) else { return }
                    selection = selectedCurrency
                    dismiss()
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(currency.name)
                            Text(currency.code).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if selected {
                            Image(systemName: "checkmark").accessibilityHidden(true)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .tint(.primary)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .navigationTitle("Currency")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $search, placement: .navigationBarDrawer(displayMode: .always), prompt: "Currency name or code")
    }
}
