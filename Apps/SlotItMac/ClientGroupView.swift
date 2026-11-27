import SwiftUI
import SlotItDomain
import SlotItStore

struct ClientGroupSection: View {
    let practice: CalendarPractice
    let client: Client
    let archived: Bool
    let edits: InlineGroupEdits
    let pricing: SessionPricing?

    @State private var standingDraft: BookingDraft?
    @State private var error: String?

    private var group: ClientGroup? { practice.group(for: client.id) }
    private var key: UUID { edits.key(for: client, in: practice) }

    var body: some View {
        Group {
            if edits.destinationID == key, let draft = edits.drafts[key] {
                InlineGroupEditor(practice: practice, draft: edits.binding(for: key, initial: draft),
                                  save: { edits.save(key, in: practice) }, cancel: { edits.close(key) })
            } else {
                savedGroup
            }
        }
        .sheet(item: $standingDraft) { draft in
            BookingEditor(practice: practice, draft: draft) { _ in }
        }
        .saveError($error)
    }

    private var savedGroup: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Group").font(.headline).accessibilityAddTraits(.isHeader)
                Spacer()
                if !archived {
                    if edits.drafts[key] != nil {
                        Button("Resume Group Edit", action: openEditor)
                    } else if group != nil {
                        Button("Edit Group…", action: openEditor)
                    } else if practice.groupCandidates.contains(where: { $0.id == client.id }) {
                        Button("Create Group…", action: openEditor)
                    }
                }
            }
            if let group {
                groupDetails(group)
            } else {
                ClientWeeklyAppointments(practice: practice, archived: archived, slots: practice.standingSlots.filter {
                    $0.group == nil && $0.client.id == client.id
                }) {
                    standingDraft = BookingDraft(clientID: client.id, day: .now,
                                                 clockTime: Date(timeIntervalSinceReferenceDate: 9 * 60 * 60),
                                                 duration: practice.soloWeeklyDuration(for: client.id),
                                                 isStanding: true, fixedStandingClient: true)
                }
            }
        }
    }

    private func groupDetails(_ group: ClientGroup) -> some View {
        return VStack(alignment: .leading, spacing: 8) {
            let details = practice.clientSidebarDetails
            let names = group.members.map { member in
                details[member.id].map { "\(member.name) (\($0))" } ?? member.name
            }
            LabeledContent("Members", value: names.joined(separator: ", "))
            LabeledContent("Pricing plan", value: pricing?.plans.first { $0.id == group.defaults.planID }?.name ?? "Unavailable")
            LabeledContent("Default session length", value: "\(group.defaults.duration) minutes")
            GroupPackagesView(practice: practice, group: group, memberID: client.id, archived: archived)
            ClientWeeklyAppointments(practice: practice, archived: archived,
                                     slots: practice.standingSlots.filter { $0.group?.id == group.id }) {
                openWeeklyAppointment(for: group)
            }
        }
    }

    private func openWeeklyAppointment(for group: ClientGroup) {
        do {
            let balances = try practice.store.groupPackages(groupID: group.id).balances
            let minutes = GroupPackage.preferredWeeklyDuration(defaultMinutes: group.defaults.duration,
                                                               headcount: group.members.count, balances: balances)
            standingDraft = BookingDraft(day: .now, clockTime: .now, duration: String(minutes),
                                         isStanding: true, standingGroup: group)
        } catch {
            self.error = "SlotIt couldn’t load the package balances. Try opening the appointment again."
        }
    }

    private func openEditor() {
        do {
            try edits.open(for: client, in: practice)
        } catch {
            self.error = "SlotIt couldn’t open the pricing settings. Try opening the group editor again."
        }
    }
}

private struct ClientWeeklyAppointments: View {
    let practice: CalendarPractice
    let archived: Bool
    let slots: [StandingSlot]
    var add: (() -> Void)? = nil

    @State private var selectedSchedule: StandingSlot?

    private var format: Date.FormatStyle {
        Date.FormatStyle(calendar: practice.calendar, timeZone: practice.store.timeZone)
    }

