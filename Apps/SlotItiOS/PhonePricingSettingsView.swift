import SlotItDomain
import SlotItStore
import SwiftUI

struct PhonePricingEditReceipt: Sendable {
    let before: SessionPricingSnapshot
    let after: SessionPricingSnapshot
}

struct PhonePricingSyncAccess {
    let binding: () -> PracticeSyncBinding?
}

struct PhonePricingSettingsView: View {
    let practice: PhonePractice
    let onEdit: (PhonePricingEditReceipt) -> Void
    let didSave: () -> Void
    var syncAccess: PhonePricingSyncAccess?
    var syncRevision = 0

    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @Environment(\.scenePhase) private var scenePhase
    @State private var draft = PhonePricingDraft()
    @State private var baseline: PhonePricingDraft?
    @State private var revisionID: UUID?
    @State private var draftLocale: Locale?
    @State private var newDuration = ""
    @State private var navigation = PhoneSheetNavigation<Page>()
    @State private var request = Load()
    @State private var needsReload = false
    @State private var loadFailed = false
    @State private var confirmingClose = false
    @State private var confirmingRevert = false
    @State private var opening = false
    @State private var saving = false
    @State private var savedNotice = false
    @State private var error: String?

    private enum Page: Hashable {
        case currency
        case plan(UUID)
    }

    private struct Load: Equatable {
        var discard = false
        var attempt = 0
    }

    private var hasChanges: Bool { baseline != nil && (draft != baseline || !newDuration.isEmpty) }
    private var accessAvailable: Bool { syncAccess == nil || syncAccess?.binding() != nil }
    private var canSave: Bool {
        accessAvailable && baseline != nil && draft != baseline && !needsReload && !loadFailed && !opening && !saving
    }

