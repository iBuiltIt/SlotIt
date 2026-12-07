import SwiftUI
import SlotItStore
#if (DEBUG && SLOTIT_DEVELOPMENT_SYNC) || SLOTIT_CUSTOMER_SYNC
import SlotItSync
#endif

@main
struct SlotItiOSApp: App {
    var body: some Scene {
        WindowGroup {
            #if DEBUG
            if PhonePrepaidReviewLaunch.isRequested {
                PhonePrepaidReviewWorkspace()
            } else {
                regularWorkspace
            }
            #else
            regularWorkspace
            #endif
        }
    }

    @ViewBuilder
    private var regularWorkspace: some View {
        #if (DEBUG && SLOTIT_DEVELOPMENT_SYNC) || SLOTIT_CUSTOMER_SYNC
        #if DEBUG && SLOTIT_DEVELOPMENT_SYNC
        let arguments = ProcessInfo.processInfo.arguments
        let usesVerificationFixture = arguments.contains("--fake-practice") && arguments.contains("--verification-workspace")
        #else
        let usesVerificationFixture = false
        #endif
        if !usesVerificationFixture &&
            (DevelopmentSyncHost.usesSharedPracticeSetup || (!PhonePractice.requestsDevelopmentSetup && PhoneDevelopmentTrial.isSelected)) {
            PhoneDevelopmentTrial()
        } else {
            PhoneWorkspace()
        }
        #else
        PhoneWorkspace()
        #endif
    }
}

private struct PhoneWorkspace: View {
    @State private var practice: PhonePractice?
    @State private var needsSetup = false
    @State private var openError: String?
    @State private var openAttempt = 0
    #if (DEBUG && SLOTIT_DEVELOPMENT_SYNC) || SLOTIT_CUSTOMER_SYNC
    @State private var setupWorkspace: PhoneSetupDevelopmentWorkspace?
    @State private var setupSync: DevelopmentSyncHost?
    @State private var showsConnectedWorkspace = false
    #endif

    var body: some View {
        Group {
            #if (DEBUG && SLOTIT_DEVELOPMENT_SYNC) || SLOTIT_CUSTOMER_SYNC
            if showsConnectedWorkspace, let setupWorkspace, let setupSync {
                PhoneDevelopmentTrial(setupWorkspace: setupWorkspace, sync: setupSync, onOpenLocal: reopen)
            } else { localContent }
            #else
            localContent
            #endif
        }
        .task(id: openAttempt) { open() }
    }

    @ViewBuilder
    private var localContent: some View {
        if let practice {
            workspace(practice)
                .environment(\.calendar, practice.calendar)
                .environment(\.timeZone, practice.store.timeZone)
        } else if let openError {
            ContentUnavailableView {
                Label("Couldn’t open SlotIt", systemImage: "calendar.badge.exclamationmark")
            } description: {
                Text(openError)
            } actions: {
                Button("Try Again") { openAttempt += 1 }
            }
        } else {
            ProgressView("Opening SlotIt…")
        }
    }

    private func open() {
        let start = PhoneVerificationLoadTiming.begin()
        openError = nil
        do {
            let opened = try PhonePractice.open()
            if let selection = opened.workspaceSelection {
                let route = try selection.route(local: opened.store)
                #if (DEBUG && SLOTIT_DEVELOPMENT_SYNC) || SLOTIT_CUSTOMER_SYNC
                if let fixture = try PhonePractice.selectedDevelopmentSetupWorkspace() {
                    if setupWorkspace != fixture {
                        setupWorkspace = fixture
                        setupSync = DevelopmentSyncHost(settingsDirectory: fixture.directory.appending(path: "AccountSettings", directoryHint: .isDirectory))
                    }
                    if try opened.store.syncInitializationStore.requiresVerifiedAccount() {
                        showConnectedWorkspace()
                        return
                    }
                    if case .verifyCloudAccount = route {
                        showConnectedWorkspace()
                        return
                    }
                }
                #endif
                switch route {
                case .setup: needsSetup = true
                case .local: needsSetup = false
                case .cloud, .verifyCloudAccount: throw PracticeSyncError.wrongAccount
                }
            }
            practice = opened
            PhoneVerificationLoadTiming.record(.opening, since: start)
        } catch PracticeOpenError.newerPractice {
            openError = "Update SlotIt to open your data."
        } catch {
            openError = "Try opening your SlotIt data again."
        }
    }