    var body: some View {
        let visibleSlots = slots.filter { $0.deletedOn == nil }
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Weekly Appointments").font(.subheadline.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                if let add, !archived {
                    Button("Add Weekly Appointment…", action: add)
                }
            }
            if visibleSlots.isEmpty {
                Text("No weekly appointments").foregroundStyle(.secondary)
            }
            ForEach(visibleSlots) { slot in
                let first = firstOccurrence(of: slot, onOrAfter: slot.firstTime.start)
                let label = slot.firstTime.start.formatted(format.weekday(.wide).hour().minute())
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(label)
                        Text("\(slot.firstTime.duration) min · From \(first.formatted(format.month().day().year()))")
                            .foregroundStyle(.secondary)
                        if let end = slot.endsBefore.flatMap(date) {
                            Text("Ends before \(end.formatted(format.month().day().year()))")
                                .foregroundStyle(.secondary)
                        }
                    }
                    .accessibilityElement(children: .combine)
                    Spacer()
                    if !archived {
                        Button("Visits…") { selectedSchedule = slot }
                            .accessibilityLabel("Visits for \(label)")
                    }
                }
            }
        }
        .sheet(item: $selectedSchedule) { slot in
            let next = firstOccurrence(of: slot, onOrAfter: .now)
            let day = slot.visit(on: next) == nil ? firstOccurrence(of: slot, onOrAfter: slot.firstTime.start) : next
            WeeklyVisitsEditor(practice: practice, slot: slot, day: day)
                .environment(\.calendar, practice.calendar)
                .environment(\.timeZone, practice.store.timeZone)
        }
    }

    private func date(_ civilDate: String) -> Date? {
        try? AppointmentTime(civilDate: civilDate, minuteOfDay: 720, zone: practice.store.timeZone, duration: 1).start
    }

    private func firstOccurrence(of slot: StandingSlot, onOrAfter day: Date) -> Date {
        let calendar = practice.calendar
        let start = max(day, slot.firstTime.start, slot.groupStartsOn.flatMap(date) ?? slot.firstTime.start)
        let first = calendar.startOfDay(for: start)
        let occurrence = slot.occurrenceDay(inWeekOf: first)
        if occurrence < first { return calendar.date(byAdding: .day, value: 7, to: occurrence) ?? first }
        return occurrence
    }
}

private struct WeeklyAppointmentDeletionReview: View {
    let practice: CalendarPractice
    let preview: StandingDeletionPreview
    let didDelete: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var error: String?
    @State private var changed = false
    @State private var requestID = UUID()

    private var format: Date.FormatStyle {
        Date.FormatStyle(calendar: practice.calendar, timeZone: practice.store.timeZone)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Remove Schedule and Cancel Bookings?").font(.headline).accessibilityAddTraits(.isHeader)
            let label = preview.slot.firstTime.start.formatted(format.weekday(.wide).hour().minute())
            Text("\(preview.slot.displayName) · \(label)")
            Text("This removes the weekly appointment and cancels its visits from today onward. Past visits and today’s recorded attendance stay in your history.")
                .foregroundStyle(.secondary)
            if !preview.visits.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(preview.visits) { visit in
                            VStack(alignment: .leading, spacing: 3) {
                                ForEach(visit.times.indices, id: \.self) { index in
                                    let time = visit.times[index]
                                    let date = time.start.formatted(format.weekday(.abbreviated).month(.abbreviated).day().year())
                                    Text("\(date) · \(bookingTimeRange(time, format: format))")
                                }
                                Text(disposition(visit)).font(.caption).foregroundStyle(.secondary)
                            }
                            .accessibilityElement(children: .combine)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(height: min(200, CGFloat(preview.visits.count) * 48))
            }
            if !preview.canDelete {
                Text("Review the flagged visits in Calendar before deleting this weekly appointment.")
                    .foregroundStyle(.secondary)
            }
            if changed {
                Text("The schedule or its bookings changed. Reopen this review to see the latest visits.")
                    .foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Remove Schedule and Cancel Bookings", role: .destructive, action: delete)
                    .disabled(!preview.canDelete || changed)
            }
        }
        .padding(22)
        .frame(width: 470)
        .saveError($error)
    }

    private func disposition(_ visit: StandingDeletionPreview.Visit) -> String {
        switch visit.disposition {
        case .cancel: visit.isConfirmed ? "Cancel confirmed booking" : "Cancel booking"
        case .keepAttendance: "Keep recorded attendance"
        case .needsReview: "Needs review"
        }
    }

    private func delete() {
        do {
            try practice.deleteStandingSchedule(preview, id: requestID)
            didDelete()
            dismiss()
        } catch BookingError.appointmentChanged {
            changed = true
        } catch {
            self.error = weeklyScheduleSaveMessage(error)
        }
    }
}

