import SlotItDomain
import SlotItStore
import SwiftUI

struct SessionPricingConflictComparison: View {
    let review: SessionPricingConflictReview
    let isAvailable: () -> Bool
    let canChoose: () -> Bool
    let save: (UUID) throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var selected: UUID?
    @State private var error: String?

    var body: some View {
        let eligible = isAvailable() && canChoose()
        NavigationStack {
            Form {
                Text("Both devices saved different pricing. Choose the settings to use for future quotes.")
                if !eligible { Text("Both versions need to be available for this review.").foregroundStyle(.secondary) }
                ForEach(Array(review.versions.enumerated()), id: \.element.id) { index, version in
                    Section {
                        pricing(version.settings)
                        Button {
                            selected = version.id
                        } label: {
                            Label(selected == version.id ? "Selected" : "Keep this version",
                                  systemImage: selected == version.id ? "checkmark.circle.fill" : "circle")
                        }
                        .accessibilityLabel("Keep version \(index + 1)")
                        .accessibilityAddTraits(selected == version.id ? .isSelected : [])
                        .disabled(!eligible)
                    } header: {
                        Text("Version \(index + 1) · \(version.recordedAt.formatted(date: .abbreviated, time: .shortened))")
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Review Pricing Conflict")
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
        LabeledContent("Currency", value: settings.currency.code)
        LabeledContent("Maximum people", value: settings.maximumPeople.formatted())
        if settings.durations.isEmpty {
            Text("No session lengths")
        } else {
            LabeledContent("Session lengths", value: settings.durations.map { "\($0) min" }.joined(separator: ", "))
        }
        let tax = (Decimal(settings.taxBasisPoints) / 10_000).formatted(.percent.precision(.fractionLength(0...2)))
        LabeledContent("Sales tax", value: settings.taxIncludedInPrice ? "\(tax) included" : "\(tax) added")
        ForEach(settings.plans) { plan in
            VStack(alignment: .leading, spacing: 6) {
                Text(plan.id == settings.defaultPlanID ? "\(plan.name) (default)" : plan.name).font(.headline)
                if plan.prices.isEmpty { Text("No prices saved").foregroundStyle(.secondary) }
                ForEach(Array(plan.prices.enumerated()), id: \.offset) { _, price in
                    let amount = settings.currency.amount(price.cents).formatted(.currency(code: settings.currency.code)
                        .precision(.fractionLength(settings.currency.fractionDigits)))
                    let people = price.people == 1 ? "1 person" : "\(price.people) people"
                    LabeledContent("\(price.duration) min · \(people)", value: amount)
                }
            }
        }
        if !settings.discounts.allSatisfy({ $0.basisPoints == 0 }) {
            ForEach(Array(settings.discounts.enumerated()), id: \.offset) { index, band in
                let first = index == 0 ? 0 : (settings.discounts[index - 1].maximumSessions ?? 0) + 1
                let range = band.maximumSessions.map { "\(first)–\($0) sessions" } ?? "\(first)+ sessions"
                let discount = (Decimal(band.basisPoints) / 10_000).formatted(.percent.precision(.fractionLength(0...2)))
                LabeledContent("Discount · \(range)", value: discount)
            }
        }
    }

    private func saveSelection() {
        guard isAvailable(), canChoose(), let selected else { return }
        do {
            try save(selected)
            dismiss()
        } catch SessionPricingError.settingsChanged {
            error = "Pricing changed again. Close this review and open it again."
        } catch AttendanceError.billingTermsNeedReview {
            error = "Both versions need to finish syncing before you can choose."
        } catch {
            self.error = "Try opening the pricing review again."
        }
    }
}
