import AppKit
import SwiftUI
import SlotItDomain
import SlotItStore

@main
struct SlotItApp: App {
    @NSApplicationDelegateAdaptor(ProfileUndoMenu.self) private var profileUndoMenu

    var body: some Scene {
        Window("SlotIt", id: "calendar") {
            CalendarWindow(profileDraftGuard: profileUndoMenu.profileDraftGuard)
                .frame(minWidth: 640, minHeight: 420)
        }
        .defaultSize(width: 760, height: 540)
        .commands {
            WorkspaceCommands()
            ProfileUndoCommands(menu: profileUndoMenu)
            CommandGroup(replacing: .help) { HelpCommand() }
        }

        Window("SlotIt Help", id: "help") {
            HelpView()
                .frame(minWidth: 420, minHeight: 350)
        }
        .defaultSize(width: 560, height: 500)
    }
}

struct WorkspaceNavigation {
    let calendar: () -> Void
    let clients: () -> Void
    let back: (() -> Void)?
    let forward: (() -> Void)?
}

struct CalendarActions {
    let bookAppointment: (() -> Void)?
    let addClient: () -> Void
}

struct ClientListActions {
    let search: () -> Void
    let changeList: () -> Void
    let otherList: ClientListKind
    let addClient: (() -> Void)?
}

struct ClientProfileActions {
    let edit: (() -> Void)?
    let save: (() -> Void)?
}

extension FocusedValues {
    @Entry var workspaceNavigation: WorkspaceNavigation?
    @Entry var calendarActions: CalendarActions?
    @Entry var clientListActions: ClientListActions?
    @Entry var clientProfileActions: ClientProfileActions?
}

private struct WorkspaceCommands: Commands {
    @FocusedValue(\.workspaceNavigation) private var navigation
    @FocusedValue(\.calendarActions) private var calendar
    @FocusedValue(\.clientListActions) private var clients
    @FocusedValue(\.clientProfileActions) private var profile

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            if let calendar {
                Button("Book Appointment…") { calendar.bookAppointment?() }
                    .keyboardShortcut("n")
                    .disabled(calendar.bookAppointment == nil)
                Button("Add Client…", action: calendar.addClient)
                    .keyboardShortcut("n", modifiers: [.command, .shift])
            } else {
                Button("Add Client…") { clients?.addClient?() }
                    .keyboardShortcut("n")
                    .disabled(clients?.addClient == nil)
            }
        }
        CommandGroup(after: .saveItem) {
            Button("Save Profile") { profile?.save?() }
                .keyboardShortcut("s")
                .disabled(profile?.save == nil)
        }
        CommandMenu("Navigate") {
            Button("Calendar") { navigation?.calendar() }
                .keyboardShortcut("1")
                .disabled(navigation == nil)
            Button("Clients") { navigation?.clients() }
                .keyboardShortcut("2")
                .disabled(navigation == nil)
            Divider()
            Button("Back") { navigation?.back?() }
                .keyboardShortcut("[")
                .disabled(navigation?.back == nil)
            Button("Forward") { navigation?.forward?() }
                .keyboardShortcut("]")
                .disabled(navigation?.forward == nil)
        }
        CommandMenu("Clients") {
            Button("Search Clients") { clients?.search() }
                .keyboardShortcut("f")
                .disabled(clients == nil)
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

    var body: some View {
        Button("SlotIt Help") { openWindow(id: "help") }
            .keyboardShortcut("?", modifiers: .command)
    }
}

struct CalendarWindow: View {
    let profileDraftGuard: ProfileDraftGuard
    @State private var practice: CalendarPractice?
    @State private var couldNotOpen = false

    var body: some View {
        Group {
            if let practice {
                WorkspaceView(practice: practice, profileDraftGuard: profileDraftGuard)
            } else if couldNotOpen {
                ContentUnavailableView {
                    Label("SlotIt couldn’t open your calendar", systemImage: "calendar.badge.exclamationmark")
                } actions: {
                    Button("Try again", action: open)
                }
            } else {
                ProgressView("Opening calendar…")
            }
        }
        .task { if practice == nil { open() } }
    }

