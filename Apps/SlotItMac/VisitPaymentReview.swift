import SwiftUI
import SlotItDomain
import SlotItStore

private enum DropInPaymentAction: Hashable {
    case upgrade, purchase, noCharge
}

struct VisitPaymentReview: View {
    let practice: CalendarPractice
    let appointment: Appointment

    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @State private var lines: [VisitPaymentLine] = []
    @State private var purchase: PurchaseRequest?
    @State private var waiver: VisitPaymentLine?
    @State private var reassign: VisitPaymentLine?
    @State private var dropInAction: DropInRequest?
    @State private var loading = true
    @State private var loadError: String?
    @State private var notice: String?
    @State private var error: String?
    @State private var requestID = UUID()

    private struct PurchaseRequest: Identifiable {
        let line: VisitPaymentLine
        let offer: GroupPurchaseOffer
        var id: VisitPaymentLine.ID { line.id }
    }

    private struct DropInRequest: Identifiable {
        let action: DropInPaymentAction
        let payment: VisitDropInPayment
        var id: DropInPaymentAction { action }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Review Payment").font(.headline).accessibilityAddTraits(.isHeader)
            let format = Date.FormatStyle(calendar: practice.calendar, timeZone: appointment.time.zone)
            Text(appointment.displayName).lineLimit(2)
            Text("\(appointment.time.start.formatted(format.weekday(.abbreviated).month(.abbreviated).day().hour().minute())) · \(appointment.time.duration) minutes")
                .foregroundStyle(.secondary)
            if loading {
                ProgressView("Checking payment…")
            } else if let loadError {
                Text(loadError)
                Button("Try Again") { load(message: notice) }
            } else if lines.isEmpty {
                Text("There’s no payment to apply to this visit.").foregroundStyle(.secondary)
            } else {
                ViewThatFits(in: .vertical) {
                    paymentLines
                    ScrollView { paymentLines }
                }
                .frame(maxHeight: 325)
            }
            if let notice {
                Text(notice).font(.callout).foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(22)
        .frame(width: 510)
        .task { load() }
        .sheet(item: $purchase, onDismiss: { load(message: notice) }) { request in
            GroupPurchaseEditor(practice: practice, account: request.line.account, offer: request.offer,
                                paymentLine: request.line) {
                applyPurchasedSession(for: request.line)
            }
        }
        .sheet(item: $dropInAction, onDismiss: { load(message: notice) }) { request in
            if request.action == .purchase {
                GroupPurchaseEditor(practice: practice, dropInPayment: request.payment) {
                    load(message: "Purchase recorded and 1 session applied to this visit.")
                }
            } else {
                DropInPaymentEditor(action: request.action, payment: request.payment, practice: practice) {
                    let freebie = request.payment.complimentaryPlaces == 1
                        ? "Drop-in marked as no charge." : "Drop-ins marked as no charge."
                    load(message: request.action == .upgrade ? "Upgrade recorded." : freebie)
                }
            }
        }
        .sheet(item: $reassign) { line in
            ChangeVisitPayer(practice: practice, line: line) { message in load(message: message) }
        }
        .alert("Waive Overage?", isPresented: Binding(get: { waiver != nil }, set: { if !$0 { waiver = nil } }),
               presenting: waiver) { line in
            Button("Cancel", role: .cancel) {}
            Button("Waive Overage") { if let preview = line.waiver { settle(.overage(preview)) } }
        } message: { line in
            Text(line.waiverDescription)
        }
        .saveError($error)
    }

