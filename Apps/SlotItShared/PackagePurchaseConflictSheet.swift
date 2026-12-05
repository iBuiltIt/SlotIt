import SlotItDomain
import SlotItStore
import SwiftUI

struct PackagePurchaseConflictSheet: View {
    private typealias Scope = PackagePurchaseConflictReview.Scope

    let store: PracticeStore
    let revision: Int
    let didSave: () -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @Environment(\.scenePhase) private var scenePhase
    @State private var review: PackagePurchaseConflictReview
    @State private var scope: Scope
    @State private var selected: UUID?
    @State private var error: String?

    init(store: PracticeStore, review: PackagePurchaseConflictReview, revision: Int, didSave: @escaping () -> Void) {
        self.store = store
        self.revision = revision
        self.didSave = didSave
        _review = State(initialValue: review)
        _scope = State(initialValue: review.options.first?.scope ?? .receipt)
    }

    private var scopes: [Scope] { [.receipt, .date, .terms].filter { scope in review.options.contains { $0.scope == scope } } }
    private var options: [PackagePurchaseConflictReview.Option] { review.options.filter { $0.scope == scope } }

    var body: some View {
        NavigationStack {
            Form {
                if scopes.count > 1 {
                    Picker("Disputed change", selection: $scope) {
                        ForEach(scopes, id: \.self) { change in Text(label(change)).tag(change) }
                    }
                }
                Section {
                    Text(prompt).font(.headline)
                    ForEach(options) { option in
                        Button {
                            selected = option.id
                        } label: {
                            HStack(alignment: .top, spacing: 8) {
                                Image(systemName: selected == option.id ? "checkmark.circle.fill" : "circle")
                                if let receipt = option.purchase {
                                    if scope == .date {
                                        Text(dateLabel(receipt.date))
                                    } else {
                                        purchase(receipt, showsDate: scope == .receipt)
                                    }
                                } else {
                                    Text("Delete this purchase")
                                }
                            }
                            .fixedSize(horizontal: false, vertical: true)
                        }
                        .disabled(!option.canKeep)
                        .accessibilityAddTraits(selected == option.id ? .isSelected : [])
                        if !option.canKeep {
                            Text("Sessions from this purchase have already been used or transferred.")
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Review Purchase Conflict")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Skip for Now") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save Choice", action: save)
                        .disabled(!options.contains { $0.id == selected && $0.canKeep })
                }
            }
        }
        .conflictSheetSize()
        .onChange(of: scope) { selected = nil }
        .onChange(of: revision) { reload() }
        .onChange(of: scenePhase) { _, phase in if phase == .active { reload() } }
        .alert("Couldn’t settle the purchase conflict", isPresented: Binding(
            get: { error != nil }, set: { if !$0 { error = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(error ?? "")
        }
    }

    private func label(_ scope: Scope) -> String {
        switch scope {
        case .receipt: "Purchase"
        case .date: "Purchase date"
        case .terms: "Price and package"
        }
    }

    private var prompt: String {
        switch scope {
        case .receipt: "Which purchase should SlotIt keep?"
        case .date: "Which purchase date should SlotIt keep?"
        case .terms: "Which price and package should SlotIt keep?"
        }
    }

    private func purchase(_ receipt: GroupPackagePurchase, showsDate: Bool) -> some View {
        let people = receipt.package.people == 1 ? "1 person" : "\(receipt.package.people) people"
        return VStack(alignment: .leading, spacing: 4) {
            if showsDate {
                Text("\(dateLabel(receipt.date)) · \(money(receipt.charge, receipt))").fontWeight(.medium)
            } else {
                Text(money(receipt.charge, receipt)).fontWeight(.medium)
            }
            Text("\(receipt.sessions.formatted()) \(receipt.sessions == 1 ? "session" : "sessions") · \(receipt.package.duration) min · \(people)")
            Text("\(receipt.planName) · \(money(receipt.sessionPrice, receipt)) per session")
            LabeledContent("Discount", value: money(receipt.discount, receipt))
            LabeledContent("Tax", value: money(receipt.includedTax, receipt))
        }
    }

    private func dateLabel(_ date: String) -> String {
        let zone = store.timeZone
        return (try? AppointmentTime(civilDate: date, minuteOfDay: 720, zone: zone, duration: 1))?.start
            .formatted(Date.FormatStyle(date: .abbreviated, time: .omitted, locale: locale, timeZone: zone)) ?? date
    }

    private func money(_ amount: Int, _ receipt: GroupPackagePurchase) -> String {
        receipt.currency.amount(amount).formatted(.currency(code: receipt.currency.code).locale(locale))
    }

    private func save() {
        guard let selected else { return }
        do {
            _ = try store.resolvePackagePurchaseConflict(review, keeping: selected, scope: scope, id: UUID())
            didSave()
            reload()
        } catch GroupPurchaseEditError.changed {
            error = "The purchase changed again. Review the latest choices."
            reload()
        } catch GroupPurchaseEditError.sessionsInUse {
            error = "Sessions from this purchase have already been used or transferred."
            reload()
        } catch {
            self.error = "Try saving the choice again."
        }
    }

    private func reload() {
        do {
            guard let current = try store.reviewPackagePurchaseConflict(id: review.purchaseID) else {
                dismiss()
                return
            }
            if current != review {
                review = current
                if !scopes.contains(scope) { scope = scopes.first ?? .receipt }
                selected = nil
            }
        } catch {
            self.error = "Close this review and open it again to see the latest purchase changes."
        }
    }
}
