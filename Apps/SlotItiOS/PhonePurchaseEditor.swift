import SlotItDomain
import SlotItStore
import SwiftUI
import UIKit

struct PhonePurchaseEditReceipt: Sendable {
    let title: String
    let purchaseID: UUID
    let before: GroupPurchaseVersion
    let after: GroupPurchaseVersion
}

struct PhonePurchaseRevisionRequest: Identifiable {
    let id: UUID
    let version: GroupPurchaseVersion
    let purchase: GroupPackagePurchase
    let pricing: SessionPricing
    let buyerName: String
}

struct PhonePersonalPurchaseAccess: Sendable {
    let binding: PracticeSyncBinding
    let isAvailable: @MainActor @Sendable () -> Bool
    let verify: @MainActor @Sendable () throws -> Void
}

struct PhonePurchaseEditor: View {
    private enum Source {
        case account(PackagePurchaseAccount)
        case receipt(PhonePurchaseRevisionRequest)
    }

    private enum Discount: Equatable {
        case percentage(String)
        case amount(String)
    }

    private struct Terms: Equatable {
        var date: Date
        var planID: UUID?
        var duration: Int?
        var people = 1
        var sessions = "1"
        var price: String?
        var discount: Discount?
    }

    let practice: PhonePractice
    private let source: Source
    private let connectedAccess: PhonePersonalPurchaseAccess?
    let onEdit: (PhonePurchaseEditReceipt) -> Void
    let didSave: () -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @State private var offer: GroupPurchaseOffer?
    @State private var terms: Terms
    @State private var baseline: Terms
    @State private var loadAttempt = 0
    @State private var requestID = UUID()
    @State private var updatedPricing = false
    @State private var saving = false
    @State private var staleReceipt = false
    @State private var confirmingDiscard = false
    @State private var saveError: String?
    @State private var loadError = false

    init(practice: PhonePractice, account: PackagePurchaseAccount, connectedAccess: PhonePersonalPurchaseAccess? = nil,
         onEdit: @escaping (PhonePurchaseEditReceipt) -> Void,
         didSave: @escaping () -> Void) {
        self.practice = practice
        source = .account(account)
        self.connectedAccess = connectedAccess
        self.onEdit = onEdit
        self.didSave = didSave
        let terms = Terms(date: practice.now)
        _terms = State(initialValue: terms)
        _baseline = State(initialValue: terms)
    }

    init(practice: PhonePractice, receipt: PhonePurchaseRevisionRequest, onEdit: @escaping (PhonePurchaseEditReceipt) -> Void,
         didSave: @escaping () -> Void) {
        self.practice = practice
        source = .receipt(receipt)
        connectedAccess = nil
        self.onEdit = onEdit
        self.didSave = didSave
        let purchase = receipt.purchase
        let date = phonePurchaseDate(purchase.date, zone: practice.calendar.timeZone) ?? practice.now
        let terms = Terms(date: date, planID: purchase.planID, duration: purchase.package.duration,
                          people: purchase.package.people, sessions: String(purchase.sessions))
        _terms = State(initialValue: terms)
        _baseline = State(initialValue: terms)
    }

    private var receipt: PhonePurchaseRevisionRequest? {
        if case .receipt(let receipt) = source { return receipt }
        return nil
    }

    private var pricing: SessionPricing? { receipt?.pricing ?? offer?.pricing }
    private var currency: BillingCurrency { receipt?.purchase.currency ?? pricing?.currency ?? .canadianDollar }
    private var hasChanges: Bool { terms != baseline }

    private var plans: [SessionPricing.Plan] {
        let plans = pricing?.plans ?? []
        guard let saved = receipt?.purchase else { return plans }
        let rates = plans.first { $0.id == saved.planID }?.prices ?? []
        let recorded = SessionPricing.Plan(id: saved.planID, name: saved.planName, prices: rates)
        return [recorded] + plans.filter { $0.id != saved.planID }
    }

    private var plan: SessionPricing.Plan? {
        if receipt == nil && offer?.allowsPlanSelection != true { return offer?.plan }
        return plans.first { $0.id == terms.planID }
    }

    private var durations: [Int] {
        Set((pricing?.durations ?? []) + [terms.duration, receipt?.purchase.package.duration].compactMap { $0 }).sorted()
    }

    private var headcounts: [Int] {
        let prices = plan?.prices.filter { $0.duration == terms.duration }.map(\.people) ?? []
        let original = receipt?.purchase.package.people ?? offer?.defaultPeople ?? 1
        return Set(prices + [terms.people, original]).sorted()
    }