    @ViewBuilder
    private func workspace(_ practice: PhonePractice) -> some View {
        if needsSetup {
            setup(for: practice, context: .fresh)
        } else {
            PhonePracticeTabs(practice: practice, didRestore: reopen, cloudSetup: settingsSetup(for: practice))
                .id(ObjectIdentifier(practice))
        }
    }

    private func setup(for practice: PhonePractice, context: PhonePracticeSetupContext) -> PhonePracticeSetupView {
        var actions = PhonePracticeSetupView.Actions(createLocal: {
            guard let selection = practice.workspaceSelection else { throw PracticeSyncError.initializationUnavailable }
            #if (DEBUG && SLOTIT_DEVELOPMENT_SYNC) || SLOTIT_CUSTOMER_SYNC
            try selection.createLocal(in: practice.store, forDevelopmentSetup: setupWorkspace != nil)
            #else
            try selection.createLocal(in: practice.store)
            #endif
            needsSetup = false
        }, didRestore: reopen)
        #if (DEBUG && SLOTIT_DEVELOPMENT_SYNC) || SLOTIT_CUSTOMER_SYNC
        if let workspace = setupWorkspace, let sync = setupSync {
            let connection = PhoneDevelopmentFirstConnection(session: sync.session, setupWorkspace: workspace)
            actions.checkCloud = {
                let access = try await verifySetupAccount(sync)
                return try await connection.checkSetupCloud(local: practice, access: access, previouslySelected: sync.cachedBinding)
            }
            actions.openCloud = { request in
                let access = try await verifySetupAccount(sync)
                try await connection.selectSetupCloud(request, workspace: workspace, local: practice, access: access)
                showConnectedWorkspace()
            }
            actions.publishLocal = { account in
                let access = try await verifySetupAccount(sync)
                guard access.account == account else { throw PracticeSyncError.wrongAccount }
                guard try await connection.checkSetupCloud(local: practice, access: access, previouslySelected: sync.cachedBinding)
                    == .firstPublication(account)
                else { throw PracticeSyncError.headChanged }
                try Task.checkCancellation()
                let source = try sync.session.openPhoneSetupDevelopmentWorkspace(workspace, access: access)
                defer {
                    if (try? source.store.syncInitializationStore.requiresVerifiedAccount()) != false { showConnectedWorkspace() }
                }
                _ = try await connection.publishConfirmedSample(source, access: access)
            }
        }
        #endif
        return PhonePracticeSetupView(practice: practice, context: context, actions: actions)
    }

    private func settingsSetup(for practice: PhonePractice) -> (() -> PhonePracticeSetupView)? {
        #if (DEBUG && SLOTIT_DEVELOPMENT_SYNC) || SLOTIT_CUSTOMER_SYNC
        if setupWorkspace != nil { return { setup(for: practice, context: .local) } }
        #endif
        return nil
    }

    #if (DEBUG && SLOTIT_DEVELOPMENT_SYNC) || SLOTIT_CUSTOMER_SYNC
    private func verifySetupAccount(_ sync: DevelopmentSyncHost) async throws -> DevelopmentPracticeSyncAccess {
        try await sync.verifyAccount()
        guard let access = sync.access else { throw PhonePracticeSetupFailure.signInRequired }
        guard access.canSync else { throw PhonePracticeSetupFailure.offline }
        return access
    }

    private func showConnectedWorkspace() {
        practice = nil
        showsConnectedWorkspace = true
    }
    #endif

    private func reopen() {
        practice = nil
        #if (DEBUG && SLOTIT_DEVELOPMENT_SYNC) || SLOTIT_CUSTOMER_SYNC
        showsConnectedWorkspace = false
        #endif
        openAttempt += 1
    }
}

enum PhoneWorkspacePage {
    case calendar, clients, overview, settings, syncIssues

    static let mainPages: [Self] = [.calendar, .clients, .overview, .settings]

    var title: String {
        switch self {
        case .calendar: "Calendar"
        case .clients: "Clients"
        case .overview: "Overview"
        case .settings: "Settings"
        case .syncIssues: "Review Sync Issues"
        }
    }

    var icon: String {
        switch self {
        case .calendar: "calendar"
        case .clients: "person.2"
        case .overview: "chart.bar"
        case .settings: "gearshape"
        case .syncIssues: "arrow.triangle.2.circlepath"
        }
    }
}

