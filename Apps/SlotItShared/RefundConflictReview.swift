import SlotItDomain
import SlotItStore
import SwiftUI

func refundConflictReceiptIDs(in entries: [SessionLogEntry], store: PracticeStore) -> Set<UUID> {
    let receipts = entries.compactMap { entry -> UUID? in
        guard case .purchase = entry.activity, case .transaction(let id) = entry.id else { return nil }
        return id
    }
    guard let first = receipts.first, let review = try? store.reviewRefundConflict(purchaseID: first),
          review.needsResolution else { return [] }
    let disputed = Set(review.choices.lazy.filter { !review.appliedIDs.contains($0.id) }.map(\.refund.purchaseID))
        .intersection(receipts)
    return disputed.isEmpty ? [first] : disputed
}

struct RefundConflictReview: View {
    let store: PracticeStore
    let reader: PracticeReader
    let purchaseID: UUID
    let onResolved: () -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @Environment(\.scenePhase) private var scenePhase
    @State private var review: RefundConflictReviewState?
    @State private var selected: Set<UUID> = []
    @State private var attempt = 0
    @State private var checking = false
    @State private var unavailable = false
    @State private var saving = false
    @State private var confirmation: Confirmation?
    @State private var notice: String?
    @State private var error: String?

    private struct Confirmation {
        let review: RefundConflictReviewState
        let keeping: Set<UUID>
    }

