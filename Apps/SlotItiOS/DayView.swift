import SwiftUI
import SlotItDomain

struct DayView: View {
    let practice: PhonePractice
    let jump: Jump?
    let dataRevision: Int
    @State private var date: Date
    @State private var day: PhoneDay?
    @State private var dayFailed = false
    @State private var reload = 0
    @State private var draft: Draft?
    @State private var note: PhoneSessionNoteRequest?
    @State private var previousNote: PreviousNoteSheet?
    @State private var attendance: Appointment?
    @State private var selectedVisit: UUID?
    @Environment(\.scenePhase) private var scenePhase

    init(practice: PhonePractice, jump: Jump? = nil, dataRevision: Int = 0) {
        self.practice = practice
        self.jump = jump
        self.dataRevision = dataRevision
        _date = State(initialValue: practice.calendar.startOfDay(for: practice.now))
    }

    struct Jump: Equatable {
        let visitID: UUID
        let date: Date
    }

    private struct Load: Equatable {
        let date: Date
        let reload: Int
        let dataRevision: Int
    }

    private struct PreviousNoteSheet: Identifiable {
        let id: UUID
        let note: PreviousSessionNote
    }

    private struct Draft: Identifiable {
        let id = UUID()
        let day: Date
        let opening: AppointmentTime?
        let clients: [Client]
    }

