import SwiftUI
import SlotItDomain

struct DayView: View {
    let practice: PhonePractice
    @State private var date: Date
    @State private var day: PhoneDay?
    @State private var dayFailed = false
    @State private var reload = 0
    @State private var draft: Draft?
    @Environment(\.scenePhase) private var scenePhase

    init(practice: PhonePractice) {
        self.practice = practice
        _date = State(initialValue: practice.calendar.startOfDay(for: practice.now))
    }

    private struct Load: Equatable {
        let date: Date
        let reload: Int
    }

    private struct Draft: Identifiable {
        let id = UUID()
        let day: Date
        let opening: AppointmentTime?
        let clients: [Client]
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    dateControls
                } footer: {
                    if let zoneLabel { Text(zoneLabel) }
                }
                schedule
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
            .task(id: Load(date: date, reload: reload)) { await loadDay(for: date) }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active { reload += 1 }
            }
            .sheet(item: $draft) { draft in
                BookingEditor(practice: practice, clients: draft.clients, date: draft.day, opening: draft.opening) { saved in
                    date = practice.calendar.startOfDay(for: saved.time.start)
                    reload += 1
                }
            }
        }
    }

    private var currentDay: PhoneDay? {
        guard let day, practice.calendar.isDate(day.date, inSameDayAs: date) else { return nil }
        return day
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
            entryLabel(booking.displayName, time: entry.interval, status: status)
                .accessibilityIdentifier(entry.id)
        case .standing(let visit, let needsNewTime):
            entryLabel(visit.slot.displayName, time: entry.interval,
                       status: needsNewTime ? "Needs a new time" : "Standing appointment")
                .accessibilityIdentifier(entry.id)
        case .blackout(let block):
            entryLabel(block.title ?? "Blackout", time: entry.interval,
                       status: block.title == nil ? nil : "Blackout")
                .accessibilityIdentifier(entry.id)
        case .hold(let name):
            entryLabel(name, time: entry.interval, status: "Time held for review")
                .accessibilityIdentifier(entry.id)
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
