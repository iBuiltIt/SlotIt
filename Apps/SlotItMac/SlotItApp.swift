import AppKit
import SwiftUI
import SlotItDomain
import SlotItStore

@main
struct SlotItApp: App {
    @NSApplicationDelegateAdaptor(ProfileUndoMenu.self) private var profileUndoMenu
    @State private var practice: CalendarPractice?
    @State private var openAttempt = 0
    #if (DEBUG && SLOTIT_DEVELOPMENT_SYNC) || SLOTIT_CUSTOMER_SYNC
    @State private var sync = DevelopmentSyncHost()
    #endif

    var body: some Scene {
        Window("SlotIt", id: "calendar") {
            mainWindow
                .environment(\.quitDraftGuard, profileUndoMenu.profileDraftGuard)
                .environment(\.pricingSettingsRevision, practice?.pricingSettingsRevision ?? 0)
                .frame(minWidth: 640, minHeight: 420)
        }
        .defaultSize(width: 760, height: 540)
        .commands {
            WorkspaceCommands()
            CommandGroup(replacing: .appInfo) { AboutCommand() }
            CommandGroup(replacing: .appTermination) {
                Button("Quit SlotIt") { profileUndoMenu.profileDraftGuard.requestQuit() }
                    .keyboardShortcut("q")
            }
            PracticeBackupCommands(practice: $practice, draftGuard: profileUndoMenu.profileDraftGuard) {
                practice = nil
                openAttempt += 1
            }
            ProfileUndoCommands(menu: profileUndoMenu)
            CommandGroup(replacing: .help) { HelpCommand() }
        }

        Window("About SlotIt", id: "about") {
            AboutView()
        }
        .defaultSize(width: 540, height: 440)

        Window("SlotIt Help", id: "help") {
            HelpView()
                .frame(minWidth: 420, minHeight: 350)
        }
        .defaultSize(width: 560, height: 500)

        Settings {
            pricingSettings
                .id(practice.map(ObjectIdentifier.init))
                .environment(\.quitDraftGuard, profileUndoMenu.profileDraftGuard)
                .environment(\.pricingSettingsRevision, practice?.pricingSettingsRevision ?? 0)
        }
    }

    private var pricingSettings: some View {
        #if (DEBUG && SLOTIT_DEVELOPMENT_SYNC) || SLOTIT_CUSTOMER_SYNC
        PricingSettingsView(practice: practice, sync: sync)
        #else
        PricingSettingsView(practice: practice)
        #endif
    }

    @ViewBuilder
    private var mainWindow: some View {
        #if DEBUG
        if MacPrepaidReviewTrial.isRequested {
            calendarWindow
        } else {
            standardWindow
        }
        #else
        standardWindow
        #endif
    }

    @ViewBuilder
    private var standardWindow: some View {
        #if (DEBUG && SLOTIT_DEVELOPMENT_SYNC) || SLOTIT_CUSTOMER_SYNC
        MacDevelopmentTrial(profileDraftGuard: profileUndoMenu.profileDraftGuard,
                            practice: $practice,
                            openAttempt: $openAttempt, sync: sync)
        #else
        calendarWindow
        #endif
    }

    private var calendarWindow: some View {
        CalendarWindow(profileDraftGuard: profileUndoMenu.profileDraftGuard,
                       practice: $practice, openAttempt: $openAttempt)
    }
}

private struct WorkspaceTitleBar: ToolbarContent {
    let shown: Bool
    let paused: Bool
    let canBook: Bool
    let skipped: [TrainerBlock.Occurrence]
    let createClient: () -> Void
    let send: (CalendarTitleBarCommand.Kind) -> Void

    var body: some ToolbarContent {
        if #available(macOS 26, *), !shown {
            titleBarItems.sharedBackgroundVisibility(.hidden)
        } else {
            titleBarItems
        }
    }

    private var titleBarItems: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            // Invisible copies keep the title bar the same width off Calendar, so the
            // traffic lights, SlotIt, and Back and Forward stay put.
            titleButton("Create client", systemImage: "person.badge.plus", help: "Create client (⇧⌘N)",
                        enabled: shown && !paused, action: createClient)
            titleButton("New Appointment…", systemImage: "plus", help: "New Appointment (⌘N)",
                        enabled: shown && !paused && canBook) { send(.newAppointment) }
            titleButton("Block Time…", systemImage: "calendar.badge.minus", help: "Block Time",
                        enabled: shown && !paused) { send(.blockTime) }
            if shown, !skipped.isEmpty {
                SkippedBlackoutMenu(occurrences: skipped) { send(.restoreSkippedBlackout($0)) }
            }
        }
    }

    private func titleButton(_ title: String, systemImage: String, help: String, enabled: Bool,
                             action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: systemImage)
        }
        .help(shown ? help : "")
        .disabled(!enabled)
        .opacity(shown ? 1 : 0)
        .accessibilityHidden(!shown)
        .allowsHitTesting(shown)
    }
}

struct WorkspaceNavigation {
    let calendar: () -> Void
    let clients: () -> Void
    let overview: () -> Void
    let selectPeriod: (CalendarDisplayMode) -> Void
    let back: (() -> Void)?
    let forward: (() -> Void)?
}

private struct WorkspaceShortcutMonitor: NSViewRepresentable {
    let navigation: WorkspaceNavigation

    func makeNSView(context: Context) -> MonitorView { MonitorView() }

    func updateNSView(_ view: MonitorView, context: Context) {
        view.navigation = navigation
    }

    final class MonitorView: NSView {
        var navigation: WorkspaceNavigation?
        private var monitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, let window = self.window, window.isKeyWindow,
                      event.window === window, window.attachedSheet == nil, NSApp.modalWindow == nil,
                      let navigation = self.navigation,
                      event.modifierFlags.intersection([.option, .command, .shift, .control]) == .option else {
                    return event
                }

                // A field editor can insert the Option character before the menu sees the shortcut.
                switch event.charactersIgnoringModifiers {
                case "1": navigation.calendar()
                case "2": navigation.clients()
                case "3": navigation.overview()
                default: return event
                }
                return nil
            }
        }
    }
}

struct CalendarActions {
    let newAppointment: (() -> Void)?
    let addClient: () -> Void
}

struct CalendarTitleBarCommand: Equatable {
    enum Kind: Equatable {
        case newAppointment
        case blockTime
        case restoreSkippedBlackout(TrainerBlock.Occurrence)
    }

    let id = UUID()
    let kind: Kind
}

struct PeriodNavigation {
    let mode: CalendarDisplayMode
    let page: ((Int) -> Void)?
}

struct ClientListActions {
    let search: () -> Void
    let changeList: () -> Void
    let otherList: ClientListKind
    let addClient: (() -> Void)?
    let addToGroup: (() -> Void)?
    let groupActionTitle: String
}

struct ClientProfileActions {
    let edit: (() -> Void)?
    let save: (() -> Void)?
}

extension FocusedValues {
    @Entry var workspaceNavigation: WorkspaceNavigation?
    @Entry var calendarActions: CalendarActions?
    @Entry var periodNavigation: PeriodNavigation?
    @Entry var clientListActions: ClientListActions?
    @Entry var clientProfileActions: ClientProfileActions?
    @Entry var settingsSaveAction: SettingsSaveAction?
    @Entry var helpSearchAction: HelpSearchAction?
}

extension EnvironmentValues {
    @Entry var macSyncReview: (() -> Void)?
    @Entry var macSyncEditsPaused = false
    @Entry var pricingSettingsRevision: Int = 0
}

struct SettingsSaveAction {
    let save: (() -> Void)?
}

private struct WorkspaceCommands: Commands {
    @FocusedValue(\.workspaceNavigation) private var navigation
    @FocusedValue(\.calendarActions) private var calendar
    @FocusedValue(\.periodNavigation) private var period
    @FocusedValue(\.clientListActions) private var clients
    @FocusedValue(\.clientProfileActions) private var profile
    @FocusedValue(\.settingsSaveAction) private var settings
    @FocusedValue(\.helpSearchAction) private var searchHelp

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            if let calendar {
                Button("New Appointment…") { calendar.newAppointment?() }
                    .keyboardShortcut("n")
                    .disabled(calendar.newAppointment == nil)
                Button("Create Client", action: calendar.addClient)
                    .keyboardShortcut("n", modifiers: [.command, .shift])
            } else {
                Button("Create Client") { clients?.addClient?() }
                    .keyboardShortcut("n")
                    .disabled(clients?.addClient == nil)
            }
        }
        CommandGroup(after: .saveItem) {
            if let settings {
                Button("Save Pricing") { settings.save?() }
                    .keyboardShortcut("s")
                    .disabled(settings.save == nil)
            } else {
                Button("Save Profile") { profile?.save?() }
                    .keyboardShortcut("s")
                    .disabled(profile?.save == nil)
            }
        }
        CommandMenu("Navigate") {
            Button("Calendar") { navigation?.calendar() }
                .keyboardShortcut("1", modifiers: .option)
                .disabled(navigation == nil)
            Button("Clients") { navigation?.clients() }
                .keyboardShortcut("2", modifiers: .option)
                .disabled(navigation == nil)
            Button("Overview") { navigation?.overview() }
                .keyboardShortcut("3", modifiers: .option)
                .disabled(navigation == nil)
            Divider()
            Button("Day") { navigation?.selectPeriod(.day) }
                .keyboardShortcut("1")
                .disabled(navigation == nil)
            Button("Week") { navigation?.selectPeriod(.week) }
                .keyboardShortcut("2")
                .disabled(navigation == nil)
            Button("Month") { navigation?.selectPeriod(.month) }
                .keyboardShortcut("3")
                .disabled(navigation == nil)
            Button("Year") { navigation?.selectPeriod(.year) }
                .keyboardShortcut("4")
                .disabled(navigation == nil)
            Divider()
            if let searchHelp {
                Button("Previous Help Result") { searchHelp.previous?() }
                    .keyboardShortcut(.leftArrow, modifiers: .option)
                    .disabled(searchHelp.previous == nil)
                Button("Next Help Result") { searchHelp.next?() }
                    .keyboardShortcut(.rightArrow, modifiers: .option)
                    .disabled(searchHelp.next == nil)
            } else {
                Button("Previous \((period?.mode ?? .day).rawValue)") { period?.page?(-1) }
                    .keyboardShortcut(.leftArrow, modifiers: .option)
                    .disabled(period?.page == nil)
                Button("Next \((period?.mode ?? .day).rawValue)") { period?.page?(1) }
                    .keyboardShortcut(.rightArrow, modifiers: .option)
                    .disabled(period?.page == nil)
            }
            Divider()
            Button("Back") { navigation?.back?() }
                .keyboardShortcut("[")
                .disabled(navigation?.back == nil)
            Button("Forward") { navigation?.forward?() }
                .keyboardShortcut("]")
                .disabled(navigation?.forward == nil)
        }
        CommandMenu("Clients") {
            if searchHelp == nil {
                Button("Search Clients") { clients?.search() }
                    .keyboardShortcut("f")
                    .disabled(clients == nil)
            }
            Button(clients?.groupActionTitle ?? "Add to Group") { clients?.addToGroup?() }
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(clients?.addToGroup == nil)
            Button("Edit Profile") { profile?.edit?() }
                .keyboardShortcut("e")
                .disabled(profile?.edit == nil)
            Button(clients?.otherList == .active ? "Show Active Clients" : "Show Archived Clients") {
                clients?.changeList()
            }
            .keyboardShortcut("a", modifiers: [.command, .shift])
            .disabled(clients == nil)
        }
    }
}

