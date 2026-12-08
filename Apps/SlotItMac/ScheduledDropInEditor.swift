import SwiftUI
import SlotItDomain
import SlotItStore

enum PlannedAttendeesSheet: Identifiable {
    case visit(PlannedAttendeesReview)
    case recurring(StandingSlot)

    var id: UUID {
        switch self {
        case .visit(let review): review.id
        case .recurring(let slot): slot.id
        }
    }

    static func canOpen(for time: AppointmentTime, recurringSlot: StandingSlot?, outcome: VisitAttendance?) -> Bool {
        if let recurringSlot { return outcome == nil || recurringSlot.deletedOn == nil }
        return outcome == nil && time.end > .now
    }

    @MainActor
    static func open(_ target: PlannedAttendeesTarget, recurringSlot: StandingSlot?, practice: CalendarPractice) throws -> Self {
        do {
            return .visit(try practice.store.reviewPlannedAttendees(for: target))
        } catch BookingError.visitHasRecordedOutcome {
            guard let recurringSlot, recurringSlot.deletedOn == nil else { throw BookingError.visitHasRecordedOutcome }
            return .recurring(recurringSlot)
        }
    }

    @MainActor
    func makeDraft() -> PlannedAttendeesDraft? {
        if case .visit(let review) = self { return PlannedAttendeesDraft(review: review) }
        return nil
    }

    @MainActor @ViewBuilder
    func content(practice: CalendarPractice, draft: PlannedAttendeesDraft?,
                 viewPerson: @escaping (UUID) -> Void, viewGroup: @escaping (UUID) -> Void) -> some View {
        switch self {
        case .visit(let review):
            if let draft {
                PlannedAttendeesEditor(practice: practice, review: review, draft: draft,
                                       viewPerson: viewPerson, viewGroup: viewGroup)
            }
        case .recurring(let slot): RecurringAttendeesEditor(practice: practice, slot: slot)
        }
    }
}

@Observable @MainActor
final class PlannedAttendeesDraft {
    var away: Set<PlannedAttendeeID>
    var oneTime: [PlannedDropIn]
    var recurringChanges: [ScheduledDropInPlan] = []
    var removedRecurring: Set<UUID>
    var endingRecurring: Set<UUID> = []
    var addedAttendeeIDs: [UUID] = []
    let requestID = UUID()
    var needsReload = false

    init(review: PlannedAttendeesReview) {
        away = review.away
        oneTime = review.oneTimeDropIns
        removedRecurring = review.removedRecurring
    }
}

private struct PlannedAttendeesEditor: View {
    private enum AddMode { case once, recurring }

    private struct ScheduleDraft: Identifiable {
        let id = UUID()
        let person: DropInPerson
        var plan: ScheduledDropInPlan?
    }

    let practice: CalendarPractice
    let review: PlannedAttendeesReview
    @Bindable var draft: PlannedAttendeesDraft
    let viewPerson: (UUID) -> Void
    let viewGroup: (UUID) -> Void

    @Environment(\.dismiss) private var dismiss
    #if (DEBUG && SLOTIT_DEVELOPMENT_SYNC) || SLOTIT_CUSTOMER_SYNC
    @Environment(DevelopmentSyncHost.self) private var developmentSync: DevelopmentSyncHost?
    #endif
    @State private var addMode = AddMode.once
    @State private var pickerFocusRequest = 0
    @State private var newestAttendeeID: UUID?
    @State private var scheduleDraft: ScheduleDraft?
    @State private var showsRecurring = false
    @State private var error: String?

    private var recurring: [PlannedDropIn] {
        let today = AppointmentTime.dayKey(.now, in: practice.calendar)
        let endedHere = review.time.civilDate >= today ? draft.endingRecurring : []
        return review.recurringDropIns(staging: activeRecurringChanges, removing: draft.removedRecurring.union(endedHere))
    }

    private var activeRecurringChanges: [ScheduledDropInPlan] {
        draft.recurringChanges.filter { !draft.endingRecurring.contains($0.id) }
    }

    private var savedPlansToEnd: Set<UUID> {
        draft.endingRecurring.intersection(review.recurringPlans.map(\.id))
    }

    private var occurrenceRemovals: Set<UUID> {
        let discardedPlans = draft.endingRecurring.subtracting(savedPlansToEnd)
        return draft.removedRecurring.subtracting(discardedPlans)
    }

