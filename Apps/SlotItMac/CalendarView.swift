import SwiftUI
import SlotItDomain

struct BookingDraft: Identifiable {
    let id = UUID()
    var appointmentID: UUID?
    var clientID: UUID?
    var day: Date
    var clockTime: Date
    var duration: String
    var isStanding = false
}

struct CalendarView: View {
    let practice: CalendarPractice
    @State private var day = Date.now
    @State private var draft: BookingDraft?
    @State private var addingClient = false
    @State private var error: String?

    // A fixed UTC day keeps the time control independent of the day picker’s DST transitions.
    static let clock: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        return calendar
    }()

    private var appointments: [Appointment] {
        guard let interval = practice.calendar.dateInterval(of: .day, for: day) else { return [] }
        return practice.appointments.filter {
            $0.time.start < interval.end && interval.start < $0.time.end
        }
    }

    var body: some View {
        let standingVisits = practice.standingVisits(on: day)
        VStack(alignment: .leading, spacing: 0) {
            header
                .padding(.horizontal, 28)
                .padding(.vertical, 22)
            Divider()
            if appointments.isEmpty && standingVisits.isEmpty {
                ContentUnavailableView {
                    Label("No appointments", systemImage: "calendar")
                } actions: {
                    if practice.clients.isEmpty {
                        Button("Add your first client") { addingClient = true }
                    } else {
                        Button("Book appointment") { book() }
                    }
                }
            } else {
                List {
                    if !appointments.isEmpty {
                        Section {
                            ForEach(appointments) { appointment in appointmentRow(appointment) }
                        } header: {
                            if !standingVisits.isEmpty { Text("Booked") }
                        }
                    }
                    if !standingVisits.isEmpty {
                        Section("Standing visits") {
                            ForEach(standingVisits) { visit in standingRow(visit) }
                        }
                    }
                }
                .listStyle(.inset)
                .accessibilityLabel("Appointments")
            }
        }
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button { addingClient = true } label: { Label("Add client", systemImage: "person.badge.plus") }
                    .keyboardShortcut("n", modifiers: [.command, .shift])
                    .help("Add client")
                Button { book(isStanding: true) } label: {
                    Label("Add standing appointment", systemImage: "repeat")
                }
                .help("Add standing appointment")
                .disabled(practice.clients.isEmpty)
                Button { book() } label: { Label("Book appointment", systemImage: "plus") }
                    .keyboardShortcut("n")
                    .help("Book appointment")
                    .disabled(practice.clients.isEmpty)
            }
        }
        .sheet(isPresented: $addingClient) { AddClientView(practice: practice) }
        .sheet(item: $draft) { initial in
            BookingEditor(practice: practice, draft: initial) { savedDate in
                day = savedDate
            }
        }
        .saveError($error)
        .environment(\.calendar, practice.calendar)
        .environment(\.timeZone, practice.store.timeZone)
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 14) {
            Text(day.formatted(dateFormat))
                .font(.title2.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
            Spacer()
            Button("Today") { day = .now }
            Button { page(by: -1) } label: { Image(systemName: "chevron.left") }
                .accessibilityLabel("Previous day")
                .help("Previous day")
            DatePicker("Calendar date", selection: $day, displayedComponents: .date)
                .labelsHidden()
                .fixedSize()
            Button { page(by: 1) } label: { Image(systemName: "chevron.right") }
                .accessibilityLabel("Next day")
                .help("Next day")
        }
    }

    private var dateFormat: Date.FormatStyle {
        Date.FormatStyle(calendar: practice.calendar, timeZone: practice.store.timeZone)
            .weekday(.wide).month(.abbreviated).day()
    }

    private var timeFormat: Date.FormatStyle {
        Date.FormatStyle(calendar: practice.calendar, timeZone: practice.store.timeZone).hour().minute()
    }

    private func appointmentRow(_ appointment: Appointment) -> some View {
        let dayStart = practice.calendar.startOfDay(for: day)
        let start = appointment.time.start
        let startLabel = start.formatted(start < dayStart ? timeFormat.month(.abbreviated).day() : timeFormat)
        return calendarRow(startLabel, duration: appointment.time.duration, client: appointment.client) {
            Button("Move appointment") { edit(appointment) }
                .accessibilityLabel("Move appointment with \(appointment.client.name)")
        }
    }

    private func standingRow(_ visit: StandingVisit) -> some View {
        let firstTime = visit.slot.firstTime
        return calendarRow(firstTime.start.formatted(timeFormat), duration: firstTime.duration, client: visit.slot.client) {
            if let time = visit.time {
                if let booking = practice.appointments.first(where: { $0.time.overlaps(time) }) {
                    Text("Overlaps a booking with \(booking.client.name)")
                        .foregroundStyle(.secondary)
                } else {
                    Button("Book this visit") {
                        do {
                            try practice.bookStandingVisit(visit, on: day)
                        } catch {
                            self.error = saveMessage(error)
                        }
                    }
                    .accessibilityLabel("Book this visit with \(visit.slot.client.name)")
                }
            } else {
                Text("This time doesn’t occur on this date")
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func calendarRow<Action: View>(_ start: String, duration: Int, client: Client,
                                           @ViewBuilder action: () -> Action) -> some View {
        HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 3) {
                Text(start)
                    .font(.body.weight(.medium).monospacedDigit())
                Text("\(duration) min")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .frame(width: 150, alignment: .leading)
            Text(client.name)
                .font(.headline)
            Spacer()
            action()
        }
        .padding(.vertical, 5)
        .padding(.horizontal, 6)
    }

    private func page(by offset: Int) {
        if let next = practice.calendar.date(byAdding: .day, value: offset, to: day) { day = next }
    }

    private func book(isStanding: Bool = false) {
        draft = BookingDraft(clientID: practice.clients.first?.id, day: day,
                             clockTime: clockTime(9 * 60), duration: "60", isStanding: isStanding)
    }

    private func edit(_ appointment: Appointment) {
        draft = BookingDraft(appointmentID: appointment.id, clientID: appointment.client.id,
                             day: appointment.time.start, clockTime: clockTime(appointment.time.minuteOfDay),
                             duration: String(appointment.time.duration))
    }

    private func clockTime(_ minute: Int) -> Date {
        Date(timeIntervalSinceReferenceDate: TimeInterval(minute * 60))
    }
}

private struct AddClientView: View {
    let practice: CalendarPractice
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focusName: Bool
    @State private var name = ""
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Add client").font(.headline)
            TextField("Name", text: $name)
                .focused($focusName)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Add client") {
                    do {
                        try practice.addClient(name)
                        dismiss()
                    } catch {
                        self.error = saveMessage(error)
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(22)
        .frame(width: 360)
        .onAppear { focusName = true }
        .saveError($error)
    }
}

private struct BookingEditor: View {
    let practice: CalendarPractice
    @State var draft: BookingDraft
    var didSave: (Date) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var error: String?

    private var title: String {
        if draft.isStanding { return "Add standing appointment" }
        return draft.appointmentID == nil ? "Book appointment" : "Move appointment"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(title).font(.headline)
            Form {
                if draft.appointmentID == nil {
                    Picker("Client", selection: $draft.clientID) {
                        ForEach(practice.clients) { client in Text(client.name).tag(Optional(client.id)) }
                    }
                } else if let client = practice.clients.first(where: { $0.id == draft.clientID }) {
                    LabeledContent("Client", value: client.name)
                }
                DatePicker(draft.isStanding ? "First date" : "Date", selection: $draft.day, displayedComponents: .date)
                DatePicker("Start time", selection: $draft.clockTime, displayedComponents: .hourAndMinute)
                    .environment(\.calendar, CalendarView.clock)
                    .environment(\.timeZone, .gmt)
                LabeledContent("Duration in minutes") {
                    TextField("Duration in minutes", text: $draft.duration)
                        .labelsHidden()
                        .frame(width: 70)
                }
            }
            if draft.isStanding {
                Text("Repeats every \(draft.day.formatted(Date.FormatStyle(calendar: practice.calendar, timeZone: practice.store.timeZone).weekday(.wide)))")
                    .foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(title) {
                    do {
                        let savedDate = try draft.isStanding
                            ? practice.addStandingSlot(draft).firstTime.start
                            : practice.save(draft).time.start
                        didSave(savedDate)
                        dismiss()
                    } catch {
                        self.error = saveMessage(error)
                    }
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(22)
        .frame(width: 410)
        .saveError($error)
    }
}