private struct HelpCommand: View {
    @Environment(\.openWindow) private var openWindow
    @FocusedValue(\.helpSearchAction) private var searchHelp

    var body: some View {
        Button("SlotIt Help") { openWindow(id: "help") }
            .keyboardShortcut("?", modifiers: .command)
        if let searchHelp {
            Button("Search Help", action: searchHelp.focus).keyboardShortcut("f")
        }
    }
}

struct CalendarWindow: View {
    let profileDraftGuard: ProfileDraftGuard
    @Binding var practice: CalendarPractice?
    @State private var openFailure: String?
    @Binding var openAttempt: Int

    var body: some View {
        Group {
            if let practice {
                WorkspaceView(practice: practice, profileDraftGuard: profileDraftGuard)
                    .id(ObjectIdentifier(practice))
            } else if let openFailure {
                ContentUnavailableView {
                    Label(openFailure, systemImage: "calendar.badge.exclamationmark")
                } actions: {
                    Button("Try again") {
                        self.openFailure = nil
                        openAttempt += 1
                    }
                }
            } else {
                ProgressView("Opening calendar…")
            }
        }
        .task(id: openAttempt) { if practice == nil { await open() } }
    }

    private func open() async {
        do {
            let opened = try await CalendarPractice.open()
            guard !Task.isCancelled else { return }
            practice = opened
            openFailure = nil
        } catch PracticeOpenError.newerPractice {
            guard !Task.isCancelled else { return }
            openFailure = newerPracticeMessage
        } catch {
            guard !Task.isCancelled else { return }
            openFailure = "SlotIt couldn’t open your calendar"
        }
    }
}

let newerPracticeMessage = "Update SlotIt to open your data."

private var macPracticeURL: URL {
    #if (DEBUG && SLOTIT_DEVELOPMENT_SYNC) || SLOTIT_CUSTOMER_SYNC
    return DevelopmentSyncHost.macPracticeDirectory.appending(path: "Practice.sqlite")
    #else
    return URL.applicationSupportDirectory.appending(path: "SlotIt", directoryHint: .isDirectory).appending(path: "Practice.sqlite")
    #endif
}

func openMacPracticeStore() throws -> PracticeStore {
    try openMacPractice().store
}

private func openMacPractice() throws -> (store: PracticeStore, url: URL) {
    #if DEBUG
    let arguments = ProcessInfo.processInfo.arguments
    if Bundle.main.bundleIdentifier == "dev.slotit.KeyboardVerification",
       let option = arguments.firstIndex(of: "--local-verification-workspace") {
        guard arguments.indices.contains(option + 1), let id = UUID(uuidString: arguments[option + 1])
        else { throw ScheduleError.invalidReference }
        let url = URL.applicationSupportDirectory.appending(path: "SlotIt/Verification", directoryHint: .isDirectory)
            .appending(path: id.uuidString, directoryHint: .isDirectory).appending(path: "Practice.sqlite")
        return (try PracticeStore(url: url), url)
    }
    if MacPrepaidReviewTrial.isRequested {
        guard let trial = MacPrepaidReviewTrial.current else { throw PracticeSyncError.invalidHead }
        return try trial.open()
    }
    #endif
    let url = macPracticeURL
    return (try PracticeStore(url: url), url)
}

private actor MacPracticeLoader {
    func open() async throws -> sending (PracticeStore, PracticeReader, PracticeWorkspaceSnapshot) {
        let (store, url) = try openMacPractice()
        let reader = try PracticeReader(url: url)
        let snapshot = try await reader.read { try $0.workspaceSnapshot() }
        return (store, reader, snapshot)
    }
}

private enum WorkspaceRoute: Equatable {
    case calendar
    case calendarPosition(CalendarDisplayMode, Date)
    case calendarVisit(UUID, Date)
    case overview
    case clients(UUID?)
    case newClient(UUID)
    case personalPurchaseHistory(UUID)
    case groupPurchaseHistory(UUID)
    case group(UUID)
    case pastGroup(UUID)
    case sessions(UUID, SessionsView.ReadingPosition)
    case plannedAttendees(UUID)

    var isCalendar: Bool {
        switch self {
        case .calendar, .calendarPosition, .calendarVisit: true
        default: false
        }
    }
}

private struct WorkspacePlanning: Identifiable {
    let id = UUID()
    let sheet: PlannedAttendeesSheet
    let source: WorkspaceRoute
    let draft: PlannedAttendeesDraft?
}

struct WorkspaceView: View {
    let practice: CalendarPractice
    let profileDraftGuard: ProfileDraftGuard
    @Environment(\.macSyncReview) private var macSyncReview
    @Environment(\.macSyncEditsPaused) private var macSyncEditsPaused
    @Environment(\.scenePhase) private var scenePhase
    @State private var day = Date.now
    @State private var calendarMode = CalendarDisplayMode.day
    @State private var clientFilter = ClientViewFilter()
    @State private var dayJump: DayTimelineJump? = .now
    @State private var overviewDate = Date.now
    @State private var overviewMode = CalendarDisplayMode.week
    @State private var expandedOverviewSubjects = Set<PracticeOverview.Subject>()
    @State private var overviewVisitToReveal: UUID?
    @State private var route = WorkspaceRoute.calendar
    @State private var back: [WorkspaceRoute] = []
    @State private var forward: [WorkspaceRoute] = []
    @State private var lastClientID: UUID?
    @State private var profileDrafts: [UUID: ClientProfileDraft] = [:]
    @State private var newClientDrafts: [NewClientDraft] = []
    @State private var groupEdits = InlineGroupEdits()
    @State private var clientList = ClientListKind.active
    @State private var clientSearch = ""
    @State private var clientAttentionOnly = false
    @State private var clientSearchRequest = 0
    @State private var planningHistory: [UUID: WorkspacePlanning] = [:]
    @State private var calendarTitleBarCommand: CalendarTitleBarCommand?

    init(practice: CalendarPractice, profileDraftGuard: ProfileDraftGuard) {
        self.practice = practice
        self.profileDraftGuard = profileDraftGuard
        #if DEBUG
        if MacPrepaidReviewTrial.current != nil, let first = practice.appointments.min(by: { $0.time.start < $1.time.start }) {
            _day = State(initialValue: first.time.start)
            _dayJump = State(initialValue: .visit(first.id))
        }
        #endif
    }

    private struct AttentionRefresh: Equatable {
        let visits: Int
        let ledger: Int
        let phase: ScenePhase
    }