    private var package: GroupPackage? {
        terms.duration.map { GroupPackage(duration: $0, people: terms.people) }
    }

    private var count: Int? {
        guard let count = phonePurchaseWholeNumber(terms.sessions), GroupPackagePurchase.sessionCounts.contains(count)
        else { return nil }
        return count
    }

    private var suggestedPrice: Int? {
        guard let package, let plan else { return nil }
        if let receipt {
            if package == receipt.purchase.package && plan.id == receipt.purchase.planID {
                return receipt.purchase.sessionPrice
            }
            return currency == receipt.pricing.currency ? plan.price(duration: package.duration, people: package.people) : nil
        }
        return offer?.suggestedSessionPrice(for: package, planID: plan.id)
    }

    private var overrides: PackagePurchaseOverrides? {
        let price: Int?
        if let text = terms.price {
            guard let parsed = parseMoney(text) else { return nil }
            price = parsed
        } else {
            price = nil
        }
        let discount: PackageDiscountOverride?
        switch terms.discount {
        case .percentage(let text):
            guard let rate = phonePurchaseFixedPoint(text, fractionDigits: 2, locale: locale) else { return nil }
            discount = .percentage(basisPoints: rate)
        case .amount(let text):
            guard let amount = parseMoney(text) else { return nil }
            discount = .amount(minorUnits: amount)
        case nil:
            discount = nil
        }
        return PackagePurchaseOverrides(sessionPrice: price, discount: discount)
    }

    private var quote: GroupPackagePurchase? {
        guard let count, let package, let plan, let overrides else { return nil }
        let day = AppointmentTime.dayKey(terms.date, in: practice.calendar)
        if let receipt {
            return receipt.purchase.corrected(date: day, package: package, sessions: count, planID: plan.id,
                                              planName: plan.name, suggestedPrice: suggestedPrice, overrides: overrides)
        }
        return offer?.quote(package, sessions: count, date: day, planID: plan.id, overrides: overrides)
    }