    private func open() {
        do {
            let directory = URL.applicationSupportDirectory.appending(path: "SlotIt", directoryHint: .isDirectory)
            let store = try PracticeStore(url: directory.appending(path: "Practice.sqlite"))
            practice = try CalendarPractice(store: store)
            couldNotOpen = false
        } catch {
            couldNotOpen = true
        }
    }
}

private enum WorkspaceRoute: Equatable {
    case calendar
    case clients(UUID?)
    case clientLog(UUID, ClientLogKind)
}

struct WorkspaceView: View {
    let practice: CalendarPractice
    let profileDraftGuard: ProfileDraftGuard
    @State private var day = Date.now
    @State private var route = WorkspaceRoute.calendar
    @State private var back: [WorkspaceRoute] = []
    @State private var forward: [WorkspaceRoute] = []
    @State private var lastClientID: UUID?
    @State private var profileDrafts: [UUID: ClientProfileDraft] = [:]
    @State private var clientList = ClientListKind.active
    @State private var clientSearch = ""
    @State private var clientSearchRequest = 0

    var body: some View {
        VStack(spacing: 0) {
            navigationBar
            Divider()
            switch route {
            case .calendar:
                CalendarView(practice: practice, day: $day)
            case .clients(let clientID):
                ClientsView(practice: practice, clientID: clientID, list: $clientList, search: $clientSearch,
                            searchRequest: clientSearchRequest,
                            selectClient: { open(.clients($0)) },
                            profileDraft: draft(for:),
                            openLog: { open(.clientLog($0, $1)) })
            case .clientLog(let clientID, let kind):
                ClientLogView(practice: practice, clientID: clientID, kind: kind)
                    .id(ClientLogIdentity(clientID: clientID, kind: kind))
            }
        }
        .background {
            ProfileDraftWindowObserver(draftGuard: profileDraftGuard, changedClients: changedProfiles,
                                       review: reviewProfileDraft, discard: { profileDrafts.removeAll() })
        }
        .focusedSceneValue(\.profileUndoContext, ProfileUndoContext(practice: practice, editingProfile: isEditingProfile))
        .focusedSceneValue(\.workspaceNavigation, workspaceNavigation)
        .environment(\.calendar, practice.calendar)
        .environment(\.timeZone, practice.store.timeZone)
    }

    private var workspaceNavigation: WorkspaceNavigation {
        let backAction: (() -> Void)? = back.isEmpty ? nil : { goBack() }
        let forwardAction: (() -> Void)? = forward.isEmpty ? nil : { goForward() }
        return WorkspaceNavigation(calendar: { open(.calendar) }, clients: { openClients() },
                                   back: backAction, forward: forwardAction)
    }

    private var navigationBar: some View {
        HStack(spacing: 10) {
            Button(action: goBack) { Image(systemName: "chevron.left") }
                .accessibilityLabel("Back")
                .help("Back (⌘[)")
                .disabled(back.isEmpty)
            Button(action: goForward) { Image(systemName: "chevron.right") }
                .accessibilityLabel("Forward")
                .help("Forward (⌘])")
                .disabled(forward.isEmpty)
            Divider().frame(height: 16)
            Button("Calendar", systemImage: "calendar") { open(.calendar) }
                .help("Calendar (⌘1)")
                .disabled(route == .calendar)
            Button("Clients", systemImage: "person.2") { openClients() }
                .help("Clients (⌘2)")
                .disabled(isClients)
            Spacer()
        }
        .controlSize(.small)
        .padding(.horizontal, 22)
        .padding(.vertical, 8)
    }

    private var isClients: Bool {
        if case .clients = route { return true }
        return false
    }