    private var paymentLines: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(lines) { line in
                if line.id != lines.first?.id { Divider() }
                paymentRow(line)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func paymentRow(_ line: VisitPaymentLine) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(line.name).font(.subheadline.weight(.semibold))
            if case .personal(let id) = line.account, let details = practice.clientSidebarDetails[id] {
                Text(details).font(.caption).foregroundStyle(.secondary)
            }
            Text(line.accountDescription(for: appointment)).font(.callout).foregroundStyle(.secondary)
            Text(line.creditDescription(locale: locale)).fixedSize(horizontal: false, vertical: true)
            if !line.paymentOnHold && (line.status == .needsPayment || line.status == .overage) {
                HStack {
                    if let settlement = line.settlement {
                        Button("Apply Prepaid Session") { settle(settlement) }
                            .accessibilityLabel("Apply Prepaid Session for \(line.name)")
                    } else if line.canRecordPurchase {
                        Button("Record Purchase…") { openPurchase(for: line) }
                            .accessibilityLabel("Record Purchase for \(line.name)")
                    }
                    if line.waiver != nil && line.dropInPayment?.base == nil {
                        Button("Waive Overage…") { waiver = line }
                    }
                    if !line.alternatePayers.isEmpty {
                        Button(line.requiresPayer ? "Choose Payer…" : "Change Payer…") { reassign = line }
                    }
                }
            }
            if let payment = line.dropInPayment {
                VStack(alignment: .leading, spacing: 6) {
                    if payment.upgrade != nil {
                        Button("Upgrade to \(payment.required.people) People…") { open(.upgrade, payment: payment) }
                    }
                    Button("Buy & Apply \(payment.required.people)-Person Session…") { open(.purchase, payment: payment) }
                    if payment.base != nil {
                        Button("No Charge for Drop-in…") { open(.noCharge, payment: payment) }
                    }
                }
            }
            if let guests = line.noChargeGuestDescription {
                Text(guests)
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
    }

    private func open(_ action: DropInPaymentAction, payment: VisitDropInPayment) {
        dropInAction = DropInRequest(action: action, payment: payment)
    }

    private func openPurchase(for line: VisitPaymentLine) {
        do {
            let current = try practice.store.reviewVisitPayment(for: appointment)
            guard let currentLine = current.first(where: { $0.matchesReview(line) }), currentLine.canRecordPurchase else {
                load(message: "The payment changed. Review the visit before recording a purchase.")
                return
            }
            purchase = PurchaseRequest(line: currentLine, offer: try practice.store.packagePurchaseOffer(for: currentLine.account))
        } catch {
            self.error = "SlotIt couldn’t open pricing for \(line.name). Try again."
        }
    }

    private func load(message: String? = nil) {
        notice = message
        do {
            lines = try practice.store.reviewVisitPayment(for: appointment)
            loadError = nil
        } catch {
            lines = []
            loadError = saveMessage(error)
        }
        loading = false
    }

    private func applyPurchasedSession(for line: VisitPaymentLine) {
        let outcome = VisitPurchaseApplication.finish(line, read: {
            try practice.store.reviewVisitPayment(for: appointment)
        }, apply: apply)
        if outcome == .complete { dismiss() }
        else { load(message: outcome.message) }
    }

    private func apply(_ settlement: VisitPaymentLine.Settlement) throws {
        switch settlement {
        case .solo(let preview):
            try practice.correctAttendance(preview, id: requestID)
        case .shared(let session, let preview):
            if case .review = try practice.saveGroupAttendance(preview, in: session, id: requestID) {
                throw VisitDropInPaymentError.reviewChanged
            }
        case .overage(let preview):
            try practice.saveGroupOverages(preview)
        }
        requestID = UUID()
    }

    private func settle(_ settlement: VisitPaymentLine.Settlement) {
        do {
            try apply(settlement)
            load()
        } catch VisitDropInPaymentError.reviewChanged {
            load(message: "The available sessions changed. Review the updated payment.")
        } catch AttendanceError.outcomeNeedsReview {
            load()
        } catch AttendanceError.outcomeChanged {
            load(message: "The visit or its sessions changed. Review the updated payment.")
        } catch BookingError.appointmentChanged {
            load(message: "The visit changed. Review the updated payment.")
        } catch {
            self.error = saveMessage(error)
        }
    }
}

private struct DropInPaymentEditor: View {
    let action: DropInPaymentAction
    let payment: VisitDropInPayment
    let practice: CalendarPractice
    let onSave: () -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @State private var selected: Set<UUID>
    @State private var guests: Int
    @State private var requestID = UUID()
    @State private var error: String?

    init(action: DropInPaymentAction, payment: VisitDropInPayment, practice: CalendarPractice, onSave: @escaping () -> Void) {
        self.action = action
        self.payment = payment
        self.practice = practice
        self.onSave = onSave
        let compAll = payment.dropIns.count + payment.billableGuests == payment.complimentaryPlaces
        _selected = State(initialValue: compAll ? Set(payment.dropIns.map(\.id)) : [])
        _guests = State(initialValue: compAll ? payment.billableGuests : 0)
    }