    var body: some View {
        NavigationStack {
            if receipt != nil {
                // Keep both actions reachable while the keypad scrolls a price into view.
                VStack(spacing: 0) {
                    HStack {
                        cancelButton.layoutPriority(1)
                        Spacer()
                        ViewThatFits(in: .horizontal) {
                            Text("Edit Purchase").fixedSize()
                            Text("Edit")
                        }
                        .font(.headline).accessibilityAddTraits(.isHeader)
                        Spacer()
                        saveButton.buttonStyle(.borderedProminent).layoutPriority(1)
                    }
                    .padding()
                    .background(.bar)
                    purchaseForm
                }
                .toolbar(.hidden, for: .navigationBar)
            } else {
                purchaseForm
                    .navigationTitle("Buy Sessions")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) { cancelButton }
                        ToolbarItem(placement: .confirmationAction) { saveButton }
                    }
            }
        }
        .interactiveDismissDisabled(hasChanges || saving)
        .task(id: loadAttempt) { await loadOffer() }
        .alert("Discard purchase changes?", isPresented: $confirmingDiscard) {
            Button("Keep Editing", role: .cancel) {}
            Button("Discard Changes", role: .destructive) { dismiss() }
        } message: {
            Text("Your changes to this purchase will be lost.")
        }
        .alert(receipt == nil ? "Couldn’t record the purchase" : "Couldn’t save the purchase", isPresented: Binding(
            get: { saveError != nil }, set: { if !$0 { saveError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(saveError ?? "")
        }
    }

    private var cancelButton: some View {
        Button("Cancel", action: cancel)
            .keyboardShortcut(.cancelAction)
            .disabled(saving)
    }

    private var saveButton: some View {
        Button(receipt == nil ? "Record" : "Save", action: save)
            .keyboardShortcut("s", modifiers: .command)
            .accessibilityLabel(receipt == nil ? "Record Purchase" : "Save Purchase Changes")
            .accessibilityIdentifier("save-purchase")
            .disabled(quote == nil || saving || staleReceipt || connectedAccess?.isAvailable() == false ||
                      (quote == receipt?.purchase && receipt?.version.needsReview == false))
    }

    private var purchaseForm: some View {
        Form {
            if let pricing {
                if updatedPricing {
                    Label("Pricing changed. Review the updated quote before recording.", systemImage: "exclamationmark.circle")
                        .foregroundStyle(.secondary)
                }
                if staleReceipt {
                    Text("Open the purchase again to review the latest receipt.").foregroundStyle(.secondary)
                } else if receipt?.version.needsReview == true {
                    Text("Review the receipt and save the terms you want to keep.").foregroundStyle(.secondary)
                }
                purchaseTerms
                if suggestedPrice != nil || receipt != nil {
                    priceFields
                    PhonePurchaseTotals(quote: quote, currency: currency,
                                       taxRate: receipt?.purchase.taxBasisPoints ?? pricing.taxBasisPoints,
                                       taxIncluded: receipt?.purchase.taxIncludedInPrice ?? pricing.taxIncludedInPrice)
                }
                if let explanation { Text(explanation).foregroundStyle(.secondary) }
            } else if loadError {
                Section {
                    Text("Couldn’t load the buyer’s pricing.").foregroundStyle(.secondary)
                    Button("Try Again") { loadAttempt += 1 }
                }
            } else {
                ProgressView("Loading purchase terms")
            }
        }
    }

    private var purchaseTerms: some View {
        Section {
            DatePicker("Purchase date", selection: $terms.date, displayedComponents: .date)
                .environment(\.calendar, practice.calendar)
                .environment(\.timeZone, practice.calendar.timeZone)
            if receipt != nil || offer?.allowsPlanSelection == true {
                PhonePurchasePlanPicker(plans: plans, selection: $terms.planID, selectedPlanName: plan?.name)
            } else {
                LabeledContent("Pricing plan", value: plan?.name ?? "Unavailable")
            }
            Picker("Duration", selection: $terms.duration) {
                if terms.duration == nil { Text("Choose a duration").tag(nil as Int?) }
                ForEach(durations, id: \.self) { minutes in Text("\(minutes) minutes").tag(Optional(minutes)) }
            }
            if connectedAccess != nil {
                LabeledContent("People per session", value: "1 person")
            } else {
                Picker("People per session", selection: $terms.people) {
                    ForEach(headcounts, id: \.self) { people in
                        Text(people == 1 ? "1 person" : "\(people) people").tag(people)
                    }
                }
            }
            PhonePurchaseNumberField("Sessions", text: $terms.sessions, keyboard: .numberPad,
                                     identifier: "purchase-session-count")
        } header: {
            if let name = receipt?.buyerName ?? offer?.buyer?.name ?? offer?.name { Text(name) }
        }
    }

    private var priceFields: some View {
        Section("Price and Discount") {
            PhonePurchaseNumberField("Price per session (\(currency.code))", text: Binding(
                get: { terms.price ?? suggestedPrice.map(editableMoney) ?? "" },
                set: { terms.price = editableInput($0) }
            ), identifier: "purchase-session-price")
            if terms.price != nil {
                Button(receipt == nil ? "Use Plan Price" : "Use Suggested Price") { terms.price = nil }
            }
            if let quote {
                LabeledContent("Subtotal", value: phonePurchaseMoney(quote.subtotal, currency: currency, locale: locale))
            }
            PhonePurchaseNumberField("Discount (%)", text: Binding(
                get: {
                    if case .percentage(let entered) = terms.discount { return entered }
                    let rate = quote?.discountBasisPoints ?? receipt?.purchase.discountBasisPoints ??
                        count.flatMap { pricing?.discountBasisPoints(for: $0) } ?? 0
                    return (Decimal(rate) / 100).formatted(.number.grouping(.never).precision(.fractionLength(0...2)).locale(locale))
                },
                set: { terms.discount = .percentage(phonePurchaseTrimmingUnit($0, unit: "%")) }
            ), identifier: "purchase-discount-percentage")
            PhonePurchaseNumberField("Discount amount (\(currency.code))", text: Binding(
                get: {
                    if case .amount(let entered) = terms.discount { return entered }
                    return quote.map { editableMoney($0.discount) } ?? ""
                },
                set: { terms.discount = .amount(editableInput($0)) }
            ), identifier: "purchase-discount-amount")
            if terms.discount != nil {
                Button(receipt == nil ? "Use Default Discount" : "Use Receipt Discount") { terms.discount = nil }
            }
        }
    }

    private var explanation: String? {
        if count == nil { return "Enter a whole number from 1 to 1,000,000." }
        if plan == nil { return "Choose a pricing plan. You can add plans in Settings." }
        if terms.duration == nil { return "Choose a session length. You can add lengths in Settings." }
        if receipt == nil && suggestedPrice == nil {
            return "Choose a combination with a rate or set its price in Settings."
        }
        if quote == nil { return "Enter a valid session price and a discount within the subtotal." }
        return nil
    }

    private func editableMoney(_ amount: Int) -> String {
        currency.amount(amount).formatted(.number.grouping(.never).precision(.fractionLength(currency.fractionDigits)).locale(locale))
    }

    private func editableInput(_ text: String) -> String {
        let formatter = NumberFormatter()
        formatter.locale = locale
        formatter.numberStyle = .currency
        formatter.currencyCode = currency.code
        let withoutCode = phonePurchaseTrimmingUnit(text, unit: currency.code)
        return phonePurchaseTrimmingUnit(withoutCode, unit: formatter.currencySymbol ?? currency.code)
    }

    private func parseMoney(_ text: String) -> Int? {
        phonePurchaseFixedPoint(text, fractionDigits: currency.fractionDigits, locale: locale, allowsExtraZeros: true)
    }

    private func loadOffer() async {
        guard case .account(let account) = source, offer == nil else { return }
        loadError = false
        do {
            let loaded = try await practice.reader.read { try $0.packagePurchaseOffer(for: account) }
            guard !Task.isCancelled else { return }
            offer = loaded
            terms.planID = loaded.plan?.id
            terms.duration = loaded.defaultDuration
            terms.people = connectedAccess == nil ? loaded.defaultPeople : 1
            baseline = terms
        } catch {
            guard !Task.isCancelled else { return }
            loadError = true
        }
    }

    private func cancel() {
        if hasChanges { confirmingDiscard = true }
        else { dismiss() }
    }

    private func save() {
        guard let quote, !saving, !staleReceipt, quote != receipt?.purchase || receipt?.version.needsReview == true
        else { return }
        saving = true
        do {
            switch source {
            case .account(let account):
                let result: GroupPurchaseSaveResult
                if let connectedAccess {
                    guard case .personal(let clientID) = account else { throw PracticeSyncError.headChanged }
                    try connectedAccess.verify()
                    result = try practice.store.recordConnectedPersonalPackagePurchase(quote, for: clientID,
                        binding: connectedAccess.binding, id: requestID)
                } else {
                    result = try practice.store.recordPackagePurchase(quote, for: account, id: requestID)
                }
                if case .review(let latest) = result {
                    if latest.pricing.currency != currency {
                        terms.price = nil
                        if case .amount = terms.discount { terms.discount = nil }
                    }
                    offer = latest
                    if plan == nil { terms.planID = nil }
                    if let duration = terms.duration, !latest.pricing.durations.contains(duration) {
                        terms.duration = nil
                    }
                    updatedPricing = true
                    saving = false
                    return
                }
                onEdit(PhonePurchaseEditReceipt(title: "Purchase", purchaseID: requestID,
                    before: GroupPurchaseVersion(purchase: nil, headIDs: []),
                    after: GroupPurchaseVersion(purchase: quote, headIDs: [requestID])))
            case .receipt(let receipt):
                let written = try practice.store.revisePackagePurchase(id: receipt.id, to: quote,
                    ifCurrent: receipt.version, operationID: requestID)
                if written != receipt.version {
                    onEdit(PhonePurchaseEditReceipt(title: "Edit Purchase", purchaseID: receipt.id,
                                                  before: receipt.version, after: written))
                }
            }
            didSave()
            dismiss()
        } catch {
            saving = false
            staleReceipt = (error as? GroupPurchaseEditError) == .changed
            saveError = connectedAccess == nil ? phonePurchaseError(error) : connectedPurchaseError(error)
        }
    }

    private func connectedPurchaseError(_ error: Error) -> String {
        if error as? ScheduleError == .clientProfileChanged || error is PracticeSyncError {
            return "Sync your SlotIt data and try again."
        }
        if error as? ScheduleError == .clientUnavailable {
            return "This client is no longer active."
        }
        if error as? AttendanceError == .billingTermsNeedReview {
            return "Review the conflicting pricing settings before recording a purchase."
        }
        return phonePurchaseError(error)
    }
}

struct PhonePurchasePlanPicker: View {
    @Environment(\.dynamicTypeSize) private var textSize

    let plans: [SessionPricing.Plan]
    @Binding var selection: UUID?
    let selectedPlanName: String?

    var body: some View {
        if textSize.isAccessibilitySize {
            let selected = selectedPlanName ?? "Choose a plan"
            Menu {
                picker.pickerStyle(.inline)
            } label: {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Pricing plan").foregroundStyle(.primary)
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(selected)
                            .fixedSize(horizontal: false, vertical: true)
                            .layoutPriority(1)
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.caption.weight(.semibold))
                            .accessibilityHidden(true)
                    }
                    .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .accessibilityLabel("Pricing plan")
            .accessibilityValue(selected)
        } else {
            picker
        }
    }

    private var picker: some View {
        Picker("Pricing plan", selection: $selection) {
            if selectedPlanName == nil { Text("Choose a plan").tag(nil as UUID?) }
            ForEach(plans) { plan in Text(plan.name).tag(Optional(plan.id)) }
        }
    }
}