    private var isEditingProfile: Bool {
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

    private func draft(for clientID: UUID) -> Binding<ClientProfileDraft?> {
        Binding(get: { profileDrafts[clientID] }, set: { profileDrafts[clientID] = $0 })
    }

    private func changedProfiles() -> [Client] {
        practice.clients.filter { profileDrafts[$0.id]?.hasChanges == true }
    }

    private func reviewProfileDraft(_ clientID: UUID) {
        clientSearch = ""
        if route == .clients(clientID) {
            show(.clients(clientID))
        } else {
            open(.clients(clientID))
        }
    }

    private func open(_ destination: WorkspaceRoute) {
        guard destination != route else { return }
        back.append(route)
        forward.removeAll()
        show(destination)
    }

    private func goBack() {
        guard let previous = back.popLast() else { return }
        forward.append(route)
        show(previous)
    }

    private func goForward() {
        guard let next = forward.popLast() else { return }
        back.append(route)
        show(next)
    }

    private func show(_ destination: WorkspaceRoute) {
        switch destination {
        case .clients(let id):
            lastClientID = id
            if let client = practice.clients.first(where: { $0.id == id }) {
                clientList = practice.isArchived(client) ? .archived : .active
            }
        case .clientLog(let id, _): lastClientID = id
        case .calendar: break
        }
        route = destination
    }
}

enum VisitAttendance: String {
    case attended = "Attended"
    case noShow = "No Show"
    case needsReview = "Attendance needs review"

    init?(review: AttendanceReview) {
        if review.hasLedgerConflict || review.hasPendingOutcome || review.hasActiveCancellation {
            self = .needsReview
            return
        }
        switch review.decision?.kind {
        case .attended: self = .attended
        case .noShow: self = .noShow
        case nil: return nil
        default: self = .needsReview
        }
    }
}

@Observable
@MainActor
final class CalendarPractice {
    let store: PracticeStore
    let hours: PracticeHours
    private(set) var clients: [Client]
    private(set) var clientReferences: [UUID: [ClientReference]]
    private(set) var appointments: [Appointment]
    private(set) var standingSlots: [StandingSlot]
    private(set) var confirmedBookingIDs: Set<UUID>
    private(set) var visitAttendance: [UUID: VisitAttendance]
    private(set) var sessionBalances: [UUID: SessionBalance]
    private(set) var clientProfileRevisions: [UUID: UUID] = [:]
    private var undoProfileEdits: [SavedProfileEdit] = []
    private var redoProfileEdits: [SavedProfileEdit] = []
    private var materializedBookingIDs: Set<UUID>

    init(store: PracticeStore) throws {
        self.store = store
        hours = try store.practiceHours()
        let profiles = try store.clientProfiles()
        clients = profiles.map(\.client)
        clientReferences = Dictionary(uniqueKeysWithValues: profiles.map { ($0.client.id, $0.details.references) })
        appointments = try store.appointments()
        standingSlots = try store.standingSlots()
        let bookings = try store.bookingStates()
        materializedBookingIDs = Set(bookings.map(\.id))
        confirmedBookingIDs = Set(bookings.filter { $0.phase == .confirmed }.map(\.id))
        visitAttendance = try store.attendanceReviews().compactMapValues(VisitAttendance.init(review:))
        sessionBalances = try store.sessionBalances()
    }

    var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = store.timeZone
        return calendar
    }

    var activeClients: [Client] { clients.filter { !isArchived($0) } }

    func isArchived(_ client: Client) -> Bool {
        let today = AppointmentTime.dayKey(.now, in: calendar)
        return client.isArchived(on: today)
    }

    func addClient(_ draft: ClientProfileDraft) throws -> Client {
        let profile = try store.addClientProfile(name: draft.name, details: draft.savedDetails(),
                                                 fileLocations: draft.fileLocations)
        updateClient(profile)
        refreshBalance(for: profile.client.id)
        return profile.client
    }