    private var draftPlans: [ScheduledDropInPlan] {
        let editedIDs = Set(draft.recurringChanges.map(\.id))
        return review.recurringPlans.filter { !editedIDs.contains($0.id) } + draft.recurringChanges
    }

    private var otherAttendees: [PlannedDropIn] {
        let people = PlannedDropIn.attendees(oneTime: draft.oneTime, recurring: recurring, roster: review.group)
            .filter { !draft.away.contains($0.attendeeID) }
        let added = Set(draft.addedAttendeeIDs)
        let byID = Dictionary(uniqueKeysWithValues: people.map { ($0.id, $0) })
        return people.filter { !added.contains($0.id) } + draft.addedAttendeeIDs.compactMap { byID[$0] }
    }

    private var hasChanges: Bool {
        draft.away != review.away || draft.oneTime != review.oneTimeDropIns ||
            occurrenceRemovals != review.removedRecurring || !activeRecurringChanges.isEmpty || !savedPlansToEnd.isEmpty
    }

    private var dateFormat: Date.FormatStyle {
        Date.FormatStyle(calendar: practice.calendar, timeZone: review.time.zone)
            .weekday(.wide).month(.abbreviated).day().hour().minute()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Planned Attendees").font(.headline).accessibilityAddTraits(.isHeader)
                if isSoloVisit {
                    Text(review.group.name).lineLimit(1).foregroundStyle(.secondary)
                } else {
                    Button(review.group.name) { viewGroup(review.group.id) }
                        .buttonStyle(.link)
                        .contextMenu {
                            Button("View Group") { viewGroup(review.group.id) }
                        }
                }
                Text(review.time.start.formatted(dateFormat))
                    .fixedSize(horizontal: false, vertical: true)
                    .foregroundStyle(.secondary)
            }
            groupBox
            otherBox
            HStack {
                if review.standingStart != nil {
                    Button("Recurring Attendees…") { showsRecurring = true }
                }
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save Planned Attendees", action: save)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(draft.needsReload || !hasChanges)
            }
        }
        .padding(22)
        .frame(width: 510)
        .sheet(isPresented: $showsRecurring, onDismiss: { pickerFocusRequest += 1 }) {
            if let start = review.standingStart {
                RecurringAttendeesEditor(practice: practice, slot: start.slot,
                    draft: .init(plans: draftPlans, ending: $draft.endingRecurring))
            }
        }
        .sheet(item: $scheduleDraft, onDismiss: { pickerFocusRequest += 1 }) { schedule in
            if let start = review.standingStart {
                ScheduledDropInEditor(practice: practice, slot: start.slot, start: start.date,
                                      person: schedule.person, draft: schedule.plan,
                                      original: review.recurringPlans.first { $0.id == schedule.plan?.id }) { plan in
                    let wasVisible = otherAttendees.contains { $0.id == plan.id }
                    draft.recurringChanges.removeAll { $0.id == plan.id }
                    draft.recurringChanges.append(plan)
                    draft.removedRecurring.remove(plan.id)
                    let attendee = PlannedDropIn(id: plan.id, person: plan.schedule.person).attendeeID
                    if draft.away.remove(attendee) != nil {
                        draft.oneTime.removeAll { $0.attendeeID == attendee }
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
                            .contextMenu { viewPersonAction(member.id) }
                            .accessibilityAction(named: Text("View \(name)")) { viewPerson(member.id) }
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
                    DropInPicker(practice: practice, clients: eligibleClients,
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
            if practice.tracksPayments, case .client(let id) = person.person {
                VStack(alignment: .leading, spacing: 1) {
                    if practice.noChargeClientIDs.contains(id) {
                        Text("No Charge").font(.caption).foregroundStyle(.secondary)
                    } else if plan == nil {
                        Toggle("Charge Self", isOn: Binding(get: { person.usesOwnSessions }, set: { enabled in
                            guard let index = draft.oneTime.firstIndex(where: { $0.id == person.id }) else { return }
                            draft.oneTime[index] = PlannedDropIn(id: person.id, person: person.person, usesOwnSessions: enabled)
                        }))
                        .toggleStyle(.checkbox)
                        .accessibilityLabel("Charge Self for \(name)")
                    } else if person.usesOwnSessions {
                        Text("Charge Self").font(.caption).foregroundStyle(.secondary)
                    }
                    if let shortage = personalShortage(for: person, plan: plan) {
                        sessionShortfallLabel(shortage)
                    }
                }
                .fixedSize(horizontal: true, vertical: false)
            }
            if let plan, plan.schedule.stoppedBefore == nil, !draft.endingRecurring.contains(plan.id), review.standingStart != nil {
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
        .contextMenu {
            if case .client(let id) = person.person { viewPersonAction(id) }
        }
    }

    private func viewPersonAction(_ id: UUID) -> some View {
        Button("View") { viewPerson(id) }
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
        draft.recurringChanges.first { $0.id == id } ?? review.recurringPlans.first { $0.id == id }
    }

    private func scheduleSummary(_ plan: ScheduledDropInPlan) -> String {
        let date = review.standingStart.map { AppointmentTime.dayKey($0.date, in: practice.calendar) } ?? review.time.civilDate
        let count = plan.visits.count { $0.occurrenceDate >= date }
        return count == 1 ? "Recurring · 1 visit from here" : "Recurring · \(count) visits from here"
    }

    private func expected(_ id: PlannedAttendeeID) -> Binding<Bool> {
        Binding { !draft.away.contains(id) } set: { expected in
            if expected { draft.away.remove(id) } else { draft.away.insert(id) }
        }
    }

    private func add(_ person: DropInPerson, mode: AddMode) {
        if mode == .recurring {
            let existing: ScheduledDropInPlan?
            if case .client = person {
                existing = draftPlans.first {
                    $0.schedule.person == person && $0.schedule.stoppedBefore == nil &&
                        !draft.endingRecurring.contains($0.id) && $0.visits.contains { $0.id == review.id }
                }
            } else { existing = nil }
            scheduleDraft = ScheduleDraft(person: person, plan: existing)
        } else if case .client(let id) = person,
                  let existing = (draft.oneTime + recurring).first(where: { $0.person == person }) {
            draft.away.remove(.client(id))
            showAddedAttendee(existing.id)
        } else {
            let attendee = PlannedDropIn(person: person)
            draft.oneTime.append(attendee)
            showAddedAttendee(attendee.id)
        }
    }

    private func showAddedAttendee(_ id: UUID) {
        draft.addedAttendeeIDs.removeAll { $0 == id }
        draft.addedAttendeeIDs.append(id)
        newestAttendeeID = id
    }

    private func remove(_ person: PlannedDropIn) {
        draft.oneTime.removeAll { $0.attendeeID == person.attendeeID }
        draft.removedRecurring.formUnion(recurring.filter { $0.attendeeID == person.attendeeID }.map(\.id))
        draft.away.remove(person.attendeeID)
        draft.addedAttendeeIDs.removeAll { $0 == person.id }
        if newestAttendeeID == person.id { newestAttendeeID = nil }
    }

    private func save() {
        do {
            #if (DEBUG && SLOTIT_DEVELOPMENT_SYNC) || SLOTIT_CUSTOMER_SYNC
            if let developmentSync, DevelopmentSyncHost.includesScopedRecurringPlanRoots,
               let plan = scopedRecurringGuest {
                guard let access = developmentSync.access, let binding = developmentSync.cachedBinding,
                      developmentSync.session.canPresentLocalReview(in: practice.store, binding: binding, access: access)
                else { throw PracticeSyncError.headChanged }
                try developmentSync.session.verifyLocalAccess(access)
                try practice.store.saveScopedRecurringGuest(plan, for: binding)
                practice.visitPlanningChanged()
                developmentSync.localEditCommitted()
                dismiss()
                return
            }
            #endif
            let storedAttendees = PlannedDropIn.attendees(oneTime: draft.oneTime, recurring: recurring, roster: review.group)
            let validIDs = Set(review.group.members.map { PlannedAttendeeID.client($0.id) } + storedAttendees.map(\.attendeeID))
            let history = try practice.store.savePlannedAttendees(draft.away.intersection(validIDs), oneTimeDropIns: draft.oneTime,
                recurringChanges: activeRecurringChanges, removedRecurring: occurrenceRemovals,
                endingRecurring: savedPlansToEnd, review: review, id: draft.requestID)
            if let history {
                practice.registerSessionEdit("Edit Planned Attendees", resource: .attendees(review.id),
                    before: history.before, after: history.after) { practice, target, expected in
                    do {
                        let restored = try practice.store.restorePlannedAttendees(target, ifCurrent: expected)
                        practice.visitPlanningChanged()
                        return restored
                    } catch PlannedAttendeesError.visitChanged {
                        throw SavedBookingEditError.changed
                    }
                }
            }
            practice.visitPlanningChanged()
            dismiss()
        } catch PlannedAttendeesError.visitChanged {
            draft.needsReload = true
            error = "The visit or its attendees changed. Reopen Planned Attendees to see the latest list."
        } catch ScheduledDropInError.scheduleChanged {
            draft.needsReload = true
            error = "The repeating schedule changed. Reopen Planned Attendees to review the dates."
        } catch BookingError.visitHasRecordedOutcome {
            draft.needsReload = true
            error = "Attendance has already been recorded for this visit."
        } catch {
            self.error = "SlotIt couldn’t save the planned attendees. Review the list and try again."
        }
    }

    #if (DEBUG && SLOTIT_DEVELOPMENT_SYNC) || SLOTIT_CUSTOMER_SYNC
    private var scopedRecurringGuest: ScheduledDropInPlan? {
        guard activeRecurringChanges.count == 1, let plan = activeRecurringChanges.first,
              plan.schedule.person == .guest, plan.schedule.soloHostID != nil,
              !review.recurringPlans.contains(where: { $0.id == plan.id }),
              draft.away == review.away, draft.oneTime == review.oneTimeDropIns,
              occurrenceRemovals == review.removedRecurring, savedPlansToEnd.isEmpty else { return nil }
        return plan
    }
    #endif
}

private struct ScheduledDropInEditor: View {
    private enum EndKind: Hashable { case count, date }

    let practice: CalendarPractice
    let slot: StandingSlot
    let start: Date
    let person: DropInPerson
    let original: ScheduledDropInPlan?
    let stage: (ScheduledDropInPlan) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var endKind: EndKind
    @State private var end: Date
    @State private var count: String
    @State private var usesOwnSessions: Bool
    @State private var plan: ScheduledDropInPlan?
    @State private var notice: String?
    @State private var requestID: UUID

    init(practice: CalendarPractice, slot: StandingSlot, start: Date, person: DropInPerson,
         draft: ScheduledDropInPlan?, original: ScheduledDropInPlan?,
         stage: @escaping (ScheduledDropInPlan) -> Void) {
        self.practice = practice
        self.slot = slot
        self.start = start
        self.person = person
        self.original = original
        self.stage = stage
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
                Text(original != nil ? "Edit Attendee Schedule" : "Plan Recurring Attendee")
                    .font(.headline).accessibilityAddTraits(.isHeader)
                let pattern = slot.recurrence.label(for: slot.firstTime.start, calendar: practice.calendar)
                let time = slot.firstTime.start.formatted(dateFormat.hour().minute())
                Text("\(slot.displayName) · \(pattern) · \(time)").foregroundStyle(.secondary)
            }
            Text(practice.dropInName(person)).font(.subheadline.weight(.semibold))
            GroupBox {
                Form {
                    LabeledContent(original == nil ? "Starts" : "Changes start",
                                   value: start.formatted(dateFormat.month(.abbreviated).day().year()))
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
            if practice.tracksPayments, case .client(let id) = person {
                if practice.noChargeClientIDs.contains(id) {
                    Text("No Charge").font(.callout).foregroundStyle(.secondary)
                } else {
                    Toggle("Charge Self", isOn: $usesOwnSessions).toggleStyle(.checkbox)
                    if usesOwnSessions, let plan {
                        let shortage = practice.personalSessionShortfall(clientID: id, durations: plan.visits.map { $0.time.duration })
                        if shortage > 0 { sessionShortfallLabel(shortage) }
                    }
                }
            }
            if let notice { Text(notice).foregroundStyle(.secondary) }
            if let plan { previewDates(plan) }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Use Schedule") {
                    guard let plan else { return }
                    stage(plan)
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(plan?.visits.isEmpty != false)
            }
        }
        .padding(22)
        .frame(width: 446)
        .environment(\.calendar, practice.calendar)
        .environment(\.timeZone, practice.store.timeZone)
        .task { reload() }
        .onChange(of: usesOwnSessions) { reload() }
        .onChange(of: ending) { reload() }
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
            notice = "SlotIt couldn’t preview the visits. Check the dates and try again."
        }
    }
}

private func sessionShortfallLabel(_ count: Int) -> some View {
    Label(count == 1 ? "1 session short" : "\(count) sessions short", systemImage: "exclamationmark.triangle")
        .font(.caption.weight(.medium))
        .foregroundStyle(.orange)
}

struct DropInPicker: View {
    let practice: CalendarPractice
    let clients: [Client]
    var focusRequest = 0
    var allowsGuest = true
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
            .disabled(!allowsGuest)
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
                .frame(height: 72)
                .onChange(of: query) { proxy.scrollTo("Top", anchor: .top) }
            }
        }
        .task(id: focusRequest) {
            await Task.yield()
            if !Task.isCancelled { searchFocused = true }
        }
    }

    private func choose(_ person: DropInPerson) {
        guard person != .guest || allowsGuest else { return }
        query = ""
        searchFocused = true
        select(person)
    }
}

