import SwiftUI
import SlotItDomain
import SlotItStore

struct GroupMembersView: View {
    let practice: CalendarPractice
    let groupID: UUID
    let openPerson: (UUID) -> Void

    var body: some View {
        if let group = practice.groups.first(where: { $0.id == groupID }) {
            VStack(alignment: .leading, spacing: 0) {
                Text(group.roster.name)
                    .font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
                    .padding(22)
                Divider()
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(group.members) { member in
                            let detail = practice.clientSidebarDetails[member.id]
                            Button {
                                openPerson(member.id)
                            } label: {
                                Text(detail.map { "\(member.name) (\($0))" } ?? member.name)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.link)
                            .padding(.vertical, 8)
                            Divider()
                        }
                    }
                    .padding(.horizontal, 22)
                    .padding(.top, 8)
                }
            }
        } else {
            ContentUnavailableView("Group unavailable", systemImage: "person.2")
        }
    }
}

struct PastGroupView: View {
    let practice: CalendarPractice
    let groupID: UUID
    let openPerson: (UUID) -> Void
    let openHistory: () -> Void

    var body: some View {
        if let group = practice.disbandedGroups.first(where: { $0.id == groupID }),
           let member = group.members.first {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text(group.roster.name).font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
                    Text("Disbanded group").foregroundStyle(.secondary)
                    GroupOwnerRow(practice: practice, group: group, canTransfer: group.ownerID == nil)
                    let pricing = try? practice.store.sessionPricing().settings
                    LabeledContent("Pricing plan", value: pricing?.plans.first { $0.id == group.defaults.planID }?.name ?? "Unavailable")
                    ForEach(group.members) { member in
                        Button(member.name) { openPerson(member.id) }.buttonStyle(.link)
                    }
                    GroupPackagesView(practice: practice, group: group, memberID: member.id,
                                      archived: true, openPurchaseHistory: openHistory)
                }
                .padding(22)
                .frame(maxWidth: 580, alignment: .topLeading)
                .frame(maxWidth: .infinity, alignment: .topLeading)
            }
        } else {
            ContentUnavailableView("Group unavailable", systemImage: "person.2")
        }
    }
}

struct SessionsView: View {
    let practice: CalendarPractice
    let clientID: UUID
    let openPlanning: (PlannedAttendeesSheet) -> Void
    let openCalendar: (Date) -> Void

    @State private var visits: [SessionVisit]?
    @State private var daysAhead = 90
    @State private var daysBack = 30
    @State private var filter = VisitFilter.history
    @State private var search = ""
    @State private var loadFailed = false
    @State private var draft: BookingDraft?
    @State private var attendance: AttendanceRequest?
    @State private var payment: Appointment?
    @State private var deletion: SessionVisit?
    @State private var seriesEnd: StandingDeletionPreview?
    @State private var error: String?

    private struct AttendanceRequest: Identifiable {
        let session: GroupAttendanceSession
        let target: PlannedAttendeesTarget
        var id: UUID { session.id }
    }

    private enum VisitFilter: String, CaseIterable {
        case history = "History"
        case scheduled = "Scheduled"
        case attention = "Needs Attention"
        case removed = "Skipped and Cancelled"
        case all = "All Sessions"
    }

    private var calendar: Calendar { practice.calendar }
    private var format: Date.FormatStyle {
        Date.FormatStyle(calendar: calendar, timeZone: practice.store.timeZone)
    }

    private var client: Client? { practice.clients.first { $0.id == clientID } }
    private var includesProjections: Bool { filter != .history && filter != .removed }