    var body: some View {
        NavigationStack(path: Binding(get: { navigation.path }, set: { navigation.open($0) })) {
            Form {
                if !accessAvailable {
                    ContentUnavailableView("Pricing settings are unavailable", systemImage: "tag.slash")
                } else if baseline != nil {
                    statusRows
                    currency
                    sessions
                    planList
                    tax
                    discounts
                    if hasChanges && !needsReload {
                        Button("Revert Changes…") { confirmingRevert = true }
                    }
                } else if loadFailed {
                    ContentUnavailableView {
                        Label("Pricing settings are unavailable", systemImage: "tag.slash")
                    } actions: {
                        Button("Try Again") { reload(discard: false) }
                    }
                } else {
                    ProgressView("Opening pricing settings")
                }
            }
            .navigationTitle("Pricing Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(hasChanges ? "Cancel" : "Done", action: close)
                        .keyboardShortcut(.cancelAction)
                        .disabled(saving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save", action: save)
                        .keyboardShortcut("s", modifiers: .command)
                        .disabled(!canSave)
                        .accessibilityLabel("Save Pricing")
                        .accessibilityIdentifier("save-pricing")
                }
            }
            .navigationDestination(for: Page.self) { destination in
                pricingPage(destination)
                    .navigationBarBackButtonHidden()
            }
        }
        .safeAreaInset(edge: .bottom, alignment: .leading, spacing: 0) {
            PhoneNavigationControls(canGoBack: !navigation.path.isEmpty, canGoForward: !navigation.forwardPath.isEmpty,
                                    back: { navigation.back() }, forward: { navigation.forward() },
                                    accessibilityPrefix: "sheet")
                .frame(maxWidth: .infinity, alignment: .leading)
                .background {
                    // Keep a price from showing after its group size scrolls behind Back.
                    if case .plan = navigation.path.last {
                        Color(uiColor: .systemGroupedBackground).ignoresSafeArea(edges: .bottom)
                    }
                }
        }
        .interactiveDismissDisabled(hasChanges || saving)
        .task(id: request) { await load(request) }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { reload(discard: false) }
        }
        .onChange(of: syncRevision) { _, _ in
            if accessAvailable { reload(discard: false) }
        }
        .onChange(of: accessAvailable) { _, available in
            if available { reload(discard: false) }
        }
        .onChange(of: draft) { _, _ in
            if draft != baseline { savedNotice = false }
        }
        .alert("Discard pricing changes?", isPresented: $confirmingClose) {
            Button("Keep Editing", role: .cancel) {}
            Button("Discard Changes", role: .destructive) { dismiss() }
        } message: {
            Text("Your edits to pricing settings will be lost.")
        }
        .alert("Reload saved pricing?", isPresented: $confirmingRevert) {
            Button("Keep Draft", role: .cancel) {}
            Button("Discard Changes & Reload", role: .destructive) { reload(discard: true) }
        } message: {
            Text("Your draft will be replaced with saved pricing if SlotIt can read it.")
        }
        .alert("Check Pricing Settings", isPresented: Binding(
            get: { error != nil }, set: { if !$0 { error = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(error ?? "")
        }
    }

    @ViewBuilder
    private func pricingPage(_ destination: Page) -> some View {
        switch destination {
        case .currency:
            PhonePricingCurrencyPicker(selection: $draft.currency)
        case .plan(let id):
            if !accessAvailable {
                ContentUnavailableView("Pricing settings are unavailable", systemImage: "tag.slash")
            } else if let plan = draft.plans.first(where: { $0.id == id }) {
                PhonePricingPlanEditor(plan: planBinding(plan), durations: draft.durations,
                                       capacity: draft.capacity, currency: draft.currency, canEdit: !needsReload) {
                    navigation.open([])
                    draft.removePlan(id)
                }
            } else {
                ContentUnavailableView("This plan was removed", systemImage: "tag")
            }
        }
    }

    @ViewBuilder
    private var statusRows: some View {
        if needsReload {
            Section {
                Label("Pricing changed while you were editing.", systemImage: "exclamationmark.circle")
                    .foregroundStyle(.orange)
                Button("Reload Saved Pricing…") { confirmingRevert = true }
            }
        }
        if loadFailed {
            Section {
                Text("Couldn’t check the latest pricing.").foregroundStyle(.secondary)
                Button("Try Again") { reload(discard: false) }
            }
        }
        if savedNotice {
            Text("Pricing saved.").foregroundStyle(.secondary)
                .accessibilityIdentifier("pricing-saved")
        }
    }

    private var currency: some View {
        Section {
            NavigationLink(value: Page.currency) {
                LabeledContent("Currency", value: currencyLabel(draft.currency.code))
            }
            .accessibilityIdentifier("pricing-currency")
        } footer: {
            if let baseline, baseline.currency != draft.currency {
                Text("New purchases use \(draft.currency.code). Review your price amounts before saving.")
            }
        }
        .disabled(needsReload)
    }

    private var sessions: some View {
        Section {
            LabeledContent("Maximum people") {
                TextField("Maximum people", text: $draft.capacityText)
                    .keyboardType(.numberPad)
                    .multilineTextAlignment(.trailing)
                    .accessibilityIdentifier("pricing-maximum-people")
            }
            ForEach(draft.durations, id: \.self) { duration in
                HStack {
                    Text("\(duration) minutes")
                    Spacer()
                    Button(role: .destructive) {
                        draft.removeDuration(duration)
                    } label: {
                        PhoneRowActionIcon(systemName: "minus.circle", tint: .red)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Remove \(duration)-minute duration")
                }
            }
            TextField("Duration in minutes", text: $newDuration)
                .keyboardType(.numberPad)
                .onSubmit(addDuration)
                .accessibilityIdentifier("pricing-new-duration")
            Button("Add Duration", systemImage: "plus", action: addDuration)
                .disabled(newDuration.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .accessibilityIdentifier("pricing-add-duration")
        } header: {
            Text("Sessions")
        } footer: {
            if draft.ratesAboveCapacity, let capacity = draft.capacity {
                Text("Saving will remove prices for more than \(capacity) people.")
            }
        }
        .disabled(needsReload)
    }

    private var planList: some View {
        Section("Pricing Plans") {
            ForEach(draft.plans) { plan in
                NavigationLink(plan.title, value: Page.plan(plan.id))
                    .swipeActions {
                        Button("Remove", role: .destructive) { draft.removePlan(plan.id) }
                    }
                    .accessibilityAction(named: Text("Remove \(plan.title)")) { draft.removePlan(plan.id) }
            }
            Button("Add Plan", systemImage: "plus") {
                let id = draft.addPlan()
                navigation.open([.plan(id)])
            }
            .accessibilityIdentifier("pricing-add-plan")
            if !draft.plans.isEmpty {
                Picker("Default price plan", selection: $draft.defaultPlanID) {
                    ForEach(draft.plans) { plan in Text(plan.title).tag(Optional(plan.id)) }
                }
                .accessibilityHint("New clients start with this plan.")
            }
        }
        .disabled(needsReload)
    }

    private var tax: some View {
        Section("Sales Tax") {
            TextField("Tax rate (%)", text: $draft.taxRate).keyboardType(.decimalPad)
                .accessibilityIdentifier("pricing-tax-rate")
            Toggle("Included in price", isOn: $draft.taxIncluded)
        }
        .disabled(needsReload)
    }

    private var discounts: some View {
        Section("Package Discounts") {
            ForEach($draft.discounts) { $band in
                VStack(alignment: .leading, spacing: 8) {
                    if let first = draft.firstQuantity(in: band.id) {
                        Text("From \(first.formatted()) sessions").font(.caption).foregroundStyle(.secondary)
                    }
                    if band.maximum != nil {
                        TextField("Through (sessions)", text: Binding(get: { band.maximum ?? "" }, set: { band.maximum = $0 }))
                            .keyboardType(.numberPad)
                    } else {
                        Text("No limit").font(.subheadline)
                    }
                    TextField("Discount (%)", text: $band.percentage).keyboardType(.decimalPad)
                }
                if draft.discounts.count > 1 {
                    let first = draft.firstQuantity(in: band.id)
                    Button("Remove Band", role: .destructive) { draft.removeBand(band.id) }
                        .accessibilityLabel(first.map { "Remove discount band starting at \($0)" } ?? "Remove discount band")
                }
            }
            Button("Add Discount Band", systemImage: "plus") { draft.addBand() }
                .accessibilityIdentifier("pricing-add-discount")
        }
        .disabled(needsReload)
    }

    private func planBinding(_ plan: PhonePricingDraft.Plan) -> Binding<PhonePricingDraft.Plan> {
        Binding {
            draft.plans.first(where: { $0.id == plan.id }) ?? plan
        } set: { replacement in
            guard let index = draft.plans.firstIndex(where: { $0.id == plan.id }) else { return }
            draft.plans[index] = replacement
        }
    }

    private func currencyLabel(_ code: String) -> String {
        guard let name = locale.localizedString(forCurrencyCode: code) else { return code }
        return "\(name) (\(code))"
    }

    private func addDuration() {
        guard let duration = PhonePricingNumber.whole(newDuration), (1...1440).contains(duration),
              !draft.durations.contains(duration) else {
            error = "Enter a duration from 1 to 1,440 minutes that you haven’t added yet."
            return
        }
        draft.durations.append(duration)
        draft.durations.sort()
        newDuration = ""
    }

    private func reload(discard: Bool) {
        opening = true
        request = Load(discard: discard, attempt: request.attempt + 1)
    }

    private func load(_ query: Load) async {
        guard accessAvailable else { return }
        do {
            let (settings, revision) = try await practice.reader.read { try $0.sessionPricing() }
            guard !Task.isCancelled, query == request, accessAvailable else { return }
            opening = false
            loadFailed = false
            if !query.discard && baseline != nil && revision == revisionID { return }
            if hasChanges && !query.discard {
                needsReload = true
                return
            }
            let loaded = PhonePricingDraft(settings, locale: locale)
            draft = loaded
            baseline = loaded
            revisionID = revision
            draftLocale = locale
            newDuration = ""
            needsReload = false
            savedNotice = false
        } catch {
            guard !Task.isCancelled, query == request else { return }
            opening = false
            loadFailed = true
        }
    }

    private func close() {
        if hasChanges { confirmingClose = true }
        else { dismiss() }
    }

    private func save() {
        guard canSave, let draftLocale else { return }
        saving = true
        defer { saving = false }
        do {
            let next = try draft.settings(locale: draftLocale)
            let binding = syncAccess?.binding()
            guard syncAccess == nil || binding != nil else { return }
            let (before, after) = try practice.store.editSessionPricing(next, expectedRevisionID: revisionID)
            let saved = PhonePricingDraft(after.settings, locale: draftLocale)
            draft = saved
            baseline = saved
            revisionID = after.revisionID
            savedNotice = true
            if before != after { onEdit(PhonePricingEditReceipt(before: before, after: after)) }
            didSave()
        } catch SessionPricingError.settingsChanged {
            needsReload = true
        } catch AttendanceError.billingTermsNeedReview {
            error = "Pricing changes need review before you can save."
        } catch let problem as SessionPricingError {
            error = message(problem)
        } catch {
            self.error = "Couldn’t save pricing. Try again."
        }
    }

    private func message(_ problem: SessionPricingError) -> String {
        switch problem {
        case .invalidDuration: "Enter a session length from 1 to 1,440 minutes."
        case .invalidCapacity: "Enter a whole number of people, starting at 1."
        case .invalidPlan: "Give each pricing plan a different name."
        case .invalidDefaultPlan: "Choose an available default price plan."
        case .invalidPrice:
            "Enter prices from 0 to 10,000,000 \(draft.currency.code) using the currency’s decimal places."
        case .invalidTaxRate: "Enter a tax rate from 0% to 100%, with up to two decimal places."
        case .invalidDiscountBands:
            "Enter increasing whole-number limits and discounts from 0% to 100%, with up to two decimal places."
        case .invalidCurrency: "Choose an available currency."
        case .settingsChanged: "Reload saved pricing to continue."
        }
    }
}
