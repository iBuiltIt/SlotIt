import SlotItDomain
import SlotItStore
import SwiftUI

struct PhoneSessionBalances: Sendable {
    let packages: [GroupPackage: Int]
    let earlierQuarterUnits: Int

    init(store: PracticeStore, clientID: UUID) throws {
        packages = try store.soloPackages(clientID: clientID).balances
        earlierQuarterUnits = try store.sessionBalance(for: clientID).remainingQuarterUnits
    }
}

struct PhoneAvailableSessions: View {
    let balances: PhoneSessionBalances?
    let loadFailed: Bool
    let retry: () -> Void

    @Environment(\.locale) private var locale

    var body: some View {
        Section("Available Sessions") {
            if loadFailed {
                Text(balances == nil ? "Session balances are unavailable." : "These balances may be out of date.")
                    .foregroundStyle(.secondary)
                Button("Try Again", action: retry)
            }
            if let balances {
                let packages = phonePurchaseAvailablePackages(balances.packages)
                ForEach(packages, id: \.self) { package in
                    LabeledContent(phonePurchasePackageLabel(package),
                                   value: balances.packages[package, default: 0].formatted(.number.locale(locale)))
                }
                if balances.earlierQuarterUnits > 0 {
                    let earlier = Decimal(balances.earlierQuarterUnits) / 4
                    LabeledContent("Earlier sessions", value: earlier.formatted(.number.locale(locale)))
                } else if packages.isEmpty && !loadFailed {
                    Text("No available sessions").foregroundStyle(.secondary)
                }
            } else if !loadFailed {
                ProgressView("Loading sessions")
            }
        }
    }
}

struct PhonePurchaseSection: View {
    enum Mode {
        case local(transfer: () -> Void)
        case connected(canBuy: Bool)

        var allowsHistoryEdits: Bool {
            if case .local = self { return true }
            return false
        }
    }

    let practice: PhonePractice
    let client: Client
    let dataRevision: Int
    let buy: () -> Void
    let mode: Mode

    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.tracksPayments) private var tracksPayments
    @State private var snapshot: PhoneSessionBalances?
    @State private var loadFailed = false
    @State private var refresh = 0
    @State private var hasBillingHistory = false

    private var canBuy: Bool {
        if case .connected(let canBuy) = mode { return canBuy && client.isActive(on: today) }
        return true
    }

    var body: some View {
        Group {
            if tracksPayments {
                billingSections
            } else if hasBillingHistory {
                Section {
                    purchaseHistory
                }
            }
        }
        .task(id: refresh) { await load() }
        .onChange(of: dataRevision) { refresh += 1 }
        .onChange(of: tracksPayments) { refresh += 1 }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { refresh += 1 }
        }
    }

    private var purchaseHistory: some View {
        NavigationLink("Purchase History", value: PhoneClientDestination.detail(.purchases(.client(client), allowsEdits: mode.allowsHistoryEdits)))
            .accessibilityIdentifier("open-purchase-history")
    }

    @ViewBuilder
    private var billingSections: some View {
        Section("Purchases") {
            purchaseHistory
            Button("Buy Sessions", systemImage: "cart.badge.plus", action: buy)
                .disabled(client.isArchived(on: today) || !canBuy)
                .accessibilityIdentifier("buy-sessions")
            if case .local(let transfer) = mode, !phonePurchaseAvailablePackages(snapshot?.packages ?? [:]).isEmpty {
                Button("Transfer Sessions…", systemImage: "arrow.left.arrow.right", action: transfer)
                    .disabled(loadFailed)
                    .accessibilityIdentifier("transfer-sessions")
            }
        }
        PhoneAvailableSessions(balances: snapshot, loadFailed: loadFailed) { refresh += 1 }
    }

    private var today: String { AppointmentTime.dayKey(practice.now, in: practice.calendar) }

    private func load() async {
        let clientID = client.id
        let request = refresh
        do {
            if !tracksPayments {
                let history = try await practice.reader.read { try $0.hasBillingHistory(for: clientID) }
                if !Task.isCancelled, request == refresh { hasBillingHistory = history }
                return
            }
            let balances = try await practice.reader.read { store in
                try PhoneSessionBalances(store: store, clientID: clientID)
            }
            guard !Task.isCancelled, request == refresh else { return }
            snapshot = balances
            loadFailed = false
        } catch {
            guard !Task.isCancelled, request == refresh else { return }
            loadFailed = true
        }
    }
}