    var body: some View {
        VStack(spacing: 0) {
            navigationBar
            Divider()
            workspaceContent.disabled(macSyncEditsPaused)
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .toolbar {
            WorkspaceTitleBar(shown: showsCalendarToolbar, paused: macSyncEditsPaused,
                              canBook: !practice.activeClients.isEmpty, skipped: calendarSkippedBlackouts,
                              createClient: createClient) { kind in
                calendarTitleBarCommand = CalendarTitleBarCommand(kind: kind)
            }
        }
        .environment(\.tracksPayments, practice.tracksPayments)
        .sheet(item: planningPresentation) { planning in
            planning.sheet.content(practice: practice, draft: planning.draft,
                                   viewPerson: { open(.clients($0)) }, viewGroup: { open(.group($0)) })
                .disabled(macSyncEditsPaused)
        }
        .background {
            ProfileDraftWindowObserver(draftGuard: profileDraftGuard, changedDrafts: changedDrafts,
                                       review: reviewDraft, discard: {
                    profileDrafts.removeAll()
                    newClientDrafts.removeAll()
                    groupEdits.discardAll()
                })
        }
        .focusedSceneValue(\.profileUndoContext, macSyncEditsPaused ? nil : ProfileUndoContext(practice: practice, editingProfile: isEditingProfile))
        .focusedSceneValue(\.workspaceNavigation, macSyncEditsPaused ? nil : workspaceNavigation)
        .background {
            if !macSyncEditsPaused { WorkspaceShortcutMonitor(navigation: workspaceNavigation) }
        }
        .environment(\.calendar, practice.calendar)
        .environment(\.timeZone, practice.store.timeZone)
        .task(id: AttentionRefresh(visits: practice.visitPlanningRevision,
                                   ledger: practice.ledgerRevision, phase: scenePhase)) {
            await practice.refreshSessionAttention()
        }
    }

    private var workspaceContent: some View {
        VStack(spacing: 0) {
            if practice.balanceRefreshFailed {
                RefreshNotice("Attendance and session balances may be out of date.", action: "Try Again", retry: practice.refreshPackageBalances)
            }
            switch activePlanning?.source ?? route {
            case .calendar, .calendarPosition, .calendarVisit:
                CalendarView(practice: practice, day: $day, mode: $calendarMode,
                             clientFilter: $clientFilter, dayJump: $dayJump,
                             titleBarCommand: $calendarTitleBarCommand,
                             createClient: createClient,
                             openClients: openClients, openVisitClient: openVisitClient, openPlanning: openPlannedAttendees,
                             openDate: { mode, date in
                                 open(.calendarPosition(mode, date), returningTo: calendarPosition)
                             },
                             openVisit: { id, date in
                                 open(.calendarVisit(id, date), returningTo: calendarPosition)
                             })
            case .overview:
                PracticeOverviewView(practice: practice, day: $overviewDate, mode: overviewMode,
                                     clientFilter: $clientFilter,
                                     expandedSubjects: $expandedOverviewSubjects, visitToReveal: $overviewVisitToReveal,
                                     showInCalendar: showOverviewVisit)
            case .clients, .newClient:
                clientsWorkspace
            case .personalPurchaseHistory(let clientID):
                PersonalPurchaseHistoryView(practice: practice, clientID: clientID).id(clientID)
            case .groupPurchaseHistory(let groupID):
                GroupPurchaseHistoryView(practice: practice, groupID: groupID).id(groupID)
            case .group(let groupID):
                GroupMembersView(practice: practice, groupID: groupID, openPerson: { open(.clients($0)) }).id(groupID)
            case .pastGroup(let groupID):
                PastGroupView(practice: practice, groupID: groupID, openPerson: { open(.clients($0)) },
                              openHistory: { open(.groupPurchaseHistory(groupID)) }).id(groupID)
            case .sessions(let clientID, let reading):
                SessionsView(practice: practice, clientID: clientID, reading: reading, openPlanning: openPlannedAttendees,
                             openCalendar: { id, date in
                                 open(.calendarVisit(id, date))
                             }).id(clientID)
            case .plannedAttendees:
                EmptyView()
            }
        }
    }

    private var clientsWorkspace: some View {
        let clientID: UUID?
        let newClientID: UUID?
        switch route {
        case .clients(let id): (clientID, newClientID) = (id, nil)
        case .newClient(let id): (clientID, newClientID) = (nil, id)
        default: (clientID, newClientID) = (nil, nil)
        }
        return ClientsView(practice: practice, clientID: clientID, newClientID: newClientID,
                           newClientDrafts: newClientDrafts, newClientProfile: newClientID.flatMap(newClientProfile(for:)),
                           createClient: createClient, selectNewClient: { open(.newClient($0)) },
                           saveNewClient: saveNewClient, cancelNewClient: cancelNewClient,
                           list: $clientList, search: $clientSearch, attentionOnly: $clientAttentionOnly,
                           searchRequest: clientSearchRequest, groupEdits: groupEdits,
                           selectClient: { open(.clients($0)) }, profileDraft: draft(for:),
                           openPurchaseHistory: { open(.personalPurchaseHistory($0)) },
                           openSessions: openSessions, openGroup: { open(.group($0)) },
                           openPastGroup: { open(.pastGroup($0)) })
    }

    private func openSessions(_ clientID: UUID) {
        let reading = SessionsView.ReadingPosition(needsAttention: practice.attentionClientIDs.contains(clientID))
        open(.sessions(clientID, reading))
    }

    private var activePlanning: WorkspacePlanning? {
        if case .plannedAttendees(let id) = route { return planningHistory[id] }
        return nil
    }

    private var planningPresentation: Binding<WorkspacePlanning?> {
        let presentedID = activePlanning?.id
        return Binding(get: { activePlanning }, set: { value in
            guard value == nil, let presentedID, route == .plannedAttendees(presentedID),
                  let planning = planningHistory.removeValue(forKey: presentedID) else { return }
            if back.last == planning.source { back.removeLast() }
            forward.removeAll { $0 == .plannedAttendees(presentedID) }
            show(planning.source)
        })
    }

    private func openPlannedAttendees(_ sheet: PlannedAttendeesSheet) {
        let planning = WorkspacePlanning(sheet: sheet, source: historyRoute, draft: sheet.makeDraft())
        planningHistory[planning.id] = planning
        open(.plannedAttendees(planning.id))
    }

    private func newClientProfile(for id: UUID) -> Binding<ClientProfileDraft>? {
        guard let draft = newClientDrafts.first(where: { $0.id == id }) else { return nil }
        return Binding(get: {
            newClientDrafts.first { $0.id == id }?.profile ?? draft.profile
        }, set: { profile in
            if let index = newClientDrafts.firstIndex(where: { $0.id == id }) {
                newClientDrafts[index].profile = profile
            }
        })
    }

    private func createClient() {
        clientAttentionOnly = false
        let draft = NewClientDraft()
        newClientDrafts.append(draft)
        clientList = .active
        open(.newClient(draft.id))
    }

    private func saveNewClient(_ id: UUID) throws {
        guard let draft = newClientDrafts.first(where: { $0.id == id }) else { return }
        let client = try practice.addClient(draft.profile)
        let draftRoute = WorkspaceRoute.newClient(id)
        let savedRoute = WorkspaceRoute.clients(client.id)
        newClientDrafts.removeAll { $0.id == id }
        back = back.map { $0 == draftRoute ? savedRoute : $0 }
        forward = forward.map { $0 == draftRoute ? savedRoute : $0 }
        if route == draftRoute { show(savedRoute) }
    }

    private func cancelNewClient(_ id: UUID) {
        let discarded = WorkspaceRoute.newClient(id)
        newClientDrafts.removeAll { $0.id == id }
        back.removeAll { $0 == discarded }
        forward.removeAll { $0 == discarded }
        if route == discarded { show(back.popLast() ?? .clients(lastClientID)) }
    }

    private var workspaceNavigation: WorkspaceNavigation {
        let backAction: (() -> Void)? = back.isEmpty ? nil : { goBack() }
        let forwardAction: (() -> Void)? = forward.isEmpty ? nil : { goForward() }
        return WorkspaceNavigation(calendar: openCalendar, clients: { openClients() },
                                   overview: { open(.overview) }, selectPeriod: selectPeriod,
                                   back: backAction, forward: forwardAction)
    }

    private var navigationBar: some View {
        Group {
            if macSyncReview != nil {
                ViewThatFits(in: .horizontal) {
                    navigationBarContent(compact: false)
                    navigationBarContent(compact: true)
                }
            } else {
                navigationBarContent(compact: false)
            }
        }
        .controlSize(.small)
        .padding(.horizontal, 22)
        .padding(.vertical, 8)
    }

    private func navigationBarContent(compact: Bool) -> some View {
        HStack(spacing: 10) {
            Group {
                Button(action: goBack) { Image(systemName: "chevron.left") }
                    .accessibilityLabel("Back")
                    .help("Back (⌘[)")
                    .disabled(back.isEmpty)
                Button(action: goForward) { Image(systemName: "chevron.right") }
                    .accessibilityLabel("Forward")
                    .help("Forward (⌘])")
                    .disabled(forward.isEmpty)
                Divider().frame(height: 16)
                Button(action: openCalendar) {
                    navigationLabel("Calendar", systemImage: "calendar", compact: compact)
                }
                .help("Calendar (⌥1)")
                .disabled(route.isCalendar)
                Button(action: openClients) {
                    HStack(spacing: 5) {
                        navigationLabel("Clients", systemImage: "person.2", compact: compact)
                        if !practice.attentionClientIDs.isEmpty { AttentionDot() }
                    }
                }
                .accessibilityValue(practice.attentionClientIDs.isEmpty ? "" : "Needs Attention")
                .help("Clients (⌥2)")
                .disabled(isClients)
                Button { open(.overview) } label: {
                    navigationLabel("Overview", systemImage: "chart.bar", compact: compact)
                }
                .help("Overview (⌥3)")
                .disabled(route == .overview)
            }
            .fixedSize(horizontal: macSyncReview != nil, vertical: false)
            .disabled(macSyncEditsPaused)
            if let macSyncReview {
                Button(action: macSyncReview) {
                    HStack(spacing: 5) {
                        Text("Review Sync Issues")
                        AttentionDot()
                    }
                }
                .accessibilityValue("Needs Attention")
                .accessibilityIdentifier("mac-review-sync-issues")
                .fixedSize(horizontal: true, vertical: false)
            }
            Spacer()
            if (activePlanning?.source ?? route).isCalendar {
                periodPicker("Calendar view", selection: Binding(get: { calendarMode }, set: selectPeriod))
                    .disabled(macSyncEditsPaused)
            } else if route == .overview {
                periodPicker("Overview period", selection: $overviewMode)
                    .disabled(macSyncEditsPaused)
            }
        }
    }

    @ViewBuilder
    private func navigationLabel(_ title: LocalizedStringKey, systemImage: String, compact: Bool) -> some View {
        if compact {
            Label(title, systemImage: systemImage).labelStyle(.iconOnly)
        } else {
            Label(title, systemImage: systemImage)
        }
    }

    private func periodPicker(_ title: String, selection: Binding<CalendarDisplayMode>) -> some View {
        Picker(title, selection: selection) {
            ForEach(CalendarDisplayMode.allCases, id: \.self) { mode in
                Text(mode.rawValue).tag(mode)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .frame(minWidth: macSyncReview == nil ? 180 : 160, idealWidth: macSyncReview == nil ? 280 : 160,
               maxWidth: 280)
    }

    private var showsCalendarToolbar: Bool {
        (activePlanning?.source ?? route).isCalendar
    }

    private var calendarSkippedBlackouts: [TrainerBlock.Occurrence] {
        guard showsCalendarToolbar, calendarMode == .day else { return [] }
        return practice.trainerBlocks.compactMap { $0.skippedOccurrence(on: day) }
    }

    private var isClients: Bool {
        switch route {
        case .clients, .newClient: true
        default: false
        }
    }

    private var isEditingProfile: Bool {
        if case .newClient = route { return true }
        guard clientList == .active, case .clients(let id?) = route,
              let client = practice.clients.first(where: { $0.id == id }),
              !practice.isArchived(client) else { return false }
        return profileDrafts[id] != nil
    }

    private func openClients() {
        if !isClients {
            open(.clients(lastClientID ?? practice.activeClients.first?.id))
        }
        clientSearchRequest += 1
    }

    private func openVisitClient(_ clientID: UUID, visitID: UUID) {
        guard let client = practice.clients.first(where: { $0.id == clientID }) else { return }
        if !practice.attentionClientIDs.contains(clientID) { clientAttentionOnly = false }
        let query = clientSearch.trimmingCharacters(in: .whitespacesAndNewlines)
        if !query.isEmpty && !client.matchesName(query) { clientSearch = "" }
        open(.clients(clientID), returningTo: .calendarVisit(visitID, day))
    }

    private func draft(for clientID: UUID) -> Binding<ClientProfileDraft?> {
        Binding(get: { profileDrafts[clientID] }, set: { profileDrafts[clientID] = $0 })
    }

    private func changedDrafts() -> [ChangedWorkspaceDraft] {
        let profiles: [ChangedWorkspaceDraft] = practice.clients.compactMap { client in
            profileDrafts[client.id]?.hasChanges == true ? .profile(client.id, client.name) : nil
        }
        let groups: [ChangedWorkspaceDraft] = groupEdits.drafts
            .filter { $0.value.hasChanges }
            .sorted { ($0.value.title, $0.key.uuidString) < ($1.value.title, $1.key.uuidString) }
            .map { .group($0.key, $0.value.title) }
        let newClients: [ChangedWorkspaceDraft] = newClientDrafts
            .filter { $0.profile.hasChanges }
            .map { .newClient($0.id, $0.profile.name) }
        return profiles + groups + newClients
    }

    private func reviewDraft(_ draft: ChangedWorkspaceDraft) {
        clientAttentionOnly = false
        let clientID: UUID
        switch draft {
        case .profile(let id, _):
            clientID = id
        case .newClient(let id, _):
            open(.newClient(id))
            return
        case .group(let id, _):
            guard let group = groupEdits.drafts[id] else { return }
            groupEdits.activate(id)
            clientID = group.client.id
        }
        clientSearch = ""
        if route == .clients(clientID) {
            show(.clients(clientID))
        } else {
            open(.clients(clientID))
        }
    }

    private func openCalendar() {
        if !route.isCalendar { open(.calendar) }
        if calendarMode == .day && practice.calendar.isDateInToday(day) { dayJump = .now }
    }

    private func selectPeriod(_ mode: CalendarDisplayMode) {
        if route == .overview {
            overviewMode = mode
        } else {
            calendarMode = mode
            openCalendar()
        }
    }

    private func showOverviewVisit(_ visit: PracticeOverview.Visit) {
        open(.calendarVisit(visit.id, visit.calendarDate))
    }

    private var calendarPosition: WorkspaceRoute { .calendarPosition(calendarMode, day) }

    private var historyRoute: WorkspaceRoute {
        if case .calendarPosition = route { return calendarPosition }
        return route
    }

    private func open(_ destination: WorkspaceRoute, returningTo source: WorkspaceRoute? = nil) {
        let origin = source ?? historyRoute
        guard destination != origin else { return }
        back.append(origin)
        for entry in forward {
            if case .plannedAttendees(let id) = entry { planningHistory.removeValue(forKey: id) }
        }
        forward.removeAll()
        show(destination)
    }

    private func goBack() {
        guard let previous = back.popLast() else { return }
        if case .overview = previous, case .calendarVisit(let id, _) = route {
            overviewVisitToReveal = id
        }
        forward.append(historyRoute)
        show(previous)
    }

    private func goForward() {
        guard let next = forward.popLast() else { return }
        back.append(historyRoute)
        show(next)
    }

    private func show(_ destination: WorkspaceRoute) {
        dayJump = nil
        switch destination {
        case .calendarPosition(let mode, let date):
            let calendar = practice.calendar
            if mode == .day && calendar.isDateInToday(date)
                && (calendarMode != .day || !calendar.isDate(day, inSameDayAs: date)) {
                dayJump = .now
            }
            calendarMode = mode
            day = date
        case .calendarVisit(let id, let date):
            day = date
            if let appointment = practice.appointments.first(where: { $0.id == id }),
               let interval = practice.calendar.dateInterval(of: .day, for: date),
               appointment.time.start >= interval.end || appointment.time.end <= interval.start {
                day = appointment.time.start
            }
            calendarMode = .day
            dayJump = .visit(id)
        case .clients(let id):
            lastClientID = id
            if let client = practice.clients.first(where: { $0.id == id }) {
                clientList = practice.isArchived(client) ? .archived : .active
            }
        case .personalPurchaseHistory(let id), .sessions(let id, _): lastClientID = id
        case .calendar, .overview, .newClient, .groupPurchaseHistory, .group, .pastGroup, .plannedAttendees: break
        }
        route = destination
    }
}

struct VisitAttendance: Sendable {
    enum Status: String, Sendable {
        case attended = "Attended"
        case noShow = "No Show"
        case needsReview = "Attendance needs review"
        case needsPayment = "Needs Payment"
        case attendeeNeedsPayment = "Attendee needs payment"
        case overage = "Overage"
        case paymentConflict = "Payment needs review"
    }

    let status: Status
    let attendedCount: Int
    /// The saved roster when this visit has a settled group or drop-in attendance record.
    let decision: GroupAttendanceDecision?

    var hasPaymentIssue: Bool {
        status == .needsPayment || status == .attendeeNeedsPayment || status == .overage
    }

    private init(_ status: Status, attendedCount: Int = 0, decision: GroupAttendanceDecision? = nil) {
        self.status = status
        self.attendedCount = attendedCount
        self.decision = decision
    }

    init?(review: AttendanceReview) {
        if review.hasLedgerConflict || review.hasPendingOutcome || review.hasActiveCancellation {
            self.init(.needsReview)
            return
        }
        guard let decision = review.decision else { return nil }
        self.init(decision: decision)
    }

    init(decision: AttendanceDecision) {
        switch decision.kind {
        case .attended: self.init(decision.packagePayment == .needsPayment ? .needsPayment : .attended, attendedCount: 1)
        case .noShow: self.init(.noShow)
        default: self.init(.needsReview)
        }
    }

    init?(groupReview: GroupAttendanceReview) {
        if groupReview.requiresPaymentChoice {
            self.init(.paymentConflict, decision: groupReview.decision)
        } else if groupReview.needsReview {
            self.init(.needsReview)
        } else if let decision = groupReview.decision {
            let status: Status = if case .open = decision.overage { .overage }
                else if decision.headcount == 0 { .noShow }
                else if decision.needsPayment { .needsPayment }
                else if !decision.attendeesNeedingPayment.isEmpty { .attendeeNeedsPayment }
                else { .attended }
            self.init(status, attendedCount: decision.headcount, decision: decision)
        } else {
            return nil
        }
    }
}

private struct CalendarAttendance: Sendable {
    let soloIDs: Set<UUID>
    let sharedIDs: Set<UUID>
    let visits: [UUID: VisitAttendance]

    init(solo: [UUID: AttendanceReview], shared: [UUID: GroupAttendanceReview]) {
        soloIDs = Set(solo.compactMap { $0.value.decision != nil ? $0.key : nil })
        sharedIDs = Set(shared.compactMap { $0.value.blocksBookingEdit ? $0.key : nil })
        var visits = solo.compactMapValues(VisitAttendance.init(review:))
        for (id, review) in shared where review.blocksBookingEdit {
            visits[id] = VisitAttendance(groupReview: review)
        }
        self.visits = visits
    }
}

@Observable
@MainActor
final class CalendarPractice {
    let store: PracticeStore
    let reader: PracticeReader
    private(set) var hours: PracticeHours
    private(set) var tracksPayments: Bool
    private(set) var practiceHoursRevision = 0
    private(set) var clients: [Client]
    private var clientIdentityDetails: [UUID: String]
    private(set) var clientReferences: [UUID: [ClientReference]]
    private(set) var clientBirthdays: [UUID: String]
    private(set) var appointments: [Appointment]
    private(set) var standingSlots: [StandingSlot]
    private(set) var trainerBlocks: [TrainerBlock]
    private(set) var groups: [ClientGroup]
    private(set) var disbandedGroups: [ClientGroup]
    private(set) var confirmedBookingIDs: Set<UUID>
    private(set) var repeatingBookingIDs: Set<UUID>
    private(set) var visitAttendance: [UUID: VisitAttendance]
    private(set) var sharedAttendanceIDs: Set<UUID>
    private(set) var legacySoloAttendanceIDs: Set<UUID>
    private(set) var sessionBalances: [UUID: SessionBalance]
    private(set) var soloPackageBalances: [UUID: [GroupPackage: Int]]
    private(set) var noChargeClientIDs: Set<UUID>
    private(set) var ledgerRevision = 0
    private(set) var packageBalanceRevision = 0
    private(set) var balanceRefreshFailed = false
    private(set) var dayAttendeePlans: DayAttendeePlans?
    private(set) var attendeePlansFailed = false
    @ObservationIgnored private var balanceRefresh: Task<Void, Never>?
    @ObservationIgnored var pricingSyncBinding: (() throws -> PracticeSyncBinding)?
    private(set) var pricingSettingsRevision = 0
    private(set) var visitPlanningRevision = 0
    private(set) var sessionNotesRevision = 0
    private(set) var attentionClientIDs: Set<UUID> = []
    private(set) var clientProfileRevisions: [UUID: UUID] = [:]
    private var undoEdits: [SessionUndoEntry] = []
    private var redoEdits: [SessionUndoEntry] = []
    private static let undoLimit = 100
    private var materializedBookingIDs: Set<UUID>

    static func open() async throws -> CalendarPractice {
        let (store, reader, snapshot) = try await MacPracticeLoader().open()
        return CalendarPractice(store: store, reader: reader, snapshot: snapshot)
    }

    #if (DEBUG && SLOTIT_DEVELOPMENT_SYNC) || SLOTIT_CUSTOMER_SYNC
    static func openDevelopmentAdoption(_ opened: MacDevelopmentPracticeAdoption.Opened) async throws -> CalendarPractice {
        let snapshot = try await opened.reader.read { try $0.workspaceSnapshot() }
        return CalendarPractice(store: opened.store, reader: opened.reader, snapshot: snapshot)
    }

    func refreshDevelopmentSchedulesAndGroups() async {
        guard let current = try? await reader.read({ store in
            try (store.practiceHours(), store.clientGroups(), store.disbandedClientGroups())
        }), !Task.isCancelled else { return }
        if hours != current.0 {
            hours = current.0
            practiceHoursRevision += 1
        }
        (groups, disbandedGroups) = (current.1, current.2)
    }

    func refreshDevelopmentClientProfiles() async {
        guard let profiles = try? await reader.read({ try $0.clientProfiles() }) else { return }
        let disputed = Set(clients.lazy.filter(\.hasProfileConflict).map(\.id))
        for snapshot in profiles where clientProfileRevisions[snapshot.client.id] != snapshot.revisionID
            || disputed.contains(snapshot.client.id) != snapshot.client.hasProfileConflict {
            if let current = try? store.clientProfileForDisplay(id: snapshot.client.id) { updateClient(current) }
        }
    }
    #endif

    func refreshPracticeHours() {
        if let current = try? store.practiceHours() { hours = current }
        practiceHoursRevision += 1
    }

    private init(store: PracticeStore, reader: PracticeReader, snapshot: PracticeWorkspaceSnapshot) {
        self.store = store
        self.reader = reader
        hours = snapshot.hours
        tracksPayments = snapshot.tracksPayments
        let profiles = snapshot.profiles
        clients = profiles.map(\.client)
        clientIdentityDetails = Dictionary(uniqueKeysWithValues: profiles.map { ($0.client.id, Self.identityDetail(for: $0)) })
        clientReferences = Dictionary(uniqueKeysWithValues: profiles.map { ($0.client.id, $0.details.references) })
        clientBirthdays = Dictionary(uniqueKeysWithValues: profiles.compactMap { profile in
            profile.details.birthday.map { (profile.client.id, $0) }
        })
        noChargeClientIDs = Set(profiles.filter { $0.details.noCharge == true }.map(\.client.id))
        appointments = snapshot.appointments
        standingSlots = snapshot.standingSlots
        trainerBlocks = snapshot.trainerBlocks
        groups = snapshot.groups
        disbandedGroups = snapshot.disbandedGroups
        let bookings = snapshot.bookings
        materializedBookingIDs = Set(bookings.map(\.id))
        confirmedBookingIDs = Set(bookings.filter { $0.phase == .confirmed }.map(\.id))
        repeatingBookingIDs = Self.repeatingIDs(in: bookings, slots: snapshot.standingSlots)
        let attendance = CalendarAttendance(solo: snapshot.attendanceReviews, shared: snapshot.groupAttendanceReviews)
        legacySoloAttendanceIDs = attendance.soloIDs
        sharedAttendanceIDs = attendance.sharedIDs
        visitAttendance = attendance.visits
        sessionBalances = snapshot.sessionBalances
        soloPackageBalances = snapshot.soloPackageBalances
    }

    var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = store.timeZone
        return calendar
    }

    private static func repeatingIDs(in bookings: [BookingState], slots: [StandingSlot]) -> Set<UUID> {
        let kept = Set(slots.compactMap(\.keptAppointmentID))
        let continuing = slots.filter { $0.hasVisits(onOrAfter: .now) }.compactMap(\.continuingAppointmentID)
        return Set(bookings.lazy.filter { $0.heads.contains { $0.standingSlotID != nil } }.map(\.id))
            .subtracting(kept).union(continuing)
    }

    var clientSidebarDetails: [UUID: String] {
        clientSidebarDetails(for: clients)
    }

    func clientSidebarDetails(for clients: [Client], identifiedClientID: UUID? = nil) -> [UUID: String] {
        let sameNames = Dictionary(grouping: clients) {
            $0.name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
        }
        var result: [UUID: String] = [:]
        for duplicates in sameNames.values where duplicates.count > 1 {
            let byDetail = Dictionary(grouping: duplicates) { clientIdentityDetails[$0.id, default: ""] }
            for (detail, clients) in byDetail {
                for client in clients {
                    let reference = "ID \(client.id.uuidString.prefix(8))"
                    if clients.count > 1, client.id != identifiedClientID {
                        result[client.id] = detail.isEmpty ? reference : "\(reference) · \(detail)"
                    } else if !detail.isEmpty {
                        result[client.id] = detail
                    }
                }
            }
        }
        return result
    }

    private static func identityDetail(for profile: ClientProfile) -> String {
        let details = profile.details
        let phone = details.phone?.filter(\.isNumber) ?? ""
        let lastDigits = phone.count >= 4 ? "Phone •••• \(phone.suffix(4))" : nil
        return [details.nickname, lastDigits, details.email, details.postalAddress?.city]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " · ")
    }

    var activeClients: [Client] { clients.filter { !isArchived($0) } }

    func appointmentDuration(for participant: BookingParticipant, weekly: Bool) -> String {
        switch participant {
        case .client(let client):
            let profile = try? store.clientProfile(id: client.id)
            return String(profile?.details.soloSessionLength ?? 60)
        case .group(let group):
            guard tracksPayments, weekly, let balances = try? store.groupPackageBalances(groupID: group.id) else {
                return String(group.defaults.duration)
            }
            return String(GroupPackage.preferredWeeklyDuration(defaultMinutes: group.defaults.duration,
                                                              headcount: group.members.count, balances: balances))
        }
    }

    func groups(for clientID: UUID) -> [ClientGroup] {
        groups.filter { $0.members.contains { $0.id == clientID } }
            .sorted { $0.roster.name.localizedStandardCompare($1.roster.name) == .orderedAscending }
    }

    var groupCandidates: [Client] {
        let today = AppointmentTime.dayKey(.now, in: calendar)
        return activeClients.filter { $0.isActive(on: today) }
    }

    func createGroup(memberIDs: [UUID], defaults: GroupDefaults, handingOver handover: GroupScheduleHandover?) throws {
        let group = try store.createClientGroup(memberIDs: memberIDs, defaults: defaults, handingOver: handover)
        groups.append(group)
        if let handover {
            let ids = Set(handover.slots.map(\.id))
            standingSlots.removeAll { ids.contains($0.id) }
            standingSlots.append(contentsOf: handover.slots.map {
                StandingSlot(id: $0.id, client: $0.client, firstTime: $0.firstTime,
                             group: group, groupStartsOn: handover.effectiveDate, endsBefore: $0.endsBefore,
                             series: $0.series, deletedOn: $0.deletedOn, recurrence: $0.recurrence,
                             continuingAppointmentID: $0.continuingAppointmentID, keptAppointmentID: $0.keptAppointmentID)
            })
        }
    }

    func saveGroup(_ group: ClientGroup, defaults: GroupDefaults, adding memberIDs: [UUID], removing memberID: UUID?) throws {
        let saved = try store.updateGroupDefaults(groupID: group.id, expectedRevisionID: group.revisionID,
                                                  defaults: defaults, adding: memberIDs, removing: memberID) { receipt in
            self.recordGroupEdit("Edit Group", receipt)
        }
        refreshGroup(saved)
    }

    func transferGroupOwnership(_ group: ClientGroup, to clientID: UUID, id: UUID) throws {
        do {
            let saved = try store.transferGroupOwnership(groupID: group.id, expectedRevisionID: group.revisionID,
                                                         to: clientID, id: id) { receipt in
                self.recordGroupEdit("Transfer Group Ownership", receipt)
            }
            refreshGroup(saved)
        } catch ClientGroupError.groupChanged {
            if let latest = try? store.clientGroups().first(where: { $0.id == group.id }) { refreshGroup(latest) }
            if let latest = try? store.disbandedClientGroups() { disbandedGroups = latest }
            throw ClientGroupError.groupChanged
        }
    }

    private func recordGroupEdit(_ name: String, _ receipt: GroupEditReceipt) {
        registerSessionEdit(name, resource: .group(receipt.before.groupID), before: receipt.before, after: receipt.after) {
            practice, target, expected in
            do {
                let restored = try practice.store.restoreGroupEdit(target, ifCurrent: expected, originalEdit: receipt)
                practice.refreshGroup(restored.group)
                return restored.revision
            } catch ClientGroupError.groupChanged {
                if let current = try? practice.store.clientGroups().first(where: { $0.id == expected.groupID }) {
                    practice.refreshGroup(current)
                }
                throw SavedBookingEditError.changed
            }
        }
    }

    func disbandGroup(_ preview: GroupDisbandPreview, id: UUID) throws {
        try store.disbandGroup(preview, id: id)
        groups.removeAll { $0.id == preview.group.id }
        if let pastGroups = try? store.disbandedClientGroups() { disbandedGroups = pastGroups }
        let affected = Set<SessionUndoResource>([.group(preview.group.id)])
            .union(preview.visits.map { .booking($0.id) })
            .union(preview.repeats.map { .standing($0.slot.seriesID) })
        invalidateSessionEdits(for: affected)
        refreshAfterSessionBookingEdit()
    }

    private func refreshGroup(_ saved: ClientGroup) {
        groups = groups.map { $0.id == saved.id ? saved : $0 }
        disbandedGroups = disbandedGroups.map { $0.id == saved.id ? saved : $0 }
        updateStandingGroup(saved)
        refreshPackageBalances()
    }

    func refreshGroupAfterMetadataReview(_ id: UUID) {
        invalidateSessionEdits(for: [.group(id)])
        if let current = try? store.clientGroups() { groups = current }
        if let past = try? store.disbandedClientGroups() { disbandedGroups = past }
        refreshAfterSessionBookingEdit()
        refreshPackageBalances()
    }

    private func refreshGroupsAfterLedgerChange() {
        guard let active = try? store.clientGroups(), let past = try? store.disbandedClientGroups(),
              groups != active || disbandedGroups != past else { return }
        (groups, disbandedGroups) = (active, past)
        refreshAfterSessionBookingEdit()
    }

    private func updateStandingGroup(_ group: ClientGroup) {
        standingSlots = standingSlots.map {
            guard $0.group?.id == group.id else { return $0 }
            return StandingSlot(id: $0.id, client: $0.client, firstTime: $0.firstTime, group: group,
                                groupStartsOn: $0.groupStartsOn, endsBefore: $0.endsBefore,
                                series: $0.series, deletedOn: $0.deletedOn, recurrence: $0.recurrence,
                                continuingAppointmentID: $0.continuingAppointmentID, keptAppointmentID: $0.keptAppointmentID)
        }
        visitPlanningChanged()
    }

    func isArchived(_ client: Client) -> Bool {
        let today = AppointmentTime.dayKey(.now, in: calendar)
        return client.isArchived(on: today)
    }

    func addClient(_ draft: ClientProfileDraft) throws -> Client {
        let profile = try store.addClientProfile(name: draft.name, details: draft.savedDetails(),
                                                 fileLocations: draft.fileLocations)
        updateClient(profile)
        refreshPackageBalances()
        return profile.client
    }

    func saveClientProfile(_ draft: ClientProfileDraft) throws -> ClientProfile {
        guard let clientID = draft.clientID, let revisionID = draft.revisionID else { throw ScheduleError.clientUnavailable }
        let (before, after) = try store.editClientProfile(clientID: clientID, expectedRevisionID: revisionID,
                                                         name: draft.name, details: draft.savedDetails(),
                                                         fileLocations: draft.fileLocations)
        recordProfileEdit("Edit Profile", before: before, after: after)
        updateClient(after.profile)
        return after.profile
    }

    private func recordProfileEdit(_ title: String, before: ClientProfileSnapshot, after: ClientProfileSnapshot) {
        registerSessionEdit(title, resource: .profile(before.profile.client.id), before: before, after: after) {
            practice, target, expected in
            let restored = try practice.store.restoreClientProfileEdit(target, ifCurrent: expected,
                                                                       originalEdit: (before, after))
            practice.updateClient(restored.profile)
            return restored
        }
    }

    func sessionEditTitle(redo: Bool) -> String? { (redo ? redoEdits : undoEdits).last?.title }

    func registerSessionEdit<Value: Equatable>(
        _ title: String, resource: SessionUndoResource, before: Value, after: Value,
        restore: @escaping @MainActor (CalendarPractice, Value, Value) throws -> Value
    ) {
        guard before != after else { return }
        registerSessionEdit(title, before: [resource: SessionUndoValue(before)], after: [resource: SessionUndoValue(after)]) {
            practice, desired, expected in
            guard let target = desired[resource]?.value as? Value, let current = expected[resource]?.value as? Value else {
                throw SavedBookingEditError.changed
            }
            return [resource: SessionUndoValue(try restore(practice, target, current))]
        }
    }

    func registerSessionEdit(
        _ title: String, before: SessionUndoVersions, after: SessionUndoVersions,
        restore: @escaping @MainActor (CalendarPractice, SessionUndoVersions, SessionUndoVersions) throws -> SessionUndoVersions
    ) {
        guard !before.isEmpty, before != after else { return }
        let staleResources = Set(before.compactMap { resource, version in
            if let last = undoEdits.last(where: { $0.after[resource] != nil }), last.after[resource] != version {
                return resource
            }
            return nil
        })
        invalidateSessionEdits(for: staleResources)
        undoEdits.append(SessionUndoEntry(title: title, before: before, after: after, restore: restore))
        if undoEdits.count > Self.undoLimit { undoEdits.removeFirst() }
        redoEdits.removeAll()
    }

    func performSessionEdit(redo: Bool) throws {
        guard var edit = (redo ? redoEdits : undoEdits).last else { return }
        let destination = redo ? edit.after : edit.before
        let expected = redo ? edit.before : edit.after
        let restored: SessionUndoVersions
        do {
            restored = try edit.restore(self, destination, expected)
        } catch {
            if error is GroupPurchaseEditError {
                invalidateSessionEdits(for: Set(expected.keys))
                refreshPackageBalances()
            } else if case .recordedAttendance(let id) = error as? SavedBookingEditError {
                invalidateSessionEdits(for: [.booking(id)])
            } else if error as? SavedBookingEditError == .changed || error as? ScheduleError == .clientProfileChanged {
                invalidateSessionEdits(for: Set(expected.keys))
                for resource in expected.keys {
                    if case .profile(let id) = resource, let current = try? store.clientProfile(id: id) {
                        updateClient(current)
                    }
                }
                refreshAfterSessionBookingEdit()
            }
            throw error
        }
        if redo {
            redoEdits.removeLast()
            for (resource, version) in restored {
                if let index = redoEdits.lastIndex(where: { $0.before[resource] != nil }),
                   redoEdits[index].before[resource] == destination[resource] {
                    redoEdits[index].before[resource] = version
                }
            }
            edit.after = restored
            undoEdits.append(edit)
        } else {
            undoEdits.removeLast()
            for (resource, version) in restored {
                if let index = undoEdits.lastIndex(where: { $0.after[resource] != nil }),
                   undoEdits[index].after[resource] == destination[resource] {
                    undoEdits[index].after[resource] = version
                }
            }
            edit.before = restored
            redoEdits.append(edit)
        }
    }

    private func invalidateSessionEdits(for resources: Set<SessionUndoResource>) {
        guard !resources.isEmpty else { return }
        undoEdits.removeAll { !resources.isDisjoint(with: $0.before.keys) }
        redoEdits.removeAll { !resources.isDisjoint(with: $0.before.keys) }
    }

    func recordBookingEdit(_ title: String) -> (BookingEditReceipt) -> Void {
        { receipt in
            self.registerSessionEdit(title, before: Self.bookingVersions(receipt.before),
                                     after: Self.bookingVersions(receipt.after)) { practice, desired, expected in
                let restored = try practice.store.restoreBookingEdit(Self.bookingSnapshots(desired),
                                                                      ifCurrent: Self.bookingSnapshots(expected))
                practice.refreshAfterSessionBookingEdit()
                return Self.bookingVersions(restored)
            }
        }
    }

    static func bookingVersions(_ snapshots: [UUID: BookingEditSnapshot]) -> SessionUndoVersions {
        Dictionary(uniqueKeysWithValues: snapshots.map { (.booking($0.key), SessionUndoValue($0.value)) })
    }

    static func bookingSnapshots(_ versions: SessionUndoVersions) -> [UUID: BookingEditSnapshot] {
        Dictionary(uniqueKeysWithValues: versions.compactMap { resource, snapshot in
            guard case .booking(let id) = resource, let value = snapshot.value as? BookingEditSnapshot else { return nil }
            return (id, value)
        })
    }

    func refreshAfterSessionBookingEdit(refreshingBlackouts: Bool = false) {
        if let currentSlots = try? store.standingSlots() { standingSlots = currentSlots }
        if let states = try? store.bookingStates(), let currentAppointments = try? store.appointments() {
            materializedBookingIDs = Set(states.map(\.id))
            confirmedBookingIDs = Set(states.filter { $0.phase == .confirmed }.map(\.id))
            repeatingBookingIDs = Self.repeatingIDs(in: states, slots: standingSlots)
            appointments = currentAppointments
        }
        if refreshingBlackouts, let currentBlocks = try? store.trainerBlocks() { trainerBlocks = currentBlocks }
        visitPlanningChanged()
    }

    func setClientArchived(_ archived: Bool, profile: ClientProfile) throws -> ClientProfile {
        let edit = try store.editClientArchive(archived, clientID: profile.client.id, expectedRevisionID: profile.revisionID)
        recordProfileEdit(archived ? "Archive Client" : "Restore Client", before: edit.before, after: edit.after)
        updateClient(edit.after.profile)
        return edit.after.profile
    }

    func refreshProfileAfterReview(_ clientID: UUID) throws {
        invalidateSessionEdits(for: [.profile(clientID)])
        updateClient(try store.clientProfileForDisplay(id: clientID))
    }

    private func updateClient(_ profile: ClientProfile) {
        let client = profile.client
        if profile.details.noCharge == true { noChargeClientIDs.insert(client.id) }
        else { noChargeClientIDs.remove(client.id) }
        clientProfileRevisions[client.id] = profile.revisionID
        clientReferences[client.id] = profile.details.references
        if let birthday = profile.details.birthday { clientBirthdays[client.id] = birthday }
        else { clientBirthdays.removeValue(forKey: client.id) }
        clientIdentityDetails[client.id] = Self.identityDetail(for: profile)
        if let index = clients.firstIndex(where: { $0.id == client.id }) {
            clients[index] = client
        } else {
            clients.append(client)
        }
        clients.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        appointments = appointments.map {
            $0.client.id == client.id ? Appointment(id: $0.id, client: client, time: $0.time, group: $0.group) : $0
        }
        for group in groups(for: client.id) {
            let updated = ClientGroup(id: group.id, revisionID: group.revisionID,
                                      members: group.members.map { $0.id == client.id ? client : $0 },
                                      defaults: group.defaults, ownerID: group.ownerID)
            groups = groups.map { $0.id == updated.id ? updated : $0 }
            updateStandingGroup(updated)
        }
        standingSlots = standingSlots.map {
            guard $0.client.id == client.id else { return $0 }
            return StandingSlot(id: $0.id, client: client, firstTime: $0.firstTime, group: $0.group,
                                groupStartsOn: $0.groupStartsOn, endsBefore: $0.endsBefore,
                                series: $0.series, deletedOn: $0.deletedOn, recurrence: $0.recurrence,
                                continuingAppointmentID: $0.continuingAppointmentID, keptAppointmentID: $0.keptAppointmentID)
        }
        visitPlanningChanged()
    }

    func openReference(_ reference: ClientReference, clientID: UUID) -> String? {
        switch reference.target {
        case .web(let url):
            return NSWorkspace.shared.open(url) ? nil : "Check the URL and try again."
        case .desktopFile:
            do {
                guard let location = try store.clientFileLocator(clientID: clientID, referenceID: reference.id) else {
                    return "To link this file on this Mac, choose Relink in Edit Profile."
                }
                let url: URL
                if let bookmark = location.bookmark {
                    var stale = false
                    url = try URL(resolvingBookmarkData: bookmark, options: [.withSecurityScope, .withoutUI],
                                  relativeTo: nil, bookmarkDataIsStale: &stale)
                } else {
                    url = location.url
                }
                let accessed = url.startAccessingSecurityScopedResource()
                defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                guard FileManager.default.isReadableFile(atPath: url.path), NSWorkspace.shared.open(url) else {
                    return "SlotIt couldn’t find or open this file. Choose Relink in Edit Profile."
                }
                return nil
            } catch {
                return "SlotIt couldn’t open this file. Choose Relink in Edit Profile."
            }
        }
    }

    func refreshDayAttendees() async {
        do {
            let updated = try await reader.read { try $0.dayAttendeePlans() }
            try Task.checkCancellation()
            dayAttendeePlans = updated
            attendeePlansFailed = false
        } catch {
            if !Task.isCancelled { attendeePlansFailed = true }
        }
    }

    func refreshPackageBalances() {
        // Day, history and reports read the committed ledger independently of the balance snapshot.
        ledgerRevision += 1
        if let enabled = try? store.tracksPayments() { tracksPayments = enabled }
        balanceRefresh?.cancel()
        balanceRefresh = Task {
            do {
                let (attendance, sessions, packages) = try await reader.read { store in
                    let snapshot = try store.attendanceSnapshot()
                    return (CalendarAttendance(solo: snapshot.solo, shared: snapshot.shared), snapshot.sessions, snapshot.packages)
                }
                try Task.checkCancellation()
                visitAttendance = attendance.visits
                legacySoloAttendanceIDs = attendance.soloIDs
                sharedAttendanceIDs = attendance.sharedIDs
                sessionBalances = sessions
                soloPackageBalances = packages
                balanceRefreshFailed = false
                packageBalanceRevision += 1
            } catch {
                if !Task.isCancelled { balanceRefreshFailed = true }
            }
        }
    }

    func setTracksPayments(_ enabled: Bool) throws {
        _ = try pricingSyncBinding?()
        try store.setTracksPayments(enabled)
        refreshPackageBalances()
    }

    func recordPackagePurchase(_ purchase: GroupPackagePurchase, for account: PackagePurchaseAccount,
                               id: UUID) throws -> GroupPurchaseSaveResult {
        let result = try store.recordPackagePurchase(purchase, for: account, id: id)
        if result == .recorded {
            rememberPurchaseChange("Purchase", id: id,
                                   before: GroupPurchaseVersion(purchase: nil, headIDs: []),
                                   after: GroupPurchaseVersion(purchase: purchase, headIDs: [id]))
            if case .group = account { refreshGroupsAfterLedgerChange() }
            refreshPackageBalances()
        }
        return result
    }

    func revisePackagePurchase(id: UUID, to purchase: GroupPackagePurchase?, ifCurrent expected: GroupPurchaseVersion) throws {
        let saved = try store.revisePackagePurchase(id: id, to: purchase, ifCurrent: expected)
        if expected.purchase != saved.purchase {
            rememberPurchaseChange(purchase == nil ? "Delete Purchase" : "Edit Purchase", id: id, before: expected, after: saved)
            refreshGroupsAfterLedgerChange()
        }
        refreshPackageBalances()
    }

    func refreshAfterPurchaseConflict(_ id: UUID) {
        invalidateSessionEdits(for: [.purchase(id)])
        refreshGroupsAfterLedgerChange()
        refreshPackageBalances()
    }

    private func rememberPurchaseChange(_ title: String, id: UUID, before: GroupPurchaseVersion, after: GroupPurchaseVersion) {
        registerSessionEdit(title, resource: .purchase(id), before: before, after: after) { practice, target, current in
            let saved = try practice.store.restorePackagePurchaseEdit(id: id, to: target, ifCurrent: current,
                                                                       originalEdit: (before, after))
            practice.refreshGroupsAfterLedgerChange()
            practice.refreshPackageBalances()
            return saved
        }
    }

    func personalSessionShortfall(clientID: UUID, durations: [Int]) -> Int {
        let balances = soloPackageBalances[clientID, default: [:]]
        return Dictionary(grouping: durations, by: { $0 }).reduce(0) { shortage, item in
            let available = balances.filter { $0.key.duration == item.key }.values.reduce(0, +)
            return shortage + max(0, item.value.count - available)
        }
    }

    func groupOwnerID(for roster: GroupRoster) -> UUID? {
        let group = groups.first { $0.id == roster.id } ?? disbandedGroups.first { $0.id == roster.id }
        return group?.ownerID
    }

    func sessionsRemaining(for clientID: UUID?, group roster: GroupRoster?, duration: Int?, people: Int? = nil) -> Int? {
        guard tracksPayments else { return nil }
        return DayVisitBalances(sessions: sessionBalances, packages: soloPackageBalances)
            .remainingQuarterUnits(clientID: clientID, group: roster, ownerID: roster.flatMap(groupOwnerID(for:)),
                                   duration: duration, people: people)
    }

    func coversOnePerson(clientID: UUID, duration: Int) -> Bool {
        if soloPackageBalances[clientID, default: [:]].contains(where: {
            $0.key.duration == duration && $0.key.people >= 1 && $0.value > 0
        }) { return true }
        guard let legacy = sessionBalances[clientID], legacy.purchased > 0 else { return false }
        return legacy.remainingQuarterUnits >= 4
    }

    func standingVisits(on day: Date) -> [StandingVisit] {
        return standingSlots.compactMap { $0.visit(on: day) }
            .filter { $0.slot.isActive(on: $0.civilDate) && !materializedBookingIDs.contains($0.id) }
            .sorted {
                let lhs = $0.slot.firstTime.minuteOfDay
                let rhs = $1.slot.firstTime.minuteOfDay
                return lhs != rhs ? lhs < rhs : $0.slot.displayName.localizedStandardCompare($1.slot.displayName) == .orderedAscending
            }
    }

    func saveRepeatingAppointment(_ draft: BookingDraft) throws -> Appointment {
        let time = try appointmentTime(for: draft)
        let saved: (slot: StandingSlot, firstVisit: Appointment)
        switch draft.participant {
        case .group(let group):
            saved = try store.bookRepeatingAppointment(groupID: group.id, expectedRevisionID: group.revisionID,
                                                        startingAt: time, recurrence: draft.recurrence, id: draft.id,
                                                        capture: recordStandingEdit("Add Repeating Appointment"))
        case .client(let client):
            saved = try store.bookRepeatingAppointment(clientID: client.id, startingAt: time, recurrence: draft.recurrence,
                                                        id: draft.id, capture: recordStandingEdit("Add Repeating Appointment"))
        case nil:
            throw ScheduleError.clientUnavailable
        }
        if !standingSlots.contains(where: { $0.id == saved.slot.id }) {
            standingSlots.append(saved.slot)
        }
        update(saved.firstVisit, repeating: true)
        return saved.firstVisit
    }

    func bookStandingVisit(_ visit: StandingVisit) throws {
        for appointment in try store.bookStandingVisits([visit], recording: recordBookingEdit("Book Visit")) {
            update(appointment, repeating: true)
        }
    }

    func saveSessionNote(_ text: String, for request: SessionNoteRequest) throws {
        if let access = request.verifiedAccess {
            guard access.isAvailable(), let save = access.saveEdit, case .booking(let id) = request.target
            else { throw PracticeSyncError.headChanged }
            try save(.init(visitID: id, expectedRevisionID: request.note?.revisionID, draftID: nil, text: text))
            sessionNotesRevision += 1
            return
        }
        switch request.target {
        case .booking(let id):
            try store.saveSessionNote(text, for: id, expectedRevisionID: request.note?.revisionID)
        case .proposal(let visit):
            update(try store.bookStandingVisit(visit, withSessionNote: text, expectedRevisionID: request.note?.revisionID),
                   repeating: true)
        }
        sessionNotesRevision += 1
    }

    func deleteBooking(_ appointment: Appointment, expectedRevisionIDs: Set<UUID>) throws {
        try removeBooking(appointment, expectedRevisionIDs: expectedRevisionIDs, fromBlackout: false)
    }

    func blackoutMoveDraft(for appointment: Appointment) throws -> BookingDraft {
        let standing = try store.editableStandingOccurrence(for: appointment)
        var draft = BookingDraft.edit(appointment, standing: standing, locked: confirmedBookingIDs.contains(appointment.id))
        draft.resolvingBlackout = true
        return draft
    }

    func editAppointmentDraft(for appointment: Appointment) throws -> BookingDraft {
        let standing = try store.editableStandingOccurrence(for: appointment)
        var draft = BookingDraft.edit(appointment, standing: standing, locked: confirmedBookingIDs.contains(appointment.id))
        draft.continuation = try store.firstContinuation(for: appointment)
        draft.offersOneOffConversion = standing == nil && draft.continuation == nil &&
            !repeatingBookingIDs.contains(appointment.id)
        return draft
    }

    func isPausedByBlackout(_ appointment: Appointment) -> Bool {
        visitAttendance[appointment.id] == nil && !sharedAttendanceIDs.contains(appointment.id) &&
            trainerBlocks.contains { $0.affectsBooking(at: appointment.time) }
    }

    func cancelBlackoutBooking(_ appointment: Appointment, expectedRevisionIDs: Set<UUID>? = nil) throws {
        let expected: Set<UUID>
        if let expectedRevisionIDs {
            expected = expectedRevisionIDs
        } else {
            guard let current = try store.bookingStates().first(where: { $0.id == appointment.id }) else {
                throw BookingError.appointmentChanged
            }
            expected = current.headIDs.union(current.confirmationIDs)
        }
        try removeBooking(appointment, expectedRevisionIDs: expected, fromBlackout: true)
    }

    func saveBlackout(_ preview: BlackoutPreview) throws -> TrainerBlock {
        let block = try store.saveBlackout(preview)
        trainerBlocks = try store.trainerBlocks()
        visitPlanningChanged()
        return block
    }

    func removeBlackout(_ occurrence: TrainerBlock.Occurrence, future: Bool) throws {
        try store.removeBlackout(occurrence, future: future)
        trainerBlocks = try store.trainerBlocks()
        visitPlanningChanged()
    }

    func restoreSkippedBlackout(_ occurrence: TrainerBlock.Occurrence) throws {
        try store.restoreSkippedBlackout(occurrence)
        trainerBlocks = try store.trainerBlocks()
        visitPlanningChanged()
    }

    private func removeBooking(_ appointment: Appointment, expectedRevisionIDs: Set<UUID>, fromBlackout: Bool) throws {
        try store.cancelUnrecordedBooking(appointment, expectedRevisionIDs: expectedRevisionIDs,
                                          reason: fromBlackout ? "Time blocked" : "Removed from calendar",
                                          requiringBlackout: fromBlackout,
                                          recording: recordBookingEdit(fromBlackout ? "Cancel Visit" : "Delete Visit"))
        materializedBookingIDs.insert(appointment.id)
        appointments.removeAll { $0.id == appointment.id }
        confirmedBookingIDs.remove(appointment.id)
        visitAttendance.removeValue(forKey: appointment.id)
        visitPlanningChanged()
    }

    func restoreCancelledBooking(_ appointment: Appointment, expectedHeads: Set<UUID>) throws {
        update(try store.restoreCancelledStandingBooking(appointment, expectedHeads: expectedHeads,
                                                         recording: recordBookingEdit("Restore Visit")), repeating: true)
    }

    func restoreCancelledOneOff(_ appointment: Appointment, expectedHeads: Set<UUID>) throws {
        update(try store.restoreCancelledOneOff(appointment, expectedHeads: expectedHeads,
                                                recording: recordBookingEdit("Restore Visit")))
    }

    func deleteStandingVisit(_ visit: StandingVisit, on day: Date) throws {
        try store.cancelStandingVisit(slotID: visit.slot.id, on: day, reason: "Removed from calendar",
                                      expectedProposal: visit, recording: recordBookingEdit("Delete Visit"))
        materializedBookingIDs.insert(visit.id)
        visitPlanningChanged()
    }

    func restoreSkippedStandingVisit(_ visit: StandingVisit, expectedHeads: Set<UUID>) throws {
        try store.restoreSkippedStandingVisit(visit, expectedHeads: expectedHeads,
                                             recording: recordBookingEdit("Restore Visit"))
        materializedBookingIDs.remove(visit.id)
        visitPlanningChanged()
    }

    func endStandingSlot(from visit: StandingVisit) throws {
        standingSlots = try store.endStandingSchedule(from: visit, capture: recordStandingEdit("End Series"))
        visitPlanningChanged()
    }

    func deleteStandingSchedule(_ preview: StandingDeletionPreview, id: UUID) throws {
        let title = preview.keptTime == nil ? "End Series" : "Keep One Appointment"
        standingSlots = try store.saveStandingDeletion(preview, id: id, capture: recordStandingEdit(title))
        if preview.keptTime != nil {
            refreshAfterSessionBookingEdit()
            return
        }
        let cancelled = preview.cancelledIDs
        appointments.removeAll { cancelled.contains($0.id) }
        materializedBookingIDs.formUnion(cancelled)
        confirmedBookingIDs.subtract(cancelled)
        for id in cancelled { visitAttendance.removeValue(forKey: id) }
        visitPlanningChanged()
    }

    func startRepeating(_ appointment: Appointment, recurrence: StandingRecurrence) throws {
        try store.startRepeating(appointment, recurrence: recurrence, capture: recordStandingEdit("Start Repeating"))
        refreshAfterSessionBookingEdit()
    }

    func saveStandingRevision(_ preview: StandingRevisionPreview, id: UUID) throws {
        standingSlots = try store.saveStandingRevision(preview, id: id, capture: recordStandingEdit("Edit Repeating Schedule"))
        let moves = preview.bookedChanges.filter { $0.originalTime != $0.appointment.time }
        if !moves.isEmpty {
            let movedIDs = Set(moves.map(\.id))
            appointments.removeAll { movedIDs.contains($0.id) }
            appointments.append(contentsOf: moves.map(\.appointment))
            appointments.sort { $0.time.start < $1.time.start }
            confirmedBookingIDs.subtract(movedIDs)
        }
        visitPlanningChanged()
    }

    private func recordStandingEdit(_ title: String) -> (StandingEditReceipt) -> Void {
        { receipt in
            let rule = SessionUndoResource.standing(receipt.seriesID)
            var before = Self.bookingVersions(receipt.bookedEdit?.before ?? [:])
            var after = Self.bookingVersions(receipt.bookedEdit?.after ?? [:])
            before[rule] = SessionUndoValue(receipt.before)
            after[rule] = SessionUndoValue(receipt.after)
            self.registerSessionEdit(title, before: before, after: after) { practice, desired, expected in
                guard let target = desired[rule]?.value as? StandingEditState,
                      let current = expected[rule]?.value as? StandingEditState else {
                    throw SavedBookingEditError.changed
                }
                let restored = try practice.store.restoreStandingEdit(receipt, target: target, ifCurrent: current,
                    targetBookings: Self.bookingSnapshots(desired), ifCurrentBookings: Self.bookingSnapshots(expected))
                practice.refreshAfterSessionBookingEdit()
                var versions = Self.bookingVersions(restored)
                versions[rule] = SessionUndoValue(target)
                return versions
            }
        }
    }

    func visitPlanningChanged() {
        visitPlanningRevision += 1
    }

    func refreshSessionAttention() async {
        while !Task.isCancelled {
            let refreshAt: Date
            if let summary = try? await reader.read({ try $0.sessionAttentionSummary() }) {
                guard !Task.isCancelled else { return }
                attentionClientIDs = summary.clientIDs
                refreshAt = summary.refreshAt
            } else {
                refreshAt = Date.now.addingTimeInterval(60)
            }
            do { try await Task.sleep(for: .seconds(max(0, refreshAt.timeIntervalSinceNow))) }
            catch { return }
        }
    }

    func setSessionAttention(_ issue: SessionAttention, for clientID: UUID, on visit: SessionVisit,
                             sleepUntil: Date?) throws {
        try store.setSessionAttention(issue, for: clientID, on: visit, sleepUntil: sleepUntil)
        visitPlanningChanged()
    }

    func recordPricingEdit(before: SessionPricingSnapshot, after: SessionPricingSnapshot) {
        registerSessionEdit("Edit Pricing", resource: .pricing, before: before, after: after) { practice, desired, expected in
            do {
                _ = try practice.pricingSyncBinding?()
                let saved = try practice.store.restoreSessionPricing(desired, ifCurrent: expected, originalEdit: (before, after))
                practice.pricingSettingsRevision += 1
                return saved
            } catch SessionPricingError.settingsChanged {
                practice.pricingSettingsRevision += 1
                throw SavedBookingEditError.changed
            }
        }
        if before != after { pricingSettingsRevision += 1 }
    }

    #if (DEBUG && SLOTIT_DEVELOPMENT_SYNC) || SLOTIT_CUSTOMER_SYNC
    func refreshDevelopmentPricingSettings() {
        pricingSettingsRevision += 1
    }
    #endif

    func dropInName(_ person: DropInPerson) -> String {
        switch person {
        case .client(let id): clients.first(where: { $0.id == id })?.name ?? "Client"
        case .guest: "Guest"
        }
    }

    func setConfirmation(_ confirmed: Bool, for appointment: Appointment, expectedRevisionIDs: Set<UUID>? = nil) throws {
        try store.setBookingConfirmation(confirmed, for: appointment, expectedRevisionIDs: expectedRevisionIDs,
                                         recording: recordBookingEdit(confirmed ? "Lock Time" : "Unlock Time"))
        if confirmed {
            confirmedBookingIDs.insert(appointment.id)
        } else {
            confirmedBookingIDs.remove(appointment.id)
        }
    }

    func lockTime(for visit: StandingVisit) throws {
        let appointment = try store.lockStandingVisit(visit, recording: recordBookingEdit("Lock Time"))
        update(appointment, repeating: true)
        confirmedBookingIDs.insert(appointment.id)
    }

    func recordAttendance(_ kind: AttendanceKind, for visit: StandingVisit) throws {
        let saved = try store.saveStandingAttendance(AttendanceInput(kind), for: visit)
        update(saved.appointment, repeating: true)
        showSavedAttendance(saved.decision, for: saved.appointment.id)
    }

    func saveGroupAttendance(_ preview: GroupAttendancePreview, in session: GroupAttendanceSession,
                             id: UUID) throws -> GroupAttendanceSaveResult {
        let result = try store.saveGroupAttendance(preview, in: session, id: id)
        if case .recorded(let review) = result {
            showSavedGroupAttendance(review, session: session)
        }
        return result
    }

    private func showSavedGroupAttendance(_ review: GroupAttendanceReview, session: GroupAttendanceSession) {
        if session.standingVisit != nil { update(session.appointment, repeating: true) }
        if review.blocksBookingEdit {
            sharedAttendanceIDs.insert(session.id)
            visitAttendance[session.id] = VisitAttendance(groupReview: review)
        } else {
            sharedAttendanceIDs.remove(session.id)
            if !legacySoloAttendanceIDs.contains(session.id) { visitAttendance.removeValue(forKey: session.id) }
        }
        refreshGroupsAfterLedgerChange()
        refreshPackageBalances()
    }

    func showSavedDayAttendance(_ saved: DayAttendanceState.Saved, target: PlannedAttendeesTarget) {
        switch saved {
        case .group(let session, let review):
            showSavedGroupAttendance(review, session: session)
        case .solo(let appointment, let decision):
            if case .proposal = target { update(appointment, repeating: true) }
            if let decision {
                showSavedAttendance(decision, for: appointment.id)
            } else {
                legacySoloAttendanceIDs.remove(appointment.id)
                visitAttendance.removeValue(forKey: appointment.id)
                refreshPackageBalances()
            }
        }
    }

    func saveGroupOverages(_ preview: GroupOveragePreview) throws {
        try store.saveGroupOverages(preview)
        refreshGroupsAfterLedgerChange()
        refreshPackageBalances()
    }

    func saveDropInPayment(_ choice: VisitDropInPayment.Choice, from review: VisitDropInPayment, id: UUID) throws {
        try store.saveDropInPayment(choice, from: review, id: id)
        refreshGroupsAfterLedgerChange()
        refreshPackageBalances()
    }

    func recordAttendance(_ kind: AttendanceKind, for appointment: Appointment) throws {
        let decision = try store.recordAttendance(AttendanceInput(kind), for: appointment)
        showSavedAttendance(decision, for: appointment.id)
    }

    private func showSavedAttendance(_ decision: AttendanceDecision, for id: UUID) {
        legacySoloAttendanceIDs.insert(id)
        visitAttendance[id] = VisitAttendance(decision: decision)
        refreshPackageBalances()
    }

    func correctAttendance(_ preview: AttendanceCorrectionPreview, id: UUID) throws {
        let outcome: VisitAttendance.Status?
        switch preview.replacement?.kind {
        case .attended: outcome = .attended
        case nil: outcome = nil
        default: throw AttendanceError.invalidEntry
        }
        let note = preview.impact.previous?.packagePayment == .needsPayment && outcome == .attended
            ? "Applied prepaid session" : (outcome.map { "Changed attendance to \($0.rawValue)" } ?? "Cleared attendance")
        defer {
            refreshPackageBalances()
        }
        try store.correctAttendance(appointmentID: preview.appointmentID, expectedHeads: preview.outcomeHeads,
                                    replacement: preview.replacement, note: note,
                                    expectedBookingHeads: preview.bookingHeads, expectedImpact: preview.impact, id: id)
        if let decision = preview.impact.proposed {
            legacySoloAttendanceIDs.insert(preview.appointmentID)
            visitAttendance[preview.appointmentID] = VisitAttendance(decision: decision)
        } else {
            legacySoloAttendanceIDs.remove(preview.appointmentID)
            visitAttendance.removeValue(forKey: preview.appointmentID)
        }
    }

    func save(_ draft: BookingDraft) throws -> Appointment {
        let time = try appointmentTime(for: draft)
        let appointment: Appointment
        switch draft.participant {
        case .client(let client):
            appointment = try store.book(clientID: client.id, at: time, recording: recordBookingEdit("Book Appointment"))
        case .group(let group):
            appointment = try store.book(groupID: group.id, expectedRevisionID: group.revisionID, at: time, id: draft.id,
                                         recording: recordBookingEdit("Book Appointment"))
        case nil:
            throw ScheduleError.clientUnavailable
        }
        update(appointment)
        return appointment
    }

    func previewMove(_ draft: BookingDraft) throws -> BookingMovePreview {
        if let visit = draft.occurrenceToMove {
            return try store.previewStandingVisitMove(visit, to: appointmentTime(for: draft))
        }
        guard let id = draft.appointmentID else { throw ScheduleError.appointmentUnavailable }
        return try store.previewBookingMove(appointmentID: id, to: appointmentTime(for: draft),
                                            resolvingBlackout: draft.resolvingBlackout)
    }

    func saveStandingMove(_ selection: StandingMoveSelection, draft: BookingDraft) throws -> Date {
        let saved = try store.moveBookedStandingVisit(selection, to: appointmentTime(for: draft),
                                                       recording: recordBookingEdit("Move Visit"))
        update(saved, repeating: true)
        return saved.time.start
    }

    func saveMove(_ preview: BookingMovePreview, acceptingSameDayVisits: Bool = false) throws -> Date {
        let changed = try store.saveBookingMove(preview, acceptingSameDayVisits: acceptingSameDayVisits,
                                               recording: recordBookingEdit("Move Visit"))
        guard let first = changed.first else { throw ScheduleError.appointmentUnavailable }
        if preview.changes.allSatisfy({ $0.originalTime == $0.appointment.time }) { return first.time.start }
        if preview.resolvesBlackout { confirmedBookingIDs.remove(first.id) }
        for appointment in changed {
            update(appointment, repeating: preview.repeatingVisitID == appointment.id)
        }
        return first.time.start
    }

    private func appointmentTime(for draft: BookingDraft) throws -> AppointmentTime {
        let clock = CalendarView.clock
        let minute = clock.component(.hour, from: draft.clockTime) * 60
            + clock.component(.minute, from: draft.clockTime)
        return try AppointmentTime(day: draft.day, minuteOfDay: minute, zone: store.timeZone,
                                   duration: Int(draft.duration) ?? 0)
    }

    private func update(_ appointment: Appointment, repeating: Bool = false) {
        materializedBookingIDs.insert(appointment.id)
        if repeating { repeatingBookingIDs.insert(appointment.id) }
        appointments.removeAll { $0.id == appointment.id }
        appointments.append(appointment)
        appointments.sort { $0.time.start < $1.time.start }
        visitPlanningChanged()
    }

}

enum SessionUndoResource: Hashable {
    case profile(UUID), booking(UUID), standing(UUID), group(UUID), attendees(UUID), purchase(UUID), pricing
}

struct SessionUndoValue: Equatable {
    let value: Any
    private let matches: (Any) -> Bool

