import SlotItDomain
import SlotItStore
import SwiftUI

struct PhonePaymentPayerEditor: View {
    let practice: PhonePractice
    let line: VisitPaymentLine
    let profiles: [ClientProfile]
    let didSave: (String) -> Void
    let reviewChanged: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var selected: UUID?
    @State private var submitted: Attempt?
    @State private var saving = false
    @State private var stale = false
    @State private var error: String?

    private struct Attempt {
        let payer: UUID
        let id: UUID
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if !line.requiresPayer {
                        LabeledContent("Current payer", value: line.name)
                    }
                    let identities = phoneGroupIdentities(profiles)
                    Picker("New payer", selection: $selected) {
                        Text("Choose a member").tag(nil as UUID?)
                        ForEach(line.alternatePayers) { payer in
                            let label = identities[payer.id].map { "\(payer.name) (\($0))" } ?? payer.name
                            Text(label).tag(Optional(payer.id))
                        }
                    }
                    .accessibilityIdentifier("payment-new-payer")
                } footer: {
                    Text("Move the unpaid charge for the \(phonePurchasePackageLabel(line.required)) visit. Review available credit next.")
                }
                if let error {
                    Text(error).foregroundStyle(.secondary)
                }
            }
            .navigationTitle(line.requiresPayer ? "Choose Payer" : "Change Payer")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(stale ? "Close" : "Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                        .disabled(saving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(line.requiresPayer ? "Set Payer" : "Change Payer", action: save)
                        .disabled(selected == nil || line.payerChangeSession == nil || saving || stale)
                        .accessibilityIdentifier("save-payment-payer")
                }
            }
        }
        .interactiveDismissDisabled(saving)
    }

    private func save() {
        guard let selected, let session = line.payerChangeSession, !saving, !stale else { return }
        saving = true
        let id = submitted.flatMap { $0.payer == selected ? $0.id : nil } ?? UUID()
        submitted = Attempt(payer: selected, id: id)
        do {
            let preview = try practice.store.previewGroupPayerChange(to: selected, in: session)
            switch try practice.store.saveGroupAttendance(preview, in: session, id: id) {
            case .recorded:
                didSave("Payer changed. Review the available credit for this visit.")
                dismiss()
            case .review:
                keepForReview("The visit changed. Review the updated payment.")
            }
        } catch {
            if phonePaymentNeedsFreshReview(error) {
                keepForReview(phonePaymentError(error))
            } else {
                self.error = phonePaymentError(error)
                saving = false
            }
        }
    }

    private func keepForReview(_ message: String) {
        stale = true
        error = message
        saving = false
        reviewChanged(message)
    }
}

struct PhonePaymentDropInEditor: View {
    enum Action {
        case upgrade, noCharge
    }

    let practice: PhonePractice
    let payment: VisitDropInPayment
    let action: Action
    let didSave: (String) -> Void
    let reviewChanged: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @State private var clients: Set<UUID>
    @State private var guests: Int
    @State private var attempt: Attempt?
    @State private var saving = false
    @State private var stale = false
    @State private var error: String?

    private struct Attempt {
        let clients: Set<UUID>
        let guests: Int
        let id: UUID
    }

    init(practice: PhonePractice, payment: VisitDropInPayment, action: Action, didSave: @escaping (String) -> Void,
         reviewChanged: @escaping (String) -> Void) {
        self.practice = practice
        self.payment = payment
        self.action = action
        self.didSave = didSave
        self.reviewChanged = reviewChanged
        let compAll = payment.dropIns.count + payment.billableGuests == payment.complimentaryPlaces
        _clients = State(initialValue: compAll ? Set(payment.dropIns.map(\.id)) : [])
        _guests = State(initialValue: compAll ? payment.billableGuests : 0)
    }

    private var isUpgrade: Bool { action == .upgrade }
    private var canSave: Bool {
        !stale && !saving && (isUpgrade ? payment.upgrade != nil : clients.count + guests == payment.complimentaryPlaces)
    }

    var body: some View {
        NavigationStack {
            Form {
                if let base = payment.base {
                    Text(payment.used == nil ? "Use one prepaid \(base.people)-person session." :
                        "Keep the \(base.people)-person session already used.")
                }
                if isUpgrade, let upgrade = payment.upgrade {
                    upgradeSummary(upgrade)
                } else if !isUpgrade {
                    noChargeControls
                }
                if let error { Text(error).foregroundStyle(.secondary) }
            }
            .navigationTitle(isUpgrade ? "Review Upgrade" : "No Charge for Drop-in")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(stale ? "Close" : "Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                        .disabled(saving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(isUpgrade ? "Record Upgrade" : "Save No Charge", action: save)
                        .disabled(!canSave)
                        .accessibilityIdentifier("save-drop-in-payment")
                }
            }
        }
        .interactiveDismissDisabled(saving)
    }

    private func upgradeSummary(_ upgrade: VisitSessionUpgrade) -> some View {
        let quote = upgrade.quote
        return Section("Upgrade to \(quote.package.people) People") {
            LabeledContent("\(upgrade.base.people)-person rate", value: money(upgrade.baseRate, currency: quote.currency))
            LabeledContent("\(quote.package.people)-person rate", value: money(upgrade.fullRate, currency: quote.currency))
            if quote.includedTax > 0 {
                LabeledContent(quote.taxIncludedInPrice ? "Tax included" : "Sales tax",
                               value: money(quote.includedTax, currency: quote.currency))
            }
            LabeledContent("Upgrade total", value: money(quote.charge, currency: quote.currency))
                .fontWeight(.semibold)
        }
    }

    private var noChargeControls: some View {
        Section {
            ForEach(payment.dropIns) { person in
                Toggle(person.name, isOn: Binding(get: { clients.contains(person.id) }, set: { included in
                    if included { clients.insert(person.id) }
                    else { clients.remove(person.id) }
                }))
            }
            if payment.billableGuests > 0 {
                Stepper("Guests at no charge: \(guests)", value: $guests,
                        in: 0...min(payment.billableGuests, payment.complimentaryPlaces))
            }
        } header: {
            let quantity = payment.complimentaryPlaces
            Text(quantity == 1 ? "Choose 1 Drop-in" : "Choose \(quantity) Drop-ins")
        } footer: {
            Text("Attendance stays recorded for everyone who came.")
        }
        .disabled(stale)
    }

    private func money(_ amount: Int, currency: BillingCurrency) -> String {
        phonePurchaseMoney(amount, currency: currency, locale: locale)
    }

    private func save() {
        guard canSave else { return }
        saving = true
        let id = attempt.flatMap { $0.clients == clients && $0.guests == guests ? $0.id : nil } ?? UUID()
        attempt = Attempt(clients: clients, guests: guests, id: id)
        do {
            let choice: VisitDropInPayment.Choice = isUpgrade ? .upgrade : .noCharge(clients: clients, guests: guests)
            try practice.store.saveDropInPayment(choice, from: payment, id: id)
            let noCharge = payment.complimentaryPlaces == 1 ? "Drop-in marked as no charge." : "Drop-ins marked as no charge."
            didSave(isUpgrade ? "Upgrade recorded." : noCharge)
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
}