private func bookingTimeRange(_ time: AppointmentTime, format: Date.FormatStyle) -> String {
    "\(time.start.formatted(format.hour().minute())) – \(time.end.formatted(format.hour().minute()))"
}

private struct WeeklyVisitsEditor: View {
    let practice: CalendarPractice
    let slot: StandingSlot
    @State var day: Date

    @State private var review: (day: Date, week: StandingWeekReview)?
    @State private var draft: BookingDraft?
    @State private var groupAttendance: AttendanceSheet?
    @State private var plannedAttendees: PlannedAttendeesReview?
    @State private var deletion: StandingDeletionPreview?
    @State private var removedSchedule = false
    @State private var destructiveAction: VisitRemoval?
    @State private var loadFailed = false
    @State private var error: String?
    @Environment(\.dismiss) private var dismiss

    private struct AttendanceSheet: Identifiable {
        let session: GroupAttendanceSession
        let mode: GroupAttendanceEditor.Mode
        var id: UUID { session.id }
    }

    private enum VisitRemoval {
        case skip(StandingVisit, day: Date)
        case cancel(StandingWeekReview.BookedVisit)
        case end(StandingVisit)

        var title: String {
            switch self {
            case .skip: "Skip This Visit"
            case .cancel: "Cancel This Visit"
            case .end: "End Weekly Repeats"
            }
        }

        var message: String {
            switch self {
            case .skip, .cancel: "This frees the time for the selected visit."
            case .end: "Unbooked visits stop from this week onward. Booked visits keep their dates and times."
            }
        }
    }

    private var format: Date.FormatStyle {
        Date.FormatStyle(calendar: practice.calendar, timeZone: practice.store.timeZone)
    }

    private var occurrenceDay: Date { slot.occurrenceDay(inWeekOf: day) }