    init<Value: Equatable>(_ value: Value) {
        self.value = value
        matches = { ($0 as? Value) == value }
    }

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.matches(rhs.value) }
}

typealias SessionUndoVersions = [SessionUndoResource: SessionUndoValue]

private struct SessionUndoEntry {
    let title: String
    var before: SessionUndoVersions
    var after: SessionUndoVersions
    let restore: @MainActor (CalendarPractice, SessionUndoVersions, SessionUndoVersions) throws -> SessionUndoVersions
}

extension View {
    func referenceOpenAlert(_ message: Binding<String?>) -> some View {
        alert("Couldn’t open reference", isPresented: Binding(
            get: { message.wrappedValue != nil },
            set: { if !$0 { message.wrappedValue = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(message.wrappedValue ?? "")
        }
    }

    func saveError(_ message: Binding<String?>) -> some View {
        alert("Couldn’t save", isPresented: Binding(
            get: { message.wrappedValue != nil },
            set: { if !$0 { message.wrappedValue = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(message.wrappedValue ?? "")
        }
    }
}

func saveMessage(_ error: Error) -> String {
    if let conflict = error as? PracticeRevisionConflict { return conflict.localizedDescription }
    if let purchaseError = error as? GroupPurchaseEditError {
        return switch purchaseError {
        case .changed: "This purchase has changed. Open it again from Purchases."
        case .sessionsInUse: "Sessions from this purchase have been used or transferred. Keep enough matching sessions to cover them."
        }
    }
    if (error as? VisitDropInPaymentError) == .reviewChanged {
        return "The visit, pricing, or available sessions changed. Reopen Review Payment."
    }
    if let attentionError = error as? SessionAttentionError {
        return switch attentionError {
        case .chooseFutureDate: "Choose tomorrow or a later date."
        case .issueChanged: "This issue has changed. Open the visit’s Actions menu again."
        }
    }
    if let groupError = error as? ClientGroupError {
        return switch groupError {
        case .selectMembers: "Choose at least one other client for the group."
        case .keepGroupMember: "Keep at least one existing member in the group."
        case .memberUnavailable: "Choose clients who are active on that date."
        case .memberAlreadyGrouped: "Choose the group for a repeating appointment, or set Repeats to Never for the individual."
        case .memberHasStandingAppointments: "Choose clients who don’t have solo standing appointments."
        case .capacityExceeded: "The group is larger than the maximum people per session in Settings."
        case .selectPlan: "Choose a pricing plan from Settings."
        case .selectDuration: "Choose a session duration from Settings."
        case .groupChanged: "The group has changed. Reopen the form to review the current group."
        case .scheduleHandoverChanged: "The repeating schedule or start date changed. Reopen Create Group to review it."
        case .groupDisbandNeedsReview: "Assign remaining group sessions and resolve visits that need review."
        case .chooseGroupOwner: "Choose an active group owner on the group card before recording a group charge."
        case .transferGroupOwnershipFirst: "Transfer the groups this client owns before removing or archiving them."
        }
    }
    switch error as? AttendanceError {
    case .appointmentNotEligible:
        return "You can record attendance from 15 minutes before the start once scheduling conflicts are resolved."
    case .noShowBeforeStart:
        return "You can record a no-show once the visit starts."
    case .outcomeChanged:
        return "This visit’s attendance has changed. Open the visit menu again."
    case .outcomeNeedsReview:
        return "This visit’s attendance needs review before you can record another outcome."
    case .attendeesNeedReview:
        return "Open Record Attendance to review who came."
    case .billingTermsNeedReview:
        return "The billing settings need review before you can record attendance."
    default:
        break
    }
    if let bookingError = error as? BookingError {
        switch bookingError {
        case .repeatConversionAlreadyStarted:
            return "You can change whether a visit repeats before it starts."
        case .sameDayVisitNeedsReview:
            return "This client has a standing visit that day. Choose a different date."
        case .standingRevisionDate:
            return "Choose a first date for this repeat or later, before the schedule ends."
        case .standingRevisionUnchanged:
            return "Choose a different first date or start time."
        case .standingRevisionMissingDate:
            return "The new schedule has no date for a booked visit. Choose a different first date."
        case .appointmentChanged, .unresolvedConflict:
            return "This appointment has changed. Open it again from the calendar."
        case .cancellationReasonRequired:
            return "Enter a reason for cancelling the appointment."
        case .invalidOperation, .selectionExceedsSevenDays:
            return "Check the selected dates and try again."
        case .confirmedVisitLocked:
            return "A visit’s time is locked. Choose another time."
        case .visitHasRecordedOutcome:
            return "A visit with recorded attendance or a missed-visit outcome is fixed. Choose another time."
        }
    }
    if let blackout = error as? BlackoutError {
        switch blackout {
        case .changed: return "The affected visits or blackout changed. Review the current schedule before saving."
        case .startsBeforeSelectedDate: return "Choose the selected blackout date or a later first date."
        case .conflictingChanges: return "Open Review Schedule Changes to settle this blackout before editing it."
        }
    }
    return switch error as? ScheduleError {
    case .missingClientName: "Enter a name for the client."
    case .invalidTime: "That time isn’t available on this date. Choose another time."
    case .invalidDuration: "Enter a duration from 1 to 1,440 minutes."
    case .overlap(let client): "That time overlaps an appointment with \(client). Choose another time."
    case .standingOverlap(let client): "That time is reserved for a standing visit with \(client). Choose another time."
    case .clientUnavailable: "Choose a client."
    case .appointmentUnavailable: "Close this editor and open the appointment again from the calendar."
    case .standingVisitUnavailable: "That standing visit isn’t available on this date."
    case .trainerBlocked: "This appointment overlaps time you’ve blocked. Choose another time."
    case .outsideClientAvailability: "Choose a time when the client is available."
    case .clientInactive: "This client is inactive on that date. Choose another date."
    case .clientProfileChanged: "This client’s details have changed. Open the latest record and try again."
    case .invalidReference: "Check the reference label and link."
    case nil: "Try again. If it still won’t save, reopen SlotIt and check the calendar."
    }
}