private struct PhoneClientAttentionKey: EnvironmentKey {
    static let defaultValue: Set<UUID> = []
}

private struct PhoneWorkspaceRevisionKey: EnvironmentKey {
    static let defaultValue = 0
}

struct PhoneWorkspaceNavigation {
    let page: Binding<PhoneWorkspacePage>
    let hasSyncIssues: Bool
    let calendarHistory: PhoneWorkspaceCalendarHistory

    @MainActor
    func openCalendar(_ jump: PhoneCalendarJump) {
        calendarHistory.forwardSource = nil
        calendarHistory.jump = jump
        page.wrappedValue = .calendar
    }
}

@MainActor
@Observable
final class PhoneWorkspaceCalendarHistory {
    var jump: PhoneCalendarJump?
    var forwardSource: PhoneCalendarJump.Source?
    var forwardRequest: UUID?
}

private struct PhoneWorkspaceNavigationKey: EnvironmentKey {
    static let defaultValue: PhoneWorkspaceNavigation? = nil
}

extension EnvironmentValues {
    var phoneWorkspaceNavigation: PhoneWorkspaceNavigation? {
        get { self[PhoneWorkspaceNavigationKey.self] }
        set { self[PhoneWorkspaceNavigationKey.self] = newValue }
    }

    var phoneAttentionClientIDs: Set<UUID> {
        get { self[PhoneClientAttentionKey.self] }
        set { self[PhoneClientAttentionKey.self] = newValue }
    }

    var phoneWorkspaceRevision: Int {
        get { self[PhoneWorkspaceRevisionKey.self] }
        set { self[PhoneWorkspaceRevisionKey.self] = newValue }
    }
}

struct PhoneWorkspacePages<Content: View>: View {
    let practice: PhonePractice
    let revision: Int
    @Binding var selected: PhoneWorkspacePage
    var hasSyncIssues = false
    @ViewBuilder let content: (PhoneWorkspacePage, PhoneWorkspaceNavigation) -> Content

    @Environment(\.scenePhase) private var scenePhase
    @State private var visited: Set<PhoneWorkspacePage> = []
    @State private var calendarHistory = PhoneWorkspaceCalendarHistory()
    @State private var attentionClientIDs: Set<UUID> = []

    var body: some View {
        let navigation = PhoneWorkspaceNavigation(page: $selected, hasSyncIssues: hasSyncIssues,
                                                  calendarHistory: calendarHistory)
        ZStack {
            ForEach(PhoneWorkspacePage.mainPages + [.syncIssues], id: \.self) { page in
                if page == selected || visited.contains(page) {
                    content(page, navigation)
                        .opacity(page == selected ? 1 : 0)
                        .allowsHitTesting(page == selected)
                        .accessibilityHidden(page != selected)
                        .zIndex(page == selected ? 1 : 0)
                }
            }
        }
        .environment(\.phoneAttentionClientIDs, attentionClientIDs)
        .environment(\.phoneWorkspaceRevision, revision)
        .environment(\.phoneWorkspaceNavigation, navigation)
        .onChange(of: selected, initial: true) { visited.insert(selected) }
        .task(id: AttentionRequest(revision: revision, phase: scenePhase)) {
            if scenePhase == .active { await refreshAttention() }
        }
    }

    private struct AttentionRequest: Equatable {
        let revision: Int
        let phase: ScenePhase
    }

    private func refreshAttention() async {
        while !Task.isCancelled {
            guard let summary = try? await practice.reader.read({ try $0.sessionAttentionSummary() }),
                  !Task.isCancelled else { return }
            attentionClientIDs = summary.clientIDs
            try? await Task.sleep(for: .seconds(max(1, summary.refreshAt.timeIntervalSince(practice.now))))
        }
    }
}

struct PhoneAttentionDot: View {
    var body: some View {
        Circle().fill(.red).frame(width: 7, height: 7).accessibilityHidden(true)
    }
}

struct PhoneWorkspaceMenu: View {
    @Environment(\.phoneWorkspaceNavigation) private var navigation
    @Environment(\.phoneAttentionClientIDs) private var attentionClientIDs
    @Environment(\.scenePhase) private var scenePhase
    @State private var showingMenu = false

    private var clientsNeedAttention: Bool { !attentionClientIDs.isEmpty }