    var body: some View {
        NavigationStack {
            List {
                if let notice { Text(notice).foregroundStyle(.secondary) }
                if unavailable { Button("Try Again") { reload() } }
                if let review {
                    content(review)
                } else if !unavailable {
                    ProgressView("Checking refund records")
                }
            }
            .navigationTitle("Review Refund Conflict")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
                }
                if let review, review.needsResolution {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Save Refund Choices") {
                            confirmation = Confirmation(review: review, keeping: review.appliedIDs.union(selected))
                        }
                            .disabled(!canSave(review))
                            .accessibilityIdentifier("save-refund-conflict")
                    }
                }
            }
        }
        .conflictSheetSize()
        .task(id: attempt) { await load() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { reload(message: notice) }
        }
        .alert("Save these refund choices?", isPresented: Binding(
            get: { confirmation != nil }, set: { if !$0 { confirmation = nil } }
        ), presenting: confirmation) { confirmed in
            Button("Cancel", role: .cancel) {}
            Button("Save Choices") { save(confirmed) }
        } message: { confirmed in
            Text(confirmationMessage(confirmed))
        }
        .alert("Couldn’t save the refund choices", isPresented: Binding(
            get: { error != nil }, set: { if !$0 { error = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(error ?? "")
        }
    }

    @ViewBuilder
    private func content(_ review: RefundConflictReviewState) -> some View {
        Section {
            Text(review.clientName).font(.headline)
            LabeledContent("Selected receipt", value: receiptLabel(review.purchase, zone: review.timeZone))
        }
        if review.hasPendingOperations {
            Section {
                Text("Waiting for related refunds or payment records. Check again before choosing which refunds to keep.")
                Button("Check Again") { reload() }
            }
        } else if !review.needsResolution {
            ContentUnavailableView("No refund conflict to review", systemImage: "checkmark.circle")
        }
        let applied = review.choices.filter { review.appliedIDs.contains($0.id) }
        if !applied.isEmpty {
            Section("Already Applied") {
                ForEach(applied) { choice in
                    refundDetails(choice, in: review)
                }
            }
        }
        if review.needsResolution {
            Section {
                ForEach(pending(review)) { choice in
                    VStack(alignment: .leading, spacing: 8) {
                        Toggle(isOn: keepChoice(choice)) {
                            Label("Keep refund", systemImage: "arrow.uturn.backward.circle")
                                .font(.headline)
                        }
                        .disabled(!canChoose(review))
                        .accessibilityLabel("Keep \(refundLabel(choice.refund, currency: choice.receipt.currency))")
                        .accessibilityHint("Recorded \(recordedTime(choice, zone: review.timeZone))")
                        .accessibilityIdentifier("keep-refund-\(choice.id.uuidString)")
                        refundDetails(choice, in: review)
                    }
                }
            } header: {
                Text("Refunds to Review")
            } footer: {
                Text("Choose which recorded refunds to keep. The ledger keeps the refunds already applied to this account.")
            }
            Section("Effect on the Account") {
                LabeledContent("Additional refunded sessions", value: sessions(additionalSessions(review)))
                LabeledContent("Additional amount recorded", value: money(additionalAmount(review), code: review.purchase.currency))
                LabeledContent("Sessions left", value: sessionBalance(remainingQuarterUnits(review)))
                if additionalSessions(review) > 0 && remainingQuarterUnits(review) < 0 {
                    Text("Choose fewer refunds to stay within the available sessions.").foregroundStyle(.orange)
                }
            }
        }
    }

    private func refundDetails(_ choice: RefundConflictReviewState.Choice, in review: RefundConflictReviewState) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(refundLabel(choice.refund, currency: choice.receipt.currency))
                .fontWeight(.medium)
            Text("Refund dated \(civilDate(choice.refund.date, zone: review.timeZone))")
            Text(choice.refund.purchaseID == review.purchaseID
                 ? "Selected receipt" : "Receipt \(receiptLabel(choice.receipt, zone: review.timeZone))")
            Text("Recorded \(recordedTime(choice, zone: review.timeZone))").foregroundStyle(.secondary)
            if let note = choice.refund.note, !note.isEmpty { Text(note) }
        }
        .font(.subheadline)
        .accessibilityElement(children: .combine)
    }

    private func keepChoice(_ choice: RefundConflictReviewState.Choice) -> Binding<Bool> {
        Binding(get: { selected.contains(choice.id) }, set: { keep in
            if keep { selected.insert(choice.id) }
            else { selected.remove(choice.id) }
        })
    }

    private func pending(_ review: RefundConflictReviewState) -> [RefundConflictReviewState.Choice] {
        review.choices.filter { !review.appliedIDs.contains($0.id) }
    }

    private func canChoose(_ review: RefundConflictReviewState) -> Bool {
        review.needsResolution && !review.hasPendingOperations && !checking && !saving && !unavailable
    }

    private func canSave(_ review: RefundConflictReviewState) -> Bool {
        canChoose(review) && !review.headIDs.isEmpty &&
            review.appliedIDs.isSubset(of: Set(review.choices.map(\.id))) &&
            selected.isSubset(of: Set(pending(review).map(\.id))) &&
            (additionalSessions(review) == 0 || remainingQuarterUnits(review) >= 0)
    }

    private func additionalSessions(_ review: RefundConflictReviewState) -> Int {
        pending(review).filter { selected.contains($0.id) }.reduce(0) { $0 + $1.refund.sessions }
    }

    private func additionalAmount(_ review: RefundConflictReviewState) -> Int {
        pending(review).filter { selected.contains($0.id) }.reduce(0) { $0 + $1.refund.amount }
    }

    private func remainingQuarterUnits(_ review: RefundConflictReviewState) -> Int {
        review.remainingQuarterUnits - 4 * additionalSessions(review)
    }

    private func confirmationMessage(_ confirmed: Confirmation) -> String {
        let kept = confirmed.keeping.subtracting(confirmed.review.appliedIDs).count
        let setAside = pending(confirmed.review).count - kept
        let setAsideText = setAside == 1 ? "Set aside 1 refund." : "Set aside \(setAside) refunds."
        let keptText = kept == 1 ? "Keep 1 refund under review." : "Keep \(kept) refunds under review."
        return "\(keptText) \(setAsideText) Previously applied refunds stay in the ledger."
    }

    private func sessionBalance(_ quarterUnits: Int) -> String {
        (Decimal(quarterUnits) / 4).formatted(.number.precision(.fractionLength(0...2)).locale(locale))
    }

    private func sessions(_ quantity: Int) -> String { quantity == 1 ? "1 session" : "\(quantity) sessions" }

    private func money(_ amount: Int, code: String) -> String {
        BillingCurrency.canadianDollar.amount(amount).formatted(.currency(code: code).locale(locale))
    }

    private func refundLabel(_ refund: SessionRefund, currency: String) -> String {
        "\(sessions(refund.sessions)) · \(money(refund.amount, code: currency))"
    }

    private func receiptLabel(_ receipt: SessionPurchase, zone: TimeZone) -> String {
        "\(civilDate(receipt.date, zone: zone)) · \(sessions(receipt.sessions)) · \(money(receipt.amount, code: receipt.currency))"
    }

    private func civilDate(_ value: String, zone: TimeZone) -> String {
        guard let date = try? AppointmentTime(civilDate: value, minuteOfDay: 720, zone: zone, duration: 1).start else { return value }
        return date.formatted(Date.FormatStyle(locale: locale, timeZone: zone).month(.abbreviated).day().year())
    }

    private func recordedTime(_ choice: RefundConflictReviewState.Choice, zone: TimeZone) -> String {
        choice.recordedAt.formatted(Date.FormatStyle(locale: locale, timeZone: zone).month(.abbreviated).day().hour().minute())
    }

    private func reload(message: String? = nil) {
        notice = message
        checking = true
        attempt += 1
    }

    private func load() async {
        let id = purchaseID
        let generation = attempt
        do {
            let current = try await reader.read { try $0.reviewRefundConflict(purchaseID: id) }
            guard !Task.isCancelled, generation == attempt else { return }
            if current != review {
                selected = []
                confirmation = nil
            }
            review = current
            unavailable = false
            checking = false
        } catch {
            guard !Task.isCancelled, generation == attempt else { return }
            notice = "Couldn’t check the latest refunds."
            unavailable = true
            checking = false
        }
    }

    private func save(_ confirmed: Confirmation) {
        let review = confirmed.review
        guard self.review == review, confirmed.keeping == review.appliedIDs.union(selected), canSave(review) else { return }
        saving = true
        defer { saving = false }
        do {
            try store.resolveRefunds(review, keeping: confirmed.keeping)
            onResolved()
            reload(message: "Refund choices saved on this device.")
        } catch AttendanceError.outcomeChanged, AttendanceError.outcomeNeedsReview, AttendanceError.invalidEntry {
            reload(message: "The refunds or available credit changed. Review the latest records before saving.")
        } catch AttendanceError.refundExceedsAvailable {
            error = "The selected refunds exceed the available sessions or a receipt’s paid amount. Review your choices and try again."
        } catch {
            self.error = "Try again."
        }
    }
}