enum PhonePurchaseOwner: Sendable {
    case client(Client)
    case group(ClientGroup)

    var id: UUID {
        switch self {
        case .client(let client): client.id
        case .group(let group): group.id
        }
    }

    var name: String {
        switch self {
        case .client(let client): client.name
        case .group(let group): group.roster.name
        }
    }

    var isGroup: Bool {
        if case .group = self { return true }
        return false
    }
}

struct PhonePurchaseHistory: View {
    let practice: PhonePractice
    let owner: PhonePurchaseOwner
    let dataRevision: Int
    let allowsEdits: Bool
    let didChange: () -> Void

    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.locale) private var locale
    @State private var items: [PurchaseHistoryItem]?
    @State private var refundConflictIDs: Set<UUID> = []
    @State private var checkingRefund: PurchaseHistoryItem?
    @State private var refundReview: PurchaseHistoryItem?
    @State private var loadedRefresh: Int?
    @State private var loadFailed = false
    @State private var refresh = 0

    var body: some View {
        List {
            if loadFailed {
                Section {
                    Text("Couldn’t load the latest purchases.").foregroundStyle(.secondary)
                    Button("Try Again") { refresh += 1 }
                }
            }
            if let items {
                Section {
                    if items.isEmpty && !loadFailed {
                        ContentUnavailableView("No purchases recorded", systemImage: "list.bullet")
                    }
                    ForEach(items) { item in
                        if let receipt = item.receipt, case .transaction(let id) = item.id {
                            let destination = PhoneClientDestination.detail(
                                .purchase(id, receipt, needsReview: item.needsReview, owner: owner, allowsEdits: allowsEdits)
                            )
                            NavigationLink(value: destination) {
                                row(item)
                            }
                            .accessibilityIdentifier("purchase-receipt-\(id.uuidString)")
                        } else if let id = refundConflictID(item) {
                            Button {
                                checkingRefund = item
                            } label: {
                                VStack(alignment: .leading, spacing: 6) {
                                    row(item)
                                    Label("Review Refund Conflict", systemImage: "exclamationmark.triangle")
                                        .font(.subheadline)
                                        .foregroundStyle(.tint)
                                }
                            }
                            .buttonStyle(.plain)
                            .disabled(checkingRefund != nil)
                            .accessibilityIdentifier("review-refund-conflict-\(id.uuidString)")
                        } else {
                            row(item)
                        }
                    }
                } header: {
                    Text(owner.name)
                }
            } else if !loadFailed {
                ProgressView("Loading purchase history")
            }
        }
        .navigationTitle(owner.isGroup ? "Group Purchase History" : "Purchases")
        .phoneWorkspaceMenu()
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await load() }
        .task(id: refresh) { await load() }
        .task(id: checkingRefund?.id) {
            if let checkingRefund { await openRefundReview(checkingRefund) }
        }
        .onChange(of: dataRevision) { refresh += 1 }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { refresh += 1 }
        }
        .sheet(item: $refundReview) { item in
            if allowsEdits, let id = item.legacyReceiptID {
                RefundConflictReview(store: practice.store, reader: practice.reader, purchaseID: id, onResolved: changed)
            }
        }
    }

    private func refundConflictID(_ item: PurchaseHistoryItem) -> UUID? {
        guard allowsEdits, !loadFailed, loadedRefresh == refresh, let id = item.legacyReceiptID,
              refundConflictIDs.contains(id) else { return nil }
        return id
    }

    private func openRefundReview(_ item: PurchaseHistoryItem) async {
        guard allowsEdits, let id = item.legacyReceiptID else { return }
        defer { if checkingRefund?.id == item.id { checkingRefund = nil } }
        let conflict = try? await practice.reader.read { try $0.refundState(purchaseID: id).needsResolution }
        guard !Task.isCancelled else { return }
        if conflict == true && refundConflictID(item) == id {
            refundReview = item
        } else {
            refresh += 1
        }
    }

    private func changed() {
        refresh += 1
        didChange()
    }

    private func row(_ item: PurchaseHistoryItem) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(item.title).font(.headline)
                Spacer()
                if let amount = item.amount {
                    Text(phonePurchaseMoney(amount.units, currency: amount.currency, locale: locale))
                        .monospacedDigit()
                } else if item.showsNoPayment {
                    Text("—").accessibilityLabel("No money changed hands")
                }
            }
            let date = dateLabel(item.date)
            Text(detail(for: item, date: date)).font(.subheadline).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
        .padding(.vertical, 2)
    }

    private func detail(for item: PurchaseHistoryItem, date: String) -> String {
        let count = item.sessions.map { value in
            if let original = item.originalTransferSessions { return "\(value) of \(original) sessions" }
            return value == 1 ? "1 session" : "\(value.formatted(.number.locale(locale))) sessions"
        }
        let package = item.package.map { phonePurchasePackageLabel($0, previousPeople: item.previousPeople) }
        return [date, count, package].compactMap { $0 }.joined(separator: " · ")
    }

    private func dateLabel(_ civilDate: String) -> String {
        phonePurchaseDateLabel(civilDate, calendar: practice.calendar, locale: locale)
    }

    private func load() async {
        let account = owner
        let request = refresh
        let includesRefundReview = allowsEdits
        do {
            let (entries, conflicts) = try await practice.reader.read { store in
                if case .group(let group) = account {
                    return (try store.groupFinances(groupID: group.id).purchases, Set<UUID>())
                }
                let entries = try store.sessionLog(for: account.id, includingCharges: true)
                let conflicts = includesRefundReview ? refundConflictReceiptIDs(in: entries, store: store) : []
                return (entries, conflicts)
            }
            guard !Task.isCancelled, request == refresh else { return }
            items = entries.compactMap { PurchaseHistoryItem($0, clientID: account.id) }
            refundConflictIDs = conflicts
            loadedRefresh = request
            loadFailed = false
        } catch {
            guard !Task.isCancelled, request == refresh else { return }
            loadFailed = true
        }
    }
}