    private var isUpgrade: Bool { action == .upgrade }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(isUpgrade ? "Upgrade to \(payment.required.people) People" : "No Charge for Drop-in")
                .font(.headline).accessibilityAddTraits(.isHeader)
            if let base = payment.base {
                Text(payment.used == nil ? "Use one prepaid \(base.people)-person session."
                    : "Keep the \(base.people)-person session already used.")
            }
            if isUpgrade, let upgrade = payment.upgrade {
                upgradeAmounts(upgrade)
            } else {
                freebieSelection
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(isUpgrade ? "Record Upgrade" : "Save No Charge", action: save)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!isUpgrade && selected.count + guests != payment.complimentaryPlaces)
            }
        }
        .padding(22)
        .frame(width: 400)
        .saveError($error)
    }

    private func upgradeAmounts(_ upgrade: VisitSessionUpgrade) -> some View {
        let quote = upgrade.quote
        return VStack(alignment: .leading, spacing: 6) {
            LabeledContent("\(upgrade.base.people)-person rate", value: currencyAmount(upgrade.baseRate, in: quote.currency, locale: locale))
            LabeledContent("\(quote.package.people)-person rate", value: currencyAmount(upgrade.fullRate, in: quote.currency, locale: locale))
            if quote.includedTax > 0 {
                LabeledContent(quote.taxIncludedInPrice ? "Tax included" : "Tax",
                               value: currencyAmount(quote.includedTax, in: quote.currency, locale: locale))
            }
            LabeledContent("Upgrade total", value: currencyAmount(quote.charge, in: quote.currency, locale: locale))
                .fontWeight(.semibold)
        }
    }

    private var freebieSelection: some View {
        let places = payment.complimentaryPlaces
        return VStack(alignment: .leading, spacing: 6) {
            Text(places == 1 ? "Choose 1 drop-in to include at no charge." : "Choose \(places) drop-ins to include at no charge.")
                .foregroundStyle(.secondary)
            ViewThatFits(in: .vertical) {
                dropInToggles
                ScrollView { dropInToggles }
            }
            .frame(maxHeight: 180)
        }
    }

    private var dropInToggles: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(payment.dropIns) { dropIn in
                Toggle(dropIn.name, isOn: Binding(get: { selected.contains(dropIn.id) }, set: {
                    if $0 { selected.insert(dropIn.id) } else { selected.remove(dropIn.id) }
                }))
            }
            if payment.billableGuests > 0 {
                Stepper("Guests at no charge: \(guests)", value: $guests,
                        in: 0...min(payment.billableGuests, payment.complimentaryPlaces))
            }
        }
    }

    private func save() {
        do {
            let choice: VisitDropInPayment.Choice = isUpgrade ? .upgrade : .noCharge(clients: selected, guests: guests)
            try practice.saveDropInPayment(choice, from: payment, id: requestID)
            onSave()
            dismiss()
        } catch {
            self.error = saveMessage(error)
        }
    }
}

private struct ChangeVisitPayer: View {
    let practice: CalendarPractice
    let line: VisitPaymentLine
    let onSave: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var payerID: UUID?
    @State private var requestID = UUID()
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Change Payer").font(.headline).accessibilityAddTraits(.isHeader)
            LabeledContent("Current payer", value: line.name)
            Picker("New payer", selection: $payerID) {
                Text("Choose a member").tag(nil as UUID?)
                ForEach(line.alternatePayers) { client in
                    let detail = practice.clientSidebarDetails[client.id]
                    Text(detail.map { "\(client.name) (\($0))" } ?? client.name).tag(Optional(client.id))
                }
            }
            Text("Move the unpaid \(line.required.label) charge for this visit.")
                .foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Change Payer", action: save).keyboardShortcut(.defaultAction).disabled(payerID == nil)
            }
        }
        .padding(22)
        .frame(width: 420)
        .saveError($error)
    }

    private func save() {
        guard let payerID, let session = line.payerChangeSession else { return }
        do {
            let preview = try practice.store.previewGroupPayerChange(to: payerID, in: session)
            switch try practice.saveGroupAttendance(preview, in: session, id: requestID) {
            case .recorded:
                onSave("Payer changed. Review the available credit for this visit.")
            case .review:
                onSave("The visit changed. Review the updated payment.")
            }
            dismiss()
        } catch AttendanceError.outcomeChanged {
            onSave("The visit changed. Review the updated payment.")
            dismiss()
        } catch {
            self.error = saveMessage(error)
        }
    }
}
