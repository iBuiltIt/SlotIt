import AppKit
import SwiftUI
import SlotItDomain
import SlotItStore

struct GroupPackagesView: View {
    let practice: CalendarPractice
    let group: ClientGroup?
    let memberID: UUID
    let archived: Bool
    var openPurchaseHistory: (() -> Void)? = nil
    var openSessionLog: (() -> Void)? = nil

    @State private var balances: [GroupPackage: Int]?
    @State private var request: GroupPurchaseRequest?
    @State private var purchaseRecorded = false
    @State private var unassigned: [GroupPackage: Int] = [:]
    @State private var hasLegacyPurchases = false
    @State private var hasBillingHistory = false
    @State private var showsCreditMove = false
    @State private var overageCount = 0
    @State private var overageHistory: [GroupOverageAdjustment] = []
    @State private var showsOverages = false
    @State private var error: String?

    var body: some View {
        Group {
            if group == nil {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Sessions").font(.headline).accessibilityAddTraits(.isHeader)
                    ViewThatFits(in: .horizontal) {
                        HStack { sessionActions }
                        VStack(alignment: .leading) { sessionActions }
                    }
                    if practice.tracksPayments {
                        Text("Available Sessions").font(.subheadline.weight(.semibold)).accessibilityAddTraits(.isHeader)
                        let available = balances?.filter { $0.value > 0 }
                        if let available, !available.isEmpty {
                            let countColumnSample = max(999, available.values.max() ?? 0).formatted()
                            ForEach(available.keys.sorted { ($0.duration, $0.people) < ($1.duration, $1.people) }, id: \.self) { package in
                                let count = (available[package] ?? 0).formatted()
                                HStack(spacing: 4) {
                                    ZStack(alignment: .trailing) {
                                        Text(countColumnSample).hidden()
                                        Text(count)
                                    }
                                    .monospacedDigit()
                                    Text("× \(package.label)")
                                }
                                .accessibilityElement(children: .ignore)
                                .accessibilityLabel("\(count) × \(package.label)")
                            }
                        }
                        if let earlier = practice.sessionBalances[memberID], earlier.remainingQuarterUnits > 0 {
                            PackageDetailRow(label: "Earlier sessions", value: sessionCountText(earlier.remainingQuarterUnits))
                        } else if practice.sessionBalances[memberID] == nil {
                            Button("Reload Earlier Sessions", action: practice.refreshPackageBalances)
                        } else if balances != nil, available?.isEmpty == true {
                            Text("No available sessions").foregroundStyle(.secondary)
                        }
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    if let openPurchaseHistory, hasLegacyPurchases {
                        Button("Group Purchase History", action: openPurchaseHistory)
                    }
                    if practice.tracksPayments, unassigned.values.contains(where: { $0 > 0 }) {
                        ForEach(unassigned.keys.filter { unassigned[$0, default: 0] > 0 }
                            .sorted { ($0.duration, $0.people) < ($1.duration, $1.people) }, id: \.self) { package in
                            PackageDetailRow(label: package.label, value: "\(unassigned[package, default: 0]) unassigned")
                        }
                        Button("Assign Existing Group Sessions…") { showsCreditMove = true }
                    }
                    if overageCount > 0 || !overageHistory.isEmpty {
                        HStack {
                            if overageCount > 0 {
                                Text(overageCount == 1 ? "1 visit with overage" : "\(overageCount) visits with overage")
                                Spacer()
                            }
                            Button(overageCount > 0 ? "Review Overage…" : "Overage History…") { showsOverages = true }
                        }
                    }
                }
            }
        }
        .task(id: group?.revisionID ?? memberID) { reloadBalances() }
        .onChange(of: practice.packageBalanceRevision) { reloadBalances() }
        .sheet(item: $request, onDismiss: finishPurchase) { request in
            GroupPurchaseEditor(practice: practice, account: .personal(memberID), offer: request.offer) {
                purchaseRecorded = true
                reloadBalances()
            }
        }
        .sheet(isPresented: $showsCreditMove) {
            let source = group.map { PackagePurchaseAccount.group($0.id) } ?? .personal(memberID)
            let available = group == nil ? (balances ?? [:]) : unassigned
            PackageCreditEditor(practice: practice, source: source, balances: available, onSave: reloadBalances)
        }
        .sheet(isPresented: $showsOverages) {
            if let group {
                GroupOverageReviewView(practice: practice, group: group, history: overageHistory)
            }
        }
        .saveError($error)
    }

    @ViewBuilder
    private var sessionActions: some View {
        if let openSessionLog {
            let needsAttention = practice.attentionClientIDs.contains(memberID)
            Button(action: openSessionLog) {
                HStack(spacing: 5) {
                    Text("History")
                    if needsAttention { AttentionDot() }
                }
            }
            .accessibilityValue(needsAttention ? "Needs Attention" : "")
            .accessibilityHint("Open the session log")
        }
        if let openPurchaseHistory, practice.tracksPayments || hasBillingHistory {
            Button(practice.tracksPayments ? "Purchases" : "Purchase History", action: openPurchaseHistory)
        }
        if practice.tracksPayments {
            Button("Buy", action: openPurchase).accessibilityLabel("Buy Sessions").disabled(archived)
            Button("Transfer") { showsCreditMove = true }
                .accessibilityLabel("Transfer Sessions")
                .disabled(balances?.values.contains(where: { $0 > 0 }) != true)
        }
    }