    func saveClientProfile(_ draft: ClientProfileDraft) throws -> ClientProfile {
        guard let clientID = draft.clientID, let revisionID = draft.revisionID else { throw ScheduleError.clientUnavailable }
        let (before, after) = try store.editClientProfile(clientID: clientID, expectedRevisionID: revisionID,
                                                         name: draft.name, details: draft.savedDetails(),
                                                         fileLocations: draft.fileLocations)
        if before != after {
            if let last = undoProfileEdits.last(where: { $0.clientID == clientID }), last.after != before {
                removeProfileHistory(for: clientID)
            }
            undoProfileEdits.append(SavedProfileEdit(before: before, after: after))
            redoProfileEdits.removeAll()
        }
        updateClient(after.profile)
        return after.profile
    }

    var canUndoProfileEdit: Bool { !undoProfileEdits.isEmpty }
    var canRedoProfileEdit: Bool { !redoProfileEdits.isEmpty }

    func undoProfileEdit() throws {
        guard var edit = undoProfileEdits.last else { return }
        let restored = try restoreProfileEdit(edit.before, ifCurrent: edit.after)
        undoProfileEdits.removeLast()
        if let index = undoProfileEdits.lastIndex(where: { $0.clientID == edit.clientID }),
           undoProfileEdits[index].after == edit.before {
            undoProfileEdits[index].after = restored
        }
        edit.before = restored
        redoProfileEdits.append(edit)
    }

    func redoProfileEdit() throws {
        guard var edit = redoProfileEdits.last else { return }
        let restored = try restoreProfileEdit(edit.after, ifCurrent: edit.before)
        redoProfileEdits.removeLast()
        if let index = redoProfileEdits.lastIndex(where: { $0.clientID == edit.clientID }),
           redoProfileEdits[index].before == edit.after {
            redoProfileEdits[index].before = restored
        }
        edit.after = restored
        undoProfileEdits.append(edit)
    }

    private func restoreProfileEdit(_ target: ClientProfileSnapshot, ifCurrent expected: ClientProfileSnapshot) throws
        -> ClientProfileSnapshot {
        do {
            let restored = try store.restoreClientProfileEdit(target, ifCurrent: expected)
            updateClient(restored.profile)
            return restored
        } catch ScheduleError.clientProfileChanged {
            let id = expected.profile.client.id
            removeProfileHistory(for: id)
            if let current = try? store.clientProfile(id: id) { updateClient(current) }
            throw ScheduleError.clientProfileChanged
        }
    }

    private func removeProfileHistory(for clientID: UUID) {
        undoProfileEdits.removeAll { $0.clientID == clientID }
        redoProfileEdits.removeAll { $0.clientID == clientID }
    }

    func setClientArchived(_ archived: Bool, profile: ClientProfile) throws -> ClientProfile {
        let updated = try store.setClientArchived(archived, clientID: profile.client.id, expectedRevisionID: profile.revisionID)
        if updated.revisionID != profile.revisionID { removeProfileHistory(for: profile.client.id) }
        updateClient(updated)
        return updated
    }

    private func updateClient(_ profile: ClientProfile) {
        let client = profile.client
        clientProfileRevisions[client.id] = profile.revisionID
        clientReferences[client.id] = profile.details.references
        if let index = clients.firstIndex(where: { $0.id == client.id }) {
            clients[index] = client
        } else {
            clients.append(client)
        }
        clients.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        appointments = appointments.map {
            $0.client.id == client.id ? Appointment(id: $0.id, client: client, time: $0.time) : $0
        }
        standingSlots = standingSlots.map {
            $0.client.id == client.id ? StandingSlot(id: $0.id, client: client, firstTime: $0.firstTime) : $0
        }
    }

    func openReference(_ reference: ClientReference, clientID: UUID) -> String? {
        switch reference.target {
        case .web(let url):
            return NSWorkspace.shared.open(url) ? nil : "Check the URL and try again."
        case .desktopFile:
            do {
                guard let location = try store.clientFileLocator(clientID: clientID, referenceID: reference.id) else {
                    return "This file hasn’t been linked on this Mac."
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
                    return "SlotIt couldn’t find or open this file. Add it again from Edit Profile."
                }
                return nil
            } catch {
                return "SlotIt couldn’t open this file. Add it again from Edit Profile."
            }
        }
    }