    var body: some View {
        if let navigation {
            let needsAttention = clientsNeedAttention || navigation.hasSyncIssues
            Button {
                showingMenu = true
            } label: {
                Image(systemName: "line.3.horizontal")
                    .frame(width: 28, height: 32)
                    .overlay(alignment: .topTrailing) {
                        if needsAttention { PhoneAttentionDot() }
                    }
            }
            .accessibilityLabel("Menu")
            .accessibilityValue(needsAttention ? "Needs Attention" : "")
            .accessibilityIdentifier("workspace-menu")
            .popover(isPresented: $showingMenu, attachmentAnchor: .rect(.bounds), arrowEdge: .top) {
                ViewThatFits(in: .vertical) {
                    menuItems(navigation)
                    ScrollView { menuItems(navigation) }
                }
                .frame(idealWidth: 280)
                .presentationCompactAdaptation(.popover)
            }
            .onChange(of: scenePhase) {
                if scenePhase != .active { showingMenu = false }
            }
        }
    }

    private func menuItems(_ navigation: PhoneWorkspaceNavigation) -> some View {
        let selected = navigation.page.wrappedValue
        return VStack(spacing: 0) {
            ForEach(PhoneWorkspacePage.mainPages, id: \.self) { destination in
                item(destination.title, icon: destination.icon, selected: selected == destination,
                     needsAttention: destination == .clients && clientsNeedAttention) {
                    navigation.page.wrappedValue = destination
                }
            }
            if navigation.hasSyncIssues {
                Divider()
                item(PhoneWorkspacePage.syncIssues.title, icon: PhoneWorkspacePage.syncIssues.icon,
                     selected: selected == .syncIssues, needsAttention: true) {
                    navigation.page.wrappedValue = .syncIssues
                }
            }
        }
        .padding(8)
    }

