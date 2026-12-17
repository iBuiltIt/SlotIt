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
    @State private var loadError: String?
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
                if let loadError {
                    Section {
                        Text(loadError)
                        Button("Try Again") { reload(message: notice) }
                    }
                }
                if let snapshot {
                    if snapshot.lines.isEmpty && loadError == nil {
                        Text("No payment is due for this visit.").foregroundStyle(.secondary)
                    }
                    let identities = phoneGroupIdentities(snapshot.profiles)
                    ForEach(snapshot.lines) { line in
                        paymentSection(line, detail: identities[line.account.id])
                    }
                } else if loadError == nil {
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
                PhonePaymentPurchaseEditor(practice: practice, source: source, onPurchaseEdit: onPurchaseEdit,
                                           didSave: { message in
                                               if case .record(let line, _) = source { applyPurchasedSession(line) }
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
                Text(line.accountDescription(for: appointment)).font(.subheadline).foregroundStyle(.secondary)
                Text(line.creditDescription(locale: locale))
                if let guests = line.noChargeGuestDescription {
                    Text(guests)
                        .foregroundStyle(.secondary)
                }
            }
            if !line.paymentOnHold && (line.status == .needsPayment || line.status == .overage) {
                paymentActions(line)
                    .disabled(loadError != nil || refreshing || confirmationSaving)
            }
        } header: {
            Text(line.name)
        }
    }

    @ViewBuilder
    private func paymentActions(_ line: VisitPaymentLine) -> some View {
        if let settlement = line.settlement {
            Button("Apply Prepaid Session") {
                confirmation = Confirmation(payer: line.name, text: line.creditDescription(locale: locale, context: .confirmation),
                                            settlement: settlement, waiver: false)
            }
            .accessibilityLabel("Apply Prepaid Session for \(line.name)")
            .accessibilityIdentifier("apply-prepaid-session")
        } else if line.canRecordPurchase {
            Button("Record Purchase…") { openPurchase(for: line) }
                .accessibilityLabel("Record Purchase for \(line.name)")
        }
        if let waiver = line.waiver, line.dropInPayment?.base == nil {
            Button("Waive Overage…") {
                confirmation = Confirmation(payer: line.name, text: line.waiverDescription, settlement: .overage(waiver), waiver: true)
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

    private func openPurchase(for line: VisitPaymentLine) {
        do {
            let current = try practice.store.reviewVisitPayment(for: appointment)
            guard let payment = current.first(where: { $0.matchesReview(line) }), payment.canRecordPurchase else {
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

    private func applyPurchasedSession(_ line: VisitPaymentLine) {
        let outcome = VisitPurchaseApplication.finish(line, read: {
            try practice.store.reviewVisitPayment(for: appointment)
        }, apply: { try apply($0, operationID: UUID()) })
        didSave()
        if outcome == .complete { dismiss() }
        else { reload(message: outcome.message) }
    }

    private func apply(_ settlement: VisitPaymentLine.Settlement, operationID: UUID) throws {
        switch settlement {
        case .solo(let preview):
            try practice.store.correctAttendance(appointmentID: preview.appointmentID, expectedHeads: preview.outcomeHeads,
                replacement: preview.replacement, note: "Applied prepaid session", expectedBookingHeads: preview.bookingHeads,
                expectedImpact: preview.impact, id: operationID)
        case .shared(let session, let preview):
            if case .review = try practice.store.saveGroupAttendance(preview, in: session, id: operationID) {
                throw VisitDropInPaymentError.reviewChanged
            }
        case .overage(let preview):
            try practice.store.saveGroupOverages(preview)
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
            loadError = nil
            refreshing = false
        } catch {
            guard !Task.isCancelled, attempt == request else { return }
            loadError = phonePaymentError(error)
            snapshot = nil
            refreshing = false
        }
    }

    private func settle(_ action: Confirmation) {
        guard loadError == nil, !refreshing, !confirmationSaving else { return }
        confirmationSaving = true
        defer { confirmationSaving = false }
        do {
            try apply(action.settlement, operationID: action.operationID)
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