    private func openPurchase() {
        do {
            request = GroupPurchaseRequest(offer: try practice.store.packagePurchaseOffer(for: .personal(memberID)))
        } catch {
            self.error = "SlotIt couldn’t load pricing. Try opening the form again."
        }
    }

    private func finishPurchase() {
        guard purchaseRecorded else { return }
        purchaseRecorded = false
        // The sheet restores the client search field. Give the saved purchase the next Undo.
        let window = NSApp.keyWindow ?? NSApp.mainWindow
        (window?.sheetParent ?? window)?.makeFirstResponder(nil)
    }

    private func reloadBalances() {
        do {
            if let group {
                let legacy = try practice.store.groupPackages(groupID: group.id)
                unassigned = legacy.balances
                hasLegacyPurchases = !legacy.history.isEmpty
            } else {
                balances = try practice.store.soloPackages(clientID: memberID).balances
                if !practice.tracksPayments {
                    hasBillingHistory = try practice.store.hasBillingHistory(for: memberID)
                }
            }
            let overages = try group.map { try practice.store.groupOverageSummary(groupID: $0.id) }
            overageCount = overages?.openCount ?? 0
            overageHistory = overages?.history ?? []
        } catch {
            self.error = "SlotIt couldn’t load the package balances. Try again."
        }
    }
}

struct PackageCreditEditor: View {
    let practice: CalendarPractice
    let source: PackagePurchaseAccount
    let onSave: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var balances: [GroupPackage: Int]
    @State private var package: GroupPackage?
    @State private var recipient: UUID?
    @State private var count = ""
    @State private var requestID = UUID()
    @State private var error: String?

    init(practice: CalendarPractice, source: PackagePurchaseAccount, balances: [GroupPackage: Int],
         onSave: @escaping () -> Void) {
        self.practice = practice
        self.source = source
        self.onSave = onSave
        let first = Self.options(balances).first
        _balances = State(initialValue: balances)
        _package = State(initialValue: first)
        if case .group = source, let first {
            _count = State(initialValue: String(min(balances[first, default: 0], GroupPackagePurchase.sessionCounts.upperBound)))
        }
    }

    private var assigning: Bool {
        if case .group = source { return true }
        return false
    }

    private var title: String { assigning ? "Assign Existing Group Sessions" : "Transfer Sessions" }

    private var available: Int { package.map { balances[$0, default: 0] } ?? 0 }

    private var quantity: Int? {
        guard let number = Int(count.trimmingCharacters(in: .whitespacesAndNewlines)),
              GroupPackagePurchase.sessionCounts.contains(number), number <= available else { return nil }
        return number
    }

    private var recipientPreview: String? {
        guard let quantity, let client = practice.clients.first(where: { $0.id == recipient }) else { return nil }
        return "\(client.name) will receive \(quantity.formatted()) \(quantity == 1 ? "session" : "sessions")."
    }

    private static func options(_ balances: [GroupPackage: Int]) -> [GroupPackage] {
        balances.filter { $0.value > 0 }.keys.sorted { ($0.duration, $0.people) < ($1.duration, $1.people) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(title).font(.headline).accessibilityAddTraits(.isHeader)
            Form {
                Picker("Package", selection: $package) {
                    if package == nil { Text("Choose a package").tag(nil as GroupPackage?) }
                    ForEach(Self.options(balances), id: \.self) { option in Text(option.label).tag(Optional(option)) }
                }
                LabeledContent("Unused sessions", value: available.formatted())
                Picker(assigning ? "Assign to" : "Transfer to", selection: $recipient) {
                    Text("Choose a client").tag(nil as UUID?)
                    ForEach(practice.activeClients.filter { $0.id != source.id }) { client in
                        let detail = practice.clientSidebarDetails[client.id]
                        Text(detail.map { "\(client.name) (\($0))" } ?? client.name).tag(Optional(client.id))
                    }
                }
                TextField("Sessions", text: $count)
            }
            let preview = recipientPreview
            Text(preview ?? " ")
                .foregroundStyle(.secondary)
                .lineLimit(1, reservesSpace: true)
                .truncationMode(.middle)
                .accessibilityHidden(preview == nil)
            if let error { Text(error).foregroundStyle(.secondary) }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(assigning ? "Assign Sessions" : "Transfer Sessions", action: save)
                    .keyboardShortcut(.defaultAction)
                    .disabled(recipient == nil || quantity == nil)
            }
        }
        .padding(22)
        .frame(width: 440)
        .onChange(of: package) {
            count = assigning ? String(min(available, GroupPackagePurchase.sessionCounts.upperBound)) : ""
            error = nil
        }
    }

    private func save() {
        guard let package, let recipient, let quantity else { return }
        do {
            try practice.store.movePackageCredit(from: source, to: recipient, package: package,
                                                 sessions: quantity, expectedBalance: available, id: requestID)
            practice.refreshPackageBalances()
            onSave()
            dismiss()
        } catch {
            do {
                balances = try assigning ? practice.store.groupPackages(groupID: source.id).balances
                    : practice.store.soloPackages(clientID: source.id).balances
                if available == 0 { self.package = Self.options(balances).first }
                self.error = "The sessions couldn’t be moved. Review the available balance and try again."
            } catch {
                self.error = "The current balance couldn’t be loaded. Try again."
            }
        }
    }
}