    private var searchDay: Date? {
        let datePattern = /[0-9]{4}-[0-9]{2}-[0-9]{2}/
        let shortDatePattern = /[0-9]{1,2}\/[0-9]{1,2}\/[0-9]{2,4}/
        if let match = search.firstMatch(of: datePattern),
           let day = civilDay(String(match.output)) {
            return day
        }
        if let match = search.firstMatch(of: shortDatePattern),
           let date = try? Date(String(match.output), strategy: format.year(.defaultDigits).month(.defaultDigits).day()) {
            return calendar.startOfDay(for: date)
        }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Group {
                if let client {
                    Text("Session Log \(client.name)")
                } else {
                    Text("Session Log")
                }
            }
            .font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
            .padding(22)

            HStack(spacing: 12) {
                Picker("Filter sessions", selection: $filter) {
                    ForEach(VisitFilter.allCases, id: \.self) { option in Text(option.rawValue).tag(option) }
                }
                .labelsHidden()
                .fixedSize()
                HStack(spacing: 5) {
                    Image(systemName: "magnifyingglass").accessibilityHidden(true)
                    TextField("Search sessions", text: $search)
                        .textFieldStyle(.plain)
                        .accessibilityLabel("Search sessions")
                    if !search.isEmpty {
                        Button { search = "" } label: {
                            Image(systemName: "xmark.circle.fill")
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Clear search")
                    }
                }
                .padding(6)
                .frame(maxWidth: 245)
                .background(.quaternary.opacity(0.55), in: RoundedRectangle(cornerRadius: 6))
                Spacer()
                Button("New Appointment") {
                    draft = .new(day: .now, participant: client.map(BookingParticipant.client))
                }
                .disabled(client.map(practice.isArchived) ?? true)
            }
            .padding(.horizontal, 22).padding(.vertical, 9)
            Divider()

            if loadFailed {
                ContentUnavailableView {
                    Label("Couldn’t load sessions", systemImage: "calendar")
                } actions: {
                    Button("Try Again", action: reload)
                }
            } else if let visits {
                TimelineView(.everyMinute) { context in
                    visitTable(visits, asOf: context.date)
                        .onChange(of: calendar.startOfDay(for: context.date)) { reload() }
                }
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .task { reload() }
        .onChange(of: includesProjections) { reload() }
        .onChange(of: searchDay) { if includesProjections { reload() } }
        .onChange(of: practice.visitPlanningRevision) { reload() }
        .onChange(of: practice.packageBalanceRevision) { reload() }
        .sheet(item: $draft, onDismiss: reload) { value in
            BookingEditor(practice: practice, draft: value) { _ in reload() }
        }
        .sheet(item: $attendance, onDismiss: reload) { request in
            GroupAttendanceEditor(practice: practice, session: request.session, mode: .attendance) { kind in
                switch request.target {
                case .booking(let appointment): try practice.recordAttendance(kind, for: appointment)
                case .proposal(let visit): try practice.recordAttendance(kind, for: visit)
                }
            }
        }
        .sheet(item: $payment, onDismiss: reload) { appointment in
            VisitPaymentReview(practice: practice, appointment: appointment)
        }
        .sheet(item: $seriesEnd, onDismiss: reload) { preview in
            StandingSeriesEndReview(preview: preview) { try practice.deleteStandingSchedule(preview, id: UUID()) }
        }
        .confirmationDialog(deletion.flatMap(standingSlot(for:)) == nil ? "Delete this visit?" : "Delete this visit or end the series?",
                            isPresented: Binding(get: { deletion != nil }, set: { if !$0 { deletion = nil } }),
                            titleVisibility: .visible, presenting: deletion) { row in
            if row.outcome == nil && !row.issues.contains(.attendanceReview) {
                Button("Delete This Visit", role: .destructive) { remove(row) }
            }
            if let slot = standingSlot(for: row), slot.deletedOn == nil {
                Button("End Series From This Date…", role: .destructive) {
                    let start: Date
                    if case .booking(let booking) = row.source { start = booking.time?.start ?? row.time.start }
                    else { start = row.time.start }
                    perform { seriesEnd = try practice.store.previewStandingSeriesEnd(slotID: slot.id, from: start) }
                }
            }
            Button("Keep Visit", role: .cancel) {}
        } message: { row in
            Text(row.time.start.formatted(format.weekday(.wide).month(.wide).day().hour().minute()))
        }
        .saveError($error)
    }

    private func visitTable(_ visits: [SessionVisit], asOf now: Date) -> some View {
        let rows = visits.filter { row in
            let categories = categories(for: row, asOf: now)
            return (filter == .all ? !categories.isEmpty : categories.contains(filter)) &&
                matches(row, categories: categories, asOf: now)
        }.sorted { left, right in
            if left.time.start == right.time.start { return left.id.uuidString < right.id.uuidString }
            return filter == .scheduled ? left.time.start < right.time.start : left.time.start > right.time.start
        }
        return VStack(spacing: 0) {
            GeometryReader { geometry in
                visitColumns(rows, width: geometry.size.width, asOf: now)
            }
            .overlay {
                if rows.isEmpty {
                    Text(search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? emptyMessage : "No matching sessions")
                        .foregroundStyle(.secondary)
                        .allowsHitTesting(false)
                }
            }

            if includesProjections {
                HStack {
                    if filter != .scheduled {
                        Button("Show Earlier Repeats") {
                            daysBack += 30
                            reload()
                        }
                    }
                    Spacer()
                    if filter != .attention {
                        Button("Show Later Repeats") {
                            daysAhead += 90
                            reload()
                        }
                    }
                }
                .padding(.horizontal, 22).padding(.vertical, 7)
            }
        }
    }

    private func visitColumns(_ rows: [SessionVisit], width: CGFloat, asOf now: Date) -> some View {
        let dateWidth: CGFloat = 96
        let timeWidth: CGFloat = 62
        let durationWidth: CGFloat = 52
        let chargeWidth: CGFloat = filter == .scheduled ? 98 : 63
        let actionsWidth: CGFloat = 65
        // The table adds space for insets between each column and for its scroll bar.
        let remaining = max(128, width - dateWidth - timeWidth - durationWidth - chargeWidth - actionsWidth - 133)
        let groupWidth = remaining * 0.54
        return Table(rows) {
            TableColumn("Date") { row in
                Text(row.time.start.formatted(format.month(.abbreviated).day().year()))
            }
            .width(dateWidth)
            TableColumn("Start") { row in
                Text(row.time.start.formatted(format.hour().minute()))
            }
            .width(timeWidth)
            TableColumn("Duration") { row in
                Text("\(row.time.duration) min")
            }
            .width(durationWidth)
            TableColumn("Group") { row in
                Text(row.groupName ?? "").help(row.groupName ?? "")
            }
            .width(groupWidth)
            TableColumn("Status") { row in
                let label = status(for: row, asOf: now)
                Text(label).lineLimit(1).help(label)
            }
            .width(remaining - groupWidth)
            TableColumn(chargeHeading) { row in
                chargeCell(for: row, asOf: now)
            }
            .width(chargeWidth)
            TableColumn("Actions") { row in
                Menu("Actions") { actions(for: row, asOf: now) }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .accessibilityLabel("Actions for \(row.time.start.formatted(format.month().day().hour().minute()))")
            }
            .width(actionsWidth)
        }
    }

    private var chargeHeading: String {
        switch filter {
        case .all: "Charge"
        case .scheduled: "Expected Charge"
        default: "Charged"
        }
    }

    private func chargeCell(for row: SessionVisit, asOf now: Date) -> some View {
        let expected = filter == .scheduled || (filter == .all && categories(for: row, asOf: now).contains(.scheduled))
        let charges = expected ? row.expectedCharges : row.charges
        let detail = charges.map { charge -> String in
            let count = sessionCountText(charge.quarterUnits)
            let sessions = charge.quarterUnits == 4 ? "\(count) session" : "\(count) sessions"
            let package = charge.package.map { " from a \($0.people)-person package (\($0.duration) min)" } ?? ""
            return expected ? "Expected to use \(sessions)\(package)." : "\(sessions) deducted\(package)."
        }.joined(separator: "\n")
        return Group {
            if charges.isEmpty {
                Text("No")
            } else {
                Text("Yes")
                    .help(detail)
                    .accessibilityValue(detail)
            }
        }
    }

    private var emptyMessage: String {
        switch filter {
        case .history: "No attended sessions"
        case .scheduled: "No scheduled sessions"
        case .attention: "No sessions need attention"
        case .removed: "No skipped, cancelled, or missed sessions"
        case .all: "No sessions"
        }
    }

    private func categories(for row: SessionVisit, asOf now: Date) -> Set<VisitFilter> {
        var filters: Set<VisitFilter> = []
        if row.attended { filters.insert(.history) }
        if row.wasRemoved && row.isParticipant { filters.insert(.removed) }
        let unrecorded = row.isParticipant && row.outcome == nil && !row.wasRemoved
        if unrecorded && row.time.end > now && !row.issues.contains(.bookingConflict) && !row.issues.contains(.needsNewTime) {
            filters.insert(.scheduled)
        }
        if !row.issues.isEmpty || (unrecorded && row.time.end <= now) { filters.insert(.attention) }
        return filters
    }

    private func matches(_ row: SessionVisit, categories: Set<VisitFilter>, asOf now: Date) -> Bool {
        let words = search.split(whereSeparator: { $0.isWhitespace || $0 == "," })
        guard !words.isEmpty else { return true }
        let start = row.time.start
        let relativeDay: String
        if calendar.isDate(start, inSameDayAs: now) { relativeDay = "today" }
        else if let tomorrow = calendar.date(byAdding: .day, value: 1, to: now),
                calendar.isDate(start, inSameDayAs: tomorrow) { relativeDay = "tomorrow" }
        else if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
                calendar.isDate(start, inSameDayAs: yesterday) { relativeDay = "yesterday" }
        else { relativeDay = "" }
        let dateText = [
            row.time.civilDate,
            start.formatted(format.weekday(.wide).month(.wide).day().year()),
            start.formatted(format.weekday(.abbreviated).month(.abbreviated).day().year()),
            start.formatted(format.month(.defaultDigits).day().year()),
            start.formatted(format.month(.defaultDigits).day().year(.twoDigits)),
            start.formatted(format.hour().minute()),
            relativeDay
        ]
        let categoriesText = categories.map(\.rawValue)
        let fields = [row.groupName ?? "Solo Personal",
                      row.isRepeating ? "Repeating recurring repeat" : "One-off one off one-time once",
                      status(for: row, asOf: now), row.guestCount > 0 ? "Guest guests" : ""]
        let searchable = (dateText + categoriesText + row.attendeeNames + fields).joined(separator: " ")
        return words.allSatisfy { searchable.localizedStandardContains(String($0)) }
    }

    private func status(for row: SessionVisit, asOf now: Date) -> String {
        var labels = row.issues.map { issue in
            switch issue {
            case .bookingConflict: "Booking conflict"
            case .needsNewTime: "Needs a new time"
            case .attendanceReview: "Attendance needs review"
            case .needsPayment: "Needs Payment"
            case .overage: "Overage"
            }
        }
        if row.outcome == .noShow {
            labels.append("No-show")
        } else if row.wasRemoved {
            if case .booking(let booking) = row.source, booking.canRestoreStandingProposal { labels.append("Skipped") }
            else { labels.append("Cancelled") }
        } else if row.outcome == nil && labels.isEmpty {
            if row.time.end <= now { labels.append("Needs Attendance") }
            else if case .booking(let booking) = row.source, booking.phase == .confirmed { labels.append("Time locked") }
        }
        if row.isRepeating && row.outcome == nil && !row.wasRemoved { labels.append("Repeating") }
        return labels.joined(separator: " · ")
    }

    private func civilDay(_ date: String) -> Date? {
        (try? AppointmentTime(civilDate: date, minuteOfDay: 720, zone: practice.store.timeZone, duration: 1))
            .map { calendar.startOfDay(for: $0.start) }
    }

    private func standingSlot(for row: SessionVisit) -> StandingSlot? {
        switch row.source {
        case .proposal(let visit): return visit.slot
        case .booking(let booking):
            return booking.heads.first?.standingSlotID.flatMap { id in practice.standingSlots.first { $0.id == id } }
        }
    }

    @ViewBuilder
    private func actions(for row: SessionVisit, asOf now: Date) -> some View {
        switch row.source {
        case .proposal(let visit):
            if row.issues.contains(.needsNewTime) {
                Button("Edit Date & Time…") { draft = .edit(visit) }
            } else if row.time.end <= now {
                Button("Record Attendance…") { openAttendance(.proposal(visit)) }
            } else {
                Button("Planned Attendees…") { openAttendees(.proposal(visit), slot: visit.slot) }
                Button("Book This Visit") { perform { try practice.bookStandingVisit(visit) } }
                Button("Lock Time") { perform { try practice.lockTime(for: visit) } }
                Button("Edit Date & Time…") { draft = .edit(visit) }
            }
            Button("Delete…", role: .destructive) { deletion = row }
        case .booking(let booking):
            if booking.phase == .cancelled {
                restoreActions(for: booking, row: row)
            } else if let appointment = practice.appointments.first(where: { $0.id == booking.id }),
                      booking.canEdit, !row.issues.contains(.bookingConflict) {
                attendanceActions(for: appointment, row: row)
                if row.outcome == nil && !row.issues.contains(.attendanceReview) {
                    let slot = standingSlot(for: row)
                    if appointment.time.end > now && PlannedAttendeesSheet.canOpen(for: appointment.time, recurringSlot: slot,
                                                                                   outcome: practice.visitAttendance[appointment.id]) {
                        Button("Planned Attendees…") { openAttendees(.booking(appointment), slot: slot) }
                    }
                    if appointment.time.end > now {
                        Button(booking.phase == .confirmed ? "Unlock Time" : "Lock Time") {
                            perform {
                                try practice.setConfirmation(booking.phase != .confirmed, for: appointment,
                                    expectedRevisionIDs: booking.headIDs.union(booking.confirmationIDs))
                            }
                        }
                        if booking.phase != .confirmed || slot != nil {
                            Button("Edit Date & Time…") {
                                perform {
                                    let occurrence = try practice.store.editableStandingOccurrence(for: appointment)
                                    draft = .edit(appointment, standing: occurrence, locked: booking.phase == .confirmed)
                                }
                            }
                        }
                    }
                    Button("Delete…", role: .destructive) { deletion = row }
                }
            }
        }
        Button("Show in Calendar") {
            if case .booking(let booking) = row.source, let time = booking.time { openCalendar(time.start) }
            else { openCalendar(row.time.start) }
        }
    }

    @ViewBuilder
    private func restoreActions(for booking: BookingState, row: SessionVisit) -> some View {
        if booking.canRestoreStandingProposal, let visit = restorableSkip(booking, row: row) {
            Button("Restore Visit") {
                perform { try practice.restoreSkippedStandingVisit(visit, expectedHeads: booking.headIDs) }
            }
        } else if !booking.canRestoreStandingProposal, row.outcome == nil, let head = booking.heads.first,
                  !["Repeating schedule ended", "Weekly appointment deleted", "Group disbanded"].contains(head.reason ?? ""),
                  let host = practice.clients.first(where: { $0.id == booking.clientID }) {
            Button("Restore Booking") {
                perform {
                    let appointment = Appointment(id: booking.id, client: host, time: head.time, group: head.group)
                    if head.standingSlotID != nil {
                        try practice.restoreCancelledBooking(appointment, expectedHeads: booking.headIDs)
                    } else {
                        try practice.restoreCancelledOneOff(appointment, expectedHeads: booking.headIDs)
                    }
                }
            }
        }
    }

    private func attendanceActions(for appointment: Appointment, row: SessionVisit) -> some View {
        let mayPay = row.issues.contains(.needsPayment) || row.issues.contains(.overage)
        return visitAttendanceActions(for: appointment, outcome: practice.visitAttendance[appointment.id], hasAttendeePlan: false,
                                      hasSharedOutcome: practice.sharedAttendanceIDs.contains(appointment.id),
                                      hasSoloOutcome: practice.legacySoloAttendanceIDs.contains(appointment.id),
                                      corrections: { practice.attendanceCorrections(for: appointment) },
                                      record: { kind in perform { try practice.recordAttendance(kind, for: appointment) } },
                                      openGroup: { _ in openAttendance(.booking(appointment)) },
                                      correct: { preview, id in perform { try practice.correctAttendance(preview, id: id) } },
                                      reviewPayment: mayPay ? { payment = appointment } : nil, prefersEditor: true)
    }

    private func restorableSkip(_ booking: BookingState, row: SessionVisit) -> StandingVisit? {
        guard let origin = standingSlot(for: row),
              let date = booking.heads.first?.occurrenceDate.flatMap(civilDay) else { return nil }
        let cycle = origin.cycleIndex(on: date)
        return practice.standingSlots.lazy.filter { $0.seriesID == origin.seriesID }.compactMap { slot in
            slot.occurrence(inCycle: cycle).flatMap { slot.visit(on: $0) }
        }.first { visit in
            visit.id == booking.id && visit.slot.isActive(on: visit.civilDate) &&
                visit.slot.group?.id == booking.group?.id
        }
    }

    private func openAttendees(_ target: PlannedAttendeesTarget, slot: StandingSlot?) {
        perform { openPlanning(try PlannedAttendeesSheet.open(target, recurringSlot: slot, practice: practice)) }
    }

    private func openAttendance(_ target: PlannedAttendeesTarget) {
        perform {
            let session = switch target {
            case .booking(let appointment): try practice.store.groupAttendanceSession(for: appointment)
            case .proposal(let visit): try practice.store.groupAttendanceSession(for: visit)
            }
            attendance = AttendanceRequest(session: session, target: target)
        }
    }

    private func remove(_ row: SessionVisit) {
        perform {
            switch row.source {
            case .proposal(let visit): try practice.deleteStandingVisit(visit, on: row.time.start)
            case .booking(let state):
                guard let appointment = practice.appointments.first(where: { $0.id == state.id }) else {
                    throw BookingError.appointmentChanged
                }
                try practice.deleteBooking(appointment, expectedRevisionIDs: state.headIDs.union(state.confirmationIDs))
            }
        }
    }

    private func reload() {
        let today = calendar.startOfDay(for: .now)
        var days: [Date] = []
        if includesProjections {
            days = (-daysBack..<daysAhead).compactMap { calendar.date(byAdding: .day, value: $0, to: today) }
            if let searchDay { days.append(searchDay) }
        }
        do {
            visits = try practice.store.sessionVisits(for: clientID, projecting: days)
            loadFailed = false
        } catch {
            loadFailed = true
        }
    }

    private func perform(_ action: () throws -> Void) {
        do { try action() }
        catch { self.error = saveMessage(error) }
        reload()
    }
}
