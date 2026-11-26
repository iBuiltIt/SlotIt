import SwiftUI
import SlotItDomain
import SlotItStore

struct ClientGroupSection: View {
    let practice: CalendarPractice
    let client: Client
    let archived: Bool
    let edits: InlineGroupEdits

    @State private var standingDraft: BookingDraft?
    @State private var pricing: SessionPricing?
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
        .task(id: group?.revisionID) {
            if group != nil { pricing = try? practice.store.sessionPricing().settings }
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
                                                 duration: "60", isStanding: true, fixedStandingClient: true)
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
    private struct DropInSheet: Identifiable {
        let slot: StandingSlot
        let start: Date
        let managing: Bool
        var id: UUID { slot.id }
    }

    let practice: CalendarPractice
    let archived: Bool
    let slots: [StandingSlot]
    var add: (() -> Void)? = nil

    @State private var change: WeeklyScheduleChange?
    @State private var deletion: StandingDeletionPreview?
    @State private var dropInSheet: DropInSheet?
    @State private var deletionError: String?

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
                let next = firstOccurrence(of: slot, onOrAfter: .now)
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
                        let hasScheduledVisit = slot.visit(on: first) != nil
                        let hasUpcomingVisit = slot.visit(on: next) != nil
                        let defaultDay = hasUpcomingVisit ? next : first
                        Menu {
                            if hasScheduledVisit {
                                Button("Book One Week…") {
                                    change = WeeklyScheduleChange(slot: slot, day: defaultDay, action: .book)
                                }
                            }
                            Button("Move Booked Visit…") {
                                change = WeeklyScheduleChange(slot: slot, day: defaultDay, action: .moveBooking)
                            }
                            Button("Confirm or Unconfirm Visit…") {
                                change = WeeklyScheduleChange(slot: slot, day: defaultDay, action: .confirmBooking)
                            }
                            Button("Visit Attendance…") {
                                change = WeeklyScheduleChange(slot: slot, day: defaultDay, action: .attendance)
                            }
                            Button("Cancel Booked Visit…") {
                                change = WeeklyScheduleChange(slot: slot, day: defaultDay, action: .cancelBooking)
                            }
                            Button("Restore Cancelled Booking…") {
                                change = WeeklyScheduleChange(slot: slot, day: defaultDay, action: .reinstateBooking)
                            }
                            if hasUpcomingVisit {
                                Button("Edit Weekly Schedule…") {
                                    change = WeeklyScheduleChange(slot: slot, day: next, action: .edit)
                                }
                                Button("Skip One Week…") {
                                    change = WeeklyScheduleChange(slot: slot, day: next, action: .skip)
                                }
                            }
                            if hasScheduledVisit {
                                Button("Restore Skipped Week…") {
                                    change = WeeklyScheduleChange(slot: slot, day: defaultDay, action: .restore)
                                }
                            }
                            if hasUpcomingVisit {
                                Button("End Weekly Schedule…", role: .destructive) {
                                    change = WeeklyScheduleChange(slot: slot, day: next, action: .end)
                                }
                            }
                            if slot.group != nil {
                                if hasUpcomingVisit {
                                    Button("Schedule Drop-in…") {
                                        dropInSheet = DropInSheet(slot: slot, start: next, managing: false)
                                    }
                                }
                                Button("Manage Scheduled Drop-ins…") {
                                    dropInSheet = DropInSheet(slot: slot, start: next, managing: true)
                                }
                            }
                            Button("Delete Weekly Appointment…", role: .destructive) {
                                do {
                                    deletion = try practice.store.previewStandingDeletion(slotID: slot.id)
                                } catch {
                                    deletionError = weeklyScheduleSaveMessage(error)
                                }
                            }
                        } label: {
                            Image(systemName: "ellipsis.circle")
                        }
                        .accessibilityLabel("Weekly schedule actions for \(label)")
                        .help("Weekly schedule actions")
                        .fixedSize()
                    }
                }
            }
        }
        .sheet(item: $change) { change in
            WeeklyScheduleChangeEditor(practice: practice, change: change)
                .environment(\.calendar, practice.calendar)
                .environment(\.timeZone, practice.store.timeZone)
        }
        .sheet(item: $deletion) { preview in
            WeeklyAppointmentDeletionReview(practice: practice, preview: preview)
        }
        .sheet(item: $dropInSheet) { sheet in
            if sheet.managing {
                ScheduledDropInManagement(practice: practice, slot: sheet.slot)
            } else {
                ScheduledDropInEditor(practice: practice, slot: sheet.slot, start: sheet.start)
            }
        }
        .saveError($deletionError)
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
    @Environment(\.dismiss) private var dismiss
    @State private var error: String?
    @State private var changed = false
    @State private var requestID = UUID()

    private var format: Date.FormatStyle {
        Date.FormatStyle(calendar: practice.calendar, timeZone: practice.store.timeZone)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Delete Weekly Appointment?").font(.headline).accessibilityAddTraits(.isHeader)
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
                Text("The schedule or its bookings changed. Open Delete Weekly Appointment again to review the latest visits.")
                    .foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Delete Weekly Appointment", role: .destructive, action: delete)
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

private struct WeeklyScheduleChange: Identifiable {
    enum Action {
        case book, moveBooking, confirmBooking, attendance, cancelBooking, reinstateBooking, edit, skip, restore, end
    }

    let slot: StandingSlot
    let day: Date
    let action: Action

    var id: UUID { slot.id }
}

private struct WeeklyScheduleChangeEditor: View {
    let practice: CalendarPractice
    let change: WeeklyScheduleChange
    @State private var day: Date
    @State private var draft: BookingDraft?
    @State private var error: String?
    @State private var weekCheck: (visit: StandingVisit, booking: BookingState?, issue: ScheduleError?)?
    @State private var moveCheck: (day: Date, review: StandingMoveReview)?
    @State private var bookedCheck: (day: Date, review: StandingBookedVisitReview)?
    @State private var cancellationCheck: (day: Date, preview: StandingCancellationPreview)?
    @State private var reinstatementCheck: (day: Date, preview: StandingReinstatementPreview)?
    @State private var groupAttendance: (session: GroupAttendanceSession, mode: GroupAttendanceEditor.Mode)?
    @Environment(\.dismiss) private var dismiss

    init(practice: CalendarPractice, change: WeeklyScheduleChange) {
        self.practice = practice
        self.change = change
        _day = State(initialValue: change.day)
    }

    private var title: String {
        switch change.action {
        case .book: "Book One Week"
        case .moveBooking: "Move Booked Visit"
        case .confirmBooking: "Confirm or Unconfirm Visit"
        case .attendance: "Visit Attendance"
        case .cancelBooking: "Cancel Booked Visit"
        case .reinstateBooking: "Restore Cancelled Booking"
        case .edit: "Edit Weekly Schedule"
        case .skip: "Skip One Week"
        case .restore: "Restore Skipped Week"
        case .end: "End Weekly Schedule"
        }
    }

    private var weekLabel: String {
        switch change.action {
        case .book: "Week to book"
        case .moveBooking, .confirmBooking, .attendance, .cancelBooking, .reinstateBooking: "Original week"
        case .edit, .end: "First affected week"
        case .skip: "Week to skip"
        case .restore: "Week to restore"
        }
    }

    var body: some View {
        if let draft {
            BookingEditor(practice: practice, draft: draft) { _ in }
        } else if let groupAttendance {
            GroupAttendanceEditor(practice: practice, session: groupAttendance.session, mode: groupAttendance.mode)
        } else {
            weekPicker
        }
    }

    private var weekPicker: some View {
        let slot = change.slot
        let occurrenceDay = slot.occurrenceDay(inWeekOf: day)
        let visit = slot.visit(on: occurrenceDay).flatMap { visit in
            visit.slot.group?.id == slot.group?.id ? visit : nil
        }
        let available = weekCheck.map { $0.visit == visit && $0.booking == nil && $0.issue == nil } == true
        let restorable = weekCheck.flatMap { check in
            check.visit == visit && check.booking?.canRestoreStandingProposal == true ? check.booking : nil
        }
        let cancellation = cancellationCheck.flatMap { $0.day == occurrenceDay ? $0.preview : nil }
        let reinstatement = reinstatementCheck.flatMap { $0.day == occurrenceDay ? $0.preview : nil }
        let move = moveCheck.flatMap { $0.day == occurrenceDay ? $0.review : nil }
        let booked = bookedCheck.flatMap { $0.day == occurrenceDay ? $0.review : nil }
        let reviewsBooking = switch change.action {
        case .moveBooking, .confirmBooking, .attendance, .cancelBooking, .reinstateBooking: true
        default: false
        }
        let message = switch change.action {
        case .moveBooking: moveMessage(move)
        case .confirmBooking, .attendance: bookedMessage(booked)
        case .cancelBooking: cancellationMessage(cancellation)
        case .reinstateBooking: reinstatementMessage(reinstatement)
        default: weekMessage(for: visit)
        }
        let format = Date.FormatStyle(calendar: practice.calendar, timeZone: practice.store.timeZone)
        return VStack(alignment: .leading, spacing: 14) {
            Text(title).font(.headline).accessibilityAddTraits(.isHeader)
            Text("\(slot.displayName) · \(slot.firstTime.start.formatted(format.weekday(.wide).hour().minute()))")
            DatePicker(weekLabel, selection: $day, displayedComponents: .date)
            if reviewsBooking {
                if let appointment = move?.appointment ?? booked?.appointment ?? cancellation?.appointment ?? reinstatement?.appointment {
                    LabeledContent(change.action == .reinstateBooking ? "Last booked for" : "Booked for",
                                   value: appointment.time.start.formatted(format.weekday(.wide).month(.abbreviated).day().year()))
                    LabeledContent("Time", value: bookingTimeRange(appointment.time, format: format))
                    if appointment.group != nil {
                        LabeledContent("Booked group", value: appointment.displayName)
                    }
                }
                if change.action == .confirmBooking, case .booked(_, let confirmed, _) = booked {
                    LabeledContent("Status", value: confirmed ? "Confirmed" : "Booked")
                }
            } else if visit != nil {
                LabeledContent("Scheduled day", value: occurrenceDay.formatted(format.weekday(.wide).month(.abbreviated).day().year()))
                if change.action == .book, let time = visit?.time {
                    LabeledContent("Time", value: bookingTimeRange(time, format: format))
                }
            } else {
                Text("This weekly schedule has no visit in the selected week.")
                    .foregroundStyle(.secondary)
            }
            if let message {
                Text(message)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if change.action == .attendance, let appointment = booked?.appointment, appointment.time.end <= .now {
                attendanceControls(for: appointment)
            }
            HStack {
                Spacer()
                Button(closeLabel, role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                switch change.action {
                case .confirmBooking:
                    if case .booked(let appointment, let confirmed, let revisions) = booked {
                        Button(confirmed ? "Unconfirm Visit" : "Confirm Visit") {
                            do {
                                try practice.setConfirmation(!confirmed, for: appointment, expectedRevisionIDs: revisions)
                                checkBooked(on: occurrenceDay)
                            } catch {
                                checkBooked(on: occurrenceDay)
                                self.error = error as? BookingError == .unresolvedConflict
                                    ? "Resolve this visit’s booking conflict before changing confirmation."
                                    : weeklyScheduleSaveMessage(error)
                            }
                        }
                    }
                case .attendance:
                    EmptyView()
                case .moveBooking:
                    if case .ready(let selection) = move {
                        Button("Choose New Time…") {
                            let appointment = selection.appointment
                            let time = appointment.time
                            draft = BookingDraft(appointmentID: appointment.id, clientID: appointment.client.id,
                                                 day: time.start,
                                                 clockTime: Date(timeIntervalSinceReferenceDate: TimeInterval(time.minuteOfDay * 60)),
                                                 duration: String(time.duration), originalTime: time,
                                                 groupName: appointment.group?.name, standingMove: selection)
                        }
                        .keyboardShortcut(.defaultAction)
                    } else {
                        Button("Choose New Time…") {}.disabled(true)
                    }
                case .cancelBooking:
                    if case .ready(let appointment, let revisions) = cancellation {
                        Button("Cancel This Visit", role: .destructive) {
                            do {
                                try practice.deleteBooking(appointment, expectedRevisionIDs: revisions)
                                dismiss()
                            } catch {
                                checkCancellation(on: occurrenceDay)
                                self.error = error as? BookingError == .visitHasRecordedOutcome
                                    ? cancellationMessage(.hasAttendance(appointment))
                                    : weeklyScheduleSaveMessage(error)
                            }
                        }
                    } else {
                        Button("Cancel This Visit", role: .destructive) {}.disabled(true)
                    }
                case .reinstateBooking:
                    if case .ready(let appointment, let heads) = reinstatement {
                        Button("Restore Booking") {
                            do {
                                try practice.restoreCancelledBooking(appointment, expectedHeads: heads)
                                dismiss()
                            } catch {
                                checkReinstatement(on: occurrenceDay)
                                self.error = weeklyScheduleSaveMessage(error)
                            }
                        }
                    } else {
                        Button("Restore Booking") {}.disabled(true)
                    }
                case .book:
                    Button("Book This Visit") {
                        guard let visit, available else { return }
                        do {
                            try practice.bookStandingVisit(visit)
                            dismiss()
                        } catch {
                            checkWeek(for: visit)
                            self.error = weeklyScheduleSaveMessage(error)
                        }
                    }
                    .disabled(!available)
                case .end:
                    Button("End Weekly Schedule", role: .destructive) {
                        guard let visit else { return }
                        do {
                            try practice.endStandingSlot(from: visit)
                            dismiss()
                        } catch {
                            self.error = weeklyScheduleSaveMessage(error)
                        }
                    }
                    .disabled(visit == nil)
                case .skip:
                    Button("Skip This Visit", role: .destructive) {
                        guard let visit, available else { return }
                        do {
                            try practice.deleteStandingVisit(visit, on: occurrenceDay)
                            dismiss()
                        } catch {
                            checkWeek(for: visit)
                            self.error = weeklyScheduleSaveMessage(error)
                        }
                    }
                    .disabled(!available)
                case .restore:
                    Button("Restore Visit") {
                        guard let visit, let restorable else { return }
                        do {
                            try practice.restoreSkippedStandingVisit(visit, expectedHeads: restorable.headIDs)
                            dismiss()
                        } catch {
                            checkWeek(for: visit)
                            self.error = weeklyScheduleSaveMessage(error)
                        }
                    }
                    .disabled(restorable == nil)
                case .edit:
                    Button("Continue") {
                        guard let visit else { return }
                        draft = BookingDraft(day: occurrenceDay,
                                             clockTime: Date(timeIntervalSinceReferenceDate: TimeInterval(slot.firstTime.minuteOfDay * 60)),
                                             duration: String(slot.firstTime.duration), isStanding: true, standingRevision: visit)
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(visit == nil)
                }
            }
        }
        .padding(22)
        .frame(width: 430)
        .task(id: occurrenceDay) {
            switch change.action {
            case .moveBooking: checkMove(on: occurrenceDay)
            case .confirmBooking, .attendance: checkBooked(on: occurrenceDay)
            case .cancelBooking: checkCancellation(on: occurrenceDay)
            case .reinstateBooking: checkReinstatement(on: occurrenceDay)
            case .book, .skip, .restore: checkWeek(for: visit)
            case .edit, .end: break
            }
        }
        .saveError($error)
    }

    private var closeLabel: String {
        switch change.action {
        case .cancelBooking: "Keep Visit"
        case .confirmBooking, .attendance: "Done"
        default: "Cancel"
        }
    }

    private func attendanceControls(for appointment: Appointment) -> some View {
        let outcome = practice.visitAttendance[appointment.id]
        return VStack(alignment: .leading, spacing: 8) {
            LabeledContent("Attendance", value: outcome?.rawValue ?? "Not recorded")
            bookedVisitAttendanceActions(for: appointment, outcome: outcome,
                                         corrections: { practice.attendanceCorrections(for: appointment) },
                                         record: { kind in
                                             do { try practice.recordAttendance(kind, for: appointment) }
                                             catch { self.error = saveMessage(error) }
                                         },
                                         openGroup: { mode in
                                             do {
                                                 let session = try practice.store.groupAttendanceSession(for: appointment)
                                                 groupAttendance = (session, mode)
                                             } catch { self.error = saveMessage(error) }
                                         },
                                         correct: { preview, id in
                                             do { try practice.correctAttendance(preview, id: id) }
                                             catch { self.error = saveMessage(error) }
                                         })
        }
    }

    private func checkBooked(on day: Date) {
        bookedCheck = nil
        do {
            let review = try practice.store.reviewStandingBookedVisit(slotID: change.slot.id, inWeekOf: day)
            bookedCheck = (day, review)
        } catch {
            self.error = "SlotIt couldn’t check this week’s booking. Choose the week again."
        }
    }

    private func bookedMessage(_ review: StandingBookedVisitReview?) -> String? {
        switch review {
        case .booked(let appointment, _, _):
            if change.action == .attendance, appointment.time.end > .now {
                return "Attendance can be recorded after this visit ends."
            }
            return nil
        case .noBooking: return "There’s no booked visit for this schedule in the selected week."
        case .cancelled: return "This booking has been cancelled."
        case .conflict: return "Resolve this visit’s booking conflict before making changes."
        case nil: return "Choose any date in the visit’s original week."
        }
    }

    private func checkMove(on day: Date) {
        moveCheck = nil
        do {
            let review = try practice.store.reviewStandingMove(slotID: change.slot.id, inWeekOf: day)
            moveCheck = (day, review)
        } catch {
            self.error = "SlotIt couldn’t check this week’s booking. Choose the week again."
        }
    }

    private func moveMessage(_ review: StandingMoveReview?) -> String {
        switch review {
        case .ready: "Choose a new date or time for this visit."
        case .noBooking: "There’s no booked visit for this schedule in the selected week."
        case .conflict: bookedVisitMoveMessage(BookingError.unresolvedConflict)
        case .blocked(_, let issue): bookedVisitMoveMessage(issue)
        case nil: "Choose any date in the visit’s original week."
        }
    }

    private func checkCancellation(on day: Date) {
        cancellationCheck = nil
        do {
            let preview = try practice.store.previewStandingCancellation(slotID: change.slot.id, inWeekOf: day)
            cancellationCheck = (day, preview)
        } catch {
            self.error = "SlotIt couldn’t check this week’s booking. Choose the week again."
        }
    }

    private func cancellationMessage(_ preview: StandingCancellationPreview?) -> String {
        switch preview {
        case .ready: "Cancelling frees the booked time for this visit."
        case .noBooking: "There’s no booked visit for this schedule in the selected week."
        case .cancelled: "This booking has already been cancelled."
        case .conflict: "Resolve this visit’s booking conflict before cancelling."
        case .hasAttendance: "Clear this visit’s attendance or resolve its attendance review before cancelling."
        case nil: "Choose any date in the visit’s original week."
        }
    }

    private func checkReinstatement(on day: Date) {
        reinstatementCheck = nil
        do {
            let preview = try practice.store.previewStandingReinstatement(slotID: change.slot.id, inWeekOf: day)
            reinstatementCheck = (day, preview)
        } catch {
            self.error = "SlotIt couldn’t check this week’s booking. Choose the week again."
        }
    }

    private func reinstatementMessage(_ preview: StandingReinstatementPreview?) -> String {
        switch preview {
        case .ready: "Restore this visit at its last booked time."
        case .blocked(_, let issue): standingBookingUnavailableReason(issue)
        case .noCancellation: "There’s no cancelled booking for this schedule in the selected week."
        case .skipped: "This visit was skipped. Use Restore Skipped Week to bring back the proposal."
        case .conflict: "Resolve this visit’s booking conflict before restoring."
        case .hasAttendance: "Clear this visit’s attendance or resolve its attendance review before restoring."
        case nil: "Choose any date in the visit’s original week."
        }
    }

    private func checkWeek(for visit: StandingVisit?) {
        weekCheck = nil
        guard let visit else { return }
        do {
            if change.action == .book {
                let preview = try practice.store.previewStandingBooking(visit)
                weekCheck = (visit, preview.booking, preview.issue)
            } else if visit.time != nil, visit.slot.isActive(on: visit.civilDate) {
                let history = try practice.store.bookingHistory(appointmentID: visit.id)
                weekCheck = (visit, BookingSchedule.project(history).first, nil)
            }
        } catch {
            self.error = error as? BookingError == .appointmentChanged
                ? weeklyScheduleSaveMessage(error)
                : "SlotIt couldn’t check this week’s booking. Choose the week again."
        }
    }

    private func weekMessage(for visit: StandingVisit?) -> String {
        switch change.action {
        case .moveBooking, .confirmBooking, .attendance, .cancelBooking, .reinstateBooking:
            return "Choose any date in the visit’s original week."
        case .edit:
            return "Choose any date in the first affected week. Booked visits keep their dates and times."
        case .end:
            return "Unbooked visits stop from this week onward. Booked visits keep their dates and times."
        case .book, .skip:
            if let weekCheck, weekCheck.visit == visit {
                if let issue = weekCheck.issue { return standingBookingUnavailableReason(issue) }
                switch weekCheck.booking?.phase {
                case .cancelled: return "This visit has already been skipped or cancelled."
                case .conflict: return "This visit has a booking conflict."
                case .scheduled, .confirmed: return "This visit is already booked."
                case nil:
                    return change.action == .book ? "Book this date on the weekly schedule."
                        : "Skipping this visit frees its time for the selected week."
                }
            }
            return change.action == .book ? "Choose any date in the week you want to book."
                : "Choose any date in the week you want to skip."
        case .restore:
            if let weekCheck, weekCheck.visit == visit {
                switch weekCheck.booking?.phase {
                case .cancelled:
                    return weekCheck.booking?.canRestoreStandingProposal == true
                        ? "Restore this date as an unbooked visit."
                        : "This visit was booked and then cancelled."
                case .conflict: return "This visit has a booking conflict."
                case .scheduled, .confirmed: return "This visit is already booked."
                case nil: return "This week hasn’t been skipped."
                }
            }
            return "Choose any date in the skipped week."
        }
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

    init(client: Client, group: ClientGroup?, pricing: SessionPricing, scheduleHandover: GroupScheduleHandover?) {
        self.client = client
        self.group = group
        self.pricing = pricing
        self.scheduleHandover = scheduleHandover
        let storedPlan = group?.defaults.planID ?? pricing.plans.first?.id
        let storedDuration = group?.defaults.duration ?? pricing.durations.first
        originalPlanID = pricing.plans.first { $0.id == storedPlan }?.id
        originalDuration = pricing.durations.first { $0 == storedDuration }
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
            let pricing = try practice.store.sessionPricing().settings
            let handover = group == nil ? try practice.store.groupScheduleHandover(for: client.id) : nil
            drafts[id] = InlineGroupDraft(client: client, group: group, pricing: pricing, scheduleHandover: handover)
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
