import SlotItDomain
import SwiftUI
import SlotItStore
import UIKit
#if (DEBUG && SLOTIT_DEVELOPMENT_SYNC) || SLOTIT_CUSTOMER_SYNC
import SlotItSync
#endif

@main
struct SlotItiOSApp: App {
    var body: some Scene {
        WindowGroup {
            Group {
                if #available(iOS 27.1, *) {
                    workspace.toolbarVerticalBehavior(.disabled)
                } else {
                    workspace
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: UITextField.textDidBeginEditingNotification),
                       perform: selectNumericValue)
        }
    }

    private func selectNumericValue(_ notification: Notification) {
        guard let field = notification.object as? UITextField,
              field.keyboardType == .numberPad || field.keyboardType == .decimalPad,
              let value = field.text, !value.isEmpty else { return }

        // Let the focusing tap finish placing the insertion point before selecting the value.
        DispatchQueue.main.async { [weak field] in
            guard let field, field.isFirstResponder, field.text == value else { return }
            field.selectedTextRange = field.textRange(from: field.beginningOfDocument, to: field.endOfDocument)
        }
    }

    @ViewBuilder
    private var workspace: some View {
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

    @ViewBuilder
    private var regularWorkspace: some View {
        #if (DEBUG && SLOTIT_DEVELOPMENT_SYNC) || SLOTIT_CUSTOMER_SYNC
        #if DEBUG && SLOTIT_DEVELOPMENT_SYNC
        let arguments = ProcessInfo.processInfo.arguments
        let usesVerificationFixture = arguments.contains("--local-verification-workspace")
            || (arguments.contains("--fake-practice") && arguments.contains("--verification-workspace"))
        #else
        let usesVerificationFixture = false
        #endif
        if !usesVerificationFixture && !PhonePractice.requestsDevelopmentSetup {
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
                _ = try await connection.publishConfirmedPractice(source, access: access)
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

@MainActor
@Observable
final class PhoneWorkspaceNavigation {
    private enum Location {
        case calendar(PhoneCalendarPosition?)
        case clients([PhoneClientDestination])
        case overview, settings, syncIssues

        var page: PhoneWorkspacePage {
            switch self {
            case .calendar: .calendar
            case .clients: .clients
            case .overview: .overview
            case .settings: .settings
            case .syncIssues: .syncIssues
            }
        }
    }

    private(set) var page = PhoneWorkspacePage.calendar
    var calendar: PhoneCalendarPosition?
    var clientFilter = ClientViewFilter()
    private(set) var clients: [PhoneClientDestination] = []
    private var backLocations: [Location] = []
    private var forwardLocations: [Location] = []

    var canGoBack: Bool { !backLocations.isEmpty }
    var canGoForward: Bool { !forwardLocations.isEmpty }

    func open(_ page: PhoneWorkspacePage) {
        guard page != self.page else { return }
        switch page {
        case .calendar: push(.calendar(calendar))
        case .clients: push(.clients(clients))
        case .overview: push(.overview)
        case .settings: push(.settings)
        case .syncIssues: push(.syncIssues)
        }
    }

    func openClientsList() {
        guard page != .clients || !clients.isEmpty else { return }
        push(.clients([]))
    }

    func openCalendar(_ jump: PhoneCalendarJump, in practiceCalendar: Calendar) {
        let date = practiceCalendar.startOfDay(for: jump.date)
        var position = calendar ?? PhoneCalendarPosition(date: date)
        position.page = .init(period: .day, date: date, visitID: jump.visitID)
        openCalendar(position)
    }

    func openCalendar(_ position: PhoneCalendarPosition) {
        push(.calendar(position))
    }

    func openClient(_ id: UUID, fromVisit visitID: UUID? = nil) {
        if page == .calendar, let visitID {
            calendar?.page.visitID = visitID
        }
        let path = page == .clients ? clients : []
        push(.clients(path + [.profile(id)]))
    }

    func setClientPath(_ path: [PhoneClientDestination]) {
        guard path != clients else { return }
        // A completed action such as disbanding a group can dismiss its own screen.
        if clients.starts(with: path) {
            clients = path
            backLocations.removeAll { location in
                guard case .clients(let previous) = location else { return false }
                return previous.count > path.count && previous.starts(with: path)
            }
            if case .clients(let previous) = backLocations.last, previous == path {
                backLocations.removeLast()
            }
            forwardLocations.removeAll()
        } else {
            push(.clients(path))
        }
    }

    func removeSyncIssues() {
        backLocations.removeAll { $0.page == .syncIssues }
        forwardLocations.removeAll { $0.page == .syncIssues }
        if page == .syncIssues {
            if let previous = backLocations.popLast() {
                restore(previous)
            } else {
                restore(.calendar(calendar))
            }
        }
    }

    func back() {
        guard let previous = backLocations.popLast() else { return }
        forwardLocations.append(location)
        restore(previous)
    }

    func forward() {
        guard let next = forwardLocations.popLast() else { return }
        backLocations.append(location)
        restore(next)
    }

    private var location: Location {
        switch page {
        case .calendar: .calendar(calendar)
        case .clients: .clients(clients)
        case .overview: .overview
        case .settings: .settings
        case .syncIssues: .syncIssues
        }
    }

    private func push(_ destination: Location) {
        backLocations.append(location)
        if backLocations.count > 40 { backLocations.removeFirst() }
        forwardLocations.removeAll()
        restore(destination)
    }

    private func restore(_ location: Location) {
        switch location {
        case .calendar(let position): calendar = position
        case .clients(let path): clients = path
        case .overview, .settings, .syncIssues: break
        }
        page = location.page
    }
}

private struct PhoneWorkspaceNavigationKey: EnvironmentKey {
    static let defaultValue: PhoneWorkspaceNavigation? = nil
}

extension EnvironmentValues {
    @Entry var phoneWorkspaceHasSyncIssues = false
    @Entry var phoneWorkspaceShowsMenu = false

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
    let navigation: PhoneWorkspaceNavigation
    var hasSyncIssues = false
    @ViewBuilder let content: (PhoneWorkspacePage) -> Content

    @Environment(\.scenePhase) private var scenePhase
    @State private var visited: Set<PhoneWorkspacePage> = []
    @State private var attentionClientIDs: Set<UUID> = []
    @State private var tracksPayments = true

    var body: some View {
        let selected = navigation.page
        ZStack {
            ForEach(PhoneWorkspacePage.mainPages + [.syncIssues], id: \.self) { page in
                if page == selected || visited.contains(page) {
                    content(page)
                        .environment(\.phoneWorkspaceShowsMenu, page == selected)
                        .opacity(page == selected ? 1 : 0)
                        .allowsHitTesting(page == selected)
                        .accessibilityHidden(page != selected)
                        .zIndex(page == selected ? 1 : 0)
                }
            }
        }
        .environment(\.phoneAttentionClientIDs, attentionClientIDs)
        .environment(\.phoneWorkspaceRevision, revision)
        .safeAreaInset(edge: .bottom, alignment: .leading, spacing: 0) {
            PhoneNavigationControls(canGoBack: navigation.canGoBack, canGoForward: navigation.canGoForward,
                                    back: navigation.back, forward: navigation.forward)
        }
        .environment(\.phoneWorkspaceNavigation, navigation)
        .environment(\.phoneWorkspaceHasSyncIssues, hasSyncIssues)
        .environment(\.tracksPayments, tracksPayments)
        .onChange(of: selected, initial: true) { visited.insert(selected) }
        .task(id: AttentionRequest(revision: revision, phase: scenePhase)) {
            if scenePhase == .active {
                if let enabled = try? await practice.reader.read({ try $0.tracksPayments() }), !Task.isCancelled {
                    tracksPayments = enabled
                }
                await refreshAttention()
            }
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

struct PhoneSheetNavigation<Route: Hashable> {
    private(set) var path: [Route] = []
    private(set) var forwardPath: [Route] = []

    mutating func open(_ path: [Route]) {
        guard path != self.path else { return }
        self.path = path
        forwardPath.removeAll()
    }

    mutating func back() {
        if let destination = path.popLast() { forwardPath.append(destination) }
    }

    mutating func forward() {
        if let destination = forwardPath.popLast() { path.append(destination) }
    }
}

struct PhoneNavigationControls: View {
    let canGoBack: Bool
    let canGoForward: Bool
    let back: () -> Void
    let forward: () -> Void
    var accessibilityPrefix = "calendar"

    var body: some View {
        if canGoBack || canGoForward {
            HStack(spacing: 0) {
                Button(action: back) {
                    Label("Back", systemImage: "chevron.backward")
                        .frame(width: 48, height: 44)
                }
                .disabled(!canGoBack)
                .keyboardShortcut("[", modifiers: .command)
                .accessibilityIdentifier("\(accessibilityPrefix).back")
                Button(action: forward) {
                    Label("Forward", systemImage: "chevron.forward")
                        .frame(width: 48, height: 44)
                }
                .disabled(!canGoForward)
                .keyboardShortcut("]", modifiers: .command)
                .accessibilityIdentifier("\(accessibilityPrefix).forward")
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .background(.regularMaterial, in: Capsule())
            .overlay { Capsule().strokeBorder(.quaternary) }
            .padding(.leading, 12)
            .padding(.bottom, 4)
        }
    }
}

struct PhoneAttentionDot: View {
    var body: some View {
        Circle().fill(.red).frame(width: 7, height: 7).accessibilityHidden(true)
    }
}

struct PhoneWorkspaceMenuItem: ToolbarContent {
    var body: some ToolbarContent {
        if #available(iOS 27, *) {
            menu.visibilityPriority(.high)
        } else {
            menu
        }
    }

    private var menu: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) { PhoneWorkspaceMenu() }
    }
}

struct PhoneWorkspaceMenu: View {
    @Environment(\.phoneWorkspaceNavigation) private var navigation
    @Environment(\.phoneWorkspaceHasSyncIssues) private var hasSyncIssues
    @Environment(\.phoneWorkspaceShowsMenu) private var showsMenu
    @Environment(\.phoneAttentionClientIDs) private var attentionClientIDs
    @Environment(\.scenePhase) private var scenePhase
    @State private var showingMenu = false

    private var clientsNeedAttention: Bool { !attentionClientIDs.isEmpty }

    var body: some View {
        if let navigation, showsMenu {
            let needsAttention = clientsNeedAttention || hasSyncIssues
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
        let selected = navigation.page
        return VStack(spacing: 0) {
            ForEach(PhoneWorkspacePage.mainPages, id: \.self) { destination in
                item(destination.title, icon: destination.icon, selected: selected == destination,
                     needsAttention: destination == .clients && clientsNeedAttention) {
                    if destination == .clients {
                        navigation.openClientsList()
                    } else {
                        navigation.open(destination)
                    }
                }
            }
            if hasSyncIssues {
                Divider()
                item(PhoneWorkspacePage.syncIssues.title, icon: PhoneWorkspacePage.syncIssues.icon,
                     selected: selected == .syncIssues, needsAttention: true) {
                    navigation.open(.syncIssues)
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
        modifier(PhoneWorkspaceMenuPlacement())
    }
}

private struct PhoneWorkspaceMenuPlacement: ViewModifier {
    @Environment(\.phoneWorkspaceNavigation) private var navigation

    func body(content: Content) -> some View {
        content
            .navigationBarBackButtonHidden(navigation != nil)
            .toolbar { PhoneWorkspaceMenuItem() }
    }
}

private struct PhonePracticeTabs: View {
    let practice: PhonePractice
    let didRestore: () -> Void
    var cloudSetup: (() -> PhonePracticeSetupView)?
    @State private var navigation = PhoneWorkspaceNavigation()
    @State private var dataRevision = 0
    @State private var scheduleHistory = PhoneScheduleHistory()

    var body: some View {
        PhoneWorkspacePages(practice: practice, revision: dataRevision, navigation: navigation) { page in
            switch page {
            case .calendar:
                calendar
            case .clients:
                PhoneClientsView(practice: practice, dataRevision: dataRevision,
                                 history: scheduleHistory, didChangeWorkspace: { dataRevision += 1 }) { visitID, date in
                    navigation.openCalendar(PhoneCalendarJump(visitID: visitID, date: date), in: practice.calendar)
                }
            case .overview:
                PhoneOverviewView(practice: practice, isVisible: navigation.page == .overview, dataRevision: dataRevision)
            case .settings, .syncIssues:
                PhonePracticeSettings(practice: practice, history: scheduleHistory,
                                      didChange: { dataRevision += 1 }, didRestore: didRestore, cloudSetup: cloudSetup)
            }
        }
        .modifier(PhoneDraftRecovery(practice: practice, canEdit: true, noteAccess: nil,
                                     savedNote: { dataRevision += 1 }) { receipt in
            if let receipt { scheduleHistory.record(receipt) }
            dataRevision += 1
            navigation.open(.clients)
        })
    }

    private var calendar: some View {
        PhoneCalendarView(practice: practice, dataRevision: dataRevision, scheduleHistory: scheduleHistory,
                          onLocalEdit: { dataRevision += 1 }) { selection in
            DayView(practice: practice, date: selection.date, selectedVisit: selection.visitID,
                    visibleClientIDs: selection.visibleClientIDs,
                    dataRevision: dataRevision, scheduleHistory: scheduleHistory,
                    onLocalEdit: { dataRevision += 1 }, onOpenClient: { id, visitID in
                        navigation.openClient(id, fromVisit: visitID)
                    })
        }
    }
}

struct PhoneDraftRecovery: ViewModifier {
    let practice: PhonePractice
    let canEdit: Bool
    let noteAccess: SessionNoteComparisonAccess?
    let savedNote: () -> Void
    let savedProfile: (PhoneProfileEditReceipt?) -> Void
    private struct Presentation: Identifiable {
        let draft: LocalPracticeDraft
        let access: SessionNoteComparisonAccess?
        var id: UUID { draft.id }
    }

    @State private var record: Presentation?
    @State private var checked = false
    @State private var needsReview = false

    func body(content: Content) -> some View {
        content
            .safeAreaInset(edge: .bottom) {
                if needsReview && canEdit {
                    Button("Review Draft", systemImage: "square.and.pencil") { checked = false }
                        .buttonStyle(.bordered)
                }
            }
            .task(id: canEdit && !checked) {
                guard canEdit, !checked else { return }
                do {
                    let draft = try await practice.reader.read { try $0.localDraft() }
                    try Task.checkCancellation()
                    guard noteAccess?.isAvailable() != false else { return }
                    checked = true
                    needsReview = false
                    record = draft.map { Presentation(draft: $0, access: noteAccess) }
                } catch {
                    if !Task.isCancelled {
                        checked = true
                        needsReview = true
                    }
                }
            }
            .sheet(item: $record, onDismiss: {
                // Closing an unavailable draft must leave a route back to its text.
                guard canEdit else { needsReview = true; return }
                do { needsReview = try practice.store.localDraft() != nil }
                catch { needsReview = true }
            }) { presentation in
                recoveredContent(presentation.draft, access: presentation.access)
                    .disabled(!canEdit)
                    .opacity(canEdit ? 1 : 0)
                    .accessibilityHidden(!canEdit)
            }
    }

    @ViewBuilder
    private func recoveredContent(_ record: LocalPracticeDraft, access: SessionNoteComparisonAccess?) -> some View {
        switch record.kind {
        case .clientProfile:
            PhoneRecoveredProfile(practice: practice, record: record, didSave: savedProfile)
        case .sessionNote:
            if let recovery = try? JSONDecoder().decode(PhoneNoteDraftRecovery.self, from: record.payload) {
                PhoneRecoveredNote(practice: practice, record: record, recovery: recovery,
                                   access: access, didSave: savedNote)
            } else {
                PhoneUnavailableDraft(practice: practice, record: record, message: "This note draft couldn’t be opened.")
            }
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
    let access: SessionNoteComparisonAccess?
    let didSave: () -> Void
    @State private var request: PhoneSessionNoteRequest?
    @State private var finished = false
    @State private var loadFailed = false
    @State private var attempt = 0

    var body: some View {
        Group {
            if let request {
                PhoneSessionNoteEditor(practice: practice, request: request, recoveredText: recovery.text,
                                       developmentAccess: access, didSave: didSave)
            } else if loadFailed {
                ContentUnavailableView {
                    Label("Couldn’t open the note draft", systemImage: "note.text")
                } actions: {
                    Button("Try Again") { attempt += 1 }
                }
            } else if finished {
                PhoneUnavailableDraft(practice: practice, record: record,
                                      message: "The visit or its note changed.",
                                      text: recovery.text)
            } else {
                ProgressView("Opening note draft…")
            }
        }
        .task(id: attempt) {
            loadFailed = false
            do {
                let resolved = try await recovery.resolve(id: record.id, in: practice)
                try Task.checkCancellation()
                request = resolved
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
                    if let text, !text.isEmpty {
                        Text(text).textSelection(.enabled)
                        Button("Copy Draft", systemImage: "doc.on.doc") { UIPasteboard.general.string = text }
                    }
                    Text("To save another note or profile, discard this draft first.")
                        .foregroundStyle(.secondary)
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