    var body: some View {
        NavigationStack {
            ScrollViewReader { scroll in
                List {
                    Section {
                        dateControls
                    } footer: {
                        if let zoneLabel { Text(zoneLabel) }
                    }
                    schedule
                }
                .onChange(of: jump, initial: true) {
                    guard let jump else { return }
                    date = practice.calendar.startOfDay(for: jump.date)
                    selectedVisit = jump.visitID
                }
                .onChange(of: selectedRowID) {
                    if let selectedRowID { scroll.scrollTo(selectedRowID, anchor: .center) }
                }
                .onAppear {
                    reload += 1
                    if let selectedRowID { scroll.scrollTo(selectedRowID, anchor: .center) }
                }
            }
            .navigationTitle("Day")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Today") { date = practice.calendar.startOfDay(for: practice.now) }
                        .accessibilityIdentifier("day.today")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Add", systemImage: "plus") { openEditor(at: currentDay?.firstOpening) }
                        .labelStyle(.titleAndIcon)
                        .disabled(currentDay?.clients.isEmpty != false)
                        .accessibilityLabel("Add visit")
                        .accessibilityIdentifier("day.add")
                }
            }
            .task(id: Load(date: date, reload: reload, dataRevision: dataRevision)) { await loadDay(for: date) }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active { reload += 1 }
            }
            .sheet(item: $draft) { draft in
                BookingEditor(practice: practice, clients: draft.clients, date: draft.day, opening: draft.opening) { saved in
                    date = practice.calendar.startOfDay(for: saved.time.start)
                    reload += 1
                }
            }
            .sheet(item: $note) {
                PhoneSessionNoteEditor(practice: practice, request: $0) { reload += 1 }
            }
            .sheet(item: $previousNote) { PhonePreviousSessionNoteView(note: $0.note) }
            .sheet(item: $attendance) {
                PhoneSoloAttendanceEditor(practice: practice, appointment: $0) { reload += 1 }
            }
        }
    }

    private var currentDay: PhoneDay? {
        guard let day, practice.calendar.isDate(day.date, inSameDayAs: date) else { return nil }
        return day
    }

    private var selectedRowID: String? {
        guard let selectedVisit else { return nil }
        return currentDay?.entries.first { entry in
            switch entry.kind {
            case .booked(let booking, _): booking.id == selectedVisit
            case .standing(let visit, _): visit.id == selectedVisit
            default: false
            }
        }?.id
    }

    private var dateControls: some View {
        HStack {
            Button { shiftDay(by: -1) } label: {
                Label("Previous day", systemImage: "chevron.left").labelStyle(.iconOnly)
                    .frame(minWidth: 44, minHeight: 44)
            }
            .buttonStyle(.borderless)
            .accessibilityIdentifier("day.previous")

            DatePicker("Practice date", selection: $date, displayedComponents: .date)
                .labelsHidden()
                .frame(maxWidth: .infinity)
                .accessibilityIdentifier("day.date")

            Button { shiftDay(by: 1) } label: {
                Label("Next day", systemImage: "chevron.right").labelStyle(.iconOnly)
                    .frame(minWidth: 44, minHeight: 44)
            }
            .buttonStyle(.borderless)
            .accessibilityIdentifier("day.next")
        }
    }

    private var zoneLabel: String? {
        let zone = practice.store.timeZone
        guard zone.identifier != TimeZone.autoupdatingCurrent.identifier else { return nil }
        let zoneName = zone.localizedName(for: .generic, locale: .current) ?? zone.identifier
        return "Times in \(zoneName)"
    }

    @ViewBuilder
    private var schedule: some View {
        Section {
            if dayFailed {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Couldn’t load this day.")
                    Button("Try Again") { reload += 1 }
                }
            } else if let day = currentDay {
                if day.entries.isEmpty {
                    Text(day.clients.isEmpty ? "There are no clients to book yet." : "No visits or available times.")
                        .foregroundStyle(.secondary)
                }
                ForEach(day.entries) { entry in
                    row(entry)
                        .id(entry.id)
                        .listRowBackground(entry.id == selectedRowID ? Color.accentColor.opacity(0.16) : nil)
                }
            } else {
                ProgressView("Loading day…")
            }
        } header: {
            if practice.isFake { Text("Sample practice") }
        }
    }

    @ViewBuilder
    private func row(_ entry: PhoneDay.Entry) -> some View {
        switch entry.kind {
        case .available(let time):
            Button { openEditor(at: time) } label: {
                HStack {
                    entryLabel("Available", time: entry.interval)
                    Spacer()
                    Image(systemName: "plus.circle")
                        .accessibilityHidden(true)
                }
                .contentShape(Rectangle())
            }
            .accessibilityElement(children: .combine)
            .accessibilityHint("Opens a new visit at this time.")
            .accessibilityIdentifier(entry.id)
        case .booked(let booking, let state):
            let status = state?.overlappingBookingIDs.isEmpty == false ? "Time needs review" :
                (state?.phase == .confirmed ? "Time locked" : "Booked")
            visitRow(entry, name: booking.displayName, status: status,
                     noteRequest: PhoneSessionNoteRequest(target: .booking(booking.id), name: booking.displayName,
                                                          time: booking.time, note: currentDay?.notes.current[booking.id]),
                     attendanceVisit: booking.group == nil && practice.now >= booking.time.end ? booking : nil,
                     visitID: booking.id)
        case .standing(let visit, let needsNewTime):
            let request = needsNewTime ? nil : visit.time.map {
                PhoneSessionNoteRequest(target: .proposal(visit), name: visit.slot.displayName,
                                        time: $0, note: currentDay?.notes.current[visit.id])
            }
            visitRow(entry, name: visit.slot.displayName, status: needsNewTime ? "Needs a new time" : "Standing appointment",
                     noteRequest: request, attendanceVisit: nil, visitID: visit.id)
        case .blackout(let block):
            entryLabel(block.title ?? "Blackout", time: entry.interval,
                       status: block.title == nil ? nil : "Blackout")
                .accessibilityIdentifier(entry.id)
        case .hold(let name):
            entryLabel(name, time: entry.interval, status: "Time held for review")
                .accessibilityIdentifier(entry.id)
        }
    }

    private func visitRow(_ entry: PhoneDay.Entry, name: String, status: String, noteRequest: PhoneSessionNoteRequest?,
                          attendanceVisit: Appointment?, visitID: UUID) -> some View {
        let previous = currentDay?.notes.previous[visitID]
        let current = currentDay?.notes.current[visitID]?.text
        return HStack {
            entryLabel(name, time: entry.interval, status: status)
                .accessibilityIdentifier(entry.id)
                .accessibilityAddTraits(entry.id == selectedRowID ? .isSelected : [])
            Spacer()
            if noteRequest != nil || attendanceVisit != nil || previous != nil {
                Menu {
                    if let noteRequest {
                        Button(current == nil ? "Add Note…" : "Edit Note…") { note = noteRequest }
                    }
                    if let previous {
                        Button("Previous Visit Note") { previousNote = PreviousNoteSheet(id: visitID, note: previous) }
                    }
                    if let attendanceVisit {
                        Button("Attendance…") { attendance = attendanceVisit }
                    }
                } label: {
                    Image(systemName: current == nil ? "ellipsis.circle" : "note.text")
                        .frame(minWidth: 44, minHeight: 44)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Actions for \(name)")
                .accessibilityIdentifier("visit-actions-\(visitID.uuidString)")
            }
        }
    }

    private func entryLabel(_ name: String, time: Range<Date>, status: String? = nil) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(name).font(.headline)
            Text(timeLabel(time)).foregroundStyle(.secondary)
            if let status { Text(status).font(.subheadline).foregroundStyle(.secondary) }
        }
        .accessibilityElement(children: .combine)
    }

    private func timeLabel(_ span: Range<Date>) -> String {
        var format = Date.FormatStyle(date: .omitted, time: .shortened)
        format.timeZone = practice.store.timeZone
        let nextDay = practice.calendar.startOfDay(for: span.upperBound) != practice.calendar.startOfDay(for: span.lowerBound)
        return nextDay
            ? "\(span.lowerBound.formatted(format)) to midnight"
            : "\(span.lowerBound.formatted(format)) – \(span.upperBound.formatted(format))"
    }

    private func shiftDay(by amount: Int) {
        if let shifted = practice.calendar.date(byAdding: .day, value: amount, to: date) {
            date = shifted
        }
    }

    private func openEditor(at opening: AppointmentTime?) {
        guard let day = currentDay else { return }
        draft = Draft(day: day.date, opening: opening, clients: day.clients)
    }

    private func loadDay(for requestedDate: Date) async {
        dayFailed = false
        do {
            let loaded = try await practice.day(on: requestedDate)
            try Task.checkCancellation()
            day = loaded
        } catch is CancellationError {
            return
        } catch {
            if !Task.isCancelled { dayFailed = true }
        }
    }
}
