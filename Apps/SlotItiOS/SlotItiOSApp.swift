import SwiftUI
import SlotItStore

@main
struct SlotItiOSApp: App {
    var body: some Scene {
        WindowGroup {
            #if DEBUG && SLOTIT_DEVELOPMENT_SYNC
            if PhoneDevelopmentTrial.isSelected {
                PhoneDevelopmentTrial()
            } else {
                PhoneWorkspace()
            }
            #else
            PhoneWorkspace()
            #endif
        }
    }
}

private struct PhoneWorkspace: View {
    @State private var practice: PhonePractice?
    @State private var needsSetup = false
    @State private var openError: String?
    @State private var openAttempt = 0

    var body: some View {
        Group {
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
        .task(id: openAttempt) {
            openError = nil
            do {
                let opened = try PhonePractice.open()
                if let selection = opened.workspaceSelection {
                    switch try selection.route(local: opened.store) {
                    case .setup: needsSetup = true
                    case .local: needsSetup = false
                    case .cloud, .verifyCloudAccount: throw PracticeSyncError.wrongAccount
                    }
                }
                practice = opened
            } catch PracticeOpenError.newerPractice {
                openError = "Update SlotIt to open this practice."
            } catch {
                openError = "Try opening your practice again."
            }
        }
    }

    @ViewBuilder
    private func workspace(_ practice: PhonePractice) -> some View {
        if needsSetup, let selection = practice.workspaceSelection {
            PhonePracticeSetupView(practice: practice, context: .fresh, actions: .init(
                createLocal: {
                    try selection.createLocal(in: practice.store)
                    needsSetup = false
                },
                didRestore: reopen
            ))
        } else {
            PhonePracticeTabs(practice: practice, didRestore: reopen)
                .id(ObjectIdentifier(practice))
        }
    }

    private func reopen() {
        practice = nil
        openAttempt += 1
    }
}

private struct PhonePracticeTabs: View {
    let practice: PhonePractice
    let didRestore: () -> Void
    @State private var tab = Tab.calendar
    @State private var jump: PhoneCalendarJump?
    @State private var pendingClient: UUID?
    @State private var returnToOverview = false
    @State private var recoveredDraft: LocalPracticeDraft?
    @State private var checkedDraft = false
    @State private var dataRevision = 0
    @State private var scheduleHistory = PhoneScheduleHistory()

    private enum Tab { case calendar, clients, overview, settings }

    var body: some View {
        TabView(selection: $tab) {
            calendar
                .tabItem { Label("Calendar", systemImage: "calendar") }
                .tag(Tab.calendar)
            PhoneClientsView(practice: practice, dataRevision: dataRevision, pendingClient: pendingClient,
                             history: scheduleHistory, didChangeWorkspace: { dataRevision += 1 }) { visitID, date in
                jump = PhoneCalendarJump(visitID: visitID, date: date)
                returnToOverview = false
                tab = .calendar
            }
            .tabItem { Label("Clients", systemImage: "person.2") }
            .tag(Tab.clients)
            PhoneOverviewView(practice: practice, isVisible: tab == .overview, dataRevision: dataRevision) { selected in
                jump = selected
                returnToOverview = true
                tab = .calendar
            }
            .tabItem { Label("Overview", systemImage: "chart.bar") }
            .tag(Tab.overview)
            PhonePracticeSettings(practice: practice, history: scheduleHistory,
                                  didChange: { dataRevision += 1 }, didRestore: didRestore)
                .tabItem { Label("Settings", systemImage: "gearshape") }
                .tag(Tab.settings)
        }
        .onChange(of: tab) {
            if tab != .clients { pendingClient = nil }
            if tab != .calendar {
                jump = nil
                returnToOverview = false
            }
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
        PhoneCalendarView(practice: practice, pendingJump: jump, dataRevision: dataRevision,
                          onReturnToOverview: returnToOverview ? { tab = .overview } : nil) { selection in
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
            if let recovery = try? JSONDecoder().decode(PhoneClientProfileRecovery.self, from: record.payload) {
                PhoneClientProfileEditor(practice: practice, draftID: record.id, recovery: recovery,
                                         pricing: try? practice.store.sessionPricing().settings) { _, receipt in
                    if let receipt { scheduleHistory.record(receipt) }
                    dataRevision += 1
                    tab = .clients
                }
            } else {
                PhoneUnavailableDraft(practice: practice, record: record, message: "This profile draft couldn’t be opened.")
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
