import SlotItDomain
import SlotItStore
import SwiftUI

struct PhoneRecurringAttendeeScheduleEditor: View {
    @Environment(\.tracksPayments) private var tracksPayments
    let practice: PhonePractice
    let start: StandingBookingStart
    let person: DropInPerson
    let visitID: UUID
    let catalog: PhoneAttendeeCatalog
    let original: ScheduledDropInPlan?
    let stage: (ScheduledDropInPlan) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var endKind: EndKind
    @State private var endDate: Date
    @State private var count: String
    @State private var usesOwnSessions: Bool
    @State private var preview: ScheduledDropInPlan?
    @State private var loadedRequest: Request?
    @State private var loadError: String?
    @State private var retry = 0
    @State private var requestID: UUID

    private enum EndKind: Hashable {
        case count, date
    }

    private struct Request: Equatable {
        let ending: ScheduledDropIn.Ending?
        let usesOwnSessions: Bool
        let retry: Int
    }

    init(practice: PhonePractice, start: StandingBookingStart, person: DropInPerson,
         visitID: UUID, catalog: PhoneAttendeeCatalog, current: ScheduledDropInPlan?, original: ScheduledDropInPlan?,
         stage: @escaping (ScheduledDropInPlan) -> Void) {
        self.practice = practice
        self.start = start
        self.person = person
        self.visitID = visitID
        self.catalog = catalog
        self.original = original
        self.stage = stage
        _requestID = State(initialValue: original == nil ? current?.id ?? UUID() : UUID())
        let calendar = practice.calendar
        let day = AppointmentTime.dayKey(start.date, in: calendar)
        let startDay = calendar.startOfDay(for: start.date)
        _usesOwnSessions = State(initialValue: current?.usesOwnSessions(on: day) ?? false)
        switch current?.ending(from: day) ?? .visits(1) {
        case .visits(let visits):
            _endKind = State(initialValue: .count)
            _count = State(initialValue: String(visits))
            _endDate = State(initialValue: startDay)
        case .through(let civilDate):
            let end = (try? AppointmentTime(civilDate: civilDate, minuteOfDay: 720,
                                           zone: calendar.timeZone, duration: 1).start) ?? startDay
            _endKind = State(initialValue: .date)
            _count = State(initialValue: "1")
            _endDate = State(initialValue: max(startDay, calendar.startOfDay(for: end)))
        }
    }

    private var request: Request {
        let ending: ScheduledDropIn.Ending?
        switch endKind {
        case .count:
            ending = Int(count.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0 > 0 ? .visits($0) : nil }
        case .date:
            ending = .through(AppointmentTime.dayKey(endDate, in: practice.calendar))
        }
        return Request(ending: ending, usesOwnSessions: usesOwnSessions, retry: retry)
    }

    private var format: Date.FormatStyle {
        Date.FormatStyle(calendar: practice.calendar, timeZone: practice.calendar.timeZone)
    }