private struct RecurringAttendeesEditor: View {
    struct Draft {
        let plans: [ScheduledDropInPlan]
        @Binding var ending: Set<UUID>
    }

    let practice: CalendarPractice
    let slot: StandingSlot
    var draft: Draft? = nil

    @Environment(\.dismiss) private var dismiss
    @State private var plans: [ScheduledDropInPlan] = []
    @State private var confirmingEnd: ScheduledDropInPlan?
    @State private var error: String?

    var body: some View {
        let upcoming = (draft?.plans ?? plans).filter { plan in
            plan.schedule.stoppedBefore == nil && (draft?.ending.contains(plan.id) == true ||
                plan.visits.contains { $0.time.end > .now })
        }
        VStack(alignment: .leading, spacing: 12) {
            Text(draft == nil ? "Planned Attendees" : "Recurring Attendees")
                .font(.headline).accessibilityAddTraits(.isHeader)
            Text(slot.displayName).foregroundStyle(.secondary)
            if upcoming.isEmpty {
                Text("No upcoming recurring attendees").foregroundStyle(.secondary)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(upcoming) { plan in
                            planRow(plan)
                        }
                    }
                    .padding(4)
                }
                .frame(height: min(190, CGFloat(upcoming.count) * 54))
            }
            HStack {
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(22)
        .frame(width: 450)
        .task { if draft == nil { reload() } }
        .alert("End Recurring Plan?", isPresented: Binding(
            get: { confirmingEnd != nil }, set: { if !$0 { confirmingEnd = nil } }
        ), presenting: confirmingEnd) { plan in
            Button("Cancel", role: .cancel) {}
            Button("End Plan", role: .destructive) { stop(plan) }
        } message: { plan in
            Text("Remove \(practice.dropInName(plan.schedule.person)) from planned visits from today onward.")
        }
        .saveError($error)
    }

