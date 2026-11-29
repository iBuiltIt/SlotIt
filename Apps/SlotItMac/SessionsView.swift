import SwiftUI
import SlotItDomain
import SlotItStore

enum SessionsScope: Hashable {
    case person(UUID)
    case group(UUID)

    func includes(clientID: UUID, groupID: UUID?) -> Bool {
        switch self {
        case .person(let id): return clientID == id && groupID == nil
        case .group(let id): return groupID == id
        }
    }
}

struct GroupHomeView: View {
    let practice: CalendarPractice
    let groupID: UUID
    let openPerson: (UUID) -> Void
    let openSessions: (UUID) -> Void
    let openHistory: (UUID) -> Void
    let canDisband: Bool
    let onDisband: () -> Void

    var body: some View {
        let active = practice.groups.first(where: { $0.id == groupID })
        if let group = active ?? practice.disbandedGroups.first(where: { $0.id == groupID }),
           let member = group.members.first(where: { !practice.isArchived($0) }) ?? group.members.first {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text(group.roster.name).font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
                    if active == nil {
                        Text("Disbanded group").foregroundStyle(.secondary)
                    } else {
                        Button("Group Sessions") { openSessions(group.id) }
                    }
                    let pricing = try? practice.store.sessionPricing().settings
                    GroupSummary(practice: practice, group: group, pricing: pricing, openPerson: openPerson,
                                 canTransferOwner: active != nil || group.ownerID == nil)
                    GroupPackagesView(practice: practice, group: group, memberID: member.id,
                                      archived: active == nil || group.members.allSatisfy(practice.isArchived),
                                      openPurchaseHistory: { openHistory(group.id) })
                    if active != nil && canDisband {
                        DisbandGroupButton(practice: practice, group: group, onDisband: onDisband)
                    }
                }
                .padding(22)
                .frame(maxWidth: 580, maxHeight: .infinity, alignment: .topLeading)
                .frame(maxWidth: .infinity, alignment: .topLeading)
            }
        } else {
            ContentUnavailableView("Group unavailable", systemImage: "person.2")
        }
    }
}

struct GroupSummary: View {
    let practice: CalendarPractice
    let group: ClientGroup
    let pricing: SessionPricing?
    var openPerson: ((UUID) -> Void)?
    var canTransferOwner = false

    var body: some View {
        let details = practice.clientSidebarDetails
        VStack(alignment: .leading, spacing: 8) {
            GroupOwnerRow(practice: practice, group: group, canTransfer: canTransferOwner)
            LabeledContent("Pricing plan", value: pricing?.plans.first { $0.id == group.defaults.planID }?.name ?? "Unavailable")
            Text("Members").font(.subheadline.weight(.semibold)).accessibilityAddTraits(.isHeader)
            if let openPerson {
                ForEach(group.members) { member in
                    Button(name(member, details: details)) { openPerson(member.id) }.buttonStyle(.link)
                }
            } else {
                ForEach(group.members) { member in Text(name(member, details: details)) }
            }
        }
    }

    private func name(_ member: Client, details: [UUID: String]) -> String {
        details[member.id].map { "\(member.name) (\($0))" } ?? member.name
    }
}

struct SessionsView: View {
    let practice: CalendarPractice
    let scope: SessionsScope
    let openPlanning: (PlannedAttendeesSheet) -> Void

    @State private var bookingStates: [BookingState] = []
    @State private var history: [SessionLogEntry] = []
    @State private var daysAhead = 90
    @State private var daysBack = 30
    @State private var visitFilter = VisitFilter.scheduled
    @State private var loadFailed = false
    @State private var draft: BookingDraft?
    @State private var attendance: AttendanceRequest?
    @State private var payment: Appointment?
    @State private var deletion: VisitRow?
    @State private var seriesEnd: StandingDeletionPreview?
    @State private var error: String?

    private struct AttendanceRequest: Identifiable {
        let session: GroupAttendanceSession
        let mode: GroupAttendanceEditor.Mode
        let target: PlannedAttendeesTarget
        var id: UUID { session.id }
    }

    private struct VisitRow: Identifiable {
        enum Target { case proposed(StandingVisit), booked(BookingState), removed(BookingState) }
        let id: UUID
        let time: AppointmentTime
        let target: Target
    }

    private enum VisitFilter: String, CaseIterable {
        case scheduled = "Scheduled Visits"
        case needsAttendance = "Needs Attendance"
        case removed = "Skipped and Cancelled"
    }