struct PhonePurchaseNumberField: View {
    @Environment(\.dynamicTypeSize) private var textSize

    let title: String
    let text: Binding<String>
    let keyboard: UIKeyboardType
    let identifier: String

    init(_ title: String, text: Binding<String>, keyboard: UIKeyboardType = .decimalPad, identifier: String) {
        self.title = title
        self.text = text
        self.keyboard = keyboard
        self.identifier = identifier
    }

    var body: some View {
        let stacked = textSize.isAccessibilitySize
        let layout = stacked ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6))
                             : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 12))
        layout {
            Text(title)
                .fixedSize(horizontal: false, vertical: true)
                .layoutPriority(1)
                .accessibilityHidden(true)
            TextField(title, text: text, prompt: Text(""))
                .keyboardType(keyboard)
                .textFieldStyle(.roundedBorder)
                .multilineTextAlignment(stacked ? .leading : .trailing)
                .frame(minWidth: stacked ? 0 : 72, maxWidth: .infinity)
                .accessibilityLabel(Text(title))
                .accessibilityIdentifier(identifier)
        }
    }
}

struct PhonePurchaseTotals: View {
    let quote: GroupPackagePurchase?
    let currency: BillingCurrency
    let taxRate: Int
    let taxIncluded: Bool
    @Environment(\.locale) private var locale