private struct PurchaseHistoryItem: Identifiable {
    let id: SessionLogEntry.ID
    let date: String
    let title: String
    var sessions: Int?
    var originalTransferSessions: Int?
    var package: GroupPackage?
    var previousPeople: Int?
    var amount: (units: Int, currency: BillingCurrency)?
    var receipt: GroupPackagePurchase?
    var legacyReceiptID: UUID?
    var needsReview = false
    var showsNoPayment = false

    init?(_ entry: SessionLogEntry, clientID: UUID) {
        id = entry.id
        date = entry.date
        switch entry.activity {
        case .purchase(let purchase):
            title = "Purchase"
            sessions = purchase.sessions
            amount = (purchase.amount, .canadianDollar)
            if case .transaction(let id) = entry.id { legacyReceiptID = id }
        case .refund(let refund):
            title = "Refund"
            sessions = refund.sessions
            amount = (refund.amount, .canadianDollar)
        case .packagePurchase(let purchase), .packagePurchaseNeedsReview(let purchase):
            if case .packagePurchaseNeedsReview = entry.activity { needsReview = true }
            title = needsReview ? "Purchase needs review" : "Purchase"
            sessions = purchase.sessions
            package = purchase.package
            amount = (purchase.charge, purchase.currency)
            receipt = purchase
        case .packageCreditMove(let move, let applied):
            let direction: String
            if move.sourceGroupID != nil {
                direction = "Assigned from \(move.sourceName)"
            } else if clientID == move.recipientID {
                direction = "Transfer from \(move.sourceName)"
            } else {
                direction = "Transfer to \(move.recipientName)"
            }
            if let retained = entry.retainedTransferSessions {
                title = "Partially released · \(direction)"
                sessions = retained
                originalTransferSessions = move.sessions
            } else {
                title = entry.transferWasReleased ? "Released · \(direction)" : applied ? direction : "Needs review · \(direction)"
                sessions = move.sessions
            }
            package = move.package
            showsNoPayment = true
        case .sessionUpgrade(let upgrade):
            let quote = upgrade.quote
            title = "Session Upgrade"
            sessions = quote.sessions
            package = quote.package
            previousPeople = upgrade.base.people
            amount = (quote.charge, quote.currency)
        case .sessionCharge(let name, let billed, let payment, let needsReview):
            let status = if needsReview { "Charge needs review" }
                else if payment == .needsPayment { "Needs Payment" }
                else { "Session used" }
            title = "\(status) · \(name)"
            package = billed
            sessions = payment.purchaseID == nil ? nil : 1
        case .releasedAssignmentCharge(let name, let billed, _):
            title = "Released session charge · \(name)"
            sessions = 1
            package = billed
        case .visit, .groupVisit, .groupOverageAdjustment:
            return nil
        }
    }
}

