import SlotItDomain
import SlotItStore
import SwiftUI

struct SessionPricingConflictComparison: View {
    let review: SessionPricingConflictReview
    let isAvailable: () -> Bool
    let canChoose: () -> Bool
    let save: (UUID) throws -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var textSize
    @State private var selected: UUID?
    @State private var error: String?

    private let title = "Review Pricing Conflict"
    private var navigationTitle: String {
        #if os(iOS)
        textSize.isAccessibilitySize ? "" : "Pricing Conflict"
        #else
        title
        #endif
    }

    var body: some View {
        let eligible = isAvailable() && canChoose()
        NavigationStack {
            Form {
                if textSize.isAccessibilitySize {
                    Text(title)
                        .font(.title2.bold())
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityAddTraits(.isHeader)
                        .listRowBackground(Color.clear)
                }
                if review.hasDifferentSettings {
                    Text("Choose which saved pricing to use for future quotes.")
                } else {
                    Text("These versions use the same pricing. Keep one to finish the review.")
                }
                if !eligible { Text("Every version needs to finish syncing before you can choose.").foregroundStyle(.secondary) }
                ForEach(Array(review.versions.enumerated()), id: \.element.id) { index, version in
                    Section {
                        pricing(version.settings)
                        Button {
                            selected = version.id
                        } label: {
                            Label(selected == version.id ? "Selected" : "Keep this version",
                                  systemImage: selected == version.id ? "checkmark.circle.fill" : "circle")
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .accessibilityLabel("Keep version \(index + 1)")
                        .accessibilityAddTraits(selected == version.id ? .isSelected : [])
                        .disabled(!eligible)
                    } header: {
                        Text("Version \(index + 1) · \(version.recordedAt.formatted(date: .abbreviated, time: .shortened))")
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle(navigationTitle)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save", action: saveSelection).disabled(selected == nil || !eligible)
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

    @ViewBuilder private func pricing(_ settings: SessionPricing) -> some View {
        pricingValue("Currency", value: settings.currency.code)
        pricingValue("Maximum people", value: settings.maximumPeople.formatted())
        if settings.durations.isEmpty {
            Text("No session lengths")
        } else {
            pricingValue("Session lengths", value: settings.durations.map { "\($0) min" }.joined(separator: ", "))
        }
        let tax = (Decimal(settings.taxBasisPoints) / 10_000).formatted(.percent.precision(.fractionLength(0...2)))
        pricingValue("Sales tax", value: settings.taxIncludedInPrice ? "\(tax) included" : "\(tax) added")
        ForEach(settings.plans) { plan in
            VStack(alignment: .leading, spacing: 6) {
                Text(plan.id == settings.defaultPlanID ? "\(plan.name) (default)" : plan.name).font(.headline)
                if plan.prices.isEmpty { Text("No prices saved").foregroundStyle(.secondary) }
                ForEach(Array(plan.prices.enumerated()), id: \.offset) { _, price in
                    let amount = settings.currency.amount(price.cents).formatted(.currency(code: settings.currency.code)
                        .precision(.fractionLength(settings.currency.fractionDigits)))
                    let people = price.people == 1 ? "1 person" : "\(price.people) people"
                    pricingValue("\(price.duration) min · \(people)", value: amount)
                }
            }
        }
        if !settings.discounts.allSatisfy({ $0.basisPoints == 0 }) {
            ForEach(Array(settings.discounts.enumerated()), id: \.offset) { index, band in
                let first = index == 0 ? 0 : (settings.discounts[index - 1].maximumSessions ?? 0) + 1
                let range = band.maximumSessions.map { "\(first)–\($0) sessions" } ?? "\(first)+ sessions"
                let discount = (Decimal(band.basisPoints) / 10_000).formatted(.percent.precision(.fractionLength(0...2)))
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
            try save(selected)
            dismiss()
        } catch SessionPricingError.settingsChanged {
            error = "Pricing changed again. Close this review and open it again."
        } catch AttendanceError.billingTermsNeedReview {
            error = "Every version needs to finish syncing before you can choose."
        } catch {
            self.error = "Try opening the pricing review again."
        }
    }
}