    var body: some View {
        let week = review.flatMap { $0.day == occurrenceDay ? $0.week : nil }
        VStack(alignment: .leading, spacing: 14) {
            Text("Visits").font(.headline).accessibilityAddTraits(.isHeader)
            Text("\(slot.displayName) · \(slot.firstTime.start.formatted(format.weekday(.wide).hour().minute()))")
            HStack(spacing: 8) {
                DatePicker("Week of", selection: $day, displayedComponents: .date)
                    .fixedSize()
                Button { stepWeek(-7) } label: { Image(systemName: "chevron.left") }
                    .accessibilityLabel("Previous week")
                Button { stepWeek(7) } label: { Image(systemName: "chevron.right") }
                    .accessibilityLabel("Next week")
            }
            Divider()
            if let week {
                visitDetails(week)
            } else if loadFailed {
                Text("This week couldn’t be loaded.").foregroundStyle(.secondary)
                Button("Try Again", action: reload)
            } else {
                ProgressView("Loading visit…")
            }
            Divider()
            HStack {
                scheduleMenu(week?.standingVisit)
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(22)
        .frame(width: 520)
        .task(id: occurrenceDay) { reload() }
        .sheet(item: $draft, onDismiss: reload) { draft in
            BookingEditor(practice: practice, draft: draft) { _ in }
        }
        .sheet(item: $groupAttendance, onDismiss: reload) { sheet in
            GroupAttendanceEditor(practice: practice, session: sheet.session, mode: sheet.mode)
        }
        .sheet(item: $plannedAttendees, onDismiss: reload) { review in
            PlannedAttendeesEditor(practice: practice, review: review)
        }
        .sheet(item: $deletion, onDismiss: {
            if removedSchedule { dismiss() }
        }) { preview in
            WeeklyAppointmentDeletionReview(practice: practice, preview: preview) { removedSchedule = true }
        }
        .alert(destructiveAction?.title ?? "", isPresented: Binding(
            get: { destructiveAction != nil }, set: { if !$0 { destructiveAction = nil } }
        ), presenting: destructiveAction) { action in
            Button("Keep", role: .cancel) {}
            Button(action.title, role: .destructive) { remove(action) }
        } message: { action in
            Text(action.message)
        }
        .saveError($error)
    }

    @ViewBuilder
    private func visitDetails(_ review: StandingWeekReview) -> some View {
        switch review.visit {
        case .none:
            Text("There’s no visit for this schedule in the selected week.").foregroundStyle(.secondary)
        case .proposal(let unavailable, let hasAttendeePlan):
            if let visit = review.standingVisit {
                if let time = visit.time {
                    visitSummary(time, status: unavailable == nil ? "Scheduled" : "Unavailable")
                    if let unavailable { Text(standingBookingUnavailableReason(unavailable)).foregroundStyle(.secondary) }
                    proposalActions(visit, time: time, day: review.occurrenceDay,
                                    canBook: unavailable == nil, hasAttendeePlan: hasAttendeePlan)
                } else {
                    Text("The usual time doesn’t occur on \(review.occurrenceDay.formatted(format.weekday(.wide).month().day())).")
                        .foregroundStyle(.secondary)
                }
            }
        case .booked(let booked):
            bookedDetails(booked, occurrence: review.occurrenceDay)
        case .skipped(let time, let heads):
            if let time { visitSummary(time, status: "Skipped") }
            else { LabeledContent("Status", value: "Skipped") }
            if let visit = review.standingVisit, visit.time != nil, visit.slot.isActive(on: visit.civilDate) {
                Button("Restore Visit") { save { try practice.restoreSkippedStandingVisit(visit, expectedHeads: heads) } }
            }
        case .cancelled(let preview):
            if let appointment = preview.appointment {
                visitSummary(appointment.time, status: "Cancelled", occurrence: review.occurrenceDay)
                bookedRoster(appointment)
            }
            else { LabeledContent("Status", value: "Cancelled") }
            if case .ready(let appointment, let heads) = preview {
                Button("Restore Booking") { save { try practice.restoreCancelledBooking(appointment, expectedHeads: heads) } }
            }
            if case .blocked(_, let issue) = preview { Text(standingBookingUnavailableReason(issue)).foregroundStyle(.secondary) }
            if case .hasAttendance = preview { Text("Review the recorded attendance before restoring this visit.").foregroundStyle(.secondary) }
        case .conflict:
            Text("Resolve this visit’s booking conflict before making changes.").foregroundStyle(.secondary)
        }
    }

    private func visitSummary(_ time: AppointmentTime, status: String, occurrence: Date? = nil) -> some View {
        let dateFormat = format.weekday(.wide).month(.abbreviated).day().year()
        return VStack(alignment: .leading, spacing: 5) {
            Text(time.start.formatted(dateFormat)).font(.subheadline.weight(.semibold))
            Text("\(bookingTimeRange(time, format: format)) · \(status)")
            if let occurrence, !practice.calendar.isDate(time.start, inSameDayAs: occurrence) {
                Text("Originally \(occurrence.formatted(dateFormat))").font(.caption).foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private func proposalActions(_ visit: StandingVisit, time: AppointmentTime, day: Date,
                                 canBook: Bool, hasAttendeePlan: Bool) -> some View {
        let appointment = Appointment(id: visit.id, client: visit.slot.client, time: time, group: visit.slot.group?.roster)
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                if canBook {
                    Button("Book This Visit") { save { try practice.bookStandingVisit(visit) } }
                    Button("Lock Time") { save { try practice.lockTime(for: visit) } }
                }
                Button("Edit Date & Time…") {
                    draft = BookingDraft(clientID: appointment.client.id, day: time.start, clockTime: clockTime(time),
                                         duration: String(time.duration), originalTime: time,
                                         groupName: appointment.group?.name, occurrenceToMove: visit)
                }
            }
            HStack {
                Button("Planned Attendees…") { openPlanning(.proposal(visit)) }
                skipButton(visit, day: day)
            }
            if canBook {
                visitAttendanceActions(for: appointment, outcome: nil, hasAttendeePlan: hasAttendeePlan, corrections: { [] },
                                       record: { kind in record(kind, target: .proposal(visit)) },
                                       openGroup: { mode in openAttendance(.proposal(visit), mode: mode) },
                                       correct: { _, _ in })
            }
        }
    }

    private func skipButton(_ visit: StandingVisit, day: Date) -> some View {
        Button("Skip This Visit…") { destructiveAction = .skip(visit, day: day) }
            .disabled(!visit.slot.isActive(on: visit.civilDate))
    }

    @ViewBuilder
    private func bookedRoster(_ appointment: Appointment) -> some View {
        if appointment.displayName != slot.displayName {
            LabeledContent("Booked for", value: appointment.displayName)
        }
    }

    private func bookedDetails(_ booked: StandingWeekReview.BookedVisit, occurrence: Date) -> some View {
        let appointment = booked.appointment
        let outcome = practice.visitAttendance[appointment.id]
        let status = outcome?.rawValue ?? (booked.canCancel
            ? (booked.confirmed ? "Time locked" : "Booked") : "Attendance recorded")
        return VStack(alignment: .leading, spacing: 8) {
            visitSummary(appointment.time, status: status, occurrence: occurrence)
            bookedRoster(appointment)
            HStack {
                Button(booked.confirmed ? "Unlock Time" : "Lock Time") {
                    save { try practice.setConfirmation(!booked.confirmed, for: appointment, expectedRevisionIDs: booked.revisionIDs) }
                }
                if let move = booked.move {
                    Button("Edit Date & Time…") {
                        let time = appointment.time
                        draft = BookingDraft(appointmentID: appointment.id, clientID: appointment.client.id,
                                             day: time.start, clockTime: clockTime(time), duration: String(time.duration),
                                             originalTime: time, groupName: appointment.group?.name, standingMove: move)
                    }
                }
                if booked.canCancel {
                    Button("Cancel This Visit…") { destructiveAction = .cancel(booked) }
                }
            }
            if booked.canCancel {
                Button("Planned Attendees…") { openPlanning(.booking(appointment)) }
            }
            if booked.canCancel || outcome != nil {
                visitAttendanceActions(for: appointment, outcome: outcome, hasAttendeePlan: booked.hasAttendeePlan,
                                       hasSharedOutcome: practice.sharedAttendanceIDs.contains(appointment.id),
                                       hasSoloOutcome: practice.legacySoloAttendanceIDs.contains(appointment.id),
                                       corrections: { practice.attendanceCorrections(for: appointment) },
                                       record: { kind in record(kind, target: .booking(appointment)) },
                                       openGroup: { mode in openAttendance(.booking(appointment), mode: mode) },
                                       correct: { preview, id in save { try practice.correctAttendance(preview, id: id) } })
            }
        }
    }

    private func scheduleMenu(_ visit: StandingVisit?) -> some View {
        Menu("Weekly Schedule") {
            if let visit, let time = visit.time {
                Button("Edit This and Future Weekly Visits…") {
                    draft = BookingDraft(day: time.start, clockTime: clockTime(time), duration: String(time.duration),
                                         isStanding: true, standingRevision: visit)
                }
            }
            if let visit {
                Button("End Weekly Repeats…", role: .destructive) { destructiveAction = .end(visit) }
            }
            Button("Remove Schedule and Cancel Future Bookings…", role: .destructive) {
                do { deletion = try practice.store.previewStandingDeletion(slotID: slot.id) }
                catch { self.error = weeklyScheduleSaveMessage(error) }
            }
        }
        .fixedSize()
    }

    private func remove(_ action: VisitRemoval) {
        save {
            switch action {
            case .skip(let visit, let day):
                try practice.deleteStandingVisit(visit, on: day)
            case .cancel(let booked):
                try practice.deleteBooking(booked.appointment, expectedRevisionIDs: booked.revisionIDs)
            case .end(let visit):
                try practice.endStandingSlot(from: visit)
            }
        }
    }

    private func openPlanning(_ target: PlannedAttendeesTarget) {
        do { plannedAttendees = try practice.store.reviewPlannedAttendees(for: target) }
        catch { self.error = "This visit’s plans changed. Choose the visit again." }
    }

    private func openAttendance(_ target: PlannedAttendeesTarget, mode: GroupAttendanceEditor.Mode) {
        do {
            let session = switch target {
            case .booking(let appointment): try practice.store.groupAttendanceSession(for: appointment)
            case .proposal(let visit): try practice.store.groupAttendanceSession(for: visit)
            }
            groupAttendance = AttendanceSheet(session: session, mode: mode)
        } catch {
            self.error = saveMessage(error)
        }
    }

    private func record(_ kind: AttendanceKind, target: PlannedAttendeesTarget) {
        do {
            switch target {
            case .booking(let appointment): try practice.recordAttendance(kind, for: appointment)
            case .proposal(let visit): try practice.recordAttendance(kind, for: visit)
            }
            reload()
        } catch AttendanceError.attendeesNeedReview {
            openAttendance(target, mode: .attendance)
        } catch {
            reload()
            self.error = saveMessage(error)
        }
    }

    private func save(_ action: () throws -> Void) {
        do { try action() }
        catch { self.error = weeklyScheduleSaveMessage(error) }
        reload()
    }

    private func reload() {
        loadFailed = false
        do {
            let week = try practice.store.reviewStandingWeek(slotID: slot.id, inWeekOf: day)
            review = (occurrenceDay, week)
        } catch {
            review = nil
            loadFailed = true
        }
    }

    private func stepWeek(_ days: Int) {
        day = practice.calendar.date(byAdding: .day, value: days, to: day) ?? day
    }

    private func clockTime(_ time: AppointmentTime) -> Date {
        Date(timeIntervalSinceReferenceDate: TimeInterval(time.minuteOfDay * 60))
    }
}

struct InlineGroupDraft {
    let client: Client
    let group: ClientGroup?
    let pricing: SessionPricing
    let scheduleHandover: GroupScheduleHandover?
    private let originalPlanID: UUID?
    private let originalDuration: Int?
    var planID: UUID?
    var duration: Int?
    var additions: [UUID] = []
    var removedMemberID: UUID?
    var useWeeklySchedule = false
    var message: String?

    init(client: Client, offer: GroupPurchaseOffer, scheduleHandover: GroupScheduleHandover?) {
        self.client = client
        group = offer.group
        pricing = offer.pricing
        self.scheduleHandover = scheduleHandover
        originalPlanID = offer.plan?.id
        originalDuration = offer.pricing.durations.first { $0 == offer.defaultDuration }
        planID = originalPlanID
        duration = originalDuration
    }

    var title: String { group?.roster.name ?? "a new group for \(client.name)" }
    var members: [Client] { group?.members ?? [client] }
    var memberCount: Int { members.filter { $0.id != removedMemberID }.count + additions.count }
    var hasChanges: Bool {
        useWeeklySchedule || removedMemberID != nil || !additions.isEmpty ||
            planID != originalPlanID || duration != originalDuration
    }
    var canSave: Bool {
        hasChanges && memberCount >= (group == nil ? 2 : 1) && memberCount <= pricing.maximumPeople &&
            planID != nil && duration != nil && (scheduleHandover == nil || useWeeklySchedule)
    }
}

@Observable @MainActor
final class InlineGroupEdits {
    private(set) var drafts: [UUID: InlineGroupDraft] = [:]
    private(set) var destinationID: UUID?

    var destination: InlineGroupDraft? { destinationID.flatMap { drafts[$0] } }

    func key(for client: Client, in practice: CalendarPractice) -> UUID {
        practice.group(for: client.id)?.id ?? client.id
    }

    func open(for client: Client, in practice: CalendarPractice) throws {
        let group = practice.group(for: client.id)
        let id = group?.id ?? client.id
        if drafts[id] == nil {
            let offer = try practice.store.groupPurchaseOffer(for: client.id)
            guard offer.group?.id == group?.id else { throw ClientGroupError.groupChanged }
            let handover = group == nil ? try practice.store.groupScheduleHandover(for: client.id) : nil
            drafts[id] = InlineGroupDraft(client: client, offer: offer, scheduleHandover: handover)
        }
        destinationID = id
    }

    func activate(_ id: UUID) {
        if drafts[id] != nil { destinationID = id }
    }

    func add(_ clientID: UUID, to id: UUID, in practice: CalendarPractice) {
        guard var draft = drafts[id], let client = practice.clients.first(where: { $0.id == clientID }) else { return }
        let now = Date.now
        let tomorrow = practice.calendar.dateInterval(of: .day, for: now)?.end ?? now
        let message: String?
        if draft.members.contains(where: { $0.id == clientID }) || draft.additions.contains(clientID) {
            message = "\(client.name) is already on the member list."
        } else if let group = practice.group(for: clientID) {
            message = "\(client.name) already belongs to \(group.roster.name)."
        } else if !client.isActive(on: AppointmentTime.dayKey(now, in: practice.calendar)) {
            message = "\(client.name) must be active to join a group."
        } else if practice.standingSlots.contains(where: {
            $0.group == nil && $0.client.id == clientID && $0.hasVisits(onOrAfter: tomorrow)
        }) {
            message = "Start Create Group from \(client.name)’s card to use their weekly schedule."
        } else if draft.memberCount >= draft.pricing.maximumPeople {
            message = "This group has reached the maximum people per session in Settings."
        } else {
            draft.additions.append(clientID)
            message = nil
        }
        draft.message = message
        drafts[id] = draft
    }

    func binding(for id: UUID, initial: InlineGroupDraft) -> Binding<InlineGroupDraft> {
        Binding(get: { self.drafts[id] ?? initial }, set: { if self.drafts[id] != nil { self.drafts[id] = $0 } })
    }

    func save(_ id: UUID, in practice: CalendarPractice) {
        guard let draft = drafts[id], draft.canSave, let planID = draft.planID, let duration = draft.duration else { return }
        let defaults = GroupDefaults(planID: planID, duration: duration)
        do {
            if let group = draft.group {
                try practice.saveGroup(group, defaults: defaults, adding: draft.additions, removing: draft.removedMemberID)
            } else {
                try practice.createGroup(memberIDs: [draft.client.id] + draft.additions, defaults: defaults,
                                         handingOver: draft.useWeeklySchedule ? draft.scheduleHandover : nil)
            }
            close(id)
        } catch {
            drafts[id]?.message = saveMessage(error)
        }
    }

    func close(_ id: UUID) {
        drafts.removeValue(forKey: id)
        if destinationID == id { destinationID = nil }
    }

    func discardAll() {
        drafts.removeAll()
        destinationID = nil
    }
}

struct InlineGroupEditor: View {
    let practice: CalendarPractice
    @Binding var draft: InlineGroupDraft
    let save: () -> Void
    let cancel: () -> Void
    @Environment(\.groupMemberDropHighlighted) private var targetingMembers

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(draft.group == nil ? "Create Group" : "Edit Group")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            if let group = draft.group {
                Text(group.roster.name).foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 8) {
                let details = practice.clientSidebarDetails
                Text("Members").font(.subheadline.weight(.semibold))
                ForEach(draft.members) { member in
                    let pendingRemoval = member.id == draft.removedMemberID
                    HStack {
                        memberLabel(member, detail: details[member.id])
                        Spacer()
                        if draft.members.count > 1 {
                            Button(pendingRemoval ? "Keep" : "Remove") {
                                draft.removedMemberID = pendingRemoval ? nil : member.id
                                draft.message = nil
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("\(pendingRemoval ? "Keep" : "Remove") \(member.name)")
                            .disabled(draft.removedMemberID != nil && !pendingRemoval)
                        }
                    }
                    if pendingRemoval {
                        Text("Leaves the group when you save.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }
                ForEach(draft.additions, id: \.self) { id in
                    if let member = practice.clients.first(where: { $0.id == id }) {
                        HStack {
                            memberLabel(member, detail: details[id])
                            Spacer()
                            Button {
                                draft.additions.removeAll { $0 == id }
                                draft.message = nil
                            } label: {
                                Image(systemName: "minus.circle")
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("Remove \(member.name) from draft")
                        }
                    }
                }
                Text("Drag clients here or highlight a search result and press ⌘Return.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
            .background(targetingMembers ? Color.accentColor.opacity(0.14) : Color.secondary.opacity(0.06),
                        in: RoundedRectangle(cornerRadius: 6))
            .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(.secondary.opacity(0.35), style: StrokeStyle(dash: [4, 3])) }
            .groupMemberDropTarget()

            if draft.removedMemberID != nil {
                Text("Booked visits keep their rosters. The weekly schedule and unused prepaid sessions stay with the group.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            if let handover = draft.scheduleHandover {
                let format = Date.FormatStyle(calendar: practice.calendar, timeZone: practice.store.timeZone)
                Toggle("Use this weekly schedule", isOn: $draft.useWeeklySchedule)
                    .toggleStyle(.checkbox)
                ForEach(handover.slots) { slot in
                    Text("\(slot.firstTime.start.formatted(format.weekday(.wide).hour().minute())) · \(slot.firstTime.duration) min")
                }
                Text("Starting \(handover.effectiveDay.formatted(format.month(.abbreviated).day())), unbooked visits use the group roster. Booked visits stay solo.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            Picker("Pricing plan", selection: $draft.planID) {
                if draft.planID == nil { Text("Choose a plan").tag(nil as UUID?) }
                ForEach(draft.pricing.plans) { Text($0.name).tag(Optional($0.id)) }
            }
            Picker("Default session length", selection: $draft.duration) {
                if draft.duration == nil { Text("Choose a duration").tag(nil as Int?) }
                ForEach(draft.pricing.durations, id: \.self) { Text("\($0) minutes").tag(Optional($0)) }
            }
            if let message = draft.message {
                Text(message).foregroundStyle(.secondary)
            } else if draft.pricing.plans.isEmpty || draft.pricing.durations.isEmpty {
                Text("Set up pricing plans and session lengths in SlotIt Settings.").foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel, action: cancel)
                Button(draft.group == nil ? "Create Group" : "Save Group", action: save)
                    .buttonStyle(.borderedProminent)
                    .disabled(!draft.canSave)
            }
        }
    }

    private func memberLabel(_ member: Client, detail: String?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(member.name)
            if let detail {
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

enum GroupMemberDragSpace {
    static let name = "Clients workspace"
}

struct GroupMemberDropFrame: PreferenceKey {
    static let defaultValue: CGRect? = nil

    static func reduce(value: inout CGRect?, nextValue: () -> CGRect?) {
        value = nextValue() ?? value
    }
}

extension EnvironmentValues {
    @Entry var groupMemberDropHighlighted = false
}

extension View {
    func groupMemberDropTarget() -> some View {
        background {
            GeometryReader { geometry in
                Color.clear.preference(key: GroupMemberDropFrame.self,
                                       value: geometry.frame(in: .named(GroupMemberDragSpace.name)))
            }
        }
    }
}
