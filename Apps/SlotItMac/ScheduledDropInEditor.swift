import SwiftUI
import SlotItDomain
import SlotItStore

struct PlannedAttendeesEditor: View {
    private enum AddMode { case once, recurring }

    private struct ScheduleDraft: Identifiable {
        let id = UUID()
        let person: DropInPerson
        var plan: ScheduledDropInPlan?
    }

    let practice: CalendarPractice
    let review: PlannedAttendeesReview

    @Environment(\.dismiss) private var dismiss
    @State private var away: Set<PlannedAttendeeID>
    @State private var oneTime: [PlannedDropIn]
    @State private var recurringChanges: [ScheduledDropInPlan] = []
    @State private var removedRecurring: Set<UUID>
    @State private var addMode = AddMode.once
    @State private var pickerFocusRequest = 0
    @State private var addedAttendeeIDs: [UUID] = []
    @State private var newestAttendeeID: UUID?
    @State private var scheduleDraft: ScheduleDraft?
    @State private var requestID = UUID()
    @State private var needsReload = false
    @State private var error: String?

    init(practice: CalendarPractice, review: PlannedAttendeesReview) {
        self.practice = practice
        self.review = review
        _away = State(initialValue: review.away)
        _oneTime = State(initialValue: review.oneTimeDropIns)
        _removedRecurring = State(initialValue: review.removedRecurring)
    }

    private var recurring: [PlannedDropIn] {
        review.recurringDropIns(staging: recurringChanges, removing: removedRecurring)
    }

    private var otherAttendees: [PlannedDropIn] {
        let people = PlannedDropIn.attendees(oneTime: oneTime, recurring: recurring, roster: review.group)
            .filter { !away.contains($0.attendeeID) }
        let added = Set(addedAttendeeIDs)
        let byID = Dictionary(uniqueKeysWithValues: people.map { ($0.id, $0) })
        return people.filter { !added.contains($0.id) } + addedAttendeeIDs.compactMap { byID[$0] }
    }

    private var hasChanges: Bool {
        away != review.away || oneTime != review.oneTimeDropIns ||
            removedRecurring != review.removedRecurring || !recurringChanges.isEmpty
    }

