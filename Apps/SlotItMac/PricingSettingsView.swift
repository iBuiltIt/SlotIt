import SwiftUI
import SlotItDomain
import SlotItStore

struct PricingSettingsView: View {
    let practice: CalendarPractice?
    #if (DEBUG && SLOTIT_DEVELOPMENT_SYNC) || SLOTIT_CUSTOMER_SYNC
    var sync: DevelopmentSyncHost?
    #endif
    @Environment(\.locale) private var locale
    @Environment(\.pricingSettingsRevision) private var pricingSettingsRevision
    @State private var store: PracticeStore?
    @State private var saved: PricingDraft?
    @State private var revisionID: UUID?
    @State private var draft = PricingDraft()
    @State private var newDuration = ""
    @State private var selectedPlan: UUID?
    @State private var message: String?
    @State private var needsReload = false
    @State private var showingHours = false

    private var canSave: Bool { practice?.tracksPayments != false && saved != nil && draft != saved && draft.capacity != nil && !needsReload }
    private var hasChanges: Bool { saved != nil && (draft != saved || !newDuration.isEmpty) }

    var body: some View {
        Group {
            if practice?.tracksPayments == false {
                ScrollView {
                    settingsHeader.frame(maxWidth: .infinity, alignment: .leading).padding(20)
                }
            } else if let saved {
                settings(saved)
            } else {
                VStack {
                    settingsHeader.padding([.horizontal, .top], 20)
                    if let message {
                        ContentUnavailableView {
                            Label("Pricing settings are unavailable", systemImage: "exclamationmark.circle")
                        } description: {
                            Text(message)
                        } actions: {
                            Button("Try Again", action: load)
                        }
                    } else {
                        ProgressView("Opening pricing settings…")
                    }
                }
            }
        }
        .frame(width: 690, height: 625)
        .sheet(isPresented: $showingHours) {
            if let practice {
                PracticeHoursSettings(store: practice.store, reader: practice.reader,
                                      revision: practice.practiceHoursRevision, canWrite: canEditPracticeHours) {
                    practice.refreshPracticeHours()
                    #if (DEBUG && SLOTIT_DEVELOPMENT_SYNC) || SLOTIT_CUSTOMER_SYNC
                    sync?.localEditCommitted()
                    #endif
                }
                .frame(width: 470, height: 470)
            }
        }
        .background { QuitDraftObserver { hasChanges ? "pricing settings" : nil } }
        .focusedSceneValue(\.settingsSaveAction, saveAction)
        .focusedSceneValue(\.profileUndoContext, practice.map { ProfileUndoContext(practice: $0, editingProfile: canSave) })
        .task(id: practice?.tracksPayments) {
            if saved == nil, practice?.tracksPayments != false { load() }
        }
        .onChange(of: draft) {
            if draft != saved && !needsReload { message = nil }
        }
        .onChange(of: pricingSettingsRevision) {
            guard let store, let current = try? store.sessionPricing(), current.revisionID != revisionID else { return }
            if hasChanges || needsReload {
                needsReload = true
                message = "Pricing changed while you were editing. Reload the saved settings to continue."
            } else {
                load()
            }
        }
    }

    private var settingsHeader: some View {
        VStack(alignment: .leading, spacing: 12) {
            practiceHoursButton
            iCloudSettings
            if let practice {
                PaymentTrackingToggle(enabled: practice.tracksPayments, canWrite: canEditPracticeHours(),
                                      save: practice.setTracksPayments)
                    .toggleStyle(.checkbox)
            }
        }
    }

    @ViewBuilder
    private var practiceHoursButton: some View {
        if practice != nil {
            Button("Practice Hours…", systemImage: "clock") { showingHours = true }
                .disabled(!canEditPracticeHours())
        }
    }

    private func canEditPracticeHours() -> Bool {
        guard let practice else { return false }
        do {
            _ = try practice.pricingSyncBinding?()
            return true
        } catch {
            return false
        }
    }

    @ViewBuilder
    private var iCloudSettings: some View {
        #if (DEBUG && SLOTIT_DEVELOPMENT_SYNC) || SLOTIT_CUSTOMER_SYNC
        if let sync { MacSyncSettings(sync: sync) }
        #endif
    }

    private var saveAction: SettingsSaveAction {
        let action: (() -> Void)? = canSave ? { save() } : nil
        return SettingsSaveAction(save: action)
    }

