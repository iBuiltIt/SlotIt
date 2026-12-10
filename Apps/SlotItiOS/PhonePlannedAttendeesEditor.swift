import SlotItDomain
import SlotItStore
import SwiftUI

struct PhonePlannedAttendeesEditor: View {
    @Environment(\.tracksPayments) private var tracksPayments
    let practice: PhonePractice
    let target: PlannedAttendeesTarget
    var recurringSlot: StandingSlot?
    var lastRoster: PhoneAttendeeRosterState?
    let onOpenClient: (UUID) -> Void
    let onEdit: (PhoneAttendeeEditReceipt) -> Void
    let didSave: () -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var textSize
    @State private var review: PlannedAttendeesReview?
    @State private var recurringOnly: StandingSlot?
    @State private var catalog = PhoneAttendeeCatalog()
    @State private var draft = Draft()
    @State private var health: PhoneAttendeeRosterState.Status?
    @State private var explanation: String?
    @State private var saveError: String?
    @State private var search = ""
    @FocusState private var searching: Bool
    @State private var showingRecurringPicker = false
    @State private var schedule: ScheduleRequest?
    @State private var pendingSchedule: ScheduleRequest?
    @State private var showingRecurring = false
    @State private var confirmingDiscard = false
    @State private var confirmingReload = false
    @State private var saving = false
    @State private var validating = false
    @State private var load = Load()
    @State private var requestID = UUID()

    private struct Draft {
        var away: Set<PlannedAttendeeID> = []
        var oneTime: [PlannedDropIn] = []
        var recurring: [ScheduledDropInPlan] = []
        var removed: Set<UUID> = []
        var ending: Set<UUID> = []

        init() {}

        init(review: PlannedAttendeesReview) {
            away = review.away
            oneTime = review.oneTimeDropIns
            removed = review.removedRecurring
        }
    }

    private struct Load: Equatable {
        var replace = false
        var refresh = 0
    }

    private struct ScheduleRequest: Identifiable {
        let id = UUID()
        let person: DropInPerson
        var plan: ScheduledDropInPlan?
    }

    static func canOpen(at time: AppointmentTime, recurringSlot: StandingSlot?, hasOutcome: Bool, now: Date) -> Bool {
        if let recurringSlot { return !hasOutcome || recurringSlot.deletedOn == nil }
        return !hasOutcome && time.end > now
    }