    private var dateFormat: Date.FormatStyle {
        Date.FormatStyle(calendar: practice.calendar, timeZone: review.time.zone)
            .weekday(.wide).month(.abbreviated).day().hour().minute()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Planned Attendees").font(.headline).accessibilityAddTraits(.isHeader)
                Text(review.group.name)
                    .lineLimit(1)
                    .foregroundStyle(.secondary)
                Text(review.time.start.formatted(dateFormat))
                    .fixedSize(horizontal: false, vertical: true)
                    .foregroundStyle(.secondary)
            }
            groupBox
            otherBox
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save Planned Attendees", action: save)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(needsReload || !hasChanges)
            }
        }
        .padding(22)
        .frame(width: 510)
        .sheet(item: $scheduleDraft, onDismiss: { pickerFocusRequest += 1 }) { draft in
            if let start = review.standingStart {
                ScheduledDropInEditor(practice: practice, slot: start.slot, start: start.date,
                                      person: draft.person, draft: draft.plan,
                                      original: review.recurringPlans.first { $0.id == draft.plan?.id }) { plan in
                    let wasVisible = otherAttendees.contains { $0.id == plan.id }
                    recurringChanges.removeAll { $0.id == plan.id }
                    recurringChanges.append(plan)
                    removedRecurring.remove(plan.id)
                    let attendee = PlannedDropIn(id: plan.id, person: plan.schedule.person).attendeeID
                    if away.remove(attendee) != nil {
                        oneTime.removeAll { $0.attendeeID == attendee }
                    }
                    if !wasVisible, otherAttendees.contains(where: { $0.id == plan.id }) {
                        showAddedAttendee(plan.id)
                    }
                }
            }
        }
        .saveError($error)
    }

    private var groupBox: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text("Name")
                    Spacer()
                    Text("Attending").frame(width: 76)
                }
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                .padding(.bottom, 5)
                Divider()
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(review.group.members) { member in
                            let name = practice.dropInName(.client(member.id))
                            HStack {
                                attendeeName(name, clientID: member.id)
                                Spacer()
                                Toggle("Attending: \(name)", isOn: expected(.client(member.id)))
                                    .labelsHidden()
                                    .toggleStyle(.checkbox)
                                    .frame(width: 76)
                            }
                            .frame(height: 30)
                            .overlay(alignment: .bottom) {
                                if member.id != review.group.members.last?.id { Divider() }
                            }
                        }
                    }
                }
                .frame(height: CGFloat(min(4, review.group.members.count)) * 30)
            }
        } label: {
            Text(isSoloVisit ? "Scheduled attendee" : "Group members").accessibilityAddTraits(.isHeader)
        }
    }

    private var isSoloVisit: Bool {
        switch review.target {
        case .booking(let appointment): appointment.group == nil
        case .proposal(let visit): visit.slot.group == nil
        }
    }

    private var otherBox: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("Other attendees").accessibilityAddTraits(.isHeader)
                Spacer()
                addButton(.once, title: "Add Attendee", icon: "plus")
                if review.standingStart != nil {
                    addButton(.recurring, title: "Add Recurring Attendee", icon: "repeat")
                }
            }
            .padding(.leading, 10)

            GroupBox {
                VStack(alignment: .leading, spacing: 8) {
                    otherAttendeesList(otherAttendees)
                    Divider()
                    Text(addMode == .recurring ? "Add recurring attendee" : "Add attendee")
                        .font(.subheadline.weight(.medium))
                    DropInPicker(practice: practice, clients: eligibleClients, autofocus: true,
                                 focusRequest: pickerFocusRequest) { person in
                        add(person, mode: addMode)
                    }
                }
            }
        }
    }

    private func otherAttendeesList(_ people: [PlannedDropIn]) -> some View {
        let guests = people.filter { $0.person == .guest }.map(\.id)
        let rowHeight: CGFloat = 34
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(people) { person in
                        let number = guests.firstIndex(of: person.id).map { $0 + 1 }
                        let name = number.flatMap { guests.count > 1 ? "Guest \($0)" : nil }
                            ?? practice.dropInName(person.person)
                        otherAttendeeRow(person, name: name)
                            .padding(.horizontal, 2)
                            .frame(height: rowHeight)
                            .overlay(alignment: .bottom) {
                                if person.id != people.last?.id { Divider() }
                            }
                            .id(person.id)
                    }
                }
            }
            .frame(height: 4 * rowHeight)
            .onChange(of: newestAttendeeID) {
                if let newestAttendeeID { proxy.scrollTo(newestAttendeeID, anchor: .bottom) }
            }
        }
    }

    private func addButton(_ mode: AddMode, title: String, icon: String) -> some View {
        Button {
            addMode = mode
            pickerFocusRequest += 1
        } label: {
            Label(title, systemImage: icon).labelStyle(.iconOnly)
        }
        .accessibilityLabel(title)
        .help(title)
    }

    private func otherAttendeeRow(_ person: PlannedDropIn, name: String) -> some View {
        let plan = recurringPlan(for: person.id)
        return HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 5) {
                    Text(name).lineLimit(1)
                    if case .client(let id) = person.person, let detail = practice.clientSidebarDetails[id] {
                        Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                if let plan {
                    Text(scheduleSummary(plan)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if case .client(let id) = person.person {
                VStack(alignment: .leading, spacing: 1) {
                    if practice.noChargeClientIDs.contains(id) {
                        Text("No Charge").font(.caption).foregroundStyle(.secondary)
                    } else if plan == nil {
                        Toggle("Use Own Sessions", isOn: Binding(get: { person.usesOwnSessions }, set: { enabled in
                            guard let index = oneTime.firstIndex(where: { $0.id == person.id }) else { return }
                            oneTime[index] = PlannedDropIn(id: person.id, person: person.person, usesOwnSessions: enabled)
                        }))
                        .toggleStyle(.checkbox)
                        .accessibilityLabel("Use Own Sessions for \(name)")
                    } else if person.usesOwnSessions {
                        Text("Use Own Sessions").font(.caption).foregroundStyle(.secondary)
                    }
                    if let shortage = personalShortage(for: person, plan: plan) {
                        sessionShortfallLabel(shortage)
                    }
                }
                .fixedSize(horizontal: true, vertical: false)
            }
            if let plan, plan.schedule.stoppedBefore == nil, review.standingStart != nil {
                Button { scheduleDraft = ScheduleDraft(person: person.person, plan: plan) } label: {
                    Label("Edit schedule for \(name)", systemImage: "calendar.badge.clock").labelStyle(.iconOnly)
                }
                .help("Edit Schedule")
            }
            Button {
                remove(person)
            } label: {
                Label("Remove \(name)", systemImage: "minus.circle").labelStyle(.iconOnly)
            }
            .help("Remove from this visit")
        }
        .controlSize(.small)
    }

    private func personalShortage(for person: PlannedDropIn, plan: ScheduledDropInPlan?) -> Int? {
        guard person.usesOwnSessions, case .client(let id) = person.person, !practice.noChargeClientIDs.contains(id) else { return nil }
        let date = review.standingStart.map { AppointmentTime.dayKey($0.date, in: practice.calendar) } ?? review.time.civilDate
        let durations = plan?.visits.filter { $0.occurrenceDate >= date }.map { $0.time.duration } ?? [review.time.duration]
        let count = practice.personalSessionShortfall(clientID: id, durations: durations)
        return count > 0 ? count : nil
    }

    private func attendeeName(_ name: String, clientID: UUID) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(name).lineLimit(1)
            if let detail = practice.clientSidebarDetails[clientID] {
                Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var eligibleClients: [Client] {
        let present = Set(review.group.members.map(\.id) + otherAttendees.compactMap {
            if case .client(let id) = $0.person { return id }
            return nil
        })
        return practice.clients.filter { $0.isActive(on: review.time.civilDate) && !present.contains($0.id) }
    }

    private func recurringPlan(for id: UUID) -> ScheduledDropInPlan? {
        recurringChanges.first { $0.id == id } ?? review.recurringPlans.first { $0.id == id }
    }

    private func scheduleSummary(_ plan: ScheduledDropInPlan) -> String {
        let date = review.standingStart.map { AppointmentTime.dayKey($0.date, in: practice.calendar) } ?? review.time.civilDate
        let count = plan.visits.count { $0.occurrenceDate >= date }
        return count == 1 ? "Recurring · 1 visit from here" : "Recurring · \(count) visits from here"
    }

    private func expected(_ id: PlannedAttendeeID) -> Binding<Bool> {
        Binding { !away.contains(id) } set: { expected in
            if expected { away.remove(id) } else { away.insert(id) }
        }
    }

    private func add(_ person: DropInPerson, mode: AddMode) {
        if mode == .recurring {
            let existing: ScheduledDropInPlan?
            if case .client = person {
                existing = (recurringChanges + review.recurringPlans).first {
                    $0.schedule.person == person && $0.schedule.stoppedBefore == nil
                }
            } else { existing = nil }
            scheduleDraft = ScheduleDraft(person: person, plan: existing)
        } else if case .client(let id) = person,
                  let existing = (oneTime + recurring).first(where: { $0.person == person }) {
            away.remove(.client(id))
            showAddedAttendee(existing.id)
        } else {
            let attendee = PlannedDropIn(person: person)
            oneTime.append(attendee)
            showAddedAttendee(attendee.id)
        }
    }

    private func showAddedAttendee(_ id: UUID) {
        addedAttendeeIDs.removeAll { $0 == id }
        addedAttendeeIDs.append(id)
        newestAttendeeID = id
    }

    private func remove(_ person: PlannedDropIn) {
        oneTime.removeAll { $0.attendeeID == person.attendeeID }
        removedRecurring.formUnion(recurring.filter { $0.attendeeID == person.attendeeID }.map(\.id))
        away.remove(person.attendeeID)
        addedAttendeeIDs.removeAll { $0 == person.id }
        if newestAttendeeID == person.id { newestAttendeeID = nil }
    }

    private func save() {
        do {
            try practice.store.savePlannedAttendees(away, oneTimeDropIns: oneTime, recurringChanges: recurringChanges,
                                                    removedRecurring: removedRecurring, review: review, id: requestID)
            practice.visitPlanningChanged()
            dismiss()
        } catch PlannedAttendeesError.visitChanged {
            needsReload = true
            error = "The visit or its attendees changed. Reopen Planned Attendees to see the latest list."
        } catch ScheduledDropInError.scheduleChanged {
            needsReload = true
            error = "The weekly schedule changed. Reopen Planned Attendees to review the dates."
        } catch BookingError.visitHasRecordedOutcome {
            needsReload = true
            error = "Attendance has already been recorded for this visit."
        } catch {
            self.error = "SlotIt couldn’t save the planned attendees. Review the list and try again."
        }
    }
}

struct ScheduledDropInEditor: View {
    private enum EndKind: Hashable { case count, date }

    let practice: CalendarPractice
    let slot: StandingSlot
    let original: ScheduledDropInPlan?
    var stage: ((ScheduledDropInPlan) -> Void)?

    @Environment(\.dismiss) private var dismiss
    @State private var person: DropInPerson?
    @State private var endKind: EndKind
    @State private var start: Date
    @State private var end: Date
    @State private var count: String
    @State private var usesOwnSessions: Bool
    @State private var plan: ScheduledDropInPlan?
    @State private var notice: String?
    @State private var error: String?
    @State private var requestID: UUID

    init(practice: CalendarPractice, slot: StandingSlot, start: Date, person: DropInPerson? = nil,
         draft: ScheduledDropInPlan? = nil, original: ScheduledDropInPlan? = nil,
         stage: ((ScheduledDropInPlan) -> Void)? = nil) {
        self.practice = practice
        self.slot = slot
        self.original = original
        self.stage = stage
        _person = State(initialValue: person)
        _start = State(initialValue: start)
        let date = AppointmentTime.dayKey(start, in: practice.calendar)
        _usesOwnSessions = State(initialValue: draft?.usesOwnSessions(on: date) ?? false)
        switch draft?.ending(from: date) ?? .visits(1) {
        case .visits(let visits):
            _endKind = State(initialValue: .count)
            _count = State(initialValue: String(visits))
            _end = State(initialValue: start)
        case .through(let day):
            _endKind = State(initialValue: .date)
            _count = State(initialValue: "1")
            _end = State(initialValue: (try? AppointmentTime(civilDate: day, minuteOfDay: 720,
                                                           zone: slot.firstTime.zone, duration: 1).start) ?? start)
        }
        _requestID = State(initialValue: original == nil ? (draft?.id ?? UUID()) : UUID())
    }

    private var ending: ScheduledDropIn.Ending? {
        if endKind == .date { return .through(AppointmentTime.dayKey(end, in: practice.calendar)) }
        return Int(count.trimmingCharacters(in: .whitespaces)).flatMap { $0 > 0 ? .visits($0) : nil }
    }

    private var dateFormat: Date.FormatStyle {
        Date.FormatStyle(calendar: practice.calendar, timeZone: practice.store.timeZone)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(original != nil ? "Edit Attendee Schedule" : "Plan Recurring Drop-in")
                    .font(.headline).accessibilityAddTraits(.isHeader)
                let weekly = slot.firstTime.start.formatted(dateFormat.weekday(.wide).hour().minute())
                Text("\(slot.displayName) · \(weekly)").foregroundStyle(.secondary)
            }
            if let person {
                HStack {
                    Text(practice.dropInName(person)).font(.subheadline.weight(.semibold))
                    Spacer()
                    if stage == nil { Button("Choose Another…") { self.person = nil } }
                }
                GroupBox {
                    Form {
                        if stage == nil {
                            DatePicker("Start date", selection: $start, displayedComponents: .date)
                                .accessibilityLabel("Start date")
                        } else {
                            LabeledContent(original == nil ? "Starts" : "Changes start",
                                           value: start.formatted(dateFormat.month(.abbreviated).day().year()))
                        }
                        Picker("End after", selection: $endKind) {
                            Text("Number of visits").tag(EndKind.count)
                            Text("End date").tag(EndKind.date)
                        }
                        .pickerStyle(.segmented)
                        if endKind == .count {
                            TextField("Number of visits", text: $count)
                                .accessibilityLabel("Number of visits")
                        } else {
                            DatePicker("End date", selection: $end, in: start..., displayedComponents: .date)
                                .accessibilityLabel("End date")
                        }
                    }
                }
                if case .client(let id) = person {
                    if practice.noChargeClientIDs.contains(id) {
                        Text("No Charge").font(.callout).foregroundStyle(.secondary)
                    } else {
                        Toggle("Use Own Sessions", isOn: $usesOwnSessions).toggleStyle(.checkbox)
                        if usesOwnSessions, let plan {
                            let shortage = practice.personalSessionShortfall(clientID: id, durations: plan.visits.map { $0.time.duration })
                            if shortage > 0 { sessionShortfallLabel(shortage) }
                        }
                    }
                }
                if let notice { Text(notice).foregroundStyle(.secondary) }
                if let plan { previewDates(plan) }
            } else {
                let members = Set(slot.participantIDs)
                DropInPicker(practice: practice, clients: practice.clients.filter { !members.contains($0.id) },
                             autofocus: true) { person = $0 }
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                if person != nil {
                    Button(stage == nil ? "Save Drop-in" : "Use Schedule", action: save)
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                        .disabled(plan?.visits.isEmpty != false)
                }
            }
        }
        .padding(22)
        .frame(width: 446)
        .environment(\.calendar, practice.calendar)
        .environment(\.timeZone, practice.store.timeZone)
        .task { reload() }
        .onChange(of: person) {
            if stage == nil { usesOwnSessions = false }
            reload()
        }
        .onChange(of: usesOwnSessions) { reload() }
        .onChange(of: start) {
            if end < start { end = start }
            reload()
        }
        .onChange(of: ending) { reload() }
        .saveError($error)
    }

    @ViewBuilder
    private func previewDates(_ plan: ScheduledDropInPlan) -> some View {
        if plan.visits.isEmpty {
            Text("No visits fall within these dates.").foregroundStyle(.secondary)
        } else {
            if case .visits(let requested) = ending, plan.visits.count < requested {
                Text("Only \(plan.visits.count) visits are available on this schedule.").foregroundStyle(.secondary)
            }
            GroupBox {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 5) {
                        ForEach(plan.visits.sorted { $0.time.start < $1.time.start }) { visit in
                            Text(visit.time.start.formatted(dateFormat.weekday(.abbreviated).month(.abbreviated)
                                .day().hour().minute()))
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(height: min(105, CGFloat(plan.visits.count) * 23))
                .accessibilityLabel("Affected visits")
            } label: {
                Text(plan.visits.count == 1 ? "1 planned visit" : "\(plan.visits.count) planned visits")
                    .accessibilityAddTraits(.isHeader)
            }
        }
    }

    private func reload() {
        plan = nil
        notice = nil
        guard let person else { return }
        guard let ending else {
            notice = "Enter a whole number of visits greater than zero."
            return
        }
        let date = AppointmentTime.dayKey(start, in: practice.calendar)
        do {
            if let original {
                plan = try practice.store.previewScheduledDropInEdit(original, from: date, ending: ending, id: requestID,
                                                                     usesOwnSessions: usesOwnSessions)
            } else {
                plan = try practice.store.previewScheduledDropIn(slotID: slot.id, person: person,
                    startDate: date, ending: ending, id: requestID, usesOwnSessions: usesOwnSessions)
            }
        } catch ScheduledDropInError.alreadyRegular {
            notice = "This client is already on the group’s regular roster."
        } catch ScheduledDropInError.scheduleChanged {
            notice = "The plan changed. Close this editor and reopen the attendee list."
        } catch {
            notice = "SlotIt couldn’t preview the drop-in. Check the dates and try again."
        }
    }

    private func save() {
        guard let plan else { return }
        if let stage {
            stage(plan)
            dismiss()
            return
        }
        do {
            try practice.store.saveScheduledDropIn(plan)
            practice.visitPlanningChanged()
            dismiss()
        } catch ScheduledDropInError.scheduleChanged {
            reload()
            if self.plan != nil { notice = "The schedule changed. Review the updated dates before saving." }
        } catch {
            self.error = "SlotIt couldn’t save the drop-in. Try again."
        }
    }
}

private func sessionShortfallLabel(_ count: Int) -> some View {
    Label(count == 1 ? "1 session short" : "\(count) sessions short", systemImage: "exclamationmark.triangle")
        .font(.caption.weight(.medium))
        .foregroundStyle(.orange)
}

private struct DropInPicker: View {
    let practice: CalendarPractice
    let clients: [Client]
    var autofocus = false
    var focusRequest: Int? = nil
    let select: (DropInPerson) -> Void

    @State private var query = ""
    @FocusState private var searchFocused: Bool

    var body: some View {
        let details = practice.clientSidebarDetails
        let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches = clients.filter {
            search.isEmpty || $0.matchesName(search) || details[$0.id]?.localizedStandardContains(search) == true
        }
        let noMatch = matches.isEmpty && !search.isEmpty && !"Guest".localizedStandardContains(search)
        let visibleClientRows = focusRequest != nil ? 3 : min(4, max(matches.count, noMatch ? 1 : 0))
        VStack(alignment: .leading, spacing: 5) {
            TextField("Search attendees", text: $query)
                .focused($searchFocused)
                .onSubmit {
                    if matches.count == 1, let match = matches.first { choose(.client(match.id)) }
                    else if !search.isEmpty, "Guest".localizedStandardContains(search), matches.isEmpty { choose(.guest) }
                }
            Button { choose(.guest) } label: {
                Label("Guest", systemImage: "person.badge.plus")
                    .fontWeight(.medium)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 5)
                    .frame(height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        Color.clear.frame(height: 0).id("Top")
                        if noMatch {
                            Text("No matching clients").font(.caption).foregroundStyle(.secondary)
                                .padding(5)
                        }
                        ForEach(matches) { client in
                            Button { choose(.client(client.id)) } label: {
                                HStack {
                                    Text(client.name)
                                    if let detail = details[client.id] {
                                        Text(detail).font(.caption).foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                }
                                .padding(.horizontal, 5)
                                .frame(height: 24)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .frame(height: CGFloat(visibleClientRows) * 24)
                .onChange(of: query) { proxy.scrollTo("Top", anchor: .top) }
            }
        }
        .task(id: focusRequest) {
            await Task.yield()
            if autofocus && !Task.isCancelled { searchFocused = true }
        }
    }

    private func choose(_ person: DropInPerson) {
        if focusRequest != nil {
            query = ""
            searchFocused = true
        }
        select(person)
    }
}

struct ScheduledDropInManagement: View {
    let practice: CalendarPractice
    let slot: StandingSlot

    @Environment(\.dismiss) private var dismiss
    @State private var plans: [ScheduledDropInPlan] = []
    @State private var ending: ScheduledDropIn?
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Recurring Drop-ins").font(.headline).accessibilityAddTraits(.isHeader)
            Text(slot.displayName).foregroundStyle(.secondary)
            if plans.isEmpty {
                Text("No upcoming drop-ins").foregroundStyle(.secondary)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(plans) { plan in
                            let upcoming = plan.visits.filter { $0.time.end > .now }
                            HStack {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(practice.dropInName(plan.schedule.person)).fontWeight(.medium)
                                    if let next = upcoming.min(by: { $0.time.start < $1.time.start }) {
                                        let style = Date.FormatStyle(calendar: practice.calendar, timeZone: practice.store.timeZone)
                                            .month(.abbreviated).day().hour().minute()
                                        Text("\(upcoming.count) upcoming · Next \(next.time.start.formatted(style))")
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                Spacer()
                                Button("End Drop-in…") { ending = plan.schedule }
                            }
                        }
                    }
                    .padding(4)
                }
                .frame(height: min(190, CGFloat(plans.count) * 54))
            }
            HStack {
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(22)
        .frame(width: 450)
        .task { reload() }
        .alert("End Recurring Drop-in?", isPresented: Binding(
            get: { ending != nil }, set: { if !$0 { ending = nil } }
        ), presenting: ending) { schedule in
            Button("Cancel", role: .cancel) {}
            Button("End Drop-in", role: .destructive) { stop(schedule) }
        } message: { schedule in
            Text("Remove \(practice.dropInName(schedule.person)) from today’s and later planned visits.")
        }
        .saveError($error)
    }

    private func reload() {
        do {
            plans = try practice.store.scheduledDropInPlans(for: slot.seriesID).filter {
                $0.schedule.stoppedBefore == nil && $0.visits.contains { $0.time.end > .now }
            }
        } catch {
            self.error = "SlotIt couldn’t load the recurring drop-ins. Try again."
        }
    }

    private func stop(_ schedule: ScheduledDropIn) {
        do {
            try practice.store.endScheduledDropIn(schedule)
            practice.visitPlanningChanged()
            reload()
        } catch {
            self.error = "SlotIt couldn’t end the drop-in. Try again."
        }
    }
}