    func refreshBalance(for clientID: UUID) {
        sessionBalances[clientID] = try? store.sessionBalance(for: clientID)
    }

    func recordPurchase(_ purchase: SessionPurchase, clientID: UUID, id: UUID) throws {
        try store.recordPurchase(purchase, clientID: clientID, id: id)
        refreshBalance(for: clientID)
    }

    func standingVisits(on day: Date) -> [StandingVisit] {
        return standingSlots.compactMap { $0.visit(on: day) }
            .filter { $0.slot.client.isActive(on: $0.civilDate) && !materializedBookingIDs.contains($0.id) }
            .sorted {
                let lhs = $0.slot.firstTime.minuteOfDay
                let rhs = $1.slot.firstTime.minuteOfDay
                return lhs != rhs ? lhs < rhs : $0.slot.client.name.localizedStandardCompare($1.slot.client.name) == .orderedAscending
            }
    }

    func addStandingSlot(_ draft: BookingDraft) throws -> StandingSlot {
        guard let id = draft.clientID else { throw ScheduleError.clientUnavailable }
        let slot = try store.addStandingSlot(clientID: id, startingAt: appointmentTime(for: draft))
        standingSlots.append(slot)
        return slot
    }

    func bookStandingVisit(_ visit: StandingVisit, on day: Date) throws {
        update(try store.bookStandingVisit(slotID: visit.slot.id, on: day))
    }

    func deleteBooking(_ appointment: Appointment, expectedRevisionIDs: Set<UUID>) throws {
        try store.cancelUnrecordedBooking(appointment, expectedRevisionIDs: expectedRevisionIDs,
                                          reason: "Removed from calendar")
        appointments.removeAll { $0.id == appointment.id }
        confirmedBookingIDs.remove(appointment.id)
        visitAttendance.removeValue(forKey: appointment.id)
    }

    func deleteStandingVisit(_ visit: StandingVisit, on day: Date) throws {
        try store.cancelStandingVisit(slotID: visit.slot.id, on: day, reason: "Removed from calendar",
                                      expectedProposal: visit)
        materializedBookingIDs.insert(visit.id)
    }

    func setConfirmation(_ confirmed: Bool, for appointment: Appointment) throws {
        try store.setBookingConfirmation(confirmed, for: appointment)
        if confirmed {
            confirmedBookingIDs.insert(appointment.id)
        } else {
            confirmedBookingIDs.remove(appointment.id)
        }
    }

    func recordAttendance(_ kind: AttendanceKind, for appointment: Appointment) throws {
        guard let booking = try store.bookingStates().first(where: { $0.id == appointment.id }),
              booking.time == appointment.time, booking.clientID == appointment.client.id
        else { throw BookingError.appointmentChanged }
        try store.recordAttendance(AttendanceInput(kind), appointmentID: appointment.id,
                                   expectedBookingHeads: booking.headIDs)
        visitAttendance[appointment.id] = kind == .attended ? .attended : .noShow
        refreshBalance(for: appointment.client.id)
    }

    func attendanceCorrections(for appointment: Appointment) -> [AttendanceCorrectionPreview] {
        let current: AttendanceKind
        let replacements: [AttendanceInput?]
        switch visitAttendance[appointment.id] {
        case .attended: (current, replacements) = (.attended, [nil])
        case .noShow: (current, replacements) = (.noShow, [AttendanceInput(.attended), nil])
        default: return []
        }
        let previews = try? store.previewAttendanceCorrections(for: appointment, replacements: replacements)
        return previews?.filter { $0.impact.previous?.kind == current } ?? []
    }