struct PhonePurchaseDetails: View {
    let practice: PhonePractice
    let purchaseID: UUID
    let initial: GroupPackagePurchase
    let needsReview: Bool
    let owner: PhonePurchaseOwner
    let allowsEdits: Bool
    let dataRevision: Int
    let onEdit: (PhonePurchaseEditReceipt) -> Void
    let didChange: () -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.locale) private var locale
    @State private var revision: PhonePurchaseRevisionRequest?
    @State private var edit: PhonePurchaseRevisionRequest?
    @State private var deletion: PhonePurchaseRevisionRequest?
    @State private var purchaseConflict: PackagePurchaseConflictReview?
    @State private var selectedConflict: PackagePurchaseConflictReview?
    @State private var loadFailed = false
    @State private var pricingUnavailable = false
    @State private var removed = false
    @State private var refresh = 0
    @State private var error: String?

    var body: some View {
        List {
            if removed {
                ContentUnavailableView("This purchase was removed", systemImage: "receipt")
            } else {
                let purchase = revision?.purchase ?? initial
                if loadFailed {
                    Section {
                        Text("Couldn’t refresh this receipt.").foregroundStyle(.secondary)
                        Button("Try Again") { refresh += 1 }
                    }
                }
                Section {
                    LabeledContent("Purchase date", value: dateLabel(purchase))
                    LabeledContent("Pricing plan", value: purchase.planName)
                    LabeledContent("Package", value: phonePurchasePackageLabel(purchase.package))
                    LabeledContent("Price per Session", value: money(purchase.sessionPrice, purchase))
                    LabeledContent("Sessions", value: purchase.sessions.formatted(.number.locale(locale)))
                    LabeledContent("Subtotal", value: money(purchase.subtotal, purchase))
                    LabeledContent("Discount", value: money(purchase.discount, purchase))
                    if revision?.version.needsReview ?? needsReview {
                        Label("Purchase needs review", systemImage: "exclamationmark.circle")
                    }
                } header: {
                    Text(owner.name)
                }
                PhonePurchaseTotals(quote: purchase, currency: purchase.currency,
                                    taxRate: purchase.taxBasisPoints, taxIncluded: purchase.taxIncludedInPrice)
                if allowsEdits {
                    Section {
                        if let purchaseConflict {
                            Button("Review Purchase Conflict…") { selectedConflict = purchaseConflict }
                        } else {
                            Button("Edit Purchase…") { edit = revision }
                                .disabled(pricingUnavailable)
                                .accessibilityIdentifier("edit-purchase")
                            if !owner.isGroup {
                                Button("Delete Purchase…", role: .destructive) { deletion = revision }
                                    .accessibilityIdentifier("delete-purchase")
                            }
                            if pricingUnavailable {
                                Text("Review Pricing Settings before editing this purchase.").foregroundStyle(.secondary)
                                Button("Try Again") { refresh += 1 }
                            }
                        }
                    }
                    .disabled(loadFailed || revision == nil)
                }
            }
        }
        .navigationTitle("Purchase Details")
        .phoneWorkspaceMenu()
        .navigationBarTitleDisplayMode(.inline)
        .task(id: refresh) { await load() }
        .onChange(of: dataRevision) { refresh += 1 }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { refresh += 1 }
        }
        .sheet(item: $edit) { request in
            if allowsEdits {
                PhonePurchaseEditor(practice: practice, receipt: request, onEdit: onEdit) {
                    refresh += 1
                    didChange()
                }
            }
        }
        .sheet(isPresented: Binding(get: { selectedConflict != nil }, set: { if !$0 { selectedConflict = nil } })) {
            if let selectedConflict {
                PackagePurchaseConflictSheet(store: practice.store, review: selectedConflict, revision: refresh) {
                    refresh += 1
                    didChange()
                }
            }
        }
        .alert("Delete purchase?", isPresented: Binding(
            get: { allowsEdits && deletion != nil }, set: { if !$0 { deletion = nil } }
        ), presenting: deletion) { request in
            Button("Cancel", role: .cancel) {}
            Button("Delete Purchase", role: .destructive) { delete(request) }
        } message: { request in
            let purchase = request.purchase
            let quantity = purchase.sessions == 1 ? "1 session" : "\(purchase.sessions.formatted(.number.locale(locale))) sessions"
            Text("Remove the \(dateLabel(purchase)) purchase of \(quantity) for \(money(purchase.charge, purchase)).")
        }
        .alert("Couldn’t delete the purchase", isPresented: Binding(
            get: { error != nil }, set: { if !$0 { error = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(error ?? "")
        }
    }

    private func dateLabel(_ purchase: GroupPackagePurchase) -> String {
        phonePurchaseDateLabel(purchase.date, calendar: practice.calendar, locale: locale)
    }

    private func money(_ amount: Int, _ purchase: GroupPackagePurchase) -> String {
        phonePurchaseMoney(amount, currency: purchase.currency, locale: locale)
    }

    private func load() async {
        let id = purchaseID
        let request = refresh
        let includesPricing = allowsEdits
        do {
            let (version, pricing, conflict) = try await practice.reader.read { store in
                let version = try store.packagePurchaseVersion(id: id)
                let pricing = includesPricing ? (try? store.sessionPricing().settings) : nil
                let conflict = try includesPricing ? store.reviewPackagePurchaseConflict(id: id) : nil
                return (version, pricing, conflict)
            }
            guard !Task.isCancelled, request == refresh else { return }
            if let purchase = version.purchase {
                revision = PhonePurchaseRevisionRequest(id: id, version: version, purchase: purchase,
                                                       pricing: pricing ?? SessionPricing(), buyerName: owner.name)
            } else {
                revision = nil
            }
            removed = version.purchase == nil
            purchaseConflict = conflict
            pricingUnavailable = includesPricing && pricing == nil
            loadFailed = false
        } catch {
            guard !Task.isCancelled, request == refresh else { return }
            loadFailed = true
        }
    }

    private func delete(_ request: PhonePurchaseRevisionRequest) {
        guard allowsEdits else { return }
        do {
            let deleted = try practice.store.revisePackagePurchase(id: purchaseID, to: nil, ifCurrent: request.version)
            if deleted != request.version {
                onEdit(PhonePurchaseEditReceipt(title: "Delete Purchase", purchaseID: purchaseID,
                                              before: request.version, after: deleted))
            }
            didChange()
            dismiss()
        } catch {
            if (error as? GroupPurchaseEditError) == .sessionsInUse {
                self.error = "Sessions from this purchase have already been used or transferred."
            } else {
                self.error = phonePurchaseError(error)
                refresh += 1
            }
        }
    }
}

func phonePurchaseAvailablePackages(_ balances: [GroupPackage: Int]) -> [GroupPackage] {
    balances.filter { $0.value > 0 }.keys.sorted { ($0.duration, $0.people) < ($1.duration, $1.people) }
}

func phonePurchasePackageLabel(_ package: GroupPackage, previousPeople: Int? = nil) -> String {
    if let previousPeople { return "\(package.duration) min · \(previousPeople) to \(package.people) people" }
    return package.label
}

func phonePurchaseDateLabel(_ civilDate: String, calendar: Calendar, locale: Locale) -> String {
    let zone = calendar.timeZone
    let format = Date.FormatStyle(locale: locale, calendar: calendar, timeZone: zone).month(.abbreviated).day().year()
    return phonePurchaseDate(civilDate, zone: zone)?.formatted(format) ?? civilDate
}