    private func item(_ title: String, icon: String, selected: Bool = false,
                      needsAttention: Bool, action: @escaping () -> Void) -> some View {
        Button {
            showingMenu = false
            action()
        } label: {
            HStack {
                Image(systemName: icon)
                    .frame(width: 26)
                    .accessibilityHidden(true)
                Text(title)
                if needsAttention { PhoneAttentionDot() }
                Spacer(minLength: 6)
                if selected { Image(systemName: "checkmark").accessibilityHidden(true) }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 8)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityValue(needsAttention ? "Needs Attention" : "")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

}

extension View {
    func phoneWorkspaceMenu() -> some View {
        toolbar {
            ToolbarItem(placement: .topBarLeading) { PhoneWorkspaceMenu() }
        }
    }
}

private struct PhonePracticeTabs: View {
    let practice: PhonePractice
    let didRestore: () -> Void
    var cloudSetup: (() -> PhonePracticeSetupView)?
    @State private var tab = PhoneWorkspacePage.calendar
    @State private var pendingClient: UUID?
    @State private var recoveredDraft: LocalPracticeDraft?
    @State private var checkedDraft = false
    @State private var dataRevision = 0
    @State private var scheduleHistory = PhoneScheduleHistory()

    var body: some View {
        PhoneWorkspacePages(practice: practice, revision: dataRevision, selected: $tab) { page, navigation in
            switch page {
            case .calendar:
                calendar
            case .clients:
                PhoneClientsView(practice: practice, dataRevision: dataRevision, pendingClient: pendingClient,
                                 history: scheduleHistory, didChangeWorkspace: { dataRevision += 1 }) { visitID, date in
                    navigation.openCalendar(PhoneCalendarJump(visitID: visitID, date: date))
                }
            case .overview:
                PhoneOverviewView(practice: practice, isVisible: tab == .overview, dataRevision: dataRevision)
            case .settings, .syncIssues:
                PhonePracticeSettings(practice: practice, history: scheduleHistory,
                                      didChange: { dataRevision += 1 }, didRestore: didRestore, cloudSetup: cloudSetup)
            }
        }
        .onChange(of: tab) {
            if tab != .clients { pendingClient = nil }
        }
        .task {
            guard !checkedDraft else { return }
            checkedDraft = true
            recoveredDraft = try? practice.store.localDraft()
        }
        .sheet(item: $recoveredDraft) { draft in
            recoveredContent(draft)
        }
    }

    private var calendar: some View {
        PhoneCalendarView(practice: practice, dataRevision: dataRevision) { selection in
            DayView(practice: practice, date: selection.date, selectedVisit: selection.visitID,
                    dataRevision: dataRevision, scheduleHistory: scheduleHistory,
                    onLocalEdit: { dataRevision += 1 }, onOpenClient: { id in
                        pendingClient = id
                        tab = .clients
                    })
        }
    }

    @ViewBuilder
    private func recoveredContent(_ record: LocalPracticeDraft) -> some View {
        switch record.kind {
        case .clientProfile:
            PhoneRecoveredProfile(practice: practice, record: record) { receipt in
                if let receipt { scheduleHistory.record(receipt) }
                dataRevision += 1
                tab = .clients
            }
        case .sessionNote:
            if let recovery = try? JSONDecoder().decode(PhoneNoteDraftRecovery.self, from: record.payload) {
                PhoneRecoveredNote(practice: practice, record: record, recovery: recovery) { dataRevision += 1 }
            } else {
                PhoneUnavailableDraft(practice: practice, record: record, message: "This note draft couldn’t be opened.")
            }
        }
    }
}

struct PhoneConnectedProfileDraftRecovery: ViewModifier {
    let practice: PhonePractice
    let canEdit: Bool
    let didSave: (PhoneProfileEditReceipt?) -> Void
    @State private var record: LocalPracticeDraft?
    @State private var checked = false

    func body(content: Content) -> some View {
        content
            .task(id: canEdit) {
                guard canEdit, !checked else { return }
                do {
                    let draft = try await practice.reader.read { try $0.localDraft() }
                    try Task.checkCancellation()
                    checked = true
                    if draft?.kind == .clientProfile { record = draft }
                } catch {
                    // A later verified read can still reopen the stored draft.
                }
            }
            .sheet(item: $record) { draft in
                PhoneRecoveredProfile(practice: practice, record: draft, didSave: didSave)
                    .disabled(!canEdit)
            }
    }
}

private struct PhoneRecoveredProfile: View {
    let practice: PhonePractice
    let record: LocalPracticeDraft
    let didSave: (PhoneProfileEditReceipt?) -> Void

    var body: some View {
        if let recovery = try? JSONDecoder().decode(PhoneClientProfileRecovery.self, from: record.payload) {
            PhoneClientProfileEditor(practice: practice, draftID: record.id, recovery: recovery,
                                     pricing: try? practice.store.sessionPricing().settings) { _, receipt in
                didSave(receipt)
            }
        } else {
            PhoneUnavailableDraft(practice: practice, record: record, message: "This profile draft couldn’t be opened.")
        }
    }
}

private struct PhoneRecoveredNote: View {
    let practice: PhonePractice
    let record: LocalPracticeDraft
    let recovery: PhoneNoteDraftRecovery
    let didSave: () -> Void
    @State private var request: PhoneSessionNoteRequest?
    @State private var finished = false
    @State private var loadFailed = false
    @State private var attempt = 0

    var body: some View {
        Group {
            if let request {
                PhoneSessionNoteEditor(practice: practice, request: request, recoveredText: recovery.text, didSave: didSave)
            } else if loadFailed {
                ContentUnavailableView {
                    Label("Couldn’t open the note draft", systemImage: "note.text")
                } actions: {
                    Button("Try Again") { attempt += 1 }
                }
            } else if finished {
                PhoneUnavailableDraft(practice: practice, record: record,
                                      message: "The visit changed. You can copy the draft text.", text: recovery.text)
            } else {
                ProgressView("Opening note draft…")
            }
        }
        .task(id: attempt) {
            loadFailed = false
            do {
                request = try await recovery.resolve(id: record.id, in: practice)
                finished = true
            } catch {
                if !Task.isCancelled { loadFailed = true }
            }
        }
    }
}

private struct PhoneUnavailableDraft: View {
    let practice: PhonePractice
    let record: LocalPracticeDraft
    let message: String
    var text: String?
    @Environment(\.dismiss) private var dismiss
    @State private var confirmingDiscard = false
    @State private var discardFailed = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text(message)
                    if let text { Text(text).textSelection(.enabled) }
                    if discardFailed { Text("Couldn’t discard the draft. Try again.").foregroundStyle(.secondary) }
                    Button("Discard Draft", role: .destructive) { confirmingDiscard = true }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
            }
            .navigationTitle("Draft")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        .alert("Discard this draft?", isPresented: $confirmingDiscard) {
            Button("Keep Draft", role: .cancel) {}
            Button("Discard Draft", role: .destructive) {
                do {
                    try practice.store.discardLocalDraft(id: record.id)
                    dismiss()
                } catch { discardFailed = true }
            }
        }
    }
}