    func correctAttendance(_ preview: AttendanceCorrectionPreview, id: UUID) throws {
        let outcome: VisitAttendance?
        switch preview.replacement?.kind {
        case .attended: outcome = .attended
        case nil: outcome = nil
        default: throw AttendanceError.invalidEntry
        }
        let note = outcome.map { "Changed attendance to \($0.rawValue)" } ?? "Cleared attendance"
        defer {
            if let review = try? store.attendanceReview(appointmentID: preview.appointmentID) {
                visitAttendance[preview.appointmentID] = VisitAttendance(review: review)
            }
            if let clientID = appointments.first(where: { $0.id == preview.appointmentID })?.client.id {
                refreshBalance(for: clientID)
            }
        }
        try store.correctAttendance(appointmentID: preview.appointmentID, expectedHeads: preview.outcomeHeads,
                                    replacement: preview.replacement, note: note,
                                    expectedBookingHeads: preview.bookingHeads, expectedImpact: preview.impact, id: id)
        visitAttendance[preview.appointmentID] = outcome
    }

    func save(_ draft: BookingDraft) throws -> Appointment {
        let time = try appointmentTime(for: draft)
        guard let id = draft.clientID else { throw ScheduleError.clientUnavailable }
        let appointment = try store.book(clientID: id, at: time)
        update(appointment)
        return appointment
    }

    func previewMove(_ draft: BookingDraft) throws -> BookingMovePreview {
        guard let id = draft.appointmentID else { throw ScheduleError.appointmentUnavailable }
        return try store.previewBookingMove(appointmentID: id, to: appointmentTime(for: draft))
    }

    func saveMove(_ preview: BookingMovePreview) throws -> Date {
        let changed = try store.saveBookingMove(preview)
        guard let first = changed.first else { throw ScheduleError.appointmentUnavailable }
        for appointment in changed { update(appointment) }
        return first.time.start
    }

    private func appointmentTime(for draft: BookingDraft) throws -> AppointmentTime {
        let clock = CalendarView.clock
        let minute = clock.component(.hour, from: draft.clockTime) * 60
            + clock.component(.minute, from: draft.clockTime)
        return try AppointmentTime(day: draft.day, minuteOfDay: minute, zone: store.timeZone,
                                   duration: Int(draft.duration) ?? 0)
    }

    private func update(_ appointment: Appointment) {
        materializedBookingIDs.insert(appointment.id)
        appointments.removeAll { $0.id == appointment.id }
        appointments.append(appointment)
        appointments.sort { $0.time.start < $1.time.start }
    }

}

private struct SavedProfileEdit {
    var before: ClientProfileSnapshot
    var after: ClientProfileSnapshot

    var clientID: UUID { before.profile.client.id }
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
    switch error as? AttendanceError {
    case .appointmentNotEligible:
        return "Attendance can be recorded after the visit ends and any scheduling conflict is cleared."
    case .outcomeChanged:
        return "This visit’s attendance has changed. Open the visit menu again."
    case .outcomeNeedsReview:
        return "This visit’s attendance needs review before you can record another outcome."
    case .billingTermsNeedReview:
        return "The billing settings need review before you can record attendance."
    default:
        break
    }
    if let bookingError = error as? BookingError {
        switch bookingError {
        case .sameDayVisitNeedsReview:
            return "This client has a standing visit that day. Choose a different date."
        case .appointmentChanged, .unresolvedConflict:
            return "This appointment has changed. Open it again from the calendar."
        case .cancellationReasonRequired:
            return "Enter a reason for cancelling the appointment."
        case .invalidOperation, .selectionExceedsSevenDays:
            return "Check the selected dates and try again."
        case .confirmedVisitLocked:
            return "A confirmed visit is fixed. Choose another time."
        case .visitHasRecordedOutcome:
            return "A visit with recorded attendance or a missed-visit outcome is fixed. Choose another time."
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
    case .outsidePracticeHours: "Choose a time within your practice hours."
    case .outsideClientAvailability: "Choose a time when the client is available."
    case .clientInactive: "This client is inactive on that date. Choose another date."
    case .clientProfileChanged: "This client’s details have changed. Open the latest record and try again."
    case .invalidReference: "Check the reference label and link."
    case nil: "Try again. If it still won’t save, reopen SlotIt and check the calendar."
    }
}
