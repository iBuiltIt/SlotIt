import SwiftUI
import SlotItDomain
import SlotItStore

struct PlannedAttendeesEditor: View {
    private struct Attendee: Identifiable {
        let id: PlannedAttendeeID
        let name: String
        var detail: String?
    }

    let practice: CalendarPractice
    let review: PlannedAttendeesReview

    @Environment(\.dismiss) private var dismiss
    @State private var away: Set<PlannedAttendeeID>
    @State private var requestID = UUID()
    @State private var changed = false
    @State private var error: String?

    init(practice: CalendarPractice, review: PlannedAttendeesReview) {
        self.practice = practice
        self.review = review
        _away = State(initialValue: review.away)
    }

    private var attendees: [Attendee] {
        let details = practice.clientSidebarDetails
        let regulars = review.group.members.map { member in
            Attendee(id: .client(member.id), name: practice.dropInName(.client(member.id)), detail: details[member.id])
        }
        let guestIDs = review.dropIns.filter { $0.person == .guest }.map(\.id)
        let dropIns = review.dropIns.map { dropIn in
            switch dropIn.person {
            case .client(let id):
                return Attendee(id: dropIn.attendeeID, name: practice.dropInName(dropIn.person), detail: details[id])
            case .guest:
                let number = guestIDs.firstIndex(of: dropIn.id).map { $0 + 1 }
                let name = guestIDs.count > 1 ? number.map { "Guest \($0)" } ?? "Guest" : "Guest"
                return Attendee(id: dropIn.attendeeID, name: name)
            }
        }
        return regulars + dropIns
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Planned Attendees").font(.headline).accessibilityAddTraits(.isHeader)
            let format = Date.FormatStyle(calendar: practice.calendar, timeZone: review.time.zone)
                .weekday(.wide).month(.abbreviated).day().hour().minute()
            Text("\(review.group.name) · \(review.time.start.formatted(format))").foregroundStyle(.secondary)
            Text("Uncheck anyone who’s away for this visit.")
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(attendees) { attendee in
                        Toggle(isOn: expected(attendee.id)) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(attendee.name)
                                if let detail = attendee.detail { Text(detail).font(.caption).foregroundStyle(.secondary) }
                            }
                        }
                        .toggleStyle(.checkbox)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(4)
            }
            .frame(height: min(200, CGFloat(attendees.count) * 38 + 8))
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save Planned Attendees", action: save).keyboardShortcut(.defaultAction)
                    .disabled(changed || away == review.away)
            }
        }
        .padding(22)
        .frame(width: 460)
        .saveError($error)
    }

    private func expected(_ id: PlannedAttendeeID) -> Binding<Bool> {
        Binding {
            !away.contains(id)
        } set: { expected in
            if expected { away.remove(id) } else { away.insert(id) }
        }
    }

    private func save() {
        do {
            try practice.store.savePlannedAttendees(away, review: review, id: requestID)
            practice.visitPlanningChanged()
            dismiss()
        } catch PlannedAttendeesError.visitChanged {
            changed = true
            error = "The visit or its planned attendees changed. Reopen Planned Attendees to review the latest list."
        } catch BookingError.visitHasRecordedOutcome {
            changed = true
            error = "Attendance has already been recorded for this visit."
        } catch {
            self.error = "SlotIt couldn’t save the planned attendees. Try again."
        }
    }
}

struct ScheduledDropInEditor: View {
    private enum PersonKind: Hashable { case client, guest }
    private enum EndKind: Hashable { case count, date }

    let practice: CalendarPractice
    let slot: StandingSlot

    @Environment(\.dismiss) private var dismiss
    @State private var personKind = PersonKind.client
    @State private var endKind = EndKind.count
    @State private var selectedClient: UUID?
    @State private var query = ""
    @State private var start: Date
    @State private var end: Date
    @State private var count = "1"
    @State private var plan: ScheduledDropInPlan?
    @State private var notice: String?
    @State private var error: String?
    @State private var requestID = UUID()

    init(practice: CalendarPractice, slot: StandingSlot, start: Date) {
        self.practice = practice
        self.slot = slot
        _start = State(initialValue: start)
        _end = State(initialValue: start)
    }

