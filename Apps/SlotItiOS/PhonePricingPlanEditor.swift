import SlotItDomain
import SwiftUI

struct PhonePricingPlanEditor: View {
    @Binding var plan: PhonePricingDraft.Plan
    let durations: [Int]
    let capacity: Int?
    let currency: BillingCurrency
    let canEdit: Bool
    let remove: () -> Void

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var expandedDurations: [Int: Bool] = [:]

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
            sessionPrices
                .disabled(!canEdit)
            Section {
                Button("Remove Plan", role: .destructive, action: remove)
                    .disabled(!canEdit)
            }
        }
        .navigationTitle(plan.title)
        .navigationBarTitleDisplayMode(.inline)
        .scrollDismissesKeyboard(.interactively)
    }

    @ViewBuilder
    private var sessionPrices: some View {
        if durations.isEmpty {
            Section("Session Prices") {
                Text("Add a session length in Pricing Settings.").foregroundStyle(.secondary)
            }
        } else if let capacity {
            ForEach(durations, id: \.self) { minutes in
                let initiallyOpen = minutes == durations.first || capacity <= 12 / durations.count
                let expanded = durations.count == 1 || (expandedDurations[minutes] ?? initiallyOpen)
                Section {
                    if expanded {
                        ForEach(1...capacity, id: \.self) { people in
                            priceRow(.init(minutes: minutes, people: people))
                        }
                    }
                } header: {
                    VStack(alignment: .leading, spacing: 8) {
                        if minutes == durations.first {
                            Text("Session Prices")
                            if capacity > 1 {
                                Text("Enter the total price for each group size.")
                                    .font(.footnote)
                            }
                        }
                        durationHeader(minutes, expanded: expanded)
                    }
                    .textCase(nil)
                } footer: {
                    if minutes == durations.last {
                        Text("Leave a price blank if you don’t offer that session. Enter 0 for a free session.")
                    }
                }
            }
        } else {
            Section("Session Prices") {
                Text("Set Maximum people in Pricing Settings.").foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private func durationHeader(_ minutes: Int, expanded: Bool) -> some View {
        let title = minutes == 1 ? "1 minute" : "\(minutes.formatted()) minutes"
        let label = HStack {
            Text(title)
            Spacer()
            Text(currency.code)
            if durations.count > 1 {
                Image(systemName: expanded ? "chevron.down" : "chevron.forward")
                    .foregroundStyle(.tint)
            }
        }
        .frame(minHeight: durations.count > 1 ? 44 : nil)
        .contentShape(Rectangle())

        if durations.count > 1 {
            Button {
                expandedDurations[minutes] = !expanded
            } label: {
                label
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(title), \(currency.code)")
            .accessibilityValue(expanded ? "Expanded" : "Collapsed")
            .accessibilityIdentifier("pricing-duration-\(minutes)")
        } else {
            label
        }
    }

    private func priceRow(_ rate: PhonePricingDraft.Rate) -> some View {
        let people = rate.people == 1 ? "1 person" : "\(rate.people.formatted()) people"
        let stacked = dynamicTypeSize.isAccessibilitySize
        let layout = stacked ? AnyLayout(VStackLayout(alignment: .leading)) : AnyLayout(HStackLayout())
        return layout {
            Text(people)
                .fixedSize(horizontal: !stacked, vertical: true)
                .accessibilityHidden(true)
            TextField("Enter price", text: priceBinding(rate))
                .keyboardType(.decimalPad)
                .multilineTextAlignment(stacked ? .leading : .trailing)
                .accessibilityLabel("Total price for \(rate.minutes) min, \(people) in \(currency.code)")
                .accessibilityIdentifier("pricing-rate-\(rate.minutes)-\(rate.people)")
                .accessibilityActions {
                    if plan.rates[rate] != nil {
                        Button("Clear price") { plan.rates.removeValue(forKey: rate) }
                    }
                }
        }
        .swipeActions {
            if plan.rates[rate] != nil {
                Button("Clear", role: .destructive) { plan.rates.removeValue(forKey: rate) }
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