    private var calendar: Calendar { practice.calendar }
    private var dayStart: Date { calendar.startOfDay(for: .now) }
    private var lastDay: Date { calendar.date(byAdding: .day, value: daysAhead, to: dayStart) ?? dayStart }
    private var format: Date.FormatStyle {
        Date.FormatStyle(calendar: calendar, timeZone: practice.store.timeZone)
    }

    private var participant: BookingParticipant? {
        switch scope {
        case .person(let id): practice.clients.first(where: { $0.id == id }).map(BookingParticipant.client)
        case .group(let id): practice.groups.first(where: { $0.id == id }).map(BookingParticipant.group)
        }
    }

    private var canBook: Bool {
        switch participant {
        case .client(let client): !practice.isArchived(client)
        case .group(let group): group.members.allSatisfy { !practice.isArchived($0) }
        case nil: false
        }
    }

    private var slots: [StandingSlot] {
        practice.standingSlots.filter { slot in
            scope.includes(clientID: slot.client.id, groupID: slot.group?.id) || personalHandover(slot) != nil
        }
    }

    private func scopedBookings(includeGroupMembers: Bool = false) -> [BookingState] {
        bookingStates.filter { booking in
            booking.heads.contains { head in
                if scope.includes(clientID: head.clientID, groupID: head.group?.id) { return true }
                guard includeGroupMembers, case .person(let id) = scope else { return false }
                return head.group?.members.contains { $0.id == id } == true
            }
        }
    }

    private func rows(asOf now: Date) -> [VisitRow] {
        if visitFilter == .removed {
            return scopedBookings().compactMap { booking in
                guard booking.phase == .cancelled, let time = booking.heads.first?.time else { return nil }
                return VisitRow(id: booking.id, time: time, target: .removed(booking))
            }.sorted { $0.time.start > $1.time.start }
        }

        let checkingPast = visitFilter == .needsAttendance
        let dayStart = calendar.startOfDay(for: now)
        let start = checkingPast ? calendar.date(byAdding: .day, value: -daysBack, to: dayStart) ?? dayStart : dayStart
        let end = checkingPast ? now : lastDay
        func includes(_ time: AppointmentTime) -> Bool {
            time.start >= start && (checkingPast ? time.end <= end : time.start < end)
        }
        let saved = scopedBookings(includeGroupMembers: checkingPast).compactMap { booking -> VisitRow? in
            guard let time = booking.time ?? booking.heldTimes.first, includes(time),
                  practice.visitAttendance[booking.id] == nil else { return nil }
            return VisitRow(id: booking.id, time: time, target: .booked(booking))
        }
        let materialized = Set(bookingStates.map(\.id))
        let proposals = slots.flatMap { slot -> [VisitRow] in
            var rows: [VisitRow] = []
            let slotEnd = min(end, personalHandover(slot) ?? end)
            var next = slot.nextOccurrence(onOrAfter: firstEligibleDay(slot, from: start))
            while let day = next, day < slotEnd {
                if let visit = slot.visit(on: day), let time = visit.time, includes(time), visit.slot.isActive(on: visit.civilDate),
                   !materialized.contains(visit.id) {
                    rows.append(.init(id: visit.id, time: time, target: .proposed(visit)))
                }
                guard let tomorrow = calendar.date(byAdding: .day, value: 1, to: day) else { break }
                next = slot.nextOccurrence(onOrAfter: tomorrow)
            }
            return rows
        }
        return (saved + proposals).sorted {
            if $0.time.start == $1.time.start { return $0.id.uuidString < $1.id.uuidString }
            return checkingPast ? $0.time.start > $1.time.start : $0.time.start < $1.time.start
        }
    }