private struct GroupOverageReviewView: View {
    let practice: CalendarPractice
    let group: ClientGroup
    let history: [GroupOverageAdjustment]

    @Environment(\.dismiss) private var dismiss
    @State private var resolution = GroupOverageResolution.applyPrepaidSession
    @State private var selection: Set<UUID>?
    @State private var preview: GroupOveragePreview?
    @State private var notice: String?
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(preview?.visits.isEmpty == true ? "Overage History" : "Review Overage")
                .font(.headline).accessibilityAddTraits(.isHeader)
            Text(group.roster.name).foregroundStyle(.secondary)
            if preview?.visits.isEmpty == false {
                Picker("Action", selection: $resolution) {
                    Text("Apply Prepaid Sessions").tag(GroupOverageResolution.applyPrepaidSession)
                    Text("Waive Overage").tag(GroupOverageResolution.waive)
                }
                .pickerStyle(.segmented)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(preview?.visits ?? []) { visit in
                        visitRow(visit)
                        Divider()
                    }
                    if !history.isEmpty {
                        Text("Past Adjustments").fontWeight(.semibold).accessibilityAddTraits(.isHeader)
                        ForEach(history) { adjustment in
                            VStack(alignment: .leading, spacing: 3) {
                                Text(adjustment.summary)
                                Text("Recorded \(adjustment.recordedAt.formatted(dateFormat))")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            .accessibilityElement(children: .combine)
                        }
                    }
                }
                .padding(5)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            if let preview, !preview.resolvedIDs.isEmpty {
                if resolution == .waive {
                    Text("Close the selected overages and keep the sessions already used.").foregroundStyle(.secondary)
                } else {
                    ForEach(preview.balancesAfter.keys.sorted { ($0.duration, $0.people) < ($1.duration, $1.people) }, id: \.self) { package in
                        let count = preview.balancesAfter[package, default: 0]
                        PackageDetailRow(label: package.label,
                                         value: count == 1 ? "1 session left after save" : "\(count) sessions left after save")
                    }
                }
            }
            if let notice { Text(notice).foregroundStyle(.secondary) }
            HStack {
                Spacer()
                Button(preview?.visits.isEmpty == true ? "Done" : "Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                if let count = preview?.resolvedIDs.count, count > 0 {
                    Button(resolution == .waive
                           ? (count == 1 ? "Waive 1 Overage" : "Waive \(count) Overages")
                           : (count == 1 ? "Settle 1 Visit" : "Settle \(count) Visits"), action: save)
                        .keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(22)
        .frame(width: 530, height: 475)
        .task { reload() }
        .onChange(of: resolution) { reload() }
        .saveError($error)
    }

    private var dateFormat: Date.FormatStyle {
        Date.FormatStyle(calendar: practice.calendar, timeZone: practice.store.timeZone)
            .month(.abbreviated).day().year()
    }

    private func visitRow(_ visit: GroupOverageVisit) -> some View {
        let format = dateFormat.hour().minute()
        let covered = visit.chargedPackage.people
        return VStack(alignment: .leading, spacing: 4) {
            Toggle(visit.time.start.formatted(format), isOn: Binding(
                get: { preview?.selectedIDs.contains(visit.id) == true },
                set: { checked in
                    var ids = preview?.selectedIDs ?? []
                    if checked { ids.insert(visit.id) } else { ids.remove(visit.id) }
                    selection = ids
                    reload()
                }
            ))
            .toggleStyle(.checkbox)
            .disabled(visit.needsReview)
            let payer = visit.payerName.map { "\($0) covers \(visit.headcount)" } ?? "\(visit.headcount) group-paid"
            Text("\(visit.time.duration) min · \(payer) · \(covered) covered · \(visit.headcount - covered) extra")
                .foregroundStyle(.secondary)
            if visit.needsReview {
                Text("Review attendance on the calendar before settling this visit.").foregroundStyle(.secondary)
            } else if let replacement = visit.replacement {
                let source = visit.replacementOwnerName.map { "\($0)’s \(replacement.label) package" } ?? replacement.label
                Text("Return 1 session to \(visit.chargedPackage.label) and use 1 from \(source).")
            } else if resolution == .applyPrepaidSession, preview?.selectedIDs.contains(visit.id) == true {
                Text("No eligible session available for this visit.").foregroundStyle(.secondary)
            }
        }
    }

    private func reload() {
        do {
            preview = try practice.store.previewGroupOverages(groupID: group.id, resolution: resolution, selecting: selection)
            notice = nil
        } catch {
            preview = nil
            notice = "SlotIt couldn’t load the overages. Reopen Packages to try again."
        }
    }

    private func save() {
        guard let preview else { return }
        do {
            try practice.saveGroupOverages(preview)
            dismiss()
        } catch AttendanceError.outcomeChanged {
            selection = preview.selectedIDs
            reload()
            if self.preview != nil {
                notice = "Attendance or available sessions changed. Review the updated adjustments before saving."
            }
        } catch {
            self.error = "SlotIt couldn’t save the adjustments. Try again."
        }
    }
}

extension GroupOverageAdjustment {
    var summary: String {
        let format = Date.FormatStyle(timeZone: visitTime.zone).month(.abbreviated).day().year().hour().minute()
        let date = visitTime.start.formatted(format)
        if let replacement {
            return "\(date) · Returned 1 session from \(chargedPackage.label) and used 1 from \(replacement.label)."
        }
        return "\(date) · Overage waived. Kept the session from \(chargedPackage.label)."
    }
}

private struct GroupPurchaseRequest: Identifiable {
    let id = UUID()
    let offer: GroupPurchaseOffer
}

struct GroupPurchaseEditRequest: Identifiable {
    let id: UUID
    let version: GroupPurchaseVersion
    let purchase: GroupPackagePurchase
    let pricing: SessionPricing
    let buyerName: String

    @MainActor init(id: UUID, buyerName: String, practice: CalendarPractice) throws {
        let version = try practice.store.packagePurchaseVersion(id: id)
        guard let purchase = version.purchase else { throw GroupPurchaseEditError.changed }
        self.id = id
        self.version = version
        self.purchase = purchase
        self.pricing = try practice.store.sessionPricing().settings
        self.buyerName = buyerName
    }
}

struct GroupPurchaseEditor: View {
    private enum Target {
        case account(PackagePurchaseAccount)
        case dropIn(VisitDropInPayment)
        case edit(GroupPurchaseEditRequest)
    }

    private enum DiscountInput {
        case percentage(String)
        case amount(String)
    }

    let practice: CalendarPractice
    private let target: Target
    private let paymentLine: VisitPaymentLine?
    private let onSave: () -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @State private var offer: GroupPurchaseOffer?
    @State private var date = Date.now
    @State private var duration: Int?
    @State private var planID: UUID?
    @State private var people: Int
    @State private var buyerID: UUID?
    @State private var sessions = "1"
    @State private var priceInput: String?
    @State private var discountInput: DiscountInput?
    @State private var requestID = UUID()
    @State private var priceChanged = false
    @State private var error: String?

    init(practice: CalendarPractice, account: PackagePurchaseAccount, offer: GroupPurchaseOffer,
         paymentLine: VisitPaymentLine? = nil, onSave: @escaping () -> Void) {
        self.init(practice: practice, target: .account(account), offer: offer, package: paymentLine?.required,
                  pricingPlanID: paymentLine?.pricingPlanID, paymentLine: paymentLine, onSave: onSave)
    }

    init(practice: CalendarPractice, dropInPayment: VisitDropInPayment, onSave: @escaping () -> Void) {
        self.init(practice: practice, target: .dropIn(dropInPayment), offer: dropInPayment.offer,
                  package: dropInPayment.required, pricingPlanID: dropInPayment.pricingPlanID, onSave: onSave)
    }

    init(practice: CalendarPractice, edit: GroupPurchaseEditRequest, onSave: @escaping () -> Void = {}) {
        self.init(practice: practice, target: .edit(edit), offer: nil, package: edit.purchase.package,
                  pricingPlanID: edit.purchase.planID, onSave: onSave)
        _sessions = State(initialValue: String(edit.purchase.sessions))
        if let time = try? AppointmentTime(civilDate: edit.purchase.date, minuteOfDay: 720,
                                           zone: practice.store.timeZone, duration: 1) {
            _date = State(initialValue: time.start)
        }
    }

    private init(practice: CalendarPractice, target: Target, offer: GroupPurchaseOffer?,
                 package: GroupPackage? = nil, pricingPlanID: UUID? = nil, paymentLine: VisitPaymentLine? = nil,
                 onSave: @escaping () -> Void) {
        self.practice = practice
        self.target = target
        self.paymentLine = paymentLine
        self.onSave = onSave
        _offer = State(initialValue: offer)
        _duration = State(initialValue: package?.duration ?? offer?.defaultDuration)
        _planID = State(initialValue: pricingPlanID ?? offer?.plan?.id)
        _people = State(initialValue: package?.people ?? offer?.defaultPeople ?? 1)
        let buyers = offer?.group?.members.filter { !practice.isArchived($0) } ?? []
        _buyerID = State(initialValue: buyers.first(where: { $0.id == offer?.buyer?.id })?.id ?? buyers.first?.id)
    }

    private var dropInPayment: VisitDropInPayment? {
        if case .dropIn(let review) = target { return review }
        return nil
    }

    private var purchaseEdit: GroupPurchaseEditRequest? {
        if case .edit(let request) = target { return request }
        return nil
    }

    private var pricing: SessionPricing { purchaseEdit?.pricing ?? offer?.pricing ?? SessionPricing() }

    private var durationOptions: [Int] {
        Set(pricing.durations + [duration, purchaseEdit?.purchase.package.duration].compactMap { $0 }).sorted()
    }

    private var canSelectPlan: Bool { purchaseEdit != nil || (offer?.allowsPlanSelection == true && dropInPayment == nil) }

    private var plans: [SessionPricing.Plan] {
        guard let saved = purchaseEdit?.purchase else { return pricing.plans }
        let current = pricing.plans.first { $0.id == saved.planID }
        let recorded = SessionPricing.Plan(id: saved.planID, name: saved.planName, prices: current?.prices ?? [])
        return [recorded] + pricing.plans.filter { $0.id != saved.planID }
    }

    private var plan: SessionPricing.Plan? {
        if purchaseEdit == nil && offer?.allowsPlanSelection != true { return offer?.plan }
        return plans.first { $0.id == planID }
    }

    private var peopleOptions: [Int] {
        let priced = plan?.prices.filter { $0.duration == duration }.map(\.people) ?? []
        return Set(priced + [people, offer?.defaultPeople ?? purchaseEdit?.purchase.package.people ?? 1]).sorted()
    }

    private var sessionCount: Int? {
        guard let count = Int(sessions.trimmingCharacters(in: .whitespacesAndNewlines)),
              GroupPackagePurchase.sessionCounts.contains(count) else { return nil }
        return count
    }

    private var quote: GroupPackagePurchase? {
        guard let sessionCount, let package, let plan, let overrides else { return nil }
        let purchaseDate = AppointmentTime.dayKey(date, in: practice.calendar)
        if let saved = purchaseEdit?.purchase {
            return saved.corrected(date: purchaseDate, package: package, sessions: sessionCount, planID: plan.id,
                                   planName: plan.name, suggestedPrice: suggestedPrice, overrides: overrides)
        }
        guard let offer else { return nil }
        let terms: GroupPurchaseOffer
        if let group = offer.group, dropInPayment == nil {
            guard let buyer = group.members.first(where: { $0.id == buyerID }) else { return nil }
            terms = GroupPurchaseOffer(group: group, pricing: offer.pricing, pricingPlanID: offer.plan?.id, owner: buyer)
        } else {
            terms = offer
        }
        return terms.quote(package, sessions: sessionCount, date: purchaseDate,
                           planID: plan.id, overrides: overrides)
    }

    private var package: GroupPackage? {
        duration.map { GroupPackage(duration: $0, people: people) }
    }

    private var suggestedPrice: Int? {
        guard let package, let plan else { return nil }
        if let saved = purchaseEdit?.purchase {
            if package == saved.package && plan.id == saved.planID { return saved.sessionPrice }
            return currency == pricing.currency ? plan.price(duration: package.duration, people: package.people) : nil
        }
        return offer?.suggestedSessionPrice(for: package, planID: plan.id)
    }

    private var currency: BillingCurrency { purchaseEdit?.purchase.currency ?? pricing.currency }

    private var currencySymbol: String {
        let formatter = NumberFormatter()
        formatter.locale = locale
        formatter.numberStyle = .currency
        formatter.currencyCode = currency.code
        return formatter.currencySymbol ?? currency.code
    }

    private var overrides: PackagePurchaseOverrides? {
        var price: Int?
        if let priceInput {
            guard let parsed = moneyValue(priceInput) else { return nil }
            price = parsed
        }
        let discount: PackageDiscountOverride?
        switch discountInput {
        case .percentage(let text):
            guard let rate = PricingNumber.decimal(numberText(text, removing: "%"), places: 2, locale: locale) else { return nil }
            discount = .percentage(basisPoints: rate)
        case .amount(let text):
            guard let amount = moneyValue(text) else { return nil }
            discount = .amount(minorUnits: amount)
        case nil:
            discount = nil
        }
        return PackagePurchaseOverrides(sessionPrice: price, discount: discount)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(purchaseEdit != nil ? "Edit Purchase" : dropInPayment == nil ? "Buy Sessions" : "Buy & Apply Sessions")
                .font(.headline).accessibilityAddTraits(.isHeader)
            Text(purchaseEdit?.buyerName ?? offer?.name ?? "").foregroundStyle(.secondary)
            Form {
                DatePicker("Purchase date", selection: $date, displayedComponents: .date)
                if let buyer = offer?.buyer, dropInPayment == nil {
                    LabeledContent("Purchased by", value: buyer.name)
                } else if let group = offer?.group, dropInPayment == nil {
                    Picker("Purchased by", selection: $buyerID) {
                        if buyerID == nil { Text("Choose a buyer").tag(nil as UUID?) }
                        ForEach(group.members.filter { !practice.isArchived($0) }) { member in
                            Text(member.name).tag(Optional(member.id))
                        }
                    }
                }
                if canSelectPlan && !plans.isEmpty {
                    Picker("Pricing plan", selection: $planID) {
                        if plan == nil { Text("Choose a plan").tag(nil as UUID?) }
                        ForEach(plans) { plan in Text(plan.name).tag(Optional(plan.id)) }
                    }
                } else {
                    LabeledContent("Pricing plan", value: plan?.name ?? "Unavailable")
                }
                if let dropInPayment {
                    LabeledContent("Session", value: dropInPayment.required.label)
                } else {
                    Picker("Duration", selection: $duration) {
                        if duration == nil { Text("Choose a duration").tag(nil as Int?) }
                        ForEach(durationOptions, id: \.self) { minutes in Text("\(minutes) minutes").tag(Optional(minutes)) }
                    }
                    Picker("People per session", selection: $people) {
                        ForEach(peopleOptions, id: \.self) { count in Text(count == 1 ? "1 person" : "\(count) people").tag(count) }
                    }
                }
                TextField("Sessions", text: $sessions)
                    .monospacedDigit()
            }
            .environment(\.calendar, practice.calendar)
            .environment(\.timeZone, practice.store.timeZone)

            if let dropInPayment {
                Text(dropInPayment.used.map { "Return the \($0.people)-person session and apply 1 purchased session to this visit." }
                    ?? "Apply 1 purchased session to this visit.")
                    .foregroundStyle(.secondary)
            }
            if priceChanged {
                Text("Pricing changed. Review the updated quote before recording.")
                    .foregroundStyle(.secondary)
            }
            if purchaseEdit?.version.needsReview == true {
                Text("Review the purchase details and save the terms you want to keep.")
                    .foregroundStyle(.secondary)
            }
            if suggestedPrice != nil || purchaseEdit != nil {
                pricingBreakdown(suggestedPrice: suggestedPrice)
                if sessionCount == nil && !sessions.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Text("Enter a whole number from 1 to 1,000,000.")
                        .foregroundStyle(.secondary)
                } else if sessionCount != nil && quote == nil {
                    Text("Enter a valid session price and a discount no larger than the subtotal.")
                        .foregroundStyle(.secondary)
                }
            } else if plan == nil {
                Text(canSelectPlan || offer?.group == nil ? "Choose a pricing plan. Add plans in Settings."
                     : "Choose an available pricing plan on the group owner’s card.")
                    .foregroundStyle(.secondary)
            } else if duration == nil {
                Text("Choose a duration. Add session lengths in Settings.")
                    .foregroundStyle(.secondary)
            } else {
                Text(dropInPayment == nil
                     ? "This combination has no price. Choose another duration or number of people, or set a price in Settings."
                     : "Set a price for this session in Settings.")
                    .foregroundStyle(.secondary)
            }

            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(purchaseEdit != nil ? "Save Changes" : dropInPayment == nil ? "Record Purchase" : "Buy & Apply", action: save)
                    .keyboardShortcut(.defaultAction)
                    .disabled(quote == nil || (quote == purchaseEdit?.purchase && purchaseEdit?.version.needsReview == false))
            }
        }
        .padding(22)
        .frame(width: 460)
        .saveError($error)
    }

    private func pricingBreakdown(suggestedPrice: Int?) -> some View {
        let current = quote
        let quantityMissing = sessionCount == nil
        let suggestedRate = purchaseEdit?.purchase.discountBasisPoints ?? sessionCount.flatMap { pricing.discountBasisPoints(for: $0) } ?? 0
        let price = Binding(
            get: { priceInput ?? suggestedPrice.map(moneyText) ?? "" },
            set: { priceInput = moneyInputText($0) }
        )
        let percentage = Binding(
            get: {
                if case .percentage(let entered) = discountInput { return entered }
                let rate = current?.discountBasisPoints ?? ((quantityMissing || discountInput == nil) ? suggestedRate : nil)
                return rate.map(percentageText) ?? ""
            },
            set: { discountInput = .percentage(numberText($0, removing: "%")) }
        )
        let amount = Binding(
            get: {
                if case .amount(let entered) = discountInput { return entered }
                return (current?.discount ?? (quantityMissing ? 0 : nil)).map(moneyText) ?? ""
            },
            set: { discountInput = .amount(moneyInputText($0)) }
        )
        return VStack(spacing: 6) {
            HStack {
                Text("Price per Session")
                Spacer()
                priceField("Price per session in \(currency.code)", text: price, unit: currencySymbol)
            }
            PackageDetailRow(label: "Subtotal", value: amountText(current?.subtotal, zeroWhenMissing: quantityMissing))
            HStack {
                Text("Discount")
                Spacer()
                priceField("Discount percentage", text: percentage, unit: "%")
                priceField("Discount amount in \(currency.code)", text: amount, unit: currencySymbol)
            }
            PackagePurchaseTotals(purchase: current, currency: currency,
                                  taxBasisPoints: purchaseEdit?.purchase.taxBasisPoints ?? pricing.taxBasisPoints,
                                  taxIncludedInPrice: purchaseEdit?.purchase.taxIncludedInPrice ?? pricing.taxIncludedInPrice,
                                  zeroWhenMissing: quantityMissing)
        }
        .monospacedDigit()
    }

    private func priceField(_ label: String, text: Binding<String>, unit: String) -> some View {
        HStack(spacing: 5) {
            TextField(label, text: text)
                .textFieldStyle(.roundedBorder)
                .multilineTextAlignment(.trailing)
                .labelsHidden()
                .accessibilityLabel(label)
                .frame(width: 96)
            Text(unit).foregroundStyle(.secondary).accessibilityHidden(true)
        }
    }

    private func moneyValue(_ text: String) -> Int? {
        PricingNumber.decimal(text, places: currency.fractionDigits, locale: locale, allowsExtraZeros: true)
    }

    private func moneyInputText(_ text: String) -> String {
        numberText(numberText(text, removing: currency.code), removing: currencySymbol)
    }

    private func numberText(_ text: String, removing unit: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix(unit) { return String(trimmed.dropFirst(unit.count)) }
        if trimmed.hasSuffix(unit) { return String(trimmed.dropLast(unit.count)) }
        return trimmed
    }

    private func moneyText(_ units: Int) -> String {
        currency.amount(units).formatted(.number.grouping(.never)
            .precision(.fractionLength(currency.fractionDigits)).locale(locale))
    }

    private func percentageText(_ basisPoints: Int) -> String {
        (Decimal(basisPoints) / 100).formatted(.number.grouping(.never).precision(.fractionLength(0...2)).locale(locale))
    }

    private func amountText(_ units: Int?, zeroWhenMissing: Bool) -> String {
        guard let units = units ?? (zeroWhenMissing ? 0 : nil) else { return "—" }
        return currencyAmount(units, in: currency, locale: locale)
    }

    private func save() {
        guard let quote else { return }
        do {
            if let purchaseEdit {
                try practice.revisePackagePurchase(id: purchaseEdit.id, to: quote, ifCurrent: purchaseEdit.version)
                onSave()
                dismiss()
                return
            }
            if let dropInPayment {
                try practice.saveDropInPayment(.purchase(quote), from: dropInPayment, id: requestID)
                onSave()
                dismiss()
                return
            }
            let account: PackagePurchaseAccount
            if let group = offer?.group, let buyerID {
                account = .groupBuyer(groupID: group.id, clientID: buyerID)
            } else {
                switch target {
                case .account(let existing): account = existing
                case .dropIn, .edit: return
                }
            }
            let result = try practice.recordPackagePurchase(quote, for: account, id: requestID, forVisit: paymentLine)
            switch result {
            case .recorded:
                onSave()
                dismiss()
            case .review(let latest):
                if latest.pricing.currency != currency {
                    priceInput = nil
                    if case .amount = discountInput { discountInput = nil }
                }
                offer = latest
                if canSelectPlan && plan == nil { planID = nil }
                priceChanged = true
            }
        } catch {
            if paymentLine != nil, error is VisitDropInPaymentError || error is AttendanceError || error is BookingError {
                self.error = "Purchase not recorded. Close this form and review the visit’s payment again."
            } else if purchaseEdit != nil {
                self.error = error is GroupPurchaseEditError ? saveMessage(error) : "SlotIt couldn’t save the purchase. Try again."
            } else {
                self.error = dropInPayment == nil ? "SlotIt couldn’t record the purchase. Try again." : saveMessage(error)
            }
        }
    }
}

