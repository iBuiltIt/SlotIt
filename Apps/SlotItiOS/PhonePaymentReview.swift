import SlotItDomain
import SlotItStore
import SwiftUI

struct PhonePaymentReview: View {
    let practice: PhonePractice
    let appointment: Appointment
    let onPurchaseEdit: (PhonePurchaseEditReceipt) -> Void
    let didSave: () -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @Environment(\.scenePhase) private var scenePhase
    @State private var snapshot: Snapshot?
    @State private var presented: Sheet?
    @State private var confirmation: Confirmation?
    @State private var confirmationSaving = false
    @State private var refreshing = false
    @State private var loadFailed = false
    @State private var request = 0
    @State private var notice: String?
    @State private var error: String?

    private struct Snapshot: Sendable {
        let lines: [VisitPaymentLine]
        let profiles: [ClientProfile]
    }

    private struct Sheet: Identifiable {
        enum Content {
            case purchase(PhonePaymentPurchaseSource)
            case payer(VisitPaymentLine)
            case dropIn(VisitDropInPayment, PhonePaymentDropInEditor.Action)
        }

        let id = UUID()
        let content: Content
    }

    private struct Confirmation {
        let payer: String
        let text: String
        let settlement: VisitPaymentLine.Settlement
        let waiver: Bool
        let operationID = UUID()
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text(appointment.displayName).font(.headline)
                    Text(visitTime).foregroundStyle(.secondary)
                }
                if let notice { Text(notice).foregroundStyle(.secondary) }
                if loadFailed {
                    Section {
                        Button("Try Again") { reload() }
                    }
                }
                if let snapshot {
                    if snapshot.lines.isEmpty && !loadFailed {
                        Text("No payment is due for this visit.").foregroundStyle(.secondary)
                    }
                    let identities = phoneGroupIdentities(snapshot.profiles)
                    ForEach(snapshot.lines) { line in
                        paymentSection(line, detail: identities[line.account.id])
                    }
                } else if !loadFailed {
                    ProgressView("Checking payment")
                }
            }
            .navigationTitle("Review Payment")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
                }
            }
        }
        .task(id: request) { await load() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { reload(message: notice) }
        }
        .sheet(item: $presented, onDismiss: { reload(message: notice) }) { sheet in
            switch sheet.content {
            case .purchase(let source):
                PhonePaymentPurchaseEditor(practice: practice, appointment: appointment, source: source, onPurchaseEdit: onPurchaseEdit,
                                           didSave: { message in
                                               if case .record(let line, _) = source { applyPurchasedSession(line, fallback: message) }
                                               else { changed(message) }
                                           }, reviewChanged: reload)
            case .payer(let line):
                PhonePaymentPayerEditor(practice: practice, line: line, profiles: snapshot?.profiles ?? [],
                                        didSave: changed, reviewChanged: reload)
            case .dropIn(let payment, let action):
                PhonePaymentDropInEditor(practice: practice, payment: payment, action: action,
                                         didSave: changed, reviewChanged: reload)
            }
        }
        .alert(confirmation?.waiver == true ? "Waive overage?" : "Apply prepaid session?", isPresented: Binding(
            get: { confirmation != nil }, set: { if !$0 { confirmation = nil } }
        ), presenting: confirmation) { action in
            Button("Cancel", role: .cancel) {}
            Button(action.waiver ? "Waive Overage" : "Apply Session") { settle(action) }
                .disabled(confirmationSaving)
        } message: { action in
            Text(action.text)
        }
        .alert("Couldn’t update the payment", isPresented: Binding(
            get: { error != nil }, set: { if !$0 { error = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(error ?? "")
        }
    }

    private var visitTime: String {
        let timeZone = appointment.time.zone
        let format = Date.FormatStyle(calendar: practice.calendar, timeZone: timeZone)
            .weekday(.abbreviated).month(.abbreviated).day().hour().minute()
        return "\(appointment.time.start.formatted(format)) · \(appointment.time.duration) minutes"
    }

    private func paymentSection(_ line: VisitPaymentLine, detail: String?) -> some View {
        Section {
            VStack(alignment: .leading, spacing: 6) {
                if let detail {
                    Text(detail).font(.caption).foregroundStyle(.secondary)
                }
                Text(accountDescription(line)).font(.subheadline).foregroundStyle(.secondary)
                Text(creditDescription(line))
                if line.noChargeGuests > 0 {
                    Text(line.noChargeGuests == 1 ? "1 guest attended at no charge." :
                            "\(line.noChargeGuests) guests attended at no charge.")
                        .foregroundStyle(.secondary)
                }
            }
            if line.status == .needsPayment || line.status == .overage {
                paymentActions(line)
                    .disabled(loadFailed || refreshing || confirmationSaving)
            }
        } header: {
            Text(line.name)
        }
    }

    @ViewBuilder
    private func paymentActions(_ line: VisitPaymentLine) -> some View {
        if let settlement = line.settlement {
            Button("Apply Prepaid Session") {
                confirmation = Confirmation(payer: line.name, text: creditDescription(line),
                                            settlement: settlement, waiver: false)
            }
            .accessibilityLabel("Apply Prepaid Session for \(line.name)")
            .accessibilityIdentifier("apply-prepaid-session")
        } else if !line.requiresPayer && line.dropInPayment == nil {
            Button("Record Purchase…") { openPurchase(for: line) }
                .accessibilityLabel("Record Purchase for \(line.name)")
        }
        if let waiver = line.waiver, line.dropInPayment?.base == nil {
            Button("Waive Overage…") {
                let text = line.used.map { "Keep the session already used from \(phonePurchasePackageLabel($0))." }
                    ?? "Close the overage for this visit."
                confirmation = Confirmation(payer: line.name, text: text, settlement: .overage(waiver), waiver: true)
            }
        }
        if !line.alternatePayers.isEmpty {
            Button(line.requiresPayer ? "Choose Payer…" : "Change Payer…") {
                presented = Sheet(content: .payer(line))
            }
        }
        if let payment = line.dropInPayment {
            if payment.upgrade != nil {
                Button("Upgrade to \(payment.required.people) People…") {
                    presented = Sheet(content: .dropIn(payment, .upgrade))
                }
            }
            Button("Buy & Apply \(payment.required.people)-Person Session…") {
                presented = Sheet(content: .purchase(.apply(payment)))
            }
            if payment.base != nil {
                Button("No Charge for Drop-in…") {
                    presented = Sheet(content: .dropIn(payment, .noCharge))
                }
            }
        }
    }

    private func accountDescription(_ line: VisitPaymentLine) -> String {
        let title: String
        switch line.account {
        case .group, .groupBuyer: title = "Group visit"
        case .personal: title = line.isHost && appointment.group != nil ? "Group visit" : "Personal balance"
        }
        guard line.status != .noCharge else { return title }
        let count = line.required.people
        let length = line.required.duration == appointment.time.duration ? "" : " · \(line.required.duration) min charged"
        return "\(title) · \(count) \(count == 1 ? "person" : "people") billed\(length)"
    }

    private func creditDescription(_ line: VisitPaymentLine) -> String {
        let available = line.available.map { package in
            let label = phonePurchasePackageLabel(package)
            return line.availableOwnerName.map { "\($0)’s \(label) package" } ?? label
        }
        let used = line.used.map { phonePurchasePackageLabel($0) }
        switch line.status {
        case .noCharge: return "No charge."
        case .waived:
            return used.map { "Overage waived. Used 1 session from \($0)." } ?? "Overage waived."
        case .covered:
            if let upgrade = line.upgrade {
                let total = phonePurchaseMoney(upgrade.quote.charge, currency: upgrade.quote.currency, locale: locale)
                return "Used one \(upgrade.base.people)-person session and recorded a \(total) upgrade."
            }
            return used.map { "Used 1 session from \($0)." } ?? "Payment applied."
        case .needsPayment:
            if line.requiresPayer { return "Choose who pays for this visit." }
            if available == nil, let base = line.dropInPayment?.base {
                return "No prepaid session covers the full visit. A \(base.people)-person session is available."
            }
            return available.map { "Use 1 session from \($0)." } ?? "No eligible prepaid sessions."
        case .overage:
            guard let used else { return "Overage needs review." }
            if let available { return "Return 1 session to \(used) and use 1 from \(available)." }
            return "Used 1 session from \(used). No prepaid session covers the full visit."
        }
    }

    private func openPurchase(for line: VisitPaymentLine) {
        do {
            let current = try practice.store.reviewVisitPayment(for: appointment)
            guard let payment = current.first(where: { $0.id == line.id }), !payment.requiresPayer,
                  payment.status == .needsPayment || payment.status == .overage else {
                reload(message: "The payer or payment changed. Review this visit again.")
                return
            }
            let offer = try practice.store.packagePurchaseOffer(for: payment.account)
            presented = Sheet(content: .purchase(.record(payment, offer)))
        } catch {
            if phonePaymentNeedsFreshReview(error) {
                reload(message: phonePaymentError(error))
            } else {
                self.error = phonePaymentError(error)
            }
        }
    }

    private func applyPurchasedSession(_ line: VisitPaymentLine, fallback: String) {
        didSave()
        do {
            let updated = try practice.store.reviewVisitPayment(for: appointment)
            guard let current = updated.first(where: { $0.account == line.account && $0.isHost == line.isHost }),
                  let settlement = current.settlement else {
                reload(message: fallback)
                return
            }
            switch settlement {
            case .solo(let preview):
                try practice.store.correctAttendance(appointmentID: preview.appointmentID, expectedHeads: preview.outcomeHeads,
                    replacement: preview.replacement, note: "Applied prepaid session", expectedBookingHeads: preview.bookingHeads,
                    expectedImpact: preview.impact, id: UUID())
            case .shared(let session, let preview):
                if case .review = try practice.store.saveGroupAttendance(preview, in: session, id: UUID()) {
                    reload(message: "The available sessions changed. Review the updated payment.")
                    return
                }
            case .overage(let preview):
                try practice.store.saveGroupOverages(preview)
            }
            let after = try practice.store.reviewVisitPayment(for: appointment)
            if after.allSatisfy({ $0.status != .needsPayment && $0.status != .overage }) {
                dismiss()
            } else {
                changed("Purchase recorded and 1 session applied to this visit.")
            }
        } catch {
            reload(message: fallback)
        }
    }

    private func changed(_ message: String) {
        didSave()
        reload(message: message)
    }

    private func reload(message: String? = nil) {
        notice = message
        refreshing = true
        request += 1
    }

    private func load() async {
        let appointment = appointment
        let attempt = request
        do {
            let current = try await practice.reader.read { store in
                let lines = try store.reviewVisitPayment(for: appointment)
                return Snapshot(lines: lines, profiles: (try? store.clientProfiles()) ?? [])
            }
            guard !Task.isCancelled, attempt == request else { return }
            snapshot = current
            loadFailed = false
            refreshing = false
        } catch {
            guard !Task.isCancelled, attempt == request else { return }
            notice = phonePaymentError(error)
            loadFailed = true
            refreshing = false
        }
    }

    private func settle(_ action: Confirmation) {
        guard !loadFailed, !refreshing, !confirmationSaving else { return }
        confirmationSaving = true
        defer { confirmationSaving = false }
        do {
            switch action.settlement {
            case .solo(let preview):
                try practice.store.correctAttendance(appointmentID: preview.appointmentID, expectedHeads: preview.outcomeHeads,
                    replacement: preview.replacement, note: "Applied prepaid session", expectedBookingHeads: preview.bookingHeads,
                    expectedImpact: preview.impact, id: action.operationID)
            case .shared(let session, let preview):
                if case .review = try practice.store.saveGroupAttendance(preview, in: session, id: action.operationID) {
                    reload(message: "The available sessions changed. Review the updated payment.")
                    return
                }
            case .overage(let preview):
                try practice.store.saveGroupOverages(preview)
            }
            changed(action.waiver ? "Overage waived for \(action.payer)." : "Prepaid session applied for \(action.payer).")
        } catch {
            if phonePaymentNeedsFreshReview(error) {
                reload(message: phonePaymentError(error))
            } else {
                self.error = phonePaymentError(error)
            }
        }
    }
}

func phonePaymentNeedsFreshReview(_ error: Error) -> Bool {
    if error is PracticeRevisionConflict { return true }
    switch error as? AttendanceError {
    case .appointmentNotEligible, .outcomeNeedsReview, .outcomeChanged, .billingTermsNeedReview:
        return true
    default:
        return (error as? BookingError) == .appointmentChanged ||
            (error as? VisitDropInPaymentError) == .reviewChanged || (error as? ClientGroupError) == .groupChanged
    }
}

func phonePaymentError(_ error: Error) -> String {
    if let conflict = error as? PracticeRevisionConflict { return conflict.localizedDescription }
    return switch error as? AttendanceError {
    case .appointmentNotEligible: "Payment review is unavailable for this visit."
    case .outcomeNeedsReview: "Resolve the visit’s attendance before changing its payment."
    case .billingTermsNeedReview: "Review Pricing Settings before changing the payment."
    default: phonePaymentNeedsFreshReview(error) ? "The visit, prices, or available sessions changed. Review payment again." : "Try again."
    }
}