    private func planRow(_ plan: ScheduledDropInPlan) -> some View {
        let upcoming = plan.visits.filter { $0.time.end > .now }
        let staged = draft?.ending.contains(plan.id) == true
        let name = practice.dropInName(plan.schedule.person)
        return HStack {
            VStack(alignment: .leading, spacing: 4) {
                Text(name).fontWeight(.medium)
                if staged {
                    Text("Ends when you save").foregroundStyle(.secondary)
                } else if let next = upcoming.min(by: { $0.time.start < $1.time.start }) {
                    let style = Date.FormatStyle(calendar: practice.calendar, timeZone: practice.store.timeZone)
                        .month(.abbreviated).day().hour().minute()
                    Text("\(upcoming.count) upcoming · Next \(next.time.start.formatted(style))")
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            if staged, let draft {
                Button("Keep Plan") { draft.ending.remove(plan.id) }
                    .accessibilityLabel("Keep plan for \(name)")
            } else {
                Button("End Plan…") { confirmingEnd = plan }
                    .accessibilityLabel("End plan for \(name)")
            }
        }
    }

    private func reload() {
        do {
            plans = try practice.store.scheduledDropInPlans(for: slot.seriesID)
        } catch {
            self.error = "SlotIt couldn’t load recurring attendees. Reopen Planned Attendees to try again."
        }
    }

    private func stop(_ plan: ScheduledDropInPlan) {
        if let draft {
            draft.ending.insert(plan.id)
            return
        }
        do {
            let ended = try practice.store.endScheduledDropIn(plan)
            practice.registerSessionEdit("End Recurring Attendee", resource: .attendees(plan.id),
                before: plan, after: ended) { practice, target, expected in
                do {
                    let restored = try practice.store.restoreScheduledDropIn(target, ifCurrent: expected)
                    practice.visitPlanningChanged()
                    return restored
                } catch ScheduledDropInError.scheduleChanged {
                    throw SavedBookingEditError.changed
                }
            }
            practice.visitPlanningChanged()
            reload()
        } catch ScheduledDropInError.scheduleChanged {
            reload()
            error = "The plan changed. Review the latest dates before ending it."
        } catch {
            self.error = "SlotIt couldn’t end the plan. Try again."
        }
    }
}