struct GroupPurchaseHistoryView: View {
    let practice: CalendarPractice
    let groupID: UUID
    @Environment(\.locale) private var locale
    @State private var history: [GroupPurchaseRecord]?
    @State private var upgrades: [SessionLogEntry] = []
    @State private var loadFailed = false
    @State private var expanded: Set<UUID> = []
    @State private var edit: GroupPurchaseEditRequest?
    @State private var purchaseConflict: PackagePurchaseConflictReview?
    @State private var error: String?

    private var groupName: String {
        (practice.groups + practice.disbandedGroups).first { $0.id == groupID }?.roster.name ?? ""
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Group Purchase History").font(.title2.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                if !groupName.isEmpty { Text(groupName).foregroundStyle(.secondary) }
            }
            .padding(22)
            Divider()
            if let history {
                if history.isEmpty && upgrades.isEmpty {
                    ContentUnavailableView("No purchases recorded", systemImage: "list.bullet")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 12) {
                            ForEach(history) { record in
                                purchaseRow(record)
                                Divider()
                            }
                            if !upgrades.isEmpty {
                                Text("Session Upgrades").font(.headline).accessibilityAddTraits(.isHeader)
                                ForEach(upgrades) { entry in
                                    if case .sessionUpgrade(let upgrade) = entry.activity {
                                        upgradeRow(upgrade, date: entry.date)
                                    }
                                }
                            }
                        }
                        .padding(22)
                    }
                }
            } else if loadFailed {
                ContentUnavailableView {
                    Label("Couldn’t open Group Purchase History", systemImage: "list.bullet")
                } actions: {
                    Button("Try Again", action: load)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .task { load() }
        .onChange(of: practice.packageBalanceRevision) { load() }
        .sheet(item: $edit) { request in
            GroupPurchaseEditor(practice: practice, edit: request)
        }
        .sheet(isPresented: Binding(get: { purchaseConflict != nil }, set: { if !$0 { purchaseConflict = nil } })) {
            if let purchaseConflict {
                PackagePurchaseConflictSheet(store: practice.store, review: purchaseConflict, revision: practice.packageBalanceRevision) {
                    practice.refreshAfterPurchaseConflict(purchaseConflict.purchaseID)
                    load()
                }
            }
        }
        .saveError($error)
    }

    private func load() {
        do {
            upgrades = try practice.store.groupSessionUpgrades(groupID: groupID)
            history = try practice.store.groupPurchaseHistory(groupID: groupID)
            loadFailed = false
        } catch {
            history = nil
            loadFailed = true
        }
    }

    private func purchaseRow(_ record: GroupPurchaseRecord) -> some View {
        let purchase = record.purchase
        let date = dateText(purchase.date)
        let isExpanded = expanded.contains(record.id)
        return HStack(alignment: .top, spacing: 10) {
            Button {
                if isExpanded { expanded.remove(record.id) } else { expanded.insert(record.id) }
            } label: {
                Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                    .frame(width: 14)
            }
            .controlSize(.small)
            .accessibilityLabel(isExpanded ? "Hide purchase details for \(date)" : "Show purchase details for \(date)")
            VStack(alignment: .leading, spacing: 3) {
                PackageDetailRow(label: date, value: currencyAmount(purchase.charge, in: purchase.currency, locale: locale))
                    .fontWeight(.medium)
                let count = purchase.sessions == 1 ? "1 session" : "\(purchase.sessions.formatted()) sessions"
                Text("\(count) · \(purchase.package.label)")
                    .foregroundStyle(.secondary)
                if record.needsReview { Text("Purchase needs review").foregroundStyle(.secondary) }
                if isExpanded {
                    VStack(alignment: .leading, spacing: 8) {
                        LabeledContent("Pricing plan", value: purchase.planName)
                        PackagePurchaseAmounts(purchase: purchase)
                        Button(record.needsReview ? "Review Purchase Conflict…" : "Edit Purchase…") {
                            do {
                                if let conflict = try practice.store.reviewPackagePurchaseConflict(id: record.id) {
                                    purchaseConflict = conflict
                                } else {
                                    edit = try GroupPurchaseEditRequest(id: record.id, buyerName: groupName, practice: practice)
                                }
                            } catch {
                                self.error = "SlotIt couldn’t open this purchase. Try again."
                            }
                        }
                    }
                    .padding(.top, 6)
                }
            }
        }
    }

    private func dateText(_ key: String) -> String {
        let timeZone = practice.store.timeZone
        guard let time = try? AppointmentTime(civilDate: key, minuteOfDay: 720, zone: timeZone, duration: 1)
        else { return key }
        return time.start.formatted(Date.FormatStyle(timeZone: timeZone).month(.abbreviated).day().year())
    }

    private func upgradeRow(_ upgrade: VisitSessionUpgrade, date: String) -> some View {
        let quote = upgrade.quote
        let amount = currencyAmount(quote.charge, in: quote.currency, locale: locale)
        return HStack(alignment: .top, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Session Upgrade").font(.body.weight(.medium))
                Text("\(upgrade.base.people) to \(quote.package.people) people · \(quote.package.duration) min · \(amount)")
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Text(dateText(date)).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
        .padding(.vertical, 5)
    }
}

struct PackagePurchaseAmounts: View {
    let purchase: GroupPackagePurchase
    var showsSessionCount = false
    @Environment(\.locale) private var locale

    var body: some View {
        VStack(spacing: 6) {
            PackageDetailRow(label: "Price per Session", value: packageMoney(purchase.sessionPrice))
            if showsSessionCount {
                PackageDetailRow(label: "Sessions", value: purchase.sessions.formatted(.number.locale(locale)))
            }
            PackageDetailRow(label: "Subtotal", value: packageMoney(purchase.subtotal))
            PackageDetailRow(label: "Discount", value: packageMoney(purchase.discount))
            PackagePurchaseTotals(purchase: purchase, currency: purchase.currency, taxBasisPoints: purchase.taxBasisPoints,
                                  taxIncludedInPrice: purchase.taxIncludedInPrice)
        }
        .monospacedDigit()
        .accessibilityElement(children: .contain)
    }

    private func packageMoney(_ minorUnits: Int) -> String {
        currencyAmount(minorUnits, in: purchase.currency, locale: locale)
    }
}

private struct PackagePurchaseTotals: View {
    let purchase: GroupPackagePurchase?
    let currency: BillingCurrency
    let taxBasisPoints: Int
    let taxIncludedInPrice: Bool
    var zeroWhenMissing = false
    @Environment(\.locale) private var locale

    var body: some View {
        VStack(spacing: 6) {
            Divider()
            PackageDetailRow(label: "Charge", value: packageMoney(purchase?.charge)).fontWeight(.semibold)
            PackageDetailRow(label: "\(taxIncludedInPrice ? "Included Tax" : "Sales Tax") (\(taxRate))",
                             value: packageMoney(purchase?.includedTax))
            PackageDetailRow(label: "Before Tax", value: packageMoney(purchase?.beforeTax))
        }
    }

    private var taxRate: String {
        (Decimal(taxBasisPoints) / 10_000).formatted(.percent.precision(.fractionLength(0...2)).locale(locale))
    }

    private func packageMoney(_ units: Int?) -> String {
        guard let minorUnits = units ?? (zeroWhenMissing ? 0 : nil) else { return "—" }
        return currencyAmount(minorUnits, in: currency, locale: locale)
    }
}

struct PackageDetailRow: View {
    let label: String
    let value: String

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(label)
            Spacer()
            Text(value)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityValue(value)
    }
}
