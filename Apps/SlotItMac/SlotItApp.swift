import AppKit
import SwiftUI
import SlotItDomain
import SlotItStore

@main
struct SlotItApp: App {
    var body: some Scene {
        Window("SlotIt", id: "calendar") {
            CalendarWindow()
                .frame(minWidth: 640, minHeight: 420)
        }
        .defaultSize(width: 760, height: 540)
        .commands {
            CommandGroup(replacing: .help) { HelpCommand() }
        }

        Window("SlotIt Help", id: "help") {
            HelpView()
                .frame(minWidth: 420, minHeight: 350)
        }
        .defaultSize(width: 560, height: 500)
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
    @State private var practice: CalendarPractice?
    @State private var couldNotOpen = false

    var body: some View {
        Group {
            if let practice {
                WorkspaceView(practice: practice)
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
    @State private var day = Date.now
    @State private var route = WorkspaceRoute.calendar
    @State private var back: [WorkspaceRoute] = []
    @State private var forward: [WorkspaceRoute] = []
    @State private var lastClientID: UUID?
    @State private var profileDrafts: [UUID: ClientProfileDraft] = [:]
    @State private var clientList = ClientListKind.active
    @State private var clientSearch = ""

    var body: some View {
        VStack(spacing: 0) {
            navigationBar
            Divider()
            switch route {
            case .calendar:
                CalendarView(practice: practice, day: $day)
            case .clients(let clientID):
                ClientsView(practice: practice, clientID: clientID, list: $clientList, search: $clientSearch,
                            selectClient: { open(.clients($0)) },
                            profileDraft: draft(for:),
                            openLog: { open(.clientLog($0, $1)) })
            case .clientLog(let clientID, let kind):
                ClientLogView(practice: practice, clientID: clientID, kind: kind)
                    .id(ClientLogIdentity(clientID: clientID, kind: kind))
            }
        }
        .environment(\.calendar, practice.calendar)
        .environment(\.timeZone, practice.store.timeZone)
    }

    private var navigationBar: some View {
        HStack(spacing: 10) {
            Button(action: goBack) { Image(systemName: "chevron.left") }
                .accessibilityLabel("Back")
                .help("Back (⌘[)")
                .keyboardShortcut("[", modifiers: .command)
                .disabled(back.isEmpty)
            Button(action: goForward) { Image(systemName: "chevron.right") }
                .accessibilityLabel("Forward")
                .help("Forward (⌘])")
                .keyboardShortcut("]", modifiers: .command)
                .disabled(forward.isEmpty)
            Divider().frame(height: 16)
            Button("Calendar", systemImage: "calendar") { open(.calendar) }
                .disabled(route == .calendar)
            Button("Clients", systemImage: "person.2") {
                open(.clients(lastClientID ?? practice.activeClients.first?.id))
            }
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

    private func draft(for clientID: UUID) -> Binding<ClientProfileDraft?> {
        Binding(get: { profileDrafts[clientID] }, set: { profileDrafts[clientID] = $0 })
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
        let profile = try store.updateClientProfile(clientID: clientID, expectedRevisionID: revisionID,
                                                    name: draft.name, details: draft.savedDetails(),
                                                    fileLocations: draft.fileLocations)
        updateClient(profile)
        return profile
    }

    func setClientArchived(_ archived: Bool, profile: ClientProfile) throws -> ClientProfile {
        let updated = try store.setClientArchived(archived, clientID: profile.client.id, expectedRevisionID: profile.revisionID)
        updateClient(updated)
        return updated
    }

    private func updateClient(_ profile: ClientProfile) {
        let client = profile.client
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