    var body: some View {
        Group {
            if let recurringOnly {
                PhoneRecurringAttendeesEditor(practice: practice, slot: recurringOnly, catalog: catalog,
                                             onEdit: onEdit, didSave: didSave)
            } else {
                visitEditor
            }
        }
        .task(id: load) { await reload(load) }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active && recurringOnly == nil { queueReload(replace: false) }
        }
    }

    private var hasChanges: Bool {
        guard let review else { return false }
        return draft.away != review.away || draft.oneTime != review.oneTimeDropIns ||
            occurrenceRemovals(review) != review.removedRecurring ||
            !activePlans.isEmpty || !savedPlansToEnd(review).isEmpty
    }

    private var activePlans: [ScheduledDropInPlan] {
        draft.recurring.filter { !draft.ending.contains($0.id) }
    }

    private var canEdit: Bool { health == .current && !validating }
    private let title = "Attendees"
    private var showsTitleInForm: Bool { textSize.isAccessibilitySize }

    private var visitEditor: some View {
        VStack(spacing: 0) {
            editorHeader
            Form {
                if showsTitleInForm {
                    Text(title)
                        .font(.title2.bold())
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityAddTraits(.isHeader)
                        .accessibilityIdentifier("planned-attendees-title")
                        .listRowBackground(Color.clear)
                }
                if let explanation, let health {
                    statusSection(explanation, health: health)
                }
                if let review {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(review.group.name).font(.headline)
                        Text(review.time.start.formatted(dateFormat.weekday(.wide).month().day().year().hour().minute()))
                            .foregroundStyle(.secondary)
                    }
                    regulars(review)
                    dropIns(review)
                } else if let health {
                    let previous = lastRoster?.status == .unavailable ? nil : lastRoster
                    let fallback = PhoneAttendeeRosterState(status: health, away: previous?.away ?? [],
                                                            dropIns: previous?.dropIns ?? [])
                    Section(previous == nil ? "Scheduled Attendees" : "Last Seen Attendees") {
                        ForEach(targetGroup.members) { member in
                            LabeledContent(member.name, value: fallback.away.contains(.client(member.id)) ? "Away" : "Scheduled")
                        }
                        ForEach(fallback.dropIns) { attendee in
                            LabeledContent(catalog.name(attendee.person), value: fallback.away.contains(attendee.attendeeID) ? "Away" : "Drop-in")
                        }
                    }
                } else {
                    ProgressView("Loading planned attendees")
                }
            }
            .accessibilityIdentifier("planned-attendees-roster")
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .interactiveDismissDisabled(hasChanges || saving)
        .sheet(isPresented: $showingRecurringPicker, onDismiss: openPendingSchedule) {
            if let review {
                PhoneDropInPicker(catalog: catalog, candidates: eligibleClients(review),
                                  title: "Add Recurring Attendee") { person in
                    queueSchedule(for: person, review: review)
                }
            }
        }
        .sheet(item: $schedule) { request in
            if let review, let start = review.standingStart {
                let original = review.recurringPlans.first { $0.id == request.plan?.id }
                PhoneRecurringAttendeeScheduleEditor(practice: practice, start: start, person: request.person,
                    visitID: review.id, catalog: catalog, current: request.plan, original: original) { plan in
                    guard canEdit else { return }
                    draft.recurring.removeAll { $0.id == plan.id }
                    draft.recurring.append(plan)
                    draft.removed.remove(plan.id)
                    switch plan.schedule.person {
                    case .client(let id): draft.away.remove(.client(id))
                    case .guest: draft.away.remove(.guest(plan.id))
                    }
                }
            }
        }
        .sheet(isPresented: $showingRecurring) {
            if let review, let slot = review.standingStart?.slot {
                PhoneRecurringAttendeesEditor(practice: practice, slot: slot, catalog: catalog, staged:
                    .init(plans: plans(review), ending: $draft.ending), onEdit: onEdit, didSave: didSave)
            }
        }
        .alert("Discard attendee changes?", isPresented: $confirmingDiscard) {
            Button("Keep Editing", role: .cancel) {}
            Button("Discard Changes", role: .destructive) { dismiss() }
        } message: {
            Text("Your changes to this visit’s attendees will be lost.")
        }
        .alert("Review the latest attendee plan?", isPresented: $confirmingReload) {
            Button("Keep Draft", role: .cancel) {}
            Button("Discard Changes & Reload", role: .destructive) { queueReload(replace: true) }
        } message: {
            Text("SlotIt will replace your draft if it can open the current plan.")
        }
        .alert("Couldn’t save planned attendees", isPresented: Binding(
            get: { saveError != nil }, set: { if !$0 { saveError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(saveError ?? "")
        }
    }

    private var editorHeader: some View {
        ZStack {
            if !showsTitleInForm {
                Text(title)
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
            }
            HStack {
                Button(health == .current ? "Cancel" : "Close", action: cancel)
                    .keyboardShortcut(.cancelAction)
                    .disabled(saving)
                    .accessibilityIdentifier("cancel-planned-attendees")
                Spacer()
                if review != nil {
                    Button("Save", action: save)
                        .keyboardShortcut("s", modifiers: .command)
                        .disabled(!hasChanges || !canEdit || saving)
                        .accessibilityIdentifier("save-planned-attendees")
                }
            }
            .buttonStyle(.bordered)
            .buttonBorderShape(.capsule)
            .controlSize(.large)
            .tint(.primary)
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
    }

    private func statusSection(_ explanation: String, health: PhoneAttendeeRosterState.Status) -> some View {
        Section {
            Label(explanation, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            Button(health == .unavailable ? "Try Again" : "Review Latest Plan") {
                if hasChanges { confirmingReload = true }
                else { queueReload(replace: true) }
            }
            .disabled(validating)
        }
    }

    private func regulars(_ review: PlannedAttendeesReview) -> some View {
        let identities = phoneGroupIdentities(catalog.profiles)
        return Section("Scheduled Attendees") {
            ForEach(review.group.members) { member in
                Toggle(isOn: expected(.client(member.id))) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(member.name)
                        if let detail = identities[member.id] {
                            Text(detail).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                .accessibilityLabel(["\(member.name) attending", identities[member.id]].compactMap { $0 }.joined(separator: ", "))
                .contextMenu {
                    Button("View Profile") { onOpenClient(member.id) }
                }
            }
        }
        .disabled(!canEdit)
    }

    private func dropIns(_ review: PlannedAttendeesReview) -> some View {
        let identities = phoneGroupIdentities(catalog.profiles)
        return Section("Other Attendees") {
            ForEach(otherAttendees(review)) { person in
                dropInRow(person, review: review, identities: identities)
            }
            if review.standingStart != nil {
                Button("Add Recurring Attendee", systemImage: "repeat") { showingRecurringPicker = true }
                    .accessibilityIdentifier("add-recurring-attendee")
                if !plans(review).isEmpty {
                    Button("Recurring Attendees…") { showingRecurring = true }
                }
            }
            HStack {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                TextField("Find a client or guest", text: $search)
                    .focused($searching)
                    .accessibilityIdentifier("find-visit-attendee")
            }
            PhoneDropInChoices(candidates: eligibleClients(review), identities: identities, search: search) { person in
                addForVisit(person, review: review)
            }
        }
        .disabled(!canEdit)
    }

    private func dropInRow(_ attendee: PlannedDropIn, review: PlannedAttendeesReview, identities: [UUID: String]) -> some View {
        let name = catalog.name(attendee.person)
        let plan = plans(review).first { $0.id == attendee.id }
        return HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text(name)
                if case .client(let id) = attendee.person, let detail = identities[id] {
                    Text(detail).font(.caption).foregroundStyle(.secondary)
                }
                if let plan {
                    let count = futureDurations(plan, review: review).count
                    Text(count == 1 ? "Recurring · 1 visit from here" : "Recurring · \(count) visits from here")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if tracksPayments, case .client(let id) = attendee.person {
                    dropInPaymentDetails(attendee, clientID: id, plan: plan, review: review)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 4)

            if tracksPayments, plan == nil, case .client(let id) = attendee.person, !catalog.isNoCharge(id) {
                dropInPayerButton(attendee, name: name)
            }
            Menu {
                if let plan, plan.schedule.stoppedBefore == nil, !draft.ending.contains(plan.id), review.standingStart != nil {
                    Button("Edit Schedule…") { schedule = ScheduleRequest(person: attendee.person, plan: plan) }
                }
                if case .client(let id) = attendee.person {
                    Button("View Profile") { onOpenClient(id) }
                }
                Button("Remove from This Visit", role: .destructive) { remove(attendee, from: review) }
            } label: {
                PhoneRowActionIcon(systemName: "ellipsis.circle")
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Actions for \(name)")
        }
        .listRowInsets(EdgeInsets(top: 0, leading: 20, bottom: 0, trailing: 10))
    }

    @ViewBuilder
    private func dropInPaymentDetails(_ attendee: PlannedDropIn, clientID: UUID, plan: ScheduledDropInPlan?,
                                      review: PlannedAttendeesReview) -> some View {
        if catalog.isNoCharge(clientID) {
            Text("No Charge").font(.caption).foregroundStyle(.secondary)
        } else if attendee.usesOwnSessions {
            if plan != nil {
                Text("Charge Self").font(.caption).foregroundStyle(.secondary)
            }
            let durations = plan.map { futureDurations($0, review: review) } ?? [review.time.duration]
            PhoneAttendeeShortfall(count: catalog.shortfall(clientID, durations: durations))
        }
    }

    private func dropInPayerButton(_ attendee: PlannedDropIn, name: String) -> some View {
        Button {
            guard let index = draft.oneTime.firstIndex(where: { $0.id == attendee.id }) else { return }
            draft.oneTime[index] = PlannedDropIn(id: attendee.id, person: attendee.person, usesOwnSessions: !attendee.usesOwnSessions)
        } label: {
            Text(attendee.usesOwnSessions ? "$" : "$!")
                .fontWeight(.semibold)
                .frame(width: PhoneRowActionIcon.width, height: PhoneRowActionIcon.width)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .accessibilityLabel("Charge Self for \(name)")
        .accessibilityValue(attendee.usesOwnSessions ? "Uses own sessions" : "Uses visit payer")
    }

    private var dateFormat: Date.FormatStyle {
        Date.FormatStyle(calendar: practice.calendar, timeZone: practice.calendar.timeZone)
    }

    private var targetGroup: GroupRoster {
        switch target {
        case .booking(let appointment): appointment.group ?? .solo(appointment.client)
        case .proposal(let visit): visit.slot.group?.roster ?? .solo(visit.slot.client)
        }
    }

    private func plans(_ review: PlannedAttendeesReview) -> [ScheduledDropInPlan] {
        let replaced = Set(draft.recurring.map(\.id))
        return review.recurringPlans.filter { !replaced.contains($0.id) } + draft.recurring
    }

    private func savedPlansToEnd(_ review: PlannedAttendeesReview) -> Set<UUID> {
        draft.ending.intersection(review.recurringPlans.map(\.id))
    }

    private func occurrenceRemovals(_ review: PlannedAttendeesReview) -> Set<UUID> {
        draft.removed.subtracting(draft.ending.subtracting(savedPlansToEnd(review)))
    }

    private func recurring(_ review: PlannedAttendeesReview) -> [PlannedDropIn] {
        let today = AppointmentTime.dayKey(practice.now, in: practice.calendar)
        let endedHere = review.time.civilDate >= today ? draft.ending : []
        return review.recurringDropIns(staging: activePlans, removing: draft.removed.union(endedHere))
    }

    private func otherAttendees(_ review: PlannedAttendeesReview) -> [PlannedDropIn] {
        PlannedDropIn.attendees(oneTime: draft.oneTime, recurring: recurring(review), roster: review.group)
            .filter { !draft.away.contains($0.attendeeID) }
    }

    private func futureDurations(_ plan: ScheduledDropInPlan, review: PlannedAttendeesReview) -> [Int] {
        let date = review.standingStart.map { AppointmentTime.dayKey($0.date, in: practice.calendar) } ?? review.time.civilDate
        return plan.visits.filter { $0.occurrenceDate >= date }.map { $0.time.duration }
    }

    private func eligibleClients(_ review: PlannedAttendeesReview) -> [Client] {
        let present = Set(review.group.members.map(\.id) + otherAttendees(review).compactMap {
            if case .client(let id) = $0.person { return id }
            return nil
        })
        return catalog.profiles.map(\.client).filter {
            $0.isActive(on: review.time.civilDate) && !present.contains($0.id)
        }
    }

    private func expected(_ id: PlannedAttendeeID) -> Binding<Bool> {
        Binding { !draft.away.contains(id) } set: { attending in
            if attending { draft.away.remove(id) }
            else { draft.away.insert(id) }
        }
    }

    private func addForVisit(_ person: DropInPerson, review: PlannedAttendeesReview) {
        guard canEdit else { return }
        if case .client(let id) = person,
           (draft.oneTime + recurring(review)).contains(where: { $0.person == person }) {
            draft.away.remove(.client(id))
        } else {
            draft.oneTime.append(PlannedDropIn(person: person))
        }
        searching = false
        search = ""
    }

    private func queueSchedule(for person: DropInPerson, review: PlannedAttendeesReview) {
        guard canEdit else { return }
        let existing = plans(review).first {
            person != .guest && $0.schedule.person == person && $0.schedule.stoppedBefore == nil &&
                !draft.ending.contains($0.id) && $0.visits.contains { $0.id == review.id }
        }
        pendingSchedule = ScheduleRequest(person: person, plan: existing)
    }

    private func openPendingSchedule() {
        schedule = pendingSchedule
        pendingSchedule = nil
    }

    private func remove(_ person: PlannedDropIn, from review: PlannedAttendeesReview) {
        draft.oneTime.removeAll { $0.attendeeID == person.attendeeID }
        draft.removed.formUnion(recurring(review).filter { $0.attendeeID == person.attendeeID }.map(\.id))
        draft.away.remove(person.attendeeID)
    }

    private func queueReload(replace: Bool) {
        validating = true
        load = Load(replace: replace, refresh: load.refresh + 1)
    }

    private func reload(_ load: Load) async {
        defer {
            if load == self.load && !Task.isCancelled { validating = false }
        }
        let target = target
        do {
            let (latest, catalog) = try await practice.reader.read { store in
                let review = try store.reviewPlannedAttendees(for: target)
                return (review, try PhoneAttendeeCatalog.read(store))
            }
            guard !Task.isCancelled, load == self.load else { return }
            if let review, latest != review, hasChanges && !load.replace {
                health = .stale
                explanation = "The visit or attendee plan changed. Review the latest plan before saving."
                return
            }
            if latest != review || load.replace {
                review = latest
                draft = Draft(review: latest)
                requestID = UUID()
            }
            self.catalog = catalog
            health = .current
            explanation = nil
        } catch BookingError.visitHasRecordedOutcome {
            guard !Task.isCancelled, load == self.load else { return }
            if review == nil, let recurringSlot, recurringSlot.deletedOn == nil {
                let newCatalog = try? await practice.reader.read { try PhoneAttendeeCatalog.read($0) }
                guard !Task.isCancelled, load == self.load else { return }
                if let newCatalog { catalog = newCatalog }
                recurringOnly = recurringSlot
            } else {
                health = .stale
                explanation = "Attendance has already been recorded for this visit."
            }
        } catch {
            guard !Task.isCancelled, load == self.load else { return }
            updateHealth(for: error)
        }
    }

    private func updateHealth(for error: Error) {
        if case .attendees = error as? PracticeRevisionConflict {
            health = .disputed
            explanation = "Attendee plan needs review. Review the competing plans before using this roster for attendance."
        } else if (error as? PlannedAttendeesError) == .visitChanged {
            health = .stale
            explanation = "The visit changed. Reopen it from the calendar to review the latest attendee plan."
        } else if health != .disputed {
            if lastRoster?.status == .disputed {
                health = .disputed
            } else {
                health = review != nil || lastRoster?.status == .current || lastRoster?.status == .stale ? .stale : .unavailable
            }
            explanation = health?.label
        }
    }

    private func cancel() {
        if hasChanges { confirmingDiscard = true }
        else { dismiss() }
    }

    private func save() {
        guard let review, hasChanges, canEdit, !saving else { return }
        saveError = nil
        saving = true
        defer { if saveError != nil { saving = false } }
        do {
            let others = PlannedDropIn.attendees(oneTime: draft.oneTime, recurring: recurring(review), roster: review.group)
            let stillPlanned = Set(review.group.members.map { PlannedAttendeeID.client($0.id) } + others.map(\.attendeeID))
            let result = try practice.store.savePlannedAttendees(draft.away.intersection(stillPlanned),
                oneTimeDropIns: draft.oneTime, recurringChanges: activePlans, removedRecurring: occurrenceRemovals(review),
                endingRecurring: savedPlansToEnd(review), review: review, id: requestID)
            if let result { onEdit(.visit(review.id, before: result.before, after: result.after)) }
            didSave()
            dismiss()
        } catch BookingError.visitHasRecordedOutcome {
            health = .stale
            explanation = "Attendance has already been recorded for this visit."
            saveError = explanation
        } catch ScheduledDropInError.scheduleChanged {
            health = .stale
            explanation = "The repeating schedule changed. Review the latest plan before saving."
            saveError = explanation
        } catch PlannedAttendeesError.invalidAttendee {
            saveError = "Check that the additional attendees are active and each appears once."
        } catch {
            if (error as? PlannedAttendeesError) == .visitChanged || error is PracticeRevisionConflict {
                updateHealth(for: error)
                saveError = explanation
            } else {
                saveError = "Try saving the attendee plan again."
            }
        }
    }
}

struct PhoneAttendeeCatalog: Sendable {
    var profiles: [ClientProfile] = []
    var balances: [UUID: [GroupPackage: Int]]?

    static func read(_ store: PracticeStore) throws -> Self {
        Self(profiles: try store.clientProfiles(), balances: try? store.soloPackageBalances())
    }

    func name(_ person: DropInPerson) -> String {
        switch person {
        case .client(let id): profiles.first { $0.client.id == id }?.client.name ?? "Drop-in"
        case .guest: "Guest"
        }
    }

    func isNoCharge(_ id: UUID) -> Bool {
        profiles.first { $0.client.id == id }?.details.noCharge == true
    }

    func shortfall(_ id: UUID, durations: [Int]) -> Int? {
        guard let balances else { return nil }
        let personal = balances[id, default: [:]]
        return Dictionary(grouping: durations, by: { $0 }).reduce(0) { shortage, item in
            let available = personal.filter { $0.key.duration == item.key }.values.reduce(0, +)
            return shortage + max(0, item.value.count - available)
        }
    }
}

struct PhoneAttendeeShortfall: View {
    let count: Int?

    var body: some View {
        if let count, count > 0 {
            Label(count == 1 ? "1 session short" : "\(count) sessions short", systemImage: "exclamationmark.triangle")
                .font(.caption)
                .foregroundStyle(.orange)
        }
    }
}

struct PhoneDropInPicker: View {
    let catalog: PhoneAttendeeCatalog
    let candidates: [Client]
    let title: String
    var allowsGuest = true
    let onChoose: (DropInPerson) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var search = ""

    var body: some View {
        NavigationStack {
            List {
                PhoneDropInChoices(candidates: candidates, identities: phoneGroupIdentities(catalog.profiles),
                                   search: search, allowsGuest: allowsGuest) { person in
                    onChoose(person)
                    dismiss()
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $search, prompt: "Find a client or guest")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                }
            }
        }
    }
}

private struct PhoneDropInChoices: View {
    let candidates: [Client]
    let identities: [UUID: String]
    let search: String
    var allowsGuest = true
    let onChoose: (DropInPerson) -> Void

    var body: some View {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches = candidates.filter {
            query.isEmpty || $0.matchesName(query) || identities[$0.id]?.localizedStandardContains(query) == true
        }
        let includesGuest = allowsGuest && (query.isEmpty || "Guest".localizedStandardContains(query))
        if includesGuest {
            Button("Guest", systemImage: "person.fill.questionmark") { onChoose(.guest) }
                .accessibilityIdentifier("choose-drop-in-guest")
        }
        if matches.isEmpty && !includesGuest {
            Text("No matching clients").foregroundStyle(.secondary)
        }
        ForEach(matches) { client in
            Button { onChoose(.client(client.id)) } label: {
                PhoneGroupPersonLabel(client: client, detail: identities[client.id])
            }
            .accessibilityIdentifier("choose-drop-in-\(client.id.uuidString)")
        }
    }
}