    private var activeRepeats: [(slot: StandingSlot, last: Date?)] {
        let materialized = Dictionary(uniqueKeysWithValues: bookingStates.map { ($0.id, $0) })
        return slots.compactMap { slot in
            let first = firstEligibleDay(slot, from: dayStart)
            let slotCutoff = [slot.endsBefore, slot.deletedOn].compactMap { $0 }.min().flatMap(civilDay)
            if let cutoff = [slotCutoff, personalHandover(slot)].compactMap({ $0 }).min() {
                let seriesSlotIDs = Set(practice.standingSlots.filter { $0.seriesID == slot.seriesID }.map(\.id))
                let lastBooking = scopedBookings().compactMap { booking -> Date? in
                    guard booking.heads.contains(where: { $0.standingSlotID.map(seriesSlotIDs.contains) == true }),
                          let time = booking.time, time.end > .now, time.start < cutoff else { return nil }
                    return time.start
                }.max()
                var previous = slot.previousOccurrence(before: cutoff)
                while let day = previous, day >= first {
                    if let visit = slot.visit(on: day), let time = visit.time, time.end > .now,
                       materialized[visit.id] == nil { break }
                    previous = slot.previousOccurrence(before: day)
                }
                let lastProposal = previous.flatMap { $0 >= first ? $0 : nil }
                guard let last = [lastProposal, lastBooking].compactMap({ $0 }).max() else { return nil }
                return (slot, last)
            }
            guard slot.nextOccurrence(onOrAfter: first) != nil else { return nil }
            return (slot, nil)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
                if let participant { Text(participant.name).foregroundStyle(.secondary) }
            }
            .padding(22)
            Divider()
            if case .group = scope, participant == nil {
                ContentUnavailableView("Group disbanded", systemImage: "person.2")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if loadFailed {
                ContentUnavailableView {
                    Label("Couldn’t load sessions", systemImage: "calendar")
                } actions: {
                    Button("Try Again", action: reload)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if case .person(let clientID) = scope {
                VSplitView {
                    scheduledList.frame(minHeight: 145)
                    historyList(for: clientID).frame(minHeight: 120)
                }
            } else {
                scheduledList
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .task { reload() }
        .onChange(of: practice.visitPlanningRevision) { reload() }
        .onChange(of: practice.packageBalanceRevision) { reload() }
        .sheet(item: $draft, onDismiss: reload) { value in
            BookingEditor(practice: practice, draft: value) { _ in reload() }
        }
        .sheet(item: $attendance, onDismiss: reload) { request in
            GroupAttendanceEditor(practice: practice, session: request.session, mode: request.mode) { kind in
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
        .confirmationDialog(deletion.flatMap(standingSlot(for:)) == nil ? "Delete this visit?" : "Delete this visit or end the series?", isPresented: Binding(
            get: { deletion != nil }, set: { if !$0 { deletion = nil } }
        ), titleVisibility: .visible, presenting: deletion) { row in
            Button("Delete This Visit", role: .destructive) { remove(row) }
            if let slot = standingSlot(for: row) {
                Button("End Series From This Date…", role: .destructive) {
                    perform { seriesEnd = try practice.store.previewStandingSeriesEnd(slotID: slot.id, from: row.time.start) }
                }
            }
            Button("Keep Visit", role: .cancel) {}
        } message: { row in
            Text(row.time.start.formatted(format.weekday(.wide).month(.wide).day().hour().minute()))
        }
        .saveError($error)
    }

    private var title: String {
        switch scope {
        case .person: "Session Log"
        case .group: "Group Sessions"
        }
    }

    private var scheduledList: some View {
        TimelineView(.everyMinute) { context in
            visitList(asOf: context.date)
        }
    }

    private func visitList(asOf now: Date) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Picker("Visits", selection: $visitFilter) {
                    ForEach(VisitFilter.allCases, id: \.self) { filter in Text(filter.rawValue).tag(filter) }
                }
                .labelsHidden()
                .fixedSize()
                Spacer()
                Button("New Appointment…") {
                    draft = .new(day: .now, participant: participant)
                }
                .disabled(!canBook)
            }
            .padding(.horizontal, 22).padding(.vertical, 8)

            List {
                if visitFilter == .scheduled && !activeRepeats.isEmpty {
                    Section("Repeating Schedules") {
                        ForEach(activeRepeats, id: \.slot.id) { repeatRow in
                            HStack {
                                Text(repeatRow.slot.recurrence.label(for: repeatRow.slot.firstTime.start, calendar: calendar))
                                Text(repeatRow.slot.firstTime.start.formatted(format.hour().minute()))
                                Spacer()
                                if let last = repeatRow.last {
                                    Text("Last visit \(last.formatted(format.month(.abbreviated).day().year()))")
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
                let visibleRows = rows(asOf: now)
                if visibleRows.isEmpty {
                    Text(visitFilter == .removed ? "No skipped or cancelled visits" : "No visits in this date range")
                        .foregroundStyle(.secondary)
                }
                ForEach(visibleRows) { row in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(row.time.start.formatted(format.weekday(.abbreviated).month(.abbreviated).day().year().hour().minute()))
                            if case .person = scope, case .booked(let booking) = row.target, let group = booking.group {
                                Text(group.name).font(.caption).foregroundStyle(.secondary)
                            }
                            Text("\(status(row)) · \(row.time.duration) min")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Menu("Actions") { actions(row) }.fixedSize()
                            .accessibilityLabel("Actions for \(row.time.start.formatted(format.month().day().hour().minute()))")
                    }
                    .contextMenu { actions(row) }
                }
                if visitFilter == .scheduled && hasMoreVisits {
                    Button("Show Next 90 Days") { daysAhead += 90 }
                }
                if visitFilter == .needsAttendance {
                    Button("Show Earlier Visits") { daysBack += 30 }
                }
            }
            .listStyle(.inset)
        }
    }

    private var hasMoreVisits: Bool {
        slots.contains { slot in
            guard let next = slot.nextOccurrence(onOrAfter: lastDay) else { return false }
            return personalHandover(slot).map { next < $0 } ?? true
        } || scopedBookings().contains {
            $0.time.map { $0.start >= lastDay } == true
        }
    }

    private func historyList(for clientID: UUID) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Session Log").font(.headline).accessibilityAddTraits(.isHeader)
                .padding(.horizontal, 22).padding(.vertical, 8)
            List(history) { entry in
                if case .visit(let id) = entry.id,
                   let appointment = practice.appointments.first(where: { $0.id == id }),
                   practice.visitAttendance[id] != nil {
                    HStack {
                        SessionHistoryRow(practice: practice, clientID: clientID, entry: entry)
                        Menu("Actions") { attendanceActions(for: appointment) }.fixedSize()
                            .accessibilityLabel("Attendance actions for \(entry.date)")
                    }
                    .contextMenu { attendanceActions(for: appointment) }
                } else {
                    SessionHistoryRow(practice: practice, clientID: clientID, entry: entry)
                }
            }
            .listStyle(.inset)
            .overlay {
                if history.isEmpty { Text("No attendance recorded").foregroundStyle(.secondary).allowsHitTesting(false) }
            }
        }
    }

    private func civilDay(_ date: String) -> Date? {
        (try? AppointmentTime(civilDate: date, minuteOfDay: 720, zone: practice.store.timeZone, duration: 1))
            .map { calendar.startOfDay(for: $0.start) }
    }

    private func firstEligibleDay(_ slot: StandingSlot, from day: Date) -> Date {
        if case .group = scope { return max(day, slot.groupStartsOn.flatMap(civilDay) ?? day) }
        return day
    }

    private func personalHandover(_ slot: StandingSlot) -> Date? {
        guard case .person(let id) = scope, slot.client.id == id else { return nil }
        return slot.groupStartsOn.flatMap(civilDay)
    }

    private func standingSlot(for row: VisitRow) -> StandingSlot? {
        switch row.target {
        case .proposed(let visit): return visit.slot
        case .booked(let booking), .removed(let booking):
            return booking.heads.first?.standingSlotID.flatMap { id in practice.standingSlots.first { $0.id == id } }
        }
    }

    private func status(_ row: VisitRow) -> String {
        switch row.target {
        case .proposed: return "Repeating visit"
        case .booked(let state):
            if state.phase == .conflict || !state.overlappingBookingIDs.isEmpty { return "Booking conflict" }
            return state.phase == .confirmed ? "Time locked" : "Booked"
        case .removed(let state): return state.canRestoreStandingProposal ? "Skipped" : "Cancelled"
        }
    }

    @ViewBuilder
    private func actions(_ row: VisitRow) -> some View {
        switch row.target {
        case .proposed(let visit):
            if row.time.end <= .now {
                Button("Record Attendance…") { openAttendance(.proposal(visit), mode: .attendance) }
            }
            Button("Planned Attendees…") { openAttendees(.proposal(visit), slot: visit.slot) }
            Button("Book This Visit") { perform { try practice.bookStandingVisit(visit) } }
            Button("Lock Time") { perform { try practice.lockTime(for: visit) } }
            Button("Edit Date & Time…") { draft = .edit(visit) }
            Divider()
            Button("Delete…", role: .destructive) { deletion = row }
        case .booked(let booking):
            if let appointment = practice.appointments.first(where: { $0.id == booking.id }), booking.canEdit {
                attendanceActions(for: appointment)
                let slot = standingSlot(for: row)
                if PlannedAttendeesSheet.canOpen(for: appointment.time, recurringSlot: slot,
                                                 outcome: practice.visitAttendance[appointment.id]) {
                    Button("Planned Attendees…") { openAttendees(.booking(appointment), slot: slot) }
                }
                Button(booking.phase == .confirmed ? "Unlock Time" : "Lock Time") {
                    perform {
                        try practice.setConfirmation(booking.phase != .confirmed, for: appointment,
                                                     expectedRevisionIDs: booking.headIDs.union(booking.confirmationIDs))
                    }
                }
                if booking.phase != .confirmed || standingSlot(for: row) != nil {
                    Button("Edit Date & Time…") {
                        perform {
                            let occurrence = try practice.store.editableStandingOccurrence(for: appointment)
                            draft = .edit(appointment, standing: occurrence, locked: booking.phase == .confirmed)
                        }
                    }
                }
                Divider()
                Button("Delete…", role: .destructive) { deletion = row }
            } else {
                Text("Review this booking conflict in Calendar.")
            }
        case .removed(let booking):
            if booking.canRestoreStandingProposal, let visit = restorableSkip(booking, row: row) {
                Button("Restore Visit") { perform { try practice.restoreSkippedStandingVisit(visit, expectedHeads: booking.headIDs) } }
            } else if !booking.canRestoreStandingProposal, let head = booking.heads.first,
                      head.reason != "Repeating schedule ended", head.reason != "Weekly appointment deleted",
                      let client = practice.clients.first(where: { $0.id == booking.clientID }) {
                Button("Restore Booking") {
                    perform {
                        let appointment = Appointment(id: booking.id, client: client, time: head.time, group: head.group)
                        if head.standingSlotID != nil {
                            try practice.restoreCancelledBooking(appointment, expectedHeads: booking.headIDs)
                        } else {
                            try practice.restoreCancelledOneOff(appointment, expectedHeads: booking.headIDs)
                        }
                    }
                }
            } else {
                Text("This visit’s repeating schedule has ended.")
            }
        }
    }

    private func attendanceActions(for appointment: Appointment) -> some View {
        visitAttendanceActions(for: appointment, outcome: practice.visitAttendance[appointment.id], hasAttendeePlan: false,
                               hasSharedOutcome: practice.sharedAttendanceIDs.contains(appointment.id),
                               hasSoloOutcome: practice.legacySoloAttendanceIDs.contains(appointment.id),
                               corrections: { practice.attendanceCorrections(for: appointment) },
                               record: { kind in perform { try practice.recordAttendance(kind, for: appointment) } },
                               openGroup: { openAttendance(.booking(appointment), mode: $0) },
                               correct: { preview, id in perform { try practice.correctAttendance(preview, id: id) } },
                               reviewPayment: { payment = appointment }, prefersEditor: true)
    }

    private func restorableSkip(_ booking: BookingState, row: VisitRow) -> StandingVisit? {
        guard let origin = standingSlot(for: row), let date = booking.heads.first?.occurrenceDate.flatMap(civilDay)
        else { return nil }
        let cycle = origin.cycleIndex(on: date)
        return slots.lazy.filter { $0.seriesID == origin.seriesID }.compactMap { slot in
            slot.occurrence(inCycle: cycle).flatMap { slot.visit(on: $0) }
        }.first { visit in
            visit.id == booking.id && visit.slot.isActive(on: visit.civilDate) &&
                scope.includes(clientID: visit.slot.client.id, groupID: visit.slot.group?.id)
        }
    }

    private func openAttendees(_ target: PlannedAttendeesTarget, slot: StandingSlot?) {
        perform { openPlanning(try PlannedAttendeesSheet.open(target, recurringSlot: slot, practice: practice)) }
    }

    private func openAttendance(_ target: PlannedAttendeesTarget, mode: GroupAttendanceEditor.Mode) {
        perform {
            let session = switch target {
            case .booking(let appointment): try practice.store.groupAttendanceSession(for: appointment)
            case .proposal(let visit): try practice.store.groupAttendanceSession(for: visit)
            }
            attendance = AttendanceRequest(session: session, mode: mode, target: target)
        }
    }

    private func remove(_ row: VisitRow) {
        perform {
            switch row.target {
            case .proposed(let visit): try practice.deleteStandingVisit(visit, on: row.time.start)
            case .booked(let state):
                guard let appointment = practice.appointments.first(where: { $0.id == state.id }) else {
                    throw BookingError.appointmentChanged
                }
                try practice.deleteBooking(appointment, expectedRevisionIDs: state.headIDs.union(state.confirmationIDs))
            case .removed: break
            }
        }
    }

    private func reload() {
        do {
            bookingStates = try practice.store.bookingStates()
            history = switch scope {
            case .person(let id):
                try practice.store.sessionLog(for: id).filter {
                    switch $0.activity {
                    case .visit(let decision): decision.kind == .attended
                    case .groupVisit, .groupOverageAdjustment: true
                    case .purchase, .packagePurchase, .refund, .packageCreditMove, .sessionCharge: false
                    }
                }
            case .group: []
            }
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