    private var sortedVisits: [ScheduledDropInVisit] {
        preview?.visits.sorted { $0.time.start < $1.time.start } ?? []
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent(original == nil ? "Starts" : "Changes start",
                                   value: start.date.formatted(format.month(.abbreviated).day().year()))
                    Picker("End after", selection: $endKind) {
                        Text("Number of visits").tag(EndKind.count)
                        Text("End date").tag(EndKind.date)
                    }
                    if endKind == .count {
                        TextField("Number of visits", text: $count).keyboardType(.numberPad)
                    } else {
                        DatePicker("End date", selection: $endDate, in: practice.calendar.startOfDay(for: start.date)...,
                                   displayedComponents: .date)
                            .environment(\.calendar, practice.calendar)
                            .environment(\.timeZone, practice.calendar.timeZone)
                    }
                    if tracksPayments, case .client(let id) = person {
                        if catalog.isNoCharge(id) {
                            Text("No Charge").foregroundStyle(.secondary)
                        } else {
                            Toggle("Charge Self", isOn: $usesOwnSessions)
                            if usesOwnSessions && loadedRequest == request {
                                let durations = sortedVisits.filter { $0.occurrenceDate >= startKey }.map { $0.time.duration }
                                PhoneAttendeeShortfall(count: catalog.shortfall(id, durations: durations))
                            }
                        }
                    }
                } header: {
                    Text(catalog.name(person))
                }
                dateReview
            }
            .navigationTitle(original == nil ? "Recurring Attendee" : "Edit Attendee Schedule")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Use Schedule", action: useSchedule)
                        .disabled(loadedRequest != request || preview?.visits.contains(where: { $0.id == visitID }) != true)
                        .accessibilityIdentifier("use-attendee-schedule")
                }
            }
        }
        .task(id: request) { await load(request) }
    }

    private var startKey: String { AppointmentTime.dayKey(start.date, in: practice.calendar) }

    @ViewBuilder
    private var dateReview: some View {
        if let loadError, loadedRequest == request {
            Section {
                Text(loadError).foregroundStyle(.secondary)
                if request.ending != nil { Button("Try Again") { retry += 1 } }
            }
        } else if loadedRequest != request {
            ProgressView("Checking visit dates")
        } else {
            let visits = sortedVisits.filter { $0.occurrenceDate >= startKey }
            Section {
                if visits.isEmpty {
                    Text("No visits fall within these dates.").foregroundStyle(.secondary)
                }
                ForEach(visits) { visit in
                    Text(visit.time.start.formatted(format.weekday(.abbreviated).month(.abbreviated).day().year().hour().minute()))
                }
            } header: {
                Text("Planned Visits")
            } footer: {
                if case .visits(let requested) = request.ending, visits.count < requested && !visits.isEmpty {
                    Text("This schedule has \(visits.count) of the \(requested) requested visits.")
                }
            }
        }
    }

    private func load(_ work: Request) async {
        guard let ending = work.ending else {
            preview = nil
            loadedRequest = work
            loadError = "Enter a whole number of visits greater than zero."
            return
        }
        let date = startKey
        let slotID = start.slot.id
        let person = person
        let original = original
        let id = requestID
        do {
            let plan = try await practice.reader.read { store in
                if let original {
                    return try store.previewScheduledDropInEdit(original, from: date, ending: ending,
                                                               id: id, usesOwnSessions: work.usesOwnSessions)
                }
                return try store.previewScheduledDropIn(slotID: slotID, person: person, startDate: date, ending: ending,
                                                       id: id, usesOwnSessions: work.usesOwnSessions)
            }
            guard !Task.isCancelled, work == request else { return }
            preview = plan
            loadedRequest = work
            loadError = nil
        } catch {
            guard !Task.isCancelled, work == request else { return }
            preview = nil
            loadedRequest = work
            loadError = recurringAttendeeError(error)
        }
    }

    private func useSchedule() {
        guard loadedRequest == request, let preview, preview.visits.contains(where: { $0.id == visitID })
        else { return }
        stage(preview)
        dismiss()
    }
}

struct PhoneRecurringAttendeesEditor: View {
    struct Staged {
        let plans: [ScheduledDropInPlan]
        @Binding var ending: Set<UUID>
    }

    let practice: PhonePractice
    let slot: StandingSlot
    let catalog: PhoneAttendeeCatalog
    var staged: Staged?
    let onEdit: (PhoneAttendeeEditReceipt) -> Void
    let didSave: () -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var plans: [ScheduledDropInPlan]?
    @State private var confirmingEnd: ScheduledDropInPlan?
    @State private var error: String?
    @State private var refreshing = false
    @State private var retry = 0