    private var person: DropInPerson? { personKind == .guest ? .guest : selectedClient.map(DropInPerson.client) }
    private var ending: ScheduledDropIn.Ending? {
        if endKind == .date { return .through(AppointmentTime.dayKey(end, in: practice.calendar)) }
        return Int(count.trimmingCharacters(in: .whitespaces)).flatMap { $0 > 0 ? .visits($0) : nil }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Schedule Drop-in").font(.headline).accessibilityAddTraits(.isHeader)
            let weekly = slot.firstTime.start.formatted(dateFormat.weekday(.wide).hour().minute())
            Text("\(slot.displayName) · \(weekly)").foregroundStyle(.secondary)
            Picker("Who’s joining?", selection: $personKind) {
                Text("Client").tag(PersonKind.client)
                Text("Guest").tag(PersonKind.guest)
            }
            .pickerStyle(.segmented)
            if personKind == .client { clientPicker }
            Form {
                DatePicker("Start date", selection: $start, displayedComponents: .date)
                Picker("End after", selection: $endKind) {
                    Text("Number of visits").tag(EndKind.count)
                    Text("End date").tag(EndKind.date)
                }
                .pickerStyle(.segmented)
                if endKind == .count {
                    TextField("Number of visits", text: $count)
                } else {
                    DatePicker("End date", selection: $end, in: start..., displayedComponents: .date)
                }
            }
            if let notice { Text(notice).foregroundStyle(.secondary) }
            if let plan {
                if plan.visits.isEmpty {
                    Text("No visits fall within these dates.").foregroundStyle(.secondary)
                } else {
                    if case .visits(let requested) = plan.schedule.ending, plan.visits.count < requested {
                        Text("Only \(plan.visits.count) visits are available on this schedule.").foregroundStyle(.secondary)
                    }
                    Text(plan.visits.count == 1 ? "1 planned visit" : "\(plan.visits.count) planned visits")
                        .fontWeight(.semibold).accessibilityAddTraits(.isHeader)
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 6) {
                            ForEach(plan.visits.sorted { $0.time.start < $1.time.start }) { visit in
                                Text(visit.time.start.formatted(dateFormat.weekday(.abbreviated).month(.abbreviated)
                                    .day().year().hour().minute()))
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(height: min(125, CGFloat(plan.visits.count) * 24))
                    .accessibilityLabel("Affected visits")
                }
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save Drop-in", action: save).keyboardShortcut(.defaultAction)
                    .disabled(plan?.visits.isEmpty != false)
            }
        }
        .padding(22)
        .frame(width: 510)
        .environment(\.calendar, practice.calendar)
        .environment(\.timeZone, practice.store.timeZone)
        .task { reload() }
        .onChange(of: person) { reload() }
        .onChange(of: start) {
            if end < start { end = start }
            reload()
        }
        .onChange(of: ending) { reload() }
        .saveError($error)
    }

    private var dateFormat: Date.FormatStyle {
        Date.FormatStyle(calendar: practice.calendar, timeZone: practice.store.timeZone)
    }

    private var clientPicker: some View {
        let members = Set(slot.participantIDs)
        let details = practice.clientSidebarDetails
        let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches = practice.clients.filter { client in
            !members.contains(client.id) && (search.isEmpty || client.matchesName(search) ||
                details[client.id]?.localizedStandardContains(search) == true)
        }
        return VStack(alignment: .leading, spacing: 6) {
            TextField("Search clients", text: $query)
            if let selectedClient {
                LabeledContent("Selected client", value: practice.dropInName(.client(selectedClient)))
            }
            if matches.isEmpty {
                Text("No matching clients").foregroundStyle(.secondary)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        ForEach(matches) { client in
                            Button {
                                selectedClient = client.id
                            } label: {
                                HStack {
                                    Text(client.name)
                                    if let detail = details[client.id] {
                                        Text(detail).font(.caption).foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    if client.id == selectedClient { Image(systemName: "checkmark").accessibilityHidden(true) }
                                }
                                .padding(.vertical, 3)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(client.id == selectedClient ? .isSelected : [])
                        }
                    }
                    .padding(5)
                }
                .frame(height: min(98, CGFloat(matches.count) * 29))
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
        guard let person else { return }
        do {
            plan = try practice.store.previewScheduledDropIn(slotID: slot.id, person: person,
                startDate: AppointmentTime.dayKey(start, in: practice.calendar), ending: ending, id: requestID)
        } catch ScheduledDropInError.alreadyRegular {
            notice = "This client is already on the group’s regular roster."
        } catch {
            notice = "SlotIt couldn’t preview the drop-in. Check the dates and try again."
        }
    }

    private func save() {
        guard let plan else { return }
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

struct ScheduledDropInManagement: View {
    let practice: CalendarPractice
    let slot: StandingSlot

    @Environment(\.dismiss) private var dismiss
    @State private var plans: [ScheduledDropInPlan] = []
    @State private var ending: ScheduledDropIn?
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Scheduled Drop-ins").font(.headline).accessibilityAddTraits(.isHeader)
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
        .alert("End Scheduled Drop-in?", isPresented: Binding(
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
            self.error = "SlotIt couldn’t load the scheduled drop-ins. Try again."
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
