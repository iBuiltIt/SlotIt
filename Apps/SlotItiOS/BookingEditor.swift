import SwiftUI
import SlotItDomain
import SlotItStore

struct BookingEditor: View {
    let practice: PhonePractice
    let clients: [Client]
    let groups: [ClientGroup]
    let recording: ((BookingEditReceipt) -> Void)?
    let recordingStanding: ((StandingEditReceipt) -> Void)?
    let allowsRepeats: Bool
    let writesEnabled: () -> Bool
    let onSave: (Appointment) -> Void

    @State private var date: Date
    @State private var clockTime: Date
    @State private var duration: String
    @State private var subject: Subject?
    @State private var recurrence: StandingRecurrence?
    @State private var requestID = UUID()
    @State private var saveError: String?
    @State private var saving = false
    @State private var saved = false
    @FocusState private var durationFocused: Bool
    @AccessibilityFocusState private var errorFocused: Bool
    @Environment(\.dismiss) private var dismiss

    fileprivate enum Subject: Hashable {
        case client(UUID)
        case group(UUID)
    }

    // Keep the time picker independent of daylight-saving transitions on the selected date.
    // AppointmentTime combines the two choices and checks the practice-local wall time.
    private static let clockCalendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        return calendar
    }()

    init(practice: PhonePractice, clients: [Client], groups: [ClientGroup] = [], date: Date, opening: AppointmentTime?,
         recording: ((BookingEditReceipt) -> Void)? = nil,
         recordingStanding: ((StandingEditReceipt) -> Void)? = nil, allowsRepeats: Bool = true,
         writesEnabled: @escaping () -> Bool = { true },
         onSave: @escaping (Appointment) -> Void) {
        self.practice = practice
        self.clients = clients
        self.groups = groups
        self.recording = recording
        self.recordingStanding = recordingStanding
        self.allowsRepeats = allowsRepeats
        self.writesEnabled = writesEnabled
        self.onSave = onSave
        _date = State(initialValue: date)
        _clockTime = State(initialValue: Date(timeIntervalSince1970: TimeInterval((opening?.minuteOfDay ?? 540) * 60)))
        _duration = State(initialValue: String(opening?.duration ?? 60))
    }

    var body: some View {
        NavigationStack {
            Form {
                if !writesEnabled() {
                    Text("Edits are paused while SlotIt checks your data.")
                        .accessibilityIdentifier("booking.writes-paused")
                }
                Section {
                    NavigationLink {
                        BookingSubjectPicker(title: subjectTitle, clients: activeClients, groups: activeGroups,
                                             subject: $subject)
                    } label: {
                        LabeledContent(subjectTitle, value: subjectName)
                    }
                    .accessibilityIdentifier("booking.client")
                } footer: {
                    if activeClients.isEmpty { Text("There are no active clients on this date.") }
                }
                .disabled(!writesEnabled())

                if allowsRepeats {
                    Section {
                        PhoneStandingRepeatFields(recurrence: $recurrence, date: date, calendar: practice.calendar, allowsNever: true)
                    }
                    .disabled(!writesEnabled())
                }

                Section {
                    DatePicker("Date", selection: $date, displayedComponents: .date)
                        .accessibilityIdentifier("booking.date")
                    DatePicker("Start time", selection: $clockTime, displayedComponents: .hourAndMinute)
                        .environment(\.calendar, Self.clockCalendar)
                        .environment(\.timeZone, .gmt)
                        .accessibilityIdentifier("booking.time")
                    HStack {
                        Text("Duration")
                        Spacer()
                        TextField("Duration in minutes", text: $duration)
                            .keyboardType(.numberPad)
                            .multilineTextAlignment(.trailing)
                            .focused($durationFocused)
                            .accessibilityIdentifier("booking.duration")
                        Text("min").foregroundStyle(.secondary).accessibilityHidden(true)
                    }
                }
                .disabled(!writesEnabled())

                if let saveError {
                    Section {
                        Text(saveError)
                            .accessibilityIdentifier("booking.error")
                            .accessibilityFocused($errorFocused)
                            .onAppear { errorFocused = true }
                    }
                }
            }
            .navigationTitle("New Visit")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", role: .cancel) { dismiss() }
                        .keyboardShortcut(.cancelAction)
                        .accessibilityIdentifier("booking.cancel")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save", action: save)
                        .keyboardShortcut(.defaultAction)
                        .disabled(!writesEnabled() || subject == nil || saving || saved)
                        .accessibilityIdentifier("booking.save")
                }
            }
        }
        .onChange(of: date) {
            switch subject {
            case .client(let id) where !activeClients.contains(where: { $0.id == id }): subject = nil
            case .group(let id) where !activeGroups.contains(where: { $0.id == id }): subject = nil
            default: break
            }
            saveError = nil
        }
        .onChange(of: subject) {
            switch subject {
            case .client(let id):
                duration = String(practice.newVisitDuration(for: id))
            case .group(let id):
                if let group = activeGroups.first(where: { $0.id == id }) {
                    duration = String(group.defaults.duration)
                }
            case nil:
                break
            }
            saveError = nil
        }
        .onChange(of: clockTime) { saveError = nil }
        .onChange(of: duration) { saveError = nil }
        .onChange(of: recurrence) { saveError = nil }
        .onChange(of: writesEnabled()) {
            if !writesEnabled() { durationFocused = false }
        }
    }

    private var subjectTitle: String { activeGroups.isEmpty ? "Client" : "Client or Group" }

    private var subjectName: String {
        switch subject {
        case .client(let id): clients.first { $0.id == id }?.name ?? "None"
        case .group(let id): groups.first { $0.id == id }?.roster.name ?? "None"
        case nil: "None"
        }
    }

    private var activeClients: [Client] {
        let civilDate = AppointmentTime.dayKey(date, in: practice.calendar)
        return clients.filter { $0.isActive(on: civilDate) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private var activeGroups: [ClientGroup] {
        let civilDate = AppointmentTime.dayKey(date, in: practice.calendar)
        return groups.filter { group in
            !group.members.isEmpty && group.members.allSatisfy { $0.isActive(on: civilDate) && !$0.hasProfileConflict }
        }.sorted { $0.roster.name.localizedStandardCompare($1.roster.name) == .orderedAscending }
    }

    private var minutes: Int? {
        let input = duration.trimmingCharacters(in: .whitespacesAndNewlines)
        let digits = input.compactMap(\.wholeNumberValue)
        guard digits.count == input.count, digits.allSatisfy({ (0...9).contains($0) }) else { return nil }
        return Int(digits.map(String.init).joined())
    }

    private func save() {
        guard writesEnabled(), !saving, !saved, let subject else { return }
        saving = true
        defer { saving = false }
        do {
            guard let minutes, (1...1440).contains(minutes) else { throw ScheduleError.invalidDuration }
            let clock = Self.clockCalendar.dateComponents([.hour, .minute], from: clockTime)
            let time = try AppointmentTime(day: date, minuteOfDay: (clock.hour ?? 0) * 60 + (clock.minute ?? 0),
                                           zone: practice.store.timeZone, duration: minutes)
            let booking: Appointment
            switch subject {
            case .client(let id):
                if let recurrence {
                    booking = try practice.store.bookRepeatingAppointment(clientID: id, startingAt: time,
                        recurrence: recurrence, id: requestID, capture: recordingStanding).firstVisit
                } else {
                    booking = try practice.store.book(clientID: id, at: time, recording: recording)
                }
            case .group(let id):
                guard let group = activeGroups.first(where: { $0.id == id }) else { throw ClientGroupError.groupChanged }
                if let recurrence {
                    booking = try practice.store.bookRepeatingAppointment(groupID: id, expectedRevisionID: group.revisionID,
                        startingAt: time, recurrence: recurrence, id: requestID, capture: recordingStanding).firstVisit
                } else {
                    booking = try practice.store.book(groupID: id, expectedRevisionID: group.revisionID,
                                                      at: time, id: requestID, recording: recording)
                }
            }
            saved = true
            onSave(booking)
            dismiss()
        } catch {
            saveError = message(for: error)
            errorFocused = true
        }
    }

    private func message(for error: any Error) -> String {
        switch error {
        case ScheduleError.overlap(let client), ScheduleError.standingOverlap(let client):
            "This overlaps a visit for \(client). Choose a different time."
        case ScheduleError.outsideClientAvailability:
            "This client is unavailable then. Choose a different time."
        case ScheduleError.trainerBlocked:
            "This time is blocked. Choose a different time."
        case ScheduleError.clientInactive, ScheduleError.clientUnavailable, PracticeRevisionConflict.client:
            "This client is unavailable on that date. Choose another date or client."
        case ClientGroupError.groupChanged, ClientGroupError.memberUnavailable:
            "This group changed. Reopen the booking to check its members."
        case ScheduleError.invalidDuration:
            "Enter a duration from 1 to 1,440 minutes."
        case ScheduleError.invalidTime:
            "That start time doesn’t exist on this date. Choose a different time."
        default:
            "Couldn’t save this visit. Try again."
        }
    }
}

private struct BookingSubjectPicker: View {
    let title: String
    let clients: [Client]
    let groups: [ClientGroup]
    @Binding var subject: BookingEditor.Subject?

    @Environment(\.dismiss) private var dismiss
    @State private var search = ""

    var body: some View {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let matchingClients = clients.filter { query.isEmpty || $0.matchesName(query) }
        let matchingGroups = groups.filter { query.isEmpty || $0.roster.name.localizedStandardContains(query) }

        List {
            if query.isEmpty {
                option(nil, id: "none") { Text("None") }
            }
            ForEach(matchingClients) { client in
                option(.client(client.id), id: "client.\(client.id)") { Text(client.name) }
            }
            ForEach(matchingGroups) { group in
                option(.group(group.id), id: "group.\(group.id)") { Label(group.roster.name, systemImage: "person.2") }
            }
            if !query.isEmpty && matchingClients.isEmpty && matchingGroups.isEmpty {
                ContentUnavailableView("No matches", systemImage: "magnifyingglass")
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $search, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search names")
        .autocorrectionDisabled()
    }

    private func option<Label: View>(_ value: BookingEditor.Subject?, id: String,
                                     @ViewBuilder label: () -> Label) -> some View {
        Button {
            subject = value
            dismiss()
        } label: {
            HStack {
                label()
                    .foregroundStyle(.primary)
                Spacer()
                if subject == value {
                    Image(systemName: "checkmark")
                        .accessibilityHidden(true)
                }
            }
            .contentShape(Rectangle())
        }
        .accessibilityAddTraits(subject == value ? .isSelected : [])
        .accessibilityIdentifier("booking.option.\(id)")
    }
}