    var body: some View {
        NavigationStack {
            List {
                if let error {
                    Section {
                        Text(error).foregroundStyle(.orange)
                        Button("Try Again") { retry += 1 }
                    }
                }
                if let all = staged?.plans ?? plans {
                    let upcoming = all.filter { plan in
                        plan.schedule.stoppedBefore == nil && (staged?.ending.contains(plan.id) == true ||
                            plan.visits.contains(where: { $0.time.end > practice.now }))
                    }
                    Section {
                        if upcoming.isEmpty {
                            Text("No upcoming recurring attendees").foregroundStyle(.secondary)
                        }
                        ForEach(upcoming) { plan in
                            planRow(plan)
                        }
                    } header: {
                        Text(slot.displayName)
                    }
                } else if error == nil {
                    ProgressView("Loading plans")
                }
            }
            .navigationTitle("Recurring Attendees")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                        .keyboardShortcut(.defaultAction)
                }
            }
        }
        .task(id: retry) { if staged == nil { await load() } }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active && staged == nil { retry += 1 }
        }
        .alert("End recurring plan?", isPresented: Binding(
            get: { confirmingEnd != nil }, set: { if !$0 { confirmingEnd = nil } }
        ), presenting: confirmingEnd) { plan in
            Button("Cancel", role: .cancel) {}
            Button("End Plan", role: .destructive) { stop(plan) }
        } message: { plan in
            let name = catalog.name(plan.schedule.person)
            Text(staged == nil ? "Remove \(name) from planned visits from today onward." :
                "Saving Planned Attendees will remove \(name) from planned visits from today onward.")
        }
    }

    private func planRow(_ plan: ScheduledDropInPlan) -> some View {
        let upcoming = plan.visits.filter { $0.time.end > practice.now }
        let name = catalog.name(plan.schedule.person)
        return VStack(alignment: .leading, spacing: 6) {
            Text(name)
            if let staged, staged.ending.contains(plan.id) {
                Text("Ends when you save").foregroundStyle(.secondary)
                Button("Keep Plan") { staged.ending.remove(plan.id) }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Keep plan for \(name)")
            } else {
                if let next = upcoming.min(by: { $0.time.start < $1.time.start }) {
                    let format = Date.FormatStyle(calendar: practice.calendar, timeZone: practice.calendar.timeZone)
                    let nextTime = next.time.start.formatted(format.month(.abbreviated).day().hour().minute())
                    Text("\(upcoming.count) upcoming · Next \(nextTime)").foregroundStyle(.secondary)
                }
                Button("End Plan…", role: .destructive) { confirmingEnd = plan }
                    .buttonStyle(.borderless)
                    .disabled(refreshing || error != nil)
                    .accessibilityLabel("End plan for \(name)")
            }
        }
    }

    private func load() async {
        let seriesID = slot.seriesID
        let query = retry
        refreshing = true
        do {
            let loaded = try await practice.reader.read { try $0.scheduledDropInPlans(for: seriesID) }
            guard !Task.isCancelled, query == retry else { return }
            plans = loaded
            error = nil
            refreshing = false
        } catch {
            guard !Task.isCancelled, query == retry else { return }
            self.error = plans == nil ? "Couldn’t load recurring attendees." : "Recurring attendees may be out of date."
            refreshing = false
        }
    }

    private func stop(_ plan: ScheduledDropInPlan) {
        if let staged {
            staged.ending.insert(plan.id)
            return
        }
        guard error == nil, !refreshing else { return }
        do {
            let saved = try practice.store.endScheduledDropIn(plan)
            if saved != plan { onEdit(.recurring(plan.id, before: plan, after: saved)) }
            didSave()
            retry += 1
        } catch ScheduledDropInError.scheduleChanged {
            error = "The recurring plan changed. Review the latest dates before ending it."
        } catch {
            self.error = "Couldn’t end the recurring plan. Try again."
        }
    }
}

private func recurringAttendeeError(_ error: Error) -> String {
    switch error as? ScheduledDropInError {
    case .invalidDates: "Choose an end date on or after this visit."
    case .invalidVisitCount: "Enter a valid number of visits."
    case .alreadyRegular: "This client is already a regular attendee."
    case .groupChanged, .scheduleChanged: "The schedule changed. Reopen the attendee list to review the latest dates."
    case nil: "Couldn’t preview these dates. Try again."
    }
}
