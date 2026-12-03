import SwiftUI
import SlotItDomain
import SlotItStore

struct BookingEditor: View {
    let practice: PhonePractice
    let clients: [Client]
    let onSave: (Appointment) -> Void

    @State private var date: Date
    @State private var clockTime: Date
    @State private var duration: String
    @State private var clientID: UUID?
    @State private var saveError: String?
    @State private var saving = false
    @State private var saved = false
    @AccessibilityFocusState private var errorFocused: Bool
    @Environment(\.dismiss) private var dismiss

    // Keep the time picker independent of daylight-saving transitions on the selected date.
    // AppointmentTime combines the two choices and checks the practice-local wall time.
    private static let clockCalendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        return calendar
    }()

    init(practice: PhonePractice, clients: [Client], date: Date, opening: AppointmentTime?,
         onSave: @escaping (Appointment) -> Void) {
        self.practice = practice
        self.clients = clients
        self.onSave = onSave
        _date = State(initialValue: date)
        _clockTime = State(initialValue: Date(timeIntervalSince1970: TimeInterval((opening?.minuteOfDay ?? 540) * 60)))
        _duration = State(initialValue: String(opening?.duration ?? 60))
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Client", selection: $clientID) {
                        Text("Choose a client").tag(nil as UUID?)
                        ForEach(activeClients) { client in
                            Text(client.name).tag(Optional(client.id))
                        }
                    }
                    .pickerStyle(.navigationLink)
                    .accessibilityIdentifier("booking.client")
                } footer: {
                    if activeClients.isEmpty { Text("There are no active clients on this date.") }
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
                            .accessibilityIdentifier("booking.duration")
                        Text("min").foregroundStyle(.secondary).accessibilityHidden(true)
                    }
                }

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
                        .disabled(clientID == nil || saving || saved)
                        .accessibilityIdentifier("booking.save")
                }
            }
        }
        .onChange(of: date) {
            if let clientID, !activeClients.contains(where: { $0.id == clientID }) {
                self.clientID = nil
            }
            saveError = nil
        }
        .onChange(of: clientID) { saveError = nil }
        .onChange(of: clockTime) { saveError = nil }
        .onChange(of: duration) { saveError = nil }
    }

    private var activeClients: [Client] {
        let civilDate = AppointmentTime.dayKey(date, in: practice.calendar)
        return clients.filter { $0.isActive(on: civilDate) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private var minutes: Int? {
        let input = duration.trimmingCharacters(in: .whitespacesAndNewlines)
        let digits = input.compactMap(\.wholeNumberValue)
        guard digits.count == input.count, digits.allSatisfy({ (0...9).contains($0) }) else { return nil }
        return Int(digits.map(String.init).joined())
    }

    private func save() {
        guard !saving, !saved, let clientID else { return }
        saving = true
        defer { saving = false }
        do {
            guard let minutes, (1...1440).contains(minutes) else { throw ScheduleError.invalidDuration }
            let clock = Self.clockCalendar.dateComponents([.hour, .minute], from: clockTime)
            let time = try AppointmentTime(day: date, minuteOfDay: (clock.hour ?? 0) * 60 + (clock.minute ?? 0),
                                           zone: practice.store.timeZone, duration: minutes)
            let booking = try practice.store.book(clientID: clientID, at: time)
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
        case ScheduleError.outsidePracticeHours:
            "This visit falls outside practice hours. Choose a different time."
        case ScheduleError.outsideClientAvailability:
            "This client is unavailable then. Choose a different time."
        case ScheduleError.trainerBlocked:
            "This time is blocked. Choose a different time."
        case ScheduleError.clientInactive, ScheduleError.clientUnavailable, PracticeRevisionConflict.client:
            "This client is unavailable on that date. Choose another date or client."
        case ScheduleError.invalidDuration:
            "Enter a duration from 1 to 1,440 minutes."
        case ScheduleError.invalidTime:
            "That start time doesn’t exist on this date. Choose a different time."
        default:
            "Couldn’t save this visit. Try again."
        }
    }
}