    private func settings(_ saved: PricingDraft) -> some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    settingsHeader
                    currency
                    HStack(alignment: .top, spacing: 16) {
                        sessionSetup.frame(maxWidth: .infinity)
                        planSetup.frame(maxWidth: .infinity)
                    }
                    if draft.capacity != nil { prices }
                    tax
                    discounts
                }
                .padding(20)
            }
            Divider()
            HStack {
                if let message {
                    Text(message).foregroundStyle(.secondary)
                }
                Spacer()
                Button(needsReload ? "Reload Saved Settings" : "Revert Changes", action: load)
                    .disabled(!needsReload && !hasChanges)
                Button("Save Pricing", action: save)
                    .buttonStyle(.borderedProminent)
                    .disabled(!canSave)
            }
            .padding(16)
        }
    }

    private var currency: some View {
        GroupBox("Currency") {
            VStack(alignment: .leading, spacing: 8) {
                BillingCurrencyPicker(selection: $draft.currency)
                if let saved, saved.currency != draft.currency {
                    Text("New purchases will use \(draft.currency.code). Review the price amounts before saving.")
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(4)
        }
    }

    private var sessionSetup: some View {
        GroupBox("Sessions") {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("Maximum people per session")
                    Spacer()
                    TextField("Maximum people per session", text: $draft.capacityText)
                        .labelsHidden()
                        .frame(width: 55)
                }
                if let notice = draft.capacityNotice {
                    Text(notice).foregroundStyle(.secondary)
                }
                Divider()
                ForEach(draft.durations, id: \.self) { minutes in
                    HStack {
                        Text("\(minutes) minutes")
                        Spacer()
                        Button {
                            draft.removeDuration(minutes)
                        } label: {
                            Image(systemName: "minus.circle")
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Remove \(minutes)-minute duration")
                        .help("Remove \(minutes)-minute duration")
                    }
                }
                HStack {
                    TextField("Duration in minutes", text: $newDuration, prompt: Text("Minutes"))
                        .labelsHidden()
                        .onSubmit(addDuration)
                    Button("Add Duration", action: addDuration)
                        .disabled(newDuration.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            .padding(4)
        }
    }

    private var planSetup: some View {
        GroupBox("Pricing Plans") {
            VStack(alignment: .leading, spacing: 10) {
                ForEach($draft.plans) { $plan in
                    HStack {
                        TextField("Plan name", text: $plan.name, prompt: Text("Plan name"))
                            .labelsHidden()
                        Button {
                            let id = plan.id
                            draft.removePlan(id)
                            if selectedPlan == id { selectedPlan = draft.plans.first?.id }
                        } label: {
                            Image(systemName: "minus.circle")
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Remove plan \(plan.title)")
                        .help("Remove plan \(plan.title)")
                    }
                }
                Button("Add Plan") {
                    selectedPlan = draft.addPlan()
                }
                if !draft.plans.isEmpty {
                    Picker("Default price plan", selection: $draft.defaultPlanID) {
                        ForEach(draft.plans) { Text($0.title).tag(Optional($0.id)) }
                    }
                    .help("New clients start with this plan.")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(4)
        }
    }

    private var prices: some View {
        GroupBox("Session Prices") {
            VStack(alignment: .leading, spacing: 10) {
                if let selectedPlan, let plan = draft.plans.first(where: { $0.id == selectedPlan }),
                   !draft.durations.isEmpty, let maximum = draft.capacity {
                    Picker("Plan", selection: $selectedPlan) {
                        ForEach(draft.plans) { option in
                            Text(option.title).tag(Optional(option.id))
                        }
                    }
                    .fixedSize()
                    Text("Enter the session price in \(draft.currency.code). Leave a price blank to make that session unavailable for purchase.")
                        .foregroundStyle(.secondary)
                    HStack(alignment: .top, spacing: 12) {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Duration").fontWeight(.medium).frame(height: 20)
                            ForEach(draft.durations, id: \.self) { minutes in
                                Text("\(minutes) min").frame(height: 26)
                            }
                        }
                        .padding(.vertical, 5)
                        ScrollView(.horizontal) {
                            LazyHStack(alignment: .top, spacing: 8) {
                                ForEach(1...maximum, id: \.self) { people in
                                    let headcount = people == 1 ? "1 person" : "\(people) people"
                                    VStack(alignment: .leading, spacing: 6) {
                                        Text(headcount)
                                            .fontWeight(.medium)
                                            .lineLimit(1)
                                            .frame(height: 20)
                                        ForEach(draft.durations, id: \.self) { minutes in
                                            TextField("", text: priceBinding(planID: plan.id, minutes: minutes, people: people))
                                                .accessibilityLabel("\(plan.title), \(minutes) minutes, \(headcount)")
                                                .multilineTextAlignment(.trailing)
                                                .frame(height: 26)
                                        }
                                    }
                                    .frame(width: 95)
                                }
                            }
                            .padding(5)
                        }
                        .id(plan.id)
                    }
                } else {
                    Text("Add a duration and a plan to set prices.")
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(4)
        }
    }

    private var tax: some View {
        GroupBox("Sales Tax") {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Tax rate (%)")
                    TextField("Tax rate (%)", text: $draft.taxRate)
                        .labelsHidden()
                        .multilineTextAlignment(.trailing)
                        .frame(width: 72)
                    Spacer()
                }
                Toggle("Included in price", isOn: $draft.taxIncluded)
                    .toggleStyle(.checkbox)
            }
            .padding(4)
        }
    }

    private var discounts: some View {
        GroupBox("Package Discounts") {
            VStack(alignment: .leading, spacing: 8) {
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
                    GridRow {
                        Text("From").frame(width: 55, alignment: .leading)
                        Text("Through").frame(width: 90, alignment: .leading)
                        Text("Discount (%)").frame(width: 100, alignment: .leading)
                        Color.clear.frame(width: 20, height: 1)
                    }
                    .fontWeight(.medium)
                    ForEach($draft.discounts) { $band in
                        let first = draft.firstQuantity(in: band.id)
                        GridRow {
                            Text(first.map(String.init) ?? "–")
                            if band.maximum == nil {
                                Text("No limit")
                            } else {
                                TextField("Last quantity in band",
                                          text: Binding(get: { band.maximum ?? "" }, set: { band.maximum = $0 }),
                                          prompt: Text("Last quantity"))
                                    .labelsHidden()
                                    .frame(width: 90)
                            }
                            TextField("Discount percentage", text: $band.percentage)
                                .labelsHidden()
                                .frame(width: 100)
                            if draft.discounts.count > 1 {
                                Button {
                                    draft.removeBand(band.id)
                                } label: {
                                    Image(systemName: "minus.circle")
                                }
                                .buttonStyle(.borderless)
                                .accessibilityLabel("Remove discount band starting at \(first.map(String.init) ?? "unknown")")
                            }
                        }
                    }
                }
                Button("Add Discount Band") {
                    draft.addBand()
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(4)
        }
    }

    private func priceBinding(planID: UUID, minutes: Int, people: Int) -> Binding<String> {
        let slot = PricingDraft.Rate(minutes: minutes, people: people)
        return Binding {
            draft.plans.first { $0.id == planID }?.rates[slot] ?? ""
        } set: { text in
            guard let index = draft.plans.firstIndex(where: { $0.id == planID }) else { return }
            draft.plans[index].rates[slot] = text.isEmpty ? nil : text
        }
    }

    private func addDuration() {
        guard draft.addDuration(newDuration) else {
            message = PricingDraft.durationNotice
            return
        }
        newDuration = ""
    }

    private func load() {
        do {
            let store = try practice?.store ?? store ?? openMacPracticeStore()
            let current = try store.sessionPricing()
            self.store = store
            revisionID = current.revisionID
            let loaded = PricingDraft(current.settings, locale: locale)
            draft = loaded
            saved = loaded
            selectedPlan = loaded.plans.contains { $0.id == selectedPlan } ? selectedPlan : loaded.plans.first?.id
            newDuration = ""
            needsReload = false
            message = nil
        } catch PracticeOpenError.newerPractice {
            message = newerPracticeMessage
        } catch {
            message = "SlotIt couldn’t read the saved pricing settings. Try again."
        }
    }

    private func save() {
        guard canSave, let store else { return }
        do {
            let settings = try draft.settings()
            _ = try practice?.pricingSyncBinding?()
            let (before, after) = try store.editSessionPricing(settings, expectedRevisionID: revisionID)
            revisionID = after.revisionID
            // Rebuild normalized fields while keeping discount row identities and keyboard focus.
            draft.keepSavedValues(after.settings)
            saved = draft
            message = "Pricing saved."
            practice?.recordPricingEdit(before: before, after: after)
        } catch SessionPricingError.settingsChanged {
            needsReload = true
            message = "Pricing changed while you were editing. Reload the saved settings to continue."
        } catch let problem as SessionPricingError {
            message = draft.message(problem)
        } catch {
            message = "SlotIt couldn’t save pricing. Try again."
        }
    }
}

private struct BillingCurrencyPicker: View {
    @Environment(\.locale) private var locale
    @Binding var selection: BillingCurrency
    @State private var showingChoices = false
    @State private var highlighted = ""
    @State private var prefix = ""
    @State private var lastType: ContinuousClock.Instant?
    @FocusState private var choicesFocused: Bool

    private struct Choice {
        let code: String
        let name: String
    }

    private var choices: [Choice] {
        BillingCurrency.availableCodes.union([selection.code])
            .map { Choice(code: $0, name: locale.localizedString(forCurrencyCode: $0) ?? $0) }
            .sorted {
                let order = $0.name.compare($1.name, options: .caseInsensitive, locale: locale)
                return order == .orderedSame ? $0.code < $1.code : order == .orderedAscending
            }
    }

    var body: some View {
        Button {
            highlighted = selection.code
            prefix = ""
            lastType = nil
            showingChoices = true
        } label: {
            HStack {
                Text(label(for: selection.code, name: locale.localizedString(forCurrencyCode: selection.code) ?? selection.code))
                Image(systemName: "chevron.up.chevron.down")
                    .font(.caption)
            }
        }
        .accessibilityLabel("Currency")
        .accessibilityValue(label(for: selection.code, name: locale.localizedString(forCurrencyCode: selection.code) ?? selection.code))
        .popover(isPresented: $showingChoices, arrowEdge: .bottom) {
            let choices = choices
            ScrollViewReader { scroll in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(choices, id: \.code) { choice in
                            Button {
                                choose(choice.code)
                            } label: {
                                HStack(spacing: 8) {
                                    Image(systemName: "checkmark")
                                        .opacity(choice.code == selection.code ? 1 : 0)
                                        .accessibilityHidden(true)
                                    Text(label(for: choice.code, name: choice.name))
                                    Spacer(minLength: 0)
                                }
                                .padding(.vertical, 5)
                                .padding(.horizontal, 8)
                                .contentShape(Rectangle())
                                .background {
                                    if choice.code == highlighted {
                                        RoundedRectangle(cornerRadius: 5).fill(Color.accentColor.opacity(0.18))
                                    }
                                }
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(choice.code == selection.code ? .isSelected : [])
                            .id(choice.code)
                        }
                    }
                    .padding(6)
                }
                .frame(width: 335, height: 300)
                .focusable()
                .focused($choicesFocused)
                .accessibilityLabel("Currencies")
                .onKeyPress(phases: .down) { press in handle(press, choices: choices) }
                .task {
                    await Task.yield()
                    scroll.scrollTo(highlighted, anchor: .center)
                    choicesFocused = true
                }
                .onChange(of: highlighted) { _, code in scroll.scrollTo(code, anchor: .center) }
            }
        }
    }

    private func handle(_ press: KeyPress, choices: [Choice]) -> KeyPress.Result {
        switch press.key {
        case .escape: showingChoices = false
        case .return, .space: choose(highlighted)
        case .upArrow, .downArrow:
            guard let index = choices.firstIndex(where: { $0.code == highlighted }) else { return .ignored }
            let next = index + (press.key == .upArrow ? -1 : 1)
            if choices.indices.contains(next) { highlighted = choices[next].code }
            prefix = ""
            lastType = nil
        default:
            guard press.modifiers.intersection([.command, .control, .option]).isEmpty,
                  !press.characters.isEmpty, press.characters.allSatisfy(\.isLetter) else { return .ignored }
            let now = ContinuousClock.now
            if let lastType, lastType.duration(to: now) <= .milliseconds(600) {
                prefix += press.characters
            } else {
                prefix = press.characters
            }
            lastType = now
            let query = searchKey(prefix)
            if let match = choices.first(where: { searchKey($0.code).hasPrefix(query) || searchKey($0.name).hasPrefix(query) }) {
                highlighted = match.code
            }
        }
        return .handled
    }

    private func choose(_ code: String) {
        if code == selection.code || BillingCurrency.availableCodes.contains(code) {
            selection = BillingCurrency(code: code) ?? selection
            showingChoices = false
        }
    }

    private func searchKey(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: locale)
    }

    private func label(for code: String, name: String) -> String {
        let formatter = NumberFormatter()
        formatter.locale = locale
        formatter.numberStyle = .currency
        formatter.currencyCode = code
        if let symbol = formatter.currencySymbol, symbol != code {
            return "\(name) (\(code), \(symbol))"
        }
        return "\(name) (\(code))"
    }
}