    var body: some View {
        let tax = (Decimal(taxRate) / 10_000).formatted(.percent.precision(.fractionLength(0...2)).locale(locale))
        Section {
            LabeledContent("Charge", value: money(quote?.charge)).fontWeight(.semibold)
            LabeledContent("\(taxIncluded ? "Included Tax" : "Sales Tax") (\(tax))", value: money(quote?.includedTax))
            LabeledContent("Before Tax", value: money(quote?.beforeTax))
        }
        .monospacedDigit()
    }

    private func money(_ amount: Int?) -> String {
        amount.map { phonePurchaseMoney($0, currency: currency, locale: locale) } ?? "—"
    }
}

func phonePurchaseMoney(_ amount: Int, currency: BillingCurrency, locale: Locale) -> String {
    currencyAmount(amount, in: currency, locale: locale)
}

func phonePurchaseDate(_ civilDate: String, zone: TimeZone) -> Date? {
    try? AppointmentTime(civilDate: civilDate, minuteOfDay: 720, zone: zone, duration: 1).start
}

func phonePurchaseWholeNumber(_ text: String) -> Int? {
    phonePurchaseFixedPoint(text, fractionDigits: 0, locale: .current)
}

private func phonePurchaseFixedPoint(_ raw: String, fractionDigits: Int, locale: Locale,
                                     allowsExtraZeros: Bool = false) -> Int? {
    let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    let parts = text.components(separatedBy: locale.decimalSeparator ?? ".")
    guard parts.count <= (fractionDigits == 0 && !allowsExtraZeros ? 1 : 2),
          parts.contains(where: { !$0.isEmpty }) else { return nil }
    let digits = parts.map { part -> String? in
        var converted = ""
        for scalar in part.unicodeScalars {
            guard scalar.properties.numericType == .decimal, let digit = Character(scalar).wholeNumberValue
            else { return nil }
            converted.append(String(digit))
        }
        return converted
    }
    guard let whole = digits[0] else { return nil }
    let fraction = digits.count == 2 ? digits[1] : ""
    guard let fraction, fraction.count <= fractionDigits ||
        (allowsExtraZeros && fraction.dropFirst(fractionDigits).allSatisfy { $0 == "0" }) else { return nil }
    let suffix = String(fraction.prefix(fractionDigits)).padding(toLength: fractionDigits, withPad: "0", startingAt: 0)
    return Int((whole.isEmpty ? "0" : whole) + suffix)
}

private func phonePurchaseTrimmingUnit(_ raw: String, unit: String) -> String {
    let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if text.hasPrefix(unit) {
        return text.dropFirst(unit.count).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    if text.hasSuffix(unit) {
        return text.dropLast(unit.count).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    return text
}

func phonePurchaseError(_ error: Error) -> String {
    if let conflict = error as? PracticeRevisionConflict { return conflict.localizedDescription }
    switch error as? GroupPurchaseEditError {
    case .changed: return "This purchase changed. Open the latest receipt and try again."
    case .sessionsInUse: return "Sessions from this purchase have been used or transferred. Keep enough matching sessions to cover them."
    case nil: return "Try again."
    }
}
