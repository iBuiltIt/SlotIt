import AppKit
import SwiftUI
import SlotItDomain
import SlotItStore

enum DayTimelineJump: Equatable {
    case visit(UUID)
    case now
}

struct RefreshNotice: View {
    let message: String
    let action: String
    let retry: () -> Void

    init(_ message: String, action: String, retry: @escaping () -> Void) {
        self.message = message
        self.action = action
        self.retry = retry
    }

    var body: some View {
        HStack {
            Label(message, systemImage: "exclamationmark.triangle")
            Button(action, action: retry)
        }
        .padding(.horizontal)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.bar)
    }
}

enum BookingParticipant: Identifiable, Equatable {
    enum ID: Hashable {
        case client(UUID)
        case group(UUID)
    }

    case client(Client)
    case group(ClientGroup)

    var id: ID {
        switch self {
        case .client(let client): .client(client.id)
        case .group(let group): .group(group.id)
        }
    }

    var name: String {
        switch self {
        case .client(let client): client.name
        case .group(let group): group.roster.name
        }
    }
}

struct BookingDraft: Identifiable {
    let id = UUID()
    var appointmentID: UUID?
    var clientID: UUID?
    var day: Date
    var clockTime: Date
    var duration: String
    var isStanding = false
    var originalTime: AppointmentTime?
    var participant: BookingParticipant?
    var group: GroupRoster?
    var standingRevision: StandingVisit?
    var standingMove: StandingMoveSelection?
    var occurrenceToMove: StandingVisit?
    var seriesEdit: StandingVisit?
    var originalBooking: Appointment?
    var continuation: StandingVisit?
    var offersOneOffConversion = false
    var isLocked = false
    var resolvingBlackout = false
    var recurrence: StandingRecurrence = .weekly

    var isNew: Bool { appointmentID == nil && standingRevision == nil && occurrenceToMove == nil }

    static func new(day: Date, startMinute: Int = 9 * 60, participant: BookingParticipant? = nil,
                    weekly: Bool = false) -> Self {
        Self(day: day, clockTime: Date(timeIntervalSinceReferenceDate: TimeInterval(startMinute * 60)), duration: "",
             isStanding: weekly, participant: participant)
    }

    static func edit(_ appointment: Appointment, standing: StandingVisit? = nil, locked: Bool = false) -> Self {
        Self(appointmentID: appointment.id, clientID: appointment.client.id, day: appointment.time.start,
             clockTime: clock(appointment.time), duration: String(appointment.time.duration),
             originalTime: appointment.time, group: appointment.group, seriesEdit: standing,
             originalBooking: appointment, isLocked: locked)
    }

    static func edit(_ occurrence: StandingVisit) -> Self? {
        guard let time = occurrence.time else { return nil }
        return Self(clientID: occurrence.slot.client.id, day: time.start, clockTime: clock(time),
                    duration: String(time.duration), originalTime: time, group: occurrence.slot.group?.roster,
                    occurrenceToMove: occurrence, seriesEdit: occurrence)
    }

    private static func clock(_ time: AppointmentTime) -> Date {
        Date(timeIntervalSinceReferenceDate: TimeInterval(time.minuteOfDay * 60))
    }
}

enum MacVisitConflictReview: Identifiable {
    case booking(UUID)
    case attendees(PlannedAttendeesTarget)
    case attendance(UUID)
    case trialAttendance(UUID, SoloAttendanceTrialAccess)
    case attendanceMove(Appointment, AttendanceMoveTrialAccess)
    case billing(Client)
    #if DEBUG || SLOTIT_CUSTOMER_SYNC
    case prepaidSession(UUID, PrepaidSessionReviewAccess)
    #endif

    var id: String {
        switch self {
        case .booking(let id): "booking-\(id)"
        case .attendees(let target): "attendees-\(target.id)"
        case .attendance(let id): "attendance-\(id)"
        case .trialAttendance(let id, _): "trial-attendance-\(id)"
        case .attendanceMove(let visit, _): "attendance-move-\(visit.id)"
        case .billing(let client): "billing-\(client.id)"
        #if DEBUG || SLOTIT_CUSTOMER_SYNC
        case .prepaidSession(let id, _): "prepaid-session-\(id)"
        #endif
        }
    }

    @MainActor @ViewBuilder
    func content(practice: CalendarPractice) -> some View {
        switch self {
        case .booking(let id):
            BookingConflictReview(store: practice.store, reader: practice.reader, bookingID: id) {
                practice.refreshAfterSessionBookingEdit()
            }
        case .attendees(let target):
            PlannedAttendeeConflictReview(store: practice.store, reader: practice.reader, target: target) {
                practice.visitPlanningChanged()
            }
        case .attendance(let id):
            SoloAttendanceConflictReview(store: practice.store, reader: practice.reader, bookingID: id) {
                practice.refreshPackageBalances()
            }
        case .trialAttendance(let id, let access):
            SoloAttendanceConflictReview(store: practice.store, reader: practice.reader, bookingID: id,
                                         trialAccess: access, dataRevision: practice.ledgerRevision) {
                practice.refreshPackageBalances()
                access.didCommit()
            }
        case .attendanceMove(let visit, let access):
            AttendanceMoveConflictReview(appointment: visit, reader: practice.reader,
                                         access: access, dataRevision: practice.ledgerRevision) {
                practice.refreshPackageBalances()
            }
        case .billing(let client):
            BillingPolicyConflictReview(store: practice.store, reader: practice.reader, client: client) {
                practice.refreshPackageBalances()
            }
        #if DEBUG || SLOTIT_CUSTOMER_SYNC
        case .prepaidSession(let id, let access):
            MacPrepaidSessionReview(visitID: id, access: access, store: practice.store, reader: practice.reader,
                                    ledgerRevision: practice.ledgerRevision, planningRevision: practice.visitPlanningRevision) {
                practice.refreshPackageBalances()
                access.didCommit()
            }
        #endif
        }
    }
}

struct CalendarView: View {
    private struct GroupAttendanceSheet: Identifiable {
        let session: GroupAttendanceSession
        let mode: GroupAttendanceEditor.Mode
        let recordSolo: ((AttendanceKind) throws -> Void)?
        var id: UUID { session.id }
    }

    private struct DayQuery: Equatable {
        let day: Date
        let planningRevision: Int
        let retry: Int
    }

    private struct ConflictQuery: Equatable {
        let interval: DateInterval
        let planningRevision: Int
        let ledgerRevision: Int
        let soloAttendanceBinding: PracticeSyncBinding?
        let retry: Int
    }

    private struct BookingHold: Identifiable, Sendable {
        let id: UUID
        let name: String
        let times: [AppointmentTime]
        let hasPrepaidReview: Bool
        let participantIDs: [UUID]
    }

    let practice: CalendarPractice
    @Binding var day: Date
    @Binding var mode: CalendarDisplayMode
    @Binding var clientFilter: ClientViewFilter
    @Binding var dayJump: DayTimelineJump?
    @Binding var titleBarCommand: CalendarTitleBarCommand?
    let createClient: () -> Void
    let openClients: () -> Void
    let openVisitClient: (UUID, UUID) -> Void
    let openPlanning: (PlannedAttendeesSheet) -> Void
    let openDate: (CalendarDisplayMode, Date) -> Void
    let openVisit: (UUID, Date) -> Void
    @State private var dayPreviewFailed = false
    @State private var previewAttempt = 0
    @State private var dayPreviews: (query: DayQuery, visits: [StandingBookingPreview])?
    @State private var draft: BookingDraft?
    @State private var error: String?
    @State private var weekRemoval: (summary: String, save: () throws -> Void)?
    @State private var referenceError: String?
    @State private var pendingMove: BookingMovePreview?
    @State private var conflictReview: MacVisitConflictReview?
    @State private var bookingHolds: (interval: DateInterval, rows: [BookingHold])?
    @State private var bookingHoldContentHeight: CGFloat?
    @State private var holdRetry = 0
    @State private var holdsFailed = false
    @State private var groupAttendance: GroupAttendanceSheet?
    @State private var attendanceRoster: Appointment?
    @State private var paymentAppointment: Appointment?
    @State private var noteRequest: SessionNoteRequest?
    @State private var sessionNotes: CalendarSessionNotes?
    @State private var corrections: [UUID: [AttendanceCorrectionPreview]] = [:]
    @State private var soloAttendanceReviews: Set<UUID> = []
    @State private var attendanceMoveReviews: Set<UUID> = []
    @State private var prepaidSessionReviews: Set<UUID> = []
    @Environment(\.attendanceMoveTrialAccess) private var attendanceMoveTrialAccess
    @Environment(\.soloAttendanceTrial) private var soloAttendanceTrial
    @Environment(\.macSyncReview) private var macSyncReview
    @State private var soloAttendanceTrialActions: [UUID: SoloAttendanceTrialAccess.Action] = [:]
    @State private var trialAttendanceRefresh = 0
    @State private var sequentialNoShowClear: SequentialNoShowClearRequest?
    @State private var seriesEnd: StandingDeletionPreview?
    @State private var seriesEndID = UUID()
    @State private var bookedStandingStarts: [UUID: StandingBookingStart] = [:]
    @State private var attendeeRetry = 0
    @State private var lastKnownAway: [UUID: Set<PlannedAttendeeID>] = [:]
    @State private var lastKnownDropIns: [UUID: [PlannedDropIn]] = [:]
    private var attendeePlans: DayAttendeePlans? { practice.dayAttendeePlans }
    @State private var blackout: BlackoutPresentation?
    @State private var skippedBlackout: TrainerBlock.Occurrence?
    @State private var blackoutCancellation: Appointment?
    @State private var afterBlackout: (() -> Void)?
    @State private var sheetParent: NSWindow?
    @FocusState private var clientFilterFocused: Bool

    // A fixed UTC day keeps the time control independent of the day picker’s DST transitions.
    static let clock: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        return calendar
    }()

    private var calendarActions: CalendarActions {
        CalendarActions(
            newAppointment: practice.activeClients.isEmpty ? nil : { newAppointment() },
            addClient: createClient
        )
    }

    private var soloAttendanceAccess: SoloAttendanceTrialAccess? { soloAttendanceTrial.access }
    private var soloAttendanceBinding: PracticeSyncBinding? {
        soloAttendanceAccess?.isAvailable() == true ? soloAttendanceAccess?.binding : nil
    }

    var body: some View {
        let dayAppointments = practice.appointments(on: day)
        let reviewsAttendanceMoves = attendanceMoveTrialAccess?.isAvailable() == true
        let calendar = practice.calendar
        let week = mode == .week ? CalendarWeek(containing: day, calendar: calendar) : nil
        let month = mode == .month ? CalendarMonth(containing: day, calendar: calendar) : nil
        let year = mode == .year ? CalendarYear(containing: day, calendar: calendar) : nil
        let nextAttendanceChange = if mode == .day, soloAttendanceTrial.isScoped, soloAttendanceBinding != nil {
            SoloAttendanceTrialAccess.nextRecordingChange(for: dayAppointments.filter { $0.group == nil }.map(\.time), after: .now)
        } else { nil as Date? }
        VStack(alignment: .leading, spacing: 0) {
            header(title: week?.title ?? month?.title ?? year?.title ?? day.formatted(dateFormat),
                   calendar: week?.calendar ?? month?.calendar ?? year?.calendar ?? calendar)
                .padding(.horizontal, 28)
                .padding(.vertical, mode == .day ? 22 : 16)
            Divider()
            if let week {
                WeekCalendarView(week: week, practice: practice, selection: $day, clientIDs: clientFilter.applied,
                                 openDay: openDay, openVisit: openVisit, removeVisit: removeWeekVisit)
            } else if let month {
                MonthCalendarView(month: month, practice: practice, selection: $day, clientIDs: clientFilter.applied,
                                  openDay: openDay, openVisit: openVisit)
            } else if let year {
                YearCalendarView(year: year, selection: $day) { date in
                    openDate(.month, date)
                }
            } else {
                if practice.attendeePlansFailed {
                    RefreshNotice(attendeePlans == nil ? "Planned attendees are unavailable." : "Planned attendees may be out of date.",
                                  action: "Retry Attendees") { attendeeRetry += 1 }
                }
                calendarContent(dayAppointments)
            }
        }
        .onChange(of: titleBarCommand) { _, command in
            guard let command else { return }
            switch command.kind {
            case .newAppointment: newAppointment()
            case .blockTime: startBlackout()
            case .restoreSkippedBlackout(let occurrence): skippedBlackout = occurrence
            }
        }
        .confirmSkippedBlackoutRestore($skippedBlackout) { occurrence in
            do { try practice.restoreSkippedBlackout(occurrence) }
            catch { self.error = "Couldn’t restore the blackout. Review the calendar and try again." }
        }
        .alert("Remove this visit?", isPresented: Binding(
            get: { weekRemoval != nil }, set: { if !$0 { weekRemoval = nil } }
        ), presenting: weekRemoval) { request in
            Button("Keep Visit", role: .cancel) {}
            Button("Remove This Visit", role: .destructive) {
                do { try request.save() }
                catch { self.error = deletionError(error) }
            }
        } message: { request in
            Text(request.summary)
        }
        .focusedSceneValue(\.calendarActions, calendarActions)
        .focusedSceneValue(\.periodNavigation, PeriodNavigation(mode: mode,
            page: sheetParent == nil && !clientFilterFocused ? { page(by: $0) } : nil))
        .onChange(of: clientFilter.chooserOpen) { _, open in
            if !open { clientFilterFocused = false }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willBeginSheetNotification)) { notification in
            if let window = notification.object as? NSWindow, window === NSApp.mainWindow {
                sheetParent = window
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didEndSheetNotification)) { notification in
            if let window = notification.object as? NSWindow, window === sheetParent {
                sheetParent = nil
            }
        }
        .task(id: [practice.visitPlanningRevision, attendeeRetry]) {
            await practice.refreshDayAttendees()
            if let attendeePlans, !Task.isCancelled, !practice.attendeePlansFailed {
                let disputed = attendeePlans.conflicts
                lastKnownAway = lastKnownAway.filter { disputed.contains($0.key) }.merging(attendeePlans.away) { _, updated in updated }
                lastKnownDropIns = lastKnownDropIns.filter { disputed.contains($0.key) }.merging(attendeePlans.dropIns) { _, updated in updated }
            }
        }
        .task(id: CorrectionQuery(appointments: dayAppointments, revision: practice.ledgerRevision,
                                  planning: practice.visitPlanningRevision, soloAttendanceBinding: soloAttendanceBinding,
                                  trialAttendanceRefresh: trialAttendanceRefresh)) {
            let ids = Set(dayAppointments.map(\.id))
            let includesPaid = soloAttendanceAccess?.includesFirstSoloPrepaidAttendance == true
            let includesClear = soloAttendanceAccess?.includesSequentialNoShowClear == true
            let includesRecording = soloAttendanceTrial.isScoped
            #if DEBUG || SLOTIT_CUSTOMER_SYNC
            let prepaidAccess = MacPrepaidSessionReview.reviewAccess(for: soloAttendanceAccess)
            let canReviewPrepaid = prepaidAccess?.isAvailable() == true
            #endif
            let review = try? await practice.reader.read { store in
                let reviews = ids.isEmpty ? [:] : (try? store.attendanceReviews()) ?? [:]
                let disputed = ids.filter { id in
                    guard let review = reviews[id] else { return false }
                    return review.hasLedgerConflict || review.hasPendingOutcome
                }
                var prepaid: Set<UUID> = []
                #if DEBUG || SLOTIT_CUSTOMER_SYNC
                if let prepaidAccess, canReviewPrepaid {
                    prepaid = Set(dayAppointments.filter {
                        (disputed.contains($0.id) || reviews[$0.id]?.decision?.packagePayment?.purchaseID != nil) &&
                        (try? MacPrepaidSessionReview.comparison(for: $0.id, access: prepaidAccess, in: store)) != nil
                    }.map(\.id))
                }
                #endif
                let trial = soloAttendanceBinding.map { SoloAttendanceTrialAccess.actions(for: ids, in: store, binding: $0,
                    includesFirstSoloPrepaidAttendance: includesPaid, includesSequentialNoShowClear: includesClear,
                    includesRecording: includesRecording) } ?? [:]
                return (try store.attendanceCorrectionMenus(for: ids), disputed, prepaid, trial)
            }
            guard !Task.isCancelled else { return }
            corrections = review?.0 ?? [:]
            soloAttendanceReviews = review?.1 ?? []
            prepaidSessionReviews = review?.2 ?? []
            soloAttendanceTrialActions = review?.3 ?? [:]
        }
        .task(id: nextAttendanceChange) {
            guard let nextAttendanceChange else { return }
            do {
                try await Task.sleep(for: .seconds(max(0, nextAttendanceChange.timeIntervalSinceNow)))
                trialAttendanceRefresh += 1
            } catch {}
        }
        .task(id: CorrectionQuery(appointments: reviewsAttendanceMoves ? dayAppointments : [],
                                  revision: practice.ledgerRevision, planning: practice.visitPlanningRevision)) {
            let ids = Set(dayAppointments.filter { $0.group == nil }.map(\.id))
            let includesScopedReview = attendanceMoveTrialAccess?.includesScopedReview == true
            let moves = if reviewsAttendanceMoves, !ids.isEmpty {
                try? await practice.reader.read {
                    try AttendanceMoveConflictReview.affectedVisits(ids, includesScopedReview: includesScopedReview, in: $0)
                }
            } else {
                Optional<Set<UUID>>.none
            }
            guard !Task.isCancelled else { return }
            attendanceMoveReviews = moves ?? []
        }
        .task(id: BookedStartsQuery(appointments: dayAppointments, slots: practice.standingSlots)) {
            await loadBookedStandingStarts(for: dayAppointments)
        }
        .sheet(item: $attendanceRoster) { appointment in
            AttendanceRosterEditor(store: practice.store, appointment: appointment) {
                practice.refreshPackageBalances()
            }
        }
        .sheet(item: $groupAttendance) { sheet in
            GroupAttendanceEditor(practice: practice, session: sheet.session, mode: sheet.mode, recordSolo: sheet.recordSolo)
        }
        .sheet(item: $conflictReview) { $0.content(practice: practice) }
        .sheet(item: $seriesEnd) { preview in
            StandingSeriesEndReview(preview: preview) {
                try practice.deleteStandingSchedule(preview, id: seriesEndID)
            }
        }
        .sheet(item: $paymentAppointment) { appointment in
            VisitPaymentReview(practice: practice, appointment: appointment)
        }
        .sheet(item: $draft) { initial in
            BookingEditor(practice: practice, draft: initial) { savedDate in
                day = savedDate
            }
        }
        .sheet(item: $blackout, onDismiss: finishBlackout) { item in
            BlackoutEditor(practice: practice, presentation: item, didSave: { day = $0 },
                           moveVisit: { visit in afterBlackout = { moveBlackoutVisit(visit) } },
                           cancelVisit: { visit in afterBlackout = { cancelBlackoutVisit(visit) } })
        }
        .sheet(item: $blackoutCancellation) { appointment in
            BlackoutCancellationSheet(appointment: appointment) { try practice.cancelBlackoutBooking(appointment) }
        }
        .sheet(isPresented: Binding(get: { pendingMove != nil }, set: { if !$0 { pendingMove = nil } })) {
            if let pendingMove {
                MoveReview(preview: pendingMove, cancel: { self.pendingMove = nil }) {
                    day = try practice.saveMove(pendingMove, acceptingSameDayVisits: !pendingMove.otherVisits.isEmpty)
                    self.pendingMove = nil
                }
            }
        }
        .sheet(item: $noteRequest) { SessionNoteEditor(practice: practice, request: $0) }
        .confirmSequentialNoShowClear($sequentialNoShowClear, save: clearSequentialNoShow)
        .onChange(of: soloAttendanceBinding) { _, binding in
            if sequentialNoShowClear?.access.binding != binding { sequentialNoShowClear = nil }
        }
        .referenceOpenAlert($referenceError)
        .saveError($error)
        .environment(\.calendar, practice.calendar)
        .environment(\.timeZone, practice.store.timeZone)
    }

    @ViewBuilder
    private func calendarContent(_ dayAppointments: [Appointment]) -> some View {
        let blackouts = practice.blackouts(on: day)
        let calendar = practice.calendar
        let query = DayQuery(day: calendar.startOfDay(for: day), planningRevision: practice.visitPlanningRevision,
                             retry: previewAttempt)
        let interval = calendar.dateInterval(of: .day, for: day)
        let conflictQuery = interval.map {
            ConflictQuery(interval: $0, planningRevision: practice.visitPlanningRevision, ledgerRevision: practice.ledgerRevision,
                          soloAttendanceBinding: soloAttendanceBinding, retry: holdRetry)
        }
        let holds = bookingHolds?.interval == interval ? bookingHolds?.rows ?? [] : []
        VStack(spacing: 0) {
            if holdsFailed {
                RefreshNotice("Couldn’t check the latest booking conflicts.", action: "Retry Conflicts") { holdRetry += 1 }
            }
            let visibleHolds = holds.filter {
                practice.matchesClientFilter(clientFilter.applied, visitID: $0.id, primary: $0.participantIDs)
            }
            if !visibleHolds.isEmpty { bookingHoldList(visibleHolds) }
            if dayAppointments.isEmpty && practice.clients.isEmpty && blackouts.isEmpty {
                ContentUnavailableView {
                    Label("No appointments", systemImage: "calendar")
                } actions: {
                    Button("Create your first client", action: createClient)
                }
                .contextMenu { backgroundActions }
            } else if let interval,
                      let previews = dayPreviews, previews.query.day == interval.start {
                let visibleAppointments = dayAppointments.filter {
                    practice.matchesClientFilter(clientFilter.applied, visitID: $0.id, primary: $0.participantIDs)
                }
                let visibleProposals = previews.visits.filter {
                    practice.matchesClientFilter(clientFilter.applied, visitID: $0.visit.id, primary: $0.visit.slot.participantIDs)
                }
                timeline(interval, appointments: visibleAppointments, proposals: visibleProposals, blackouts: blackouts,
                         conflictIDs: Set(visibleHolds.map(\.id)),
                         birthdayHolds: visibleHolds.map {
                             ClientBirthday.Visit(id: $0.id, participantIDs: $0.participantIDs)
                         })
                    .task(id: [previews.query.planningRevision, practice.sessionNotesRevision, practice.ledgerRevision]) {
                        await loadSessionNotes(for: visibleAppointments, proposals: visibleProposals.map(\.visit))
                    }
                    .id(interval.start)
            }
        }
        .task(id: query) { await loadDayPreviews(query) }
        .task(id: conflictQuery) {
            if let conflictQuery { await loadBookingHolds(conflictQuery) }
        }
        .alert("Couldn’t load repeating visits", isPresented: $dayPreviewFailed) {
            Button("Try again") { previewAttempt += 1 }
            Button("Close", role: .cancel) {}
        }
    }

    private func bookingHoldList(_ holds: [BookingHold]) -> some View {
        let heightLimit: CGFloat = 156
        let contentHeight = bookingHoldContentHeight ?? heightLimit
        return ScrollView {
            bookingHoldRows(holds)
                .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { bookingHoldContentHeight = $0 }
        }
        .frame(height: min(contentHeight, heightLimit))
        .scrollDisabled(contentHeight <= heightLimit)
        .padding(.horizontal, 28)
        .padding(.vertical, 8)
        .background(Color.orange.opacity(0.10))
        .accessibilityIdentifier("schedule-conflict-holds")
    }

    private func bookingHoldRows(_ holds: [BookingHold]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Booking conflicts", systemImage: "exclamationmark.triangle")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            ForEach(holds) { hold in
                let birthday = holdBirthdayPhrase(hold)
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 5) {
                            Text(hold.name)
                            if let birthday { BirthdaySymbol(phrase: birthday).accessibilityHidden(true) }
                        }
                        Text(hold.times.map { conflictTimeLabel($0, locale: .current) }.joined(separator: " · "))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Review Conflict…") { conflictReview = .booking(hold.id) }
                        .accessibilityLabel("Review booking conflict for \(hold.name)\(birthday.map { ", \($0)" } ?? "")")
                    #if DEBUG || SLOTIT_CUSTOMER_SYNC
                    if hold.hasPrepaidReview, let access = MacPrepaidSessionReview.reviewAccess(for: soloAttendanceAccess) {
                        Button("Review Prepaid Session…") {
                            guard access.isAvailable() else { return }
                            conflictReview = .prepaidSession(hold.id, access)
                        }
                        .accessibilityLabel("Review prepaid session for \(hold.name)")
                        .accessibilityIdentifier("review-prepaid-session")
                    }
                    #endif
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func holdBirthdayPhrase(_ hold: BookingHold) -> String? {
        let named = practice.birthdayPeople(on: day, included: clientFilter.applied)
            .filter { hold.participantIDs.contains($0.clientID) }
        return named.isEmpty ? nil : ClientBirthday.phrase(for: named)
    }

    private func loadBookingHolds(_ query: ConflictQuery) async {
        #if DEBUG || SLOTIT_CUSTOMER_SYNC
        let prepaidAccess = MacPrepaidSessionReview.reviewAccess(for: soloAttendanceAccess)
        let canReviewPrepaid = prepaidAccess?.isAvailable() == true
        #endif
        do {
            let holds = try await practice.reader.read { store in
                let states = try store.bookingStates().filter { $0.phase == .conflict || !$0.overlappingBookingIDs.isEmpty }
                guard !states.isEmpty else { return [BookingHold]() }
                let names = Dictionary(uniqueKeysWithValues: try store.clients().map { ($0.id, $0.name) })
                return states.compactMap { state -> BookingHold? in
                    let times = state.occupiedTimes.filter { $0.start < query.interval.end && $0.end > query.interval.start }
                        .sorted { $0.start < $1.start }
                    guard !times.isEmpty else { return nil }
                    var hasPrepaidReview = false
                    #if DEBUG || SLOTIT_CUSTOMER_SYNC
                    if let prepaidAccess, canReviewPrepaid, let candidate = PrepaidSessionReviewAccess.Candidate(state) {
                        hasPrepaidReview = (try? prepaidAccess.review(candidate, in: store)) != nil
                    }
                    #endif
                    return BookingHold(id: state.id, name: state.group?.name ?? names[state.clientID] ?? "Booking",
                                       times: times, hasPrepaidReview: hasPrepaidReview,
                                       participantIDs: state.participantIDs)
                }.sorted { ($0.times[0].start, $0.id.uuidString) < ($1.times[0].start, $1.id.uuidString) }
            }
            guard !Task.isCancelled else { return }
            bookingHolds = (query.interval, holds)
            holdsFailed = false
        } catch {
            guard !Task.isCancelled else { return }
            holdsFailed = true
        }
    }

    private func loadDayPreviews(_ query: DayQuery) async {
        do {
            let previews = try await practice.reader.read { try $0.previewStandingBookings(firstDate: query.day, lastDate: query.day) }
            guard !Task.isCancelled else { return }
            dayPreviews = (query, previews.filter { $0.visit.slot.isActive(on: $0.visit.civilDate) })
        } catch {
            guard !Task.isCancelled else { return }
            dayPreviews = (query, [])
            dayPreviewFailed = true
        }
    }

    private func loadSessionNotes(for appointments: [Appointment], proposals: [StandingVisit]) async {
        let notes = try? await practice.reader.read { try $0.calendarSessionNotes(for: appointments, proposals: proposals) }
        guard !Task.isCancelled else { return }
        sessionNotes = notes
    }

    private func timeline(_ interval: DateInterval, appointments: [Appointment], proposals: [StandingBookingPreview],
                          blackouts: [TrainerBlock.Occurrence], conflictIDs: Set<UUID>,
                          birthdayHolds: [ClientBirthday.Visit]) -> DayTimeline {
        let addAppointment: ((Int) -> Void)? = practice.activeClients.isEmpty ? nil : { startMinute in
            draft = .new(day: day, startMinute: startMinute)
        }
        return DayTimeline(practice: practice, day: interval, calendar: practice.calendar, hours: practice.hours, jump: $dayJump,
                           appointments: appointments, confirmedIDs: practice.confirmedBookingIDs,
                           repeatingBookingIDs: practice.repeatingBookingIDs,
                           attendance: practice.visitAttendance, sharedAttendanceIDs: practice.sharedAttendanceIDs,
                           legacySoloAttendanceIDs: practice.legacySoloAttendanceIDs, soloAttendanceReviews: soloAttendanceReviews,
                           attendanceMoveReviews: attendanceMoveTrialAccess?.isAvailable() == true ? attendanceMoveReviews : [],
                           attendanceMoveTrialAccess: attendanceMoveTrialAccess,
                           soloAttendanceTrial: soloAttendanceTrial, soloAttendanceTrialActions: soloAttendanceTrialActions,
                           recordTrialAttendance: recordTrialAttendance,
                           requestSequentialNoShowClear: { sequentialNoShowClear = $0 },
                           prepaidSessionReviews: prepaidSessionReviews,
                           plannedVisitIDs: Set((attendeePlans?.dropIns ?? [:]).keys).union((attendeePlans?.away ?? [:]).keys),
                           conflictedPlans: attendeePlans?.conflicts ?? [],
                           attendeePlansUnavailable: practice.attendeePlansFailed || attendeePlans == nil,
                           conflictIDs: conflictIDs, reviewConflict: { conflictReview = $0 },
                           sessionsRemaining: practice.sessionsRemaining, billedPeople: billedPeople,
                           groupOwnerID: practice.groupOwnerID,
                           dropInNames: dropInNames, dropInNameList: dropInNameList, awayNames: awayNames, openPlannedAttendees: openPlannedAttendees,
                           openAttendanceRoster: { attendanceRoster = $0 },
                           bookedStandingStarts: bookedStandingStarts,
                           proposals: proposals, clientReferences: practice.clientReferences,
                           sessionNotes: sessionNotes, openNote: { noteRequest = $0 },
                           openReference: { reference, clientID in
                               referenceError = practice.openReference(reference, clientID: clientID)
                           },
                           edit: edit, editOccurrence: editOccurrence,
                           move: move, moveOccurrence: move, setConfirmation: setConfirmation, lockOccurrence: lockOccurrence,
                           recordAttendance: recordAttendance, openGroupAttendance: openGroupAttendance,
                           recordOccurrenceAttendance: recordAttendance, openOccurrenceAttendance: openGroupAttendance,
                           attendanceCorrections: { corrections[$0.id] ?? [] },
                           correctAttendance: correctAttendance, reviewPayment: { paymentAppointment = $0 },
                           deleteBooking: { requestDeletion($0) }, deleteProposal: { requestDeletion($0) },
                           newAppointment: addAppointment, openClients: openClients, openVisitClient: openVisitClient,
                           blackouts: blackouts,
                           blackoutBookings: Set(appointments.filter { practice.isPausedByBlackout($0) }.map(\.id)),
                           blackoutProposals: Set(proposals.filter { preview in
                               preview.visit.time.map { time in practice.trainerBlocks.contains { $0.overlaps(time) } } ?? false
                           }.map(\.visit.id)),
                           blockTime: { startBlackout(at: $0) },
                           openBlackout: { blackout = .init(day: day, occurrence: $0) },
                           moveBlackoutVisit: moveBlackoutVisit, cancelBlackoutVisit: cancelBlackoutVisit,
                           includedClientIDs: clientFilter.applied,
                           birthdayHolds: birthdayHolds)
    }

    @ViewBuilder
    private var backgroundActions: some View {
        Button("New Appointment…", action: newAppointment).disabled(practice.activeClients.isEmpty)
        Button("Block Time…") { startBlackout() }
        Button("Clients", action: openClients)
    }

    private func startBlackout(at minute: Int = 9 * 60) {
        blackout = BlackoutPresentation(day: day, startMinute: minute)
    }

    private func finishBlackout() {
        let action = afterBlackout
        afterBlackout = nil
        action?()
    }

    private func moveBlackoutVisit(_ visit: BlackoutVisit) {
        do {
            switch visit {
            case .booking(let appointment): draft = try practice.blackoutMoveDraft(for: appointment)
            case .proposal(let proposal): draft = .edit(proposal)
            }
        } catch { self.error = saveMessage(error) }
    }

    private func cancelBlackoutVisit(_ visit: BlackoutVisit) {
        switch visit {
        case .booking(let appointment): blackoutCancellation = appointment
        case .proposal(let proposal): requestDeletion(proposal, skipping: true)
        }
    }

    private func header(title: String, calendar: Calendar) -> some View {
        let unit = mode.rawValue.lowercased()
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 14) {
                HStack(spacing: 6) {
                    Button { page(by: -1) } label: { Image(systemName: "chevron.left") }
                        .accessibilityLabel("Previous \(unit)")
                        .help("Previous \(unit) (⌥←)")
                    DatePicker("Calendar date", selection: $day, displayedComponents: .date)
                        .datePickerStyle(.compact)
                        .labelsHidden()
                        .fixedSize()
                        .environment(\.calendar, calendar)
                    Button { page(by: 1) } label: { Image(systemName: "chevron.right") }
                        .accessibilityLabel("Next \(unit)")
                        .help("Next \(unit) (⌥→)")
                }
                Text(title)
                    .font(.title2.weight(.semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                    .accessibilityAddTraits(.isHeader)
                    .layoutPriority(1)
                Button("Today") {
                    let now = Date.now
                    if mode != .day || !calendar.isDate(day, inSameDayAs: now) { day = now }
                    dayJump = mode == .day ? .now : nil
                }
                ClientFilterButtons(filter: $clientFilter)
            }
            if clientFilter.chooserOpen {
                ClientFilterChooser(filter: $clientFilter, clients: practice.activeClients,
                                    searchFocused: $clientFilterFocused)
            }
        }
    }

    private var dateFormat: Date.FormatStyle {
        Date.FormatStyle(calendar: practice.calendar, timeZone: practice.store.timeZone)
            .weekday(.wide).month(.abbreviated).day()
    }

    private func lockOccurrence(_ visit: StandingVisit) {
        do {
            try practice.lockTime(for: visit)
        } catch {
            self.error = saveMessage(error)
        }
    }

    private func removeWeekVisit(_ visit: WeekVisitRemoval) {
        switch visit {
        case .booking(let appointment): requestDeletion(appointment, onlyThisVisit: true)
        case .proposal(let proposal): requestDeletion(proposal, onlyThisVisit: true)
        }
    }

    private func requestDeletion(_ appointment: Appointment, onlyThisVisit: Bool = false) {
        do {
            let slot = onlyThisVisit ? nil : bookedStandingStarts[appointment.id]?.slot
            let canDeleteVisit = practice.visitAttendance[appointment.id] == nil
            guard canDeleteVisit || slot.map({ $0.deletedOn == nil }) == true else {
                throw BookingError.visitHasRecordedOutcome
            }
            guard let booking = try practice.store.bookingStates().first(where: { $0.id == appointment.id }),
                  booking.canEdit, booking.time == appointment.time, booking.clientID == appointment.client.id else {
                throw BookingError.appointmentChanged
            }
            if onlyThisVisit && !booking.overlappingBookingIDs.isEmpty { throw BookingError.unresolvedConflict }
            confirmDeletion(for: appointment.displayName, at: appointment.time, slot: slot,
                            canDeleteVisit: canDeleteVisit, onlyThisVisit: onlyThisVisit) {
                try practice.deleteBooking(appointment, expectedRevisionIDs: booking.headIDs.union(booking.confirmationIDs))
            }
        } catch {
            self.error = deletionError(error)
        }
    }

    private func requestDeletion(_ proposal: StandingVisit, skipping: Bool = false, onlyThisVisit: Bool = false) {
        guard let time = proposal.time else { return }
        confirmDeletion(for: proposal.slot.displayName, at: time, slot: skipping || onlyThisVisit ? nil : proposal.slot,
                        skipping: skipping, onlyThisVisit: onlyThisVisit) {
            let date = try AppointmentTime(civilDate: proposal.civilDate, minuteOfDay: 720, zone: time.zone, duration: 1)
            try practice.deleteStandingVisit(proposal, on: date.start)
        }
    }

    private func confirmDeletion(for name: String, at time: AppointmentTime, slot: StandingSlot?,
                                 canDeleteVisit: Bool = true, skipping: Bool = false, onlyThisVisit: Bool = false,
                                 save: @escaping () throws -> Void) {
        let date = time.start.formatted(dateFormat.year())
        let clock = time.start.formatted(Date.FormatStyle(calendar: practice.calendar, timeZone: practice.store.timeZone)
            .hour().minute())
        let summary = "\(name) · \(date) at \(clock)"
        if onlyThisVisit {
            weekRemoval = (summary, save)
            return
        }
        guard let window = NSApp.keyWindow, window.attachedSheet == nil else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        let canEndSeries = slot.map { $0.deletedOn == nil } == true
        alert.messageText = skipping ? "Skip this visit?" :
            (canEndSeries ? "Delete this visit or end the series?" : "Delete this visit?")
        alert.informativeText = summary
        alert.addButton(withTitle: "Cancel")
        let deleteButton = alert.addButton(withTitle: skipping ? "Skip This Visit" : "Delete This Visit")
        deleteButton.hasDestructiveAction = true
        deleteButton.keyEquivalent = ""
        deleteButton.isEnabled = canDeleteVisit
        if canEndSeries {
            alert.addButton(withTitle: "End Series From This Date…").keyEquivalent = ""
        }

        let escapeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak sheet = alert.window] event in
            guard let sheet, event.window === sheet, event.charactersIgnoringModifiers == "\u{1B}",
                  event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty else { return event }
            sheet.sheetParent?.endSheet(sheet, returnCode: .alertFirstButtonReturn)
            return nil
        }
        alert.beginSheetModal(for: window) { response in
            if let escapeMonitor { NSEvent.removeMonitor(escapeMonitor) }
            do {
                switch response {
                case .alertSecondButtonReturn: if canDeleteVisit { try save() }
                case .alertThirdButtonReturn:
                    if let slot {
                        seriesEndID = UUID()
                        seriesEnd = try practice.store.previewStandingSeriesEnd(slotID: slot.id, from: time.start)
                    }
                default: break
                }
            } catch {
                self.error = deletionError(error)
            }
        }
    }

    private func deletionError(_ error: Error) -> String {
        if error as? BookingError == .visitHasRecordedOutcome {
            return "Clear this visit’s attendance or resolve its attendance review before deleting the appointment."
        }
        return saveMessage(error)
    }

    private func setConfirmation(_ confirmed: Bool, for appointment: Appointment) {
        do {
            try practice.setConfirmation(confirmed, for: appointment)
        } catch {
            self.error = saveMessage(error)
        }
    }

    private func openGroupAttendance(_ appointment: Appointment, mode: GroupAttendanceEditor.Mode) {
        do {
            let session = try practice.store.groupAttendanceSession(for: appointment)
            groupAttendance = GroupAttendanceSheet(session: session, mode: mode,
                recordSolo: { kind in try practice.recordAttendance(kind, for: appointment) })
        } catch PracticeRevisionConflict.attendees {
            conflictReview = .attendees(.booking(appointment))
        } catch AttendanceError.outcomeNeedsReview {
            if let macSyncReview { macSyncReview() }
            else { error = "This visit’s attendance is waiting for related changes before it can be reviewed." }
        } catch {
            self.error = saveMessage(error)
        }
    }

    private func openGroupAttendance(_ visit: StandingVisit, mode: GroupAttendanceEditor.Mode) {
        do {
            let session = try practice.store.groupAttendanceSession(for: visit)
            groupAttendance = GroupAttendanceSheet(session: session, mode: mode,
                recordSolo: { kind in try practice.recordAttendance(kind, for: visit) })
        } catch PracticeRevisionConflict.attendees {
            conflictReview = .attendees(.proposal(visit))
        } catch {
            self.error = saveMessage(error)
        }
    }

    private func recordTrialAttendance(_ kind: AttendanceKind, for appointment: Appointment, access: SoloAttendanceTrialAccess) {
        do {
            try access.verify()
            guard let booking = try practice.store.bookingStates().first(where: { $0.id == appointment.id }),
                  booking.clientID == appointment.client.id, booking.time == appointment.time
            else { throw BookingError.appointmentChanged }
            let input = AttendanceInput(kind)
            let preview = try practice.store.previewAttendance(input, appointmentID: appointment.id,
                soloAttendanceTrialBinding: access.binding, includesFirstSoloPrepaidAttendance: access.includesFirstSoloPrepaidAttendance)
            try practice.store.recordAttendance(input, appointmentID: appointment.id,
                expectedBookingHeads: booking.headIDs, expectedDecision: preview.proposed,
                soloAttendanceTrialBinding: access.binding, includesFirstSoloPrepaidAttendance: access.includesFirstSoloPrepaidAttendance)
            practice.refreshPackageBalances()
            access.didCommit()
        } catch AttendanceError.billingTermsNeedReview {
            reviewBilling(for: appointment.client)
        } catch {
            self.error = saveMessage(error)
        }
    }

    private func recordAttendance(_ kind: AttendanceKind, for appointment: Appointment) {
        do {
            try practice.recordAttendance(kind, for: appointment)
        } catch AttendanceError.attendeesNeedReview {
            openGroupAttendance(appointment, mode: .attendance)
        } catch PracticeRevisionConflict.attendees {
            conflictReview = .attendees(.booking(appointment))
        } catch AttendanceError.billingTermsNeedReview {
            reviewBilling(for: appointment.client)
        } catch {
            self.error = saveMessage(error)
        }
    }

    private func recordAttendance(_ kind: AttendanceKind, for visit: StandingVisit) {
        do {
            try practice.recordAttendance(kind, for: visit)
        } catch AttendanceError.attendeesNeedReview {
            openGroupAttendance(visit, mode: .attendance)
        } catch PracticeRevisionConflict.attendees {
            conflictReview = .attendees(.proposal(visit))
        } catch AttendanceError.billingTermsNeedReview {
            reviewBilling(for: visit.slot.client)
        } catch {
            self.error = saveMessage(error)
        }
    }

    private func reviewBilling(for client: Client) {
        let store = practice.store
        if (try? store.billingPolicyFieldReviews().isEmpty) == false ||
            (try? store.billingPolicyFieldReviews(clientID: client.id).isEmpty) == false {
            conflictReview = .billing(client)
        } else {
            error = saveMessage(AttendanceError.billingTermsNeedReview)
        }
    }

    private func correctAttendance(_ preview: AttendanceCorrectionPreview, id: UUID) {
        do {
            try practice.correctAttendance(preview, id: id)
        } catch {
            self.error = saveMessage(error)
        }
    }

    private func clearSequentialNoShow(_ request: SequentialNoShowClearRequest) {
        do {
            try request.save(in: practice.store)
            practice.refreshPackageBalances()
            request.access.didCommit()
        } catch {
            practice.refreshPackageBalances()
            self.error = "Couldn’t clear attendance. Open the visit’s menu again to check the latest attendance."
        }
    }

    private func move(_ appointment: Appointment, to time: AppointmentTime) {
        do {
            let preview = try practice.store.previewBookingMove(appointmentID: appointment.id, to: time)
            guard preview.changes.first?.originalTime == appointment.time else { throw BookingError.appointmentChanged }
            try applyMove(preview)
        } catch {
            self.error = saveMessage(error)
        }
    }

    private func move(_ visit: StandingVisit, to time: AppointmentTime) {
        do {
            try applyMove(practice.store.previewStandingVisitMove(visit, to: time))
        } catch {
            self.error = saveMessage(error)
        }
    }

    private func applyMove(_ preview: BookingMovePreview) throws {
        if preview.needsReview {
            pendingMove = preview
        } else {
            day = try practice.saveMove(preview)
        }
    }

    private func page(by offset: Int) {
        if let next = practice.calendar.date(byAdding: mode.pageUnit, value: offset, to: day) { day = next }
    }

    private func openDay(_ date: Date) {
        openDate(.day, date)
    }

    private func newAppointment() { draft = .new(day: day) }

    private func edit(_ appointment: Appointment) {
        do {
            draft = try practice.editAppointmentDraft(for: appointment)
        } catch {
            self.error = bookedVisitMoveMessage(error)
        }
    }

    private func editOccurrence(_ visit: StandingVisit) {
        draft = .edit(visit)
    }

    private struct CorrectionQuery: Equatable {
        let appointments: [Appointment]
        let revision: Int
        let planning: Int
        var soloAttendanceBinding: PracticeSyncBinding? = nil
        var trialAttendanceRefresh = 0
    }

    private struct BookedStartsQuery: Equatable {
        let appointments: [Appointment]
        let slots: [StandingSlot]
    }

    private func loadBookedStandingStarts(for appointments: [Appointment]) async {
        let ids = Set(appointments.map(\.id))
        let starts = try? await practice.reader.read { try $0.standingBookingStarts(for: ids) }
        guard !Task.isCancelled else { return }
        bookedStandingStarts = starts ?? [:]
    }

    private func dropIns(for id: UUID, roster: GroupRoster?) -> [PlannedDropIn] {
        guard let roster else { return [] }
        let earlier = attendeePlans?.conflicts.contains(id) == true ? lastKnownDropIns[id] : nil
        return PlannedDropIn.attendees(oneTime: attendeePlans?.dropIns[id] ?? earlier ?? [], recurring: [], roster: roster)
    }

    private func dropInNames(_ id: UUID, roster: GroupRoster?) -> String? {
        let away = plannedAway(for: id) ?? []
        let people = dropIns(for: id, roster: roster).filter { !away.contains($0.attendeeID) }
        let names = people.map { practice.dropInName($0.person) }
        guard !names.isEmpty else { return nil }
        return names.joined(separator: ", ")
    }

    private func dropInNameList(_ id: UUID, roster: GroupRoster?, duration: Int) -> [String] {
        let away = plannedAway(for: id) ?? []
        let people = dropIns(for: id, roster: roster).filter { !away.contains($0.attendeeID) }
        return people.map { dropIn in
            let name = practice.dropInName(dropIn.person)
            guard dropIn.usesOwnSessions, case .client(let clientID) = dropIn.person,
                  !practice.noChargeClientIDs.contains(clientID),
                  !practice.coversOnePerson(clientID: clientID, duration: duration) else { return name }
            return "\(name) $!"
        }
    }

    private func billedPeople(id: UUID, group: GroupRoster?, clientID: UUID) -> Int {
        let roster = group ?? GroupRoster(id: clientID, members: [.init(id: clientID, name: "")])
        let away = plannedAway(for: id) ?? []
        let additions = dropIns(for: id, roster: roster).filter { !away.contains($0.attendeeID) && !$0.usesOwnSessions }
        if let group {
            return group.members.filter { !away.contains(.client($0.id)) }.count + additions.count
        }
        return (away.contains(.client(clientID)) ? 0 : 1) + additions.count
    }

    private func awayNames(_ id: UUID, roster: GroupRoster?) -> String? {
        guard let away = plannedAway(for: id) else { return nil }
        let regulars = roster?.members.filter { away.contains(.client($0.id)) }
            .map { practice.dropInName(.client($0.id)) } ?? []
        let incoming = dropIns(for: id, roster: roster)
        let guestIDs = incoming.filter { $0.person == .guest }.map(\.id)
        let dropIns = incoming.filter { away.contains($0.attendeeID) }.map { dropIn in
            if guestIDs.count > 1, let index = guestIDs.firstIndex(of: dropIn.id) { return "Guest \(index + 1)" }
            return practice.dropInName(dropIn.person)
        }
        let names = regulars + dropIns
        return names.isEmpty ? nil : names.joined(separator: ", ")
    }

    private func plannedAway(for id: UUID) -> Set<PlannedAttendeeID>? {
        let earlier = attendeePlans?.conflicts.contains(id) == true ? lastKnownAway[id] : nil
        return attendeePlans?.away[id] ?? earlier
    }

    private func openPlannedAttendees(_ target: PlannedAttendeesTarget, recurringSlot: StandingSlot?) {
        do {
            openPlanning(try PlannedAttendeesSheet.open(target, recurringSlot: recurringSlot, practice: practice))
        } catch PracticeRevisionConflict.attendees {
            conflictReview = .attendees(target)
        } catch let conflict as PracticeRevisionConflict {
            error = conflict.localizedDescription
        } catch BookingError.visitHasRecordedOutcome {
            error = "Attendance has already been recorded for this visit."
        } catch {
            self.error = "SlotIt couldn’t open the planned attendees. Check the visit and try again."
        }
    }
}

private struct DayTimeline: View {
    @Environment(\.tracksPayments) private var tracksPayments
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor
    let practice: CalendarPractice
    let day: DateInterval
    let calendar: Calendar
    let hours: PracticeHours
    @Binding var jump: DayTimelineJump?
    let appointments: [Appointment]
    let confirmedIDs: Set<UUID>
    let repeatingBookingIDs: Set<UUID>
    let attendance: [UUID: VisitAttendance]
    let sharedAttendanceIDs: Set<UUID>
    let legacySoloAttendanceIDs: Set<UUID>
    let soloAttendanceReviews: Set<UUID>
    let attendanceMoveReviews: Set<UUID>
    let attendanceMoveTrialAccess: AttendanceMoveTrialAccess?
    let soloAttendanceTrial: SoloAttendanceTrial
    let soloAttendanceTrialActions: [UUID: SoloAttendanceTrialAccess.Action]
    let recordTrialAttendance: (AttendanceKind, Appointment, SoloAttendanceTrialAccess) -> Void
    let requestSequentialNoShowClear: (SequentialNoShowClearRequest) -> Void
    let prepaidSessionReviews: Set<UUID>
    let plannedVisitIDs: Set<UUID>
    let conflictedPlans: Set<UUID>
    let attendeePlansUnavailable: Bool
    let conflictIDs: Set<UUID>
    let reviewConflict: (MacVisitConflictReview) -> Void
    let sessionsRemaining: (UUID?, GroupRoster?, Int?, Int?) -> Int?
    let billedPeople: (UUID, GroupRoster?, UUID) -> Int
    let groupOwnerID: (GroupRoster) -> UUID?
    let dropInNames: (UUID, GroupRoster?) -> String?
    let dropInNameList: (UUID, GroupRoster?, Int) -> [String]
    let awayNames: (UUID, GroupRoster?) -> String?
    let openPlannedAttendees: (PlannedAttendeesTarget, StandingSlot?) -> Void
    let openAttendanceRoster: (Appointment) -> Void
    let bookedStandingStarts: [UUID: StandingBookingStart]
    let proposals: [StandingBookingPreview]
    let clientReferences: [UUID: [ClientReference]]
    let sessionNotes: CalendarSessionNotes?
    let openNote: (SessionNoteRequest) -> Void
    let openReference: (ClientReference, UUID) -> Void
    let edit: (Appointment) -> Void
    let editOccurrence: (StandingVisit) -> Void
    let move: (Appointment, AppointmentTime) -> Void
    let moveOccurrence: (StandingVisit, AppointmentTime) -> Void
    let setConfirmation: (Bool, Appointment) -> Void
    let lockOccurrence: (StandingVisit) -> Void
    let recordAttendance: (AttendanceKind, Appointment) -> Void
    let openGroupAttendance: (Appointment, GroupAttendanceEditor.Mode) -> Void
    let recordOccurrenceAttendance: (AttendanceKind, StandingVisit) -> Void
    let openOccurrenceAttendance: (StandingVisit, GroupAttendanceEditor.Mode) -> Void
    let attendanceCorrections: (Appointment) -> [AttendanceCorrectionPreview]
    let correctAttendance: (AttendanceCorrectionPreview, UUID) -> Void
    let reviewPayment: (Appointment) -> Void
    let deleteBooking: (Appointment) -> Void
    let deleteProposal: (StandingVisit) -> Void
    let newAppointment: ((Int) -> Void)?
    let openClients: () -> Void
    let openVisitClient: (UUID, UUID) -> Void
    let blackouts: [TrainerBlock.Occurrence]
    let blackoutBookings: Set<UUID>
    let blackoutProposals: Set<UUID>
    let blockTime: (Int) -> Void
    let openBlackout: (TrainerBlock.Occurrence) -> Void
    let moveBlackoutVisit: (BlackoutVisit) -> Void
    let cancelBlackoutVisit: (BlackoutVisit) -> Void
    let includedClientIDs: Set<UUID>
    let birthdayHolds: [ClientBirthday.Visit]

    @GestureState private var dragGestureActive = false
    @State private var drag: AppointmentDrag?
    @State private var dragWasCancelled = false
    @State private var scroll = TimelineScroll()
    @State private var dayAttendance = DayAttendanceState()
    @State private var measuredAttendancePanel: AttendancePanelMeasurement?
    @Environment(\.sessionNoteComparisonAccess) private var noteComparisonAccess
    @Environment(\.requiresVerifiedSessionNoteEditing) private var requiresVerifiedNoteEditing
    @FocusState private var selectedID: UUID?
    private let hourHeight: CGFloat = 76
    private let labelWidth: CGFloat = 77
    private let minimumCardHeight: CGFloat = 27
    private let cardTopInset: CGFloat = 2

    private enum CoordinateSpace { case viewport }
    private enum ScrollAnchor: Hashable { case visit(UUID) }

    private struct AttendancePanelMeasurement: Equatable {
        let visitID: UUID
        let height: CGFloat
    }

    private struct AttendanceGap {
        let top: CGFloat
        let panelHeight: CGFloat

        var panelTop: CGFloat { top + 4 }
        var height: CGFloat { panelHeight + 8 }

        func display(_ y: CGFloat) -> CGFloat { y < top ? y : y + height }

        func timeline(_ y: CGFloat) -> CGFloat {
            y < top ? y : max(top, y - height)
        }
    }

    private struct AppointmentDrag {
        let appointment: Appointment
        let startLocation: CGPoint
        let startOffset: CGFloat
        var location: CGPoint
        var target: AppointmentTime?

        func translation(at offset: CGFloat) -> CGFloat {
            location.y - startLocation.y + offset - startOffset
        }
    }

    private struct Card: Identifiable {
        let id: UUID
        let client: Client
        let time: AppointmentTime
        var appointment: Appointment?
        var proposal: StandingVisit?
        var proposalIssue: ScheduleError?
        var isPaused = false
        var name: String { appointment?.displayName ?? proposal?.slot.displayName ?? client.name }
        var group: GroupRoster? { appointment?.group ?? proposal?.slot.group?.roster }
        var roster: GroupRoster { group ?? .solo(client) }
    }

    private struct Placement: Identifiable {
        let card: Card
        let lane: Int
        let laneCount: Int
        let groupOverlapsTimedBlock: Bool
        let overlapsTimedBlock: Bool
        var id: UUID { card.id }
    }

    private var timeFormat: Date.FormatStyle {
        Date.FormatStyle(calendar: calendar, timeZone: calendar.timeZone).hour().minute()
    }

    var body: some View {
        ScrollViewReader { proxy in
            TimelineView(.everyMinute) { context in
                timelineContent(now: context.date, proxy: proxy)
            }
        }
    }

    private func timelineContent(now: Date, proxy: ScrollViewProxy) -> some View {
        let request = jump
        let isToday = day.start <= now && now < day.end
        let bounds = workingTimelineBounds
        let showsNow = isToday && bounds.start <= now && now <= bounds.end
        let preview = dragGestureActive ? drag : nil
        let timed = blackouts.filter { !$0.block.isAllDay }
        let allDay = blackouts.filter { $0.block.isAllDay }
        let cards = placements(in: bounds, timed: timed)
        let expanded = cards.first { $0.id == dayAttendance.opened?.id }?.card
        let expandedVisit = expanded.flatMap(dayVisit(for:))
        let measurement = measuredAttendancePanel.flatMap { $0.visitID == expandedVisit?.id ? $0 : nil }
        let gap = expandedVisit == nil ? nil : expanded.map {
            attendanceGap(after: $0, cards: cards, bounds: bounds, panelHeight: measurement?.height ?? 0)
        }
        let timelineHeight = position(of: bounds.end, from: bounds.start) + (gap?.height ?? 0) + 12
        let unplaced = proposals.map(\.visit).filter { $0.time == nil }
        let birthdays = birthdayPlacement()
        return ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                GeometryReader { geometry in
                    let width = max(0, geometry.size.width - labelWidth)
                    let blackoutLabelWidth = timed.isEmpty ? 0 : min(190, width * 0.30)
                    ZStack(alignment: .topLeading) {
                        TimelineBackground(startMinute: { startMinute(at: gap?.timeline($0) ?? $0, in: bounds) },
                                           newAppointment: newAppointment, openClients: openClients, blockTime: blockTime)
                            .contentShape(Rectangle())
                            .onTapGesture {
                                selectedID = nil
                                dayAttendance.close()
                            }
                            .accessibilityHidden(true)
                        ForEach(hourTicks(in: bounds), id: \.self) { tick in
                            let markerNearTick = showsNow && abs(position(of: now, from: tick)) < 12
                            hourLine(tick, showLabel: !markerNearTick)
                                .offset(y: displayPosition(of: tick, in: bounds, gap: gap) - 8)
                                .allowsHitTesting(false)
                        }
                        ForEach(timed) { occurrence in
                            let top = displayPosition(of: occurrence.interval.lowerBound, in: bounds, gap: gap)
                            let height = displayPosition(of: occurrence.interval.upperBound, in: bounds, gap: gap) - top
                            RoundedRectangle(cornerRadius: 5)
                                .fill(CalendarBlackoutStyle.band)
                                .frame(width: width, height: max(1, height))
                                .offset(x: labelWidth, y: top)
                                .allowsHitTesting(false)
                                .accessibilityHidden(true)
                            blackoutButton(occurrence)
                                .frame(width: max(0, blackoutLabelWidth - 8), alignment: .leading)
                                .offset(x: labelWidth + width - blackoutLabelWidth + 4, y: top + 2)
                        }
                        ForEach(cards) { placement in
                            let card = placement.card
                            let height = cardHeight(card.time, in: bounds)
                            let gutter = placement.groupOverlapsTimedBlock ? blackoutLabelWidth : 0
                            let laneWidth = (width - gutter) / CGFloat(placement.laneCount)
                            // Keep simultaneous lanes aligned. A clear card on the right can use the label space.
                            let canUseGutter = placement.lane == placement.laneCount - 1 && !placement.overlapsTimedBlock
                            let cardWidth = laneWidth + (canUseGutter ? gutter : 0)
                            timelineCard(card, compact: height < 49, height: height, bounds: bounds, gap: gap, now: now,
                                         birthday: birthdays.phrase(for: card.id))
                                .frame(width: max(0, cardWidth - 5), height: height)
                                .overlay {
                                    if selectedID == card.id {
                                        RoundedRectangle(cornerRadius: 7)
                                            .strokeBorder(Color.accentColor, lineWidth: 2)
                                            .allowsHitTesting(false)
                                    }
                                }
                                .opacity(preview?.target != nil && preview?.appointment.id == card.id ? 0.3 : 1)
                                .padding(.leading, labelWidth + CGFloat(placement.lane) * laneWidth)
                                .padding(.top, displayCardTop(card.time, in: bounds, gap: gap))
                                .padding(.bottom, 36)
                        }
                        if showsNow {
                            CalendarCurrentTimeMarker(time: now.formatted(timeFormat), labelWidth: labelWidth)
                                .offset(y: displayPosition(of: now, in: bounds, gap: gap) - CalendarCurrentTimeMarker.height / 2)
                        }
                        if let preview, let target = preview.target {
                            let height = cardHeight(target, in: bounds)
                            let card = Card(id: preview.appointment.id, client: preview.appointment.client,
                                            time: target, appointment: preview.appointment)
                            bookingSurface(for: card) {
                                bookedFace(card: card, compact: height < 49, birthday: birthdays.phrase(for: card.id))
                            }
                                .frame(width: width - 5, height: height)
                                .overlay { RoundedRectangle(cornerRadius: 7).strokeBorder(Color.accentColor, lineWidth: 2) }
                                .offset(x: labelWidth, y: displayCardTop(target, in: bounds, gap: gap))
                                .allowsHitTesting(false)
                                .accessibilityHidden(true)
                        }

                    }
                }
                .frame(height: timelineHeight)
                .background {
                    TimelineScrollProbe(scroll: scroll)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
                if !unplaced.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Needs a new time").font(.headline)
                        ForEach(unplaced) { visit in
                            let details = "\(visit.slot.displayName) · This time doesn’t occur on this date"
                            HStack(spacing: 6) {
                                CalendarRepeatIcon()
                                Text(details).foregroundStyle(.secondary)
                            }
                            .padding(4)
                            .overlay {
                                if selectedID == visit.id {
                                    RoundedRectangle(cornerRadius: 5).strokeBorder(Color.accentColor, lineWidth: 2)
                                }
                            }
                            .focusable()
                            .focusEffectDisabled()
                            .focused($selectedID, equals: visit.id)
                            .help("\(details), Repeating appointment")
                            .accessibilityLabel("\(details), Repeating appointment")
                            .accessibilityAddTraits(selectedID == visit.id ? .isSelected : [])
                            .id(ScrollAnchor.visit(visit.id))
                        }
                    }
                    .padding(.leading, labelWidth)
                }
            }
            .padding(.horizontal, 22)
            .padding(.vertical, 16)
        }
        .accessibilityLabel("Day timeline")
        .coordinateSpace(.named(CoordinateSpace.viewport))
        .safeAreaInset(edge: .top, spacing: 0) {
            if !allDay.isEmpty || timed.count > 1 || !birthdays.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    if !birthdays.isEmpty {
                        BirthdayBanner(phrase: ClientBirthday.phrase(for: birthdays.people))
                    }
                    ForEach(allDay) { occurrence in
                        blackoutButton(occurrence, allDay: true)
                    }
                    if timed.count > 1 {
                        Menu("Blackouts on This Date") {
                            ForEach(timed) { occurrence in
                                Button("\(occurrence.interval.lowerBound.formatted(timeFormat)) · \(occurrence.block.displayName)") {
                                    openBlackout(occurrence)
                                }
                            }
                        }.menuStyle(.borderlessButton)
                    }
                }
                .padding(.vertical, 6)
                .padding(.horizontal, 22 + labelWidth)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.regularMaterial)
            }
        }
        .task(id: drag?.appointment.id) {
            guard let appointmentID = drag?.appointment.id else { return }
            await scrollWhileDragging(appointmentID, in: bounds, gap: gap)
        }
        .task(id: measurement) {
            guard let measurement, let expanded, let gap,
                  await scroll.waitForLayout(minimumHeight: timelineHeight),
                  dayAttendance.opened?.id == measurement.visitID, measuredAttendancePanel == measurement
            else { return }
            scroll.revealPanel(top: gap.panelTop, height: gap.panelHeight,
                               cardTop: displayCardTop(expanded.time, in: bounds, gap: gap))
        }
        .task(id: request) {
            guard let request, request != .now || isToday,
                  await scroll.waitForLayout(), jump == request else { return }
            switch request {
            case .visit(let id):
                if let card = cards.first(where: { $0.id == id })?.card {
                    selectedID = id
                    let top = displayCardTop(card.time, in: bounds, gap: gap)
                    scroll.reveal(top: top, height: cardHeight(card.time, in: bounds))
                } else if unplaced.contains(where: { $0.id == id }) {
                    selectedID = id
                    proxy.scrollTo(ScrollAnchor.visit(id), anchor: .center)
                }
            case .now:
                selectedID = nil
                let target = min(bounds.end, max(bounds.start, now))
                scroll.position(displayPosition(of: target, in: bounds, gap: gap), at: 1.0 / 3)
            }
            jump = nil
        }
        .onChange(of: dragGestureActive) { _, active in
            if !active {
                drag = nil
                dragWasCancelled = false
            }
        }
        .onChange(of: day.start) { dayAttendance.close() }
        .onChange(of: practice.ledgerRevision) { dayAttendance.refreshed() }
        .onExitCommand(perform: cancelDrag)
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { notification in
            if let window = notification.object as? NSWindow, window === scroll.anchor?.window {
                cancelDrag()
            }
        }
    }

    private var workingTimelineBounds: DateInterval {
        let windows = hours.windows(on: calendar.component(.weekday, from: day.start))
        let start = boundary(windows.first?.lowerBound ?? 0)
        let end = boundary(windows.last?.upperBound ?? 1440)
        guard start < end else { return day }
        let times = appointments.map(\.time) + proposals.compactMap(\.visit.time)
        let timed = blackouts.filter { !$0.block.isAllDay }
        let earliest = (times.map(\.start) + timed.map(\.interval.lowerBound)).min() ?? start
        let latest = (times.map(\.end) + timed.map(\.interval.upperBound)).max() ?? end
        return DateInterval(start: max(day.start, min(start, earliest)), end: min(day.end, max(end, latest)))
    }

    private func blackoutButton(_ occurrence: TrainerBlock.Occurrence, allDay: Bool = false) -> some View {
        Button { openBlackout(occurrence) } label: {
            Label(allDay ? "\(occurrence.block.displayName) · All day" : occurrence.block.displayName,
                  systemImage: "lock.fill")
                .font(.caption.weight(.semibold))
                .lineLimit(1)
                .padding(.horizontal, 6)
                .padding(.vertical, 4)
                .background(CalendarBlackoutStyle.label, in: RoundedRectangle(cornerRadius: 5))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(allDay ? "\(occurrence.block.displayName), all day" :
            "\(occurrence.block.displayName), \(occurrence.interval.lowerBound.formatted(timeFormat)) to \(occurrence.interval.upperBound.formatted(timeFormat))")
        .help("Open blackout and affected visits")
    }

    private func boundary(_ minute: Int) -> Date {
        if minute == 0 { return day.start }
        if minute == 1440 { return day.end }
        if let time = try? AppointmentTime(day: day.start, minuteOfDay: minute, zone: calendar.timeZone, duration: 1) {
            return time.start
        }
        return calendar.date(bySettingHour: minute / 60, minute: minute % 60, second: 0,
                             of: day.start, matchingPolicy: .nextTime) ?? day.end
    }

    private func hourTicks(in bounds: DateInterval) -> [Date] {
        var ticks = [bounds.start]
        var tick = calendar.dateInterval(of: .hour, for: bounds.start)?.end ?? bounds.end
        while tick < bounds.end {
            ticks.append(tick)
            tick = tick.addingTimeInterval(3600)
        }
        if bounds.end != bounds.start { ticks.append(bounds.end) }
        return ticks
    }

    private func position(of date: Date, from start: Date) -> CGFloat {
        date.timeIntervalSince(start) / 3600 * hourHeight
    }

    private func startMinute(at y: CGFloat, in bounds: DateInterval) -> Int {
        let quarterHour: TimeInterval = 15 * 60
        let offset = bounds.start.timeIntervalSince(day.start) + min(y / hourHeight * 3600, bounds.duration)
        let rounded = (offset / quarterHour).rounded() * quarterHour
        let snapped = rounded < day.duration ? rounded : rounded - quarterHour
        let clock = calendar.dateComponents([.hour, .minute], from: day.start.addingTimeInterval(snapped))
        return (clock.hour ?? 0) * 60 + (clock.minute ?? 0)
    }

    private func cardHeight(_ time: AppointmentTime, in bounds: DateInterval) -> CGFloat {
        max(minimumCardHeight, position(of: min(bounds.end, time.end), from: max(bounds.start, time.start)) - 4)
    }

    private func cardTop(_ time: AppointmentTime, in bounds: DateInterval) -> CGFloat {
        position(of: max(time.start, bounds.start), from: bounds.start) + cardTopInset
    }

    private func displayPosition(of date: Date, in bounds: DateInterval, gap: AttendanceGap?) -> CGFloat {
        let y = position(of: date, from: bounds.start)
        return gap?.display(y) ?? y
    }

    private func displayCardTop(_ time: AppointmentTime, in bounds: DateInterval, gap: AttendanceGap?) -> CGFloat {
        let y = cardTop(time, in: bounds)
        return gap?.display(y) ?? y
    }

    private func attendanceGap(after card: Card, cards: [Placement], bounds: DateInterval,
                               panelHeight: CGFloat) -> AttendanceGap {
        let start = cardTop(card.time, in: bounds)
        var bottom = start + cardHeight(card.time, in: bounds)
        // Keep cards in overlapping lanes whole before inserting the panel.
        for placement in cards {
            let other = placement.card
            let top = cardTop(other.time, in: bounds)
            guard top < bottom else { break }
            bottom = max(bottom, top + cardHeight(other.time, in: bounds))
        }
        // An immediate next card starts at the same boundary as the next hour line.
        let withinTimeline = min(position(of: bounds.end, from: bounds.start), bottom + 2)
        return AttendanceGap(top: withinTimeline, panelHeight: panelHeight)
    }

    private func placements(in bounds: DateInterval, timed: [TrainerBlock.Occurrence]) -> [Placement] {
        var cards = appointments.map {
            Card(id: $0.id, client: $0.client, time: $0.time, appointment: $0,
                 isPaused: blackoutBookings.contains($0.id))
        }
        cards += proposals.compactMap { preview in
            let visit = preview.visit
            guard let time = visit.time else { return nil }
            return Card(id: visit.id, client: visit.slot.client, time: time, proposal: visit,
                        proposalIssue: preview.issue, isPaused: blackoutProposals.contains(visit.id))
        }
        cards.sort { $0.time.start != $1.time.start ? $0.time.start < $1.time.start : $0.id.uuidString < $1.id.uuidString }
        var placements: [Placement] = []
        var laneEnds: [CGFloat] = []
        var group: [(card: Card, lane: Int, overlapsTimedBlock: Bool)] = []

        func finishGroup() {
            guard !group.isEmpty else { return }
            let laneCount = laneEnds.count
            let groupOverlapsTimedBlock = group.contains { $0.overlapsTimedBlock }
            placements += group.map {
                Placement(card: $0.card, lane: $0.lane, laneCount: laneCount,
                          groupOverlapsTimedBlock: groupOverlapsTimedBlock, overlapsTimedBlock: $0.overlapsTimedBlock)
            }
            group.removeAll(keepingCapacity: true)
            laneEnds.removeAll(keepingCapacity: true)
        }

        for card in cards {
            let start = position(of: max(card.time.start, bounds.start), from: bounds.start)
            if laneEnds.allSatisfy({ $0 <= start }) { finishGroup() }
            let lane = laneEnds.firstIndex(where: { $0 <= start }) ?? laneEnds.count
            let end = start + cardHeight(card.time, in: bounds) + 4
            if lane == laneEnds.count { laneEnds.append(end) }
            else { laneEnds[lane] = end }
            let overlapsTimedBlock = timed.contains { $0.interval.overlaps(card.time.start..<card.time.end) }
            group.append((card, lane, overlapsTimedBlock))
        }
        finishGroup()
        return placements
    }

    private func hourLine(_ date: Date, showLabel: Bool) -> some View {
        HStack(spacing: 8) {
            Text(date.formatted(timeFormat))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: labelWidth - 8, alignment: .trailing)
                .opacity(showLabel ? 1 : 0)
            Rectangle().fill(.quaternary).frame(height: 1)
        }
        .frame(height: 16)
        .accessibilityHidden(true)
    }

    private func attendanceVisit(for card: Card) -> DayAttendanceVisit? {
        let outcome = attendance[card.id]
        guard !soloAttendanceTrial.isScoped, soloAttendanceTrialActions[card.id] == nil,
              !card.isPaused, card.proposalIssue == nil, !conflictIDs.contains(card.id),
              !conflictedPlans.contains(card.id), !attendeePlansUnavailable,
              !attendanceMoveReviews.contains(card.id), !prepaidSessionReviews.contains(card.id),
              !soloAttendanceReviews.contains(card.id), outcome?.status != .needsReview,
              outcome?.status != .paymentConflict
        else { return nil }
        return dayVisit(for: card)
    }

    private func dayVisit(for card: Card) -> DayAttendanceVisit? {
        let target: PlannedAttendeesTarget
        if let proposal = card.proposal { target = .proposal(proposal) }
        else if let appointment = card.appointment { target = .booking(appointment) }
        else { return nil }
        return DayAttendanceVisit(target: target, time: card.time, recordedCount: attendance[card.id]?.attendedCount,
                                  reviewsRoster: plannedVisitIDs.contains(card.id))
    }

    private func attendancePanel(_ visit: DayAttendanceVisit, card: Card, now: Date) -> some View {
        let allowsAttendance = attendanceVisit(for: card) != nil
        let canEdit = attendance[card.id] == nil && !conflictIDs.contains(card.id) &&
            (!confirmedIDs.contains(card.id) || isRepeating(card) || card.isPaused || visit.time.start > now)
        let slot = card.proposal?.slot ?? bookedStandingStarts[card.id]?.slot
        let canPlan = !card.isPaused && !conflictIDs.contains(card.id) && !conflictedPlans.contains(card.id) &&
            !attendeePlansUnavailable && PlannedAttendeesSheet.canOpen(for: visit.time, recurringSlot: slot, outcome: attendance[card.id])
        let correctRoster: (() -> Void)? = if let appointment = card.appointment, !card.isPaused, !conflictIDs.contains(card.id),
            AttendanceKind.attended.canRecord(for: visit.time, at: now) || attendance[card.id] != nil {
            { openAttendanceRoster(appointment) }
        } else {
            nil
        }
        return VStack(alignment: .leading, spacing: 0) {
            if !allowsAttendance {
                HStack {
                    visitReviewActions(for: card, inPanel: true)
                }
                .padding([.top, .horizontal], 10)
            }
            DayAttendancePanel(visit: visit, state: dayAttendance, store: practice.store, now: now,
                openClient: { openVisitClient($0, visit.id) },
                editVisit: canEdit ? {
                    if let proposal = card.proposal {
                        if card.isPaused { moveBlackoutVisit(.proposal(proposal)) }
                        else { editOccurrence(proposal) }
                    } else if let appointment = card.appointment {
                        if card.isPaused { moveBlackoutVisit(.booking(appointment)) }
                        else { edit(appointment) }
                    }
                } : nil,
                plannedAttendees: correctRoster == nil && canPlan ? { openPlannedAttendees(visit.target, slot) } : nil,
                correctRoster: correctRoster,
                editNote: sessionNotes != nil && canEditNote(for: card) ? { openNote(noteRequest(for: card)) } : nil,
                allowsAttendance: allowsAttendance, macPractice: practice)
        }
        .background(.background, in: RoundedRectangle(cornerRadius: 7))
        .overlay { RoundedRectangle(cornerRadius: 7).strokeBorder(.quaternary) }
        .id(visit.id)
    }

    private func birthdayPlacement() -> ClientBirthday.Placement {
        var visits: [ClientBirthday.Visit] = []
        visits.reserveCapacity(appointments.count + proposals.count + birthdayHolds.count)
        for appointment in appointments {
            visits.append(ClientBirthday.Visit(id: appointment.id, participantIDs: practice.birthdaySessionIDs(
                primary: appointment.participantIDs, visitID: appointment.id)))
        }
        for preview in proposals {
            visits.append(ClientBirthday.Visit(id: preview.visit.id, participantIDs: practice.birthdaySessionIDs(
                primary: preview.visit.slot.participantIDs, visitID: preview.visit.id)))
        }
        visits.append(contentsOf: birthdayHolds)
        return practice.birthdayPlacement(on: day.start, visits: visits, included: includedClientIDs)
    }

    private func timelineCard(_ card: Card, compact: Bool, height: CGFloat, bounds: DateInterval,
                              gap: AttendanceGap?, now: Date, birthday: String?) -> some View {
        let appointment = card.appointment ?? Appointment(id: card.id, client: card.client, time: card.time, group: card.group)
        return bookingSurface(for: card) {
            HStack(spacing: 0) {
                bookedCardContent(card, appointment: appointment, compact: compact, height: height, bounds: bounds, gap: gap,
                                  birthday: birthday)
                noteButtons(for: card)
                if appointment.group == nil { referenceButtons(for: card.client.id) }
                if let visit = attendanceVisit(for: card) {
                    DayAttendanceCircle(visit: visit, state: dayAttendance, now: now, marksEveryone: true) {
                        dayAttendance.press(visit, store: practice.store, now: .now, acceptsEveryone: true) {
                            practice.showSavedDayAttendance($0, target: visit.target)
                        }
                    }
                }
            }
        }
    }

    private func selectableFace<Content: View>(_ card: Card, deletion: @escaping () -> Void,
                                               @ViewBuilder content: () -> Content) -> some View {
        content()
            .focusable()
            .focusEffectDisabled()
            .focused($selectedID, equals: card.id)
            .onDeleteCommand(perform: deletion)
            .onKeyPress(keys: [.delete, .deleteForward], phases: .down) { _ in
                deletion()
                return .handled
            }
    }

    @ViewBuilder
    private func bookedCardContent(_ card: Card, appointment: Appointment, compact: Bool, height: CGFloat,
                                   bounds: DateInterval, gap: AttendanceGap?, birthday: String?) -> some View {
        let outcome = attendance[card.id]
        let confirmed = confirmedIDs.contains(card.id)
        let scheduleConflict = conflictIDs.contains(card.id)
        let canEdit = !confirmed && outcome == nil && !card.isPaused && !scheduleConflict
        let repeats = card.proposal != nil || bookedStandingStarts[card.id].map { $0.slot.deletedOn == nil } == true
        let canOpenEditor = !scheduleConflict && outcome == nil &&
            (canEdit || repeats || card.isPaused || appointment.time.start > .now)
        let canDelete = !scheduleConflict && (outcome == nil || repeats)
        let select = { selectedID = card.id }
        let blackoutVisit = card.proposal.map(BlackoutVisit.proposal) ?? .booking(appointment)
        let editDate = {
            selectedID = card.id
            if card.isPaused { moveBlackoutVisit(blackoutVisit) }
            else if let visit = card.proposal { editOccurrence(visit) }
            else { edit(appointment) }
        }
        let remove = {
            selectedID = card.id
            if scheduleConflict { reviewConflict(.booking(card.id)) }
            else if card.isPaused { cancelBlackoutVisit(blackoutVisit) }
            else if let visit = card.proposal { deleteProposal(visit) }
            else { deleteBooking(appointment) }
        }
        selectableFace(card, deletion: remove) {
            let face = bookedFace(card: card, compact: compact,
                                  confirmed: confirmed, outcome: outcome, showsAttendanceMark: attendanceVisit(for: card) == nil,
                                  birthday: birthday)
                .frame(maxWidth: .infinity, minHeight: height, maxHeight: height, alignment: .leading)
                .contentShape(.interaction, RoundedRectangle(cornerRadius: 7))
            if canEdit {
                face.gesture(dragGesture(for: appointment, bounds: bounds, gap: gap) { target in
                    if let visit = card.proposal { moveOccurrence(visit, target) }
                    else { move(appointment, target) }
                }.exclusively(before:
                    TapGesture(count: 2).onEnded { editDate() }
                        .exclusively(before: TapGesture().onEnded { select() })
                ))
            } else if scheduleConflict {
                face.gesture(TapGesture(count: 2).onEnded { reviewConflict(.booking(card.id)) }
                    .exclusively(before: TapGesture().onEnded { select() }))
            } else if canOpenEditor {
                face.gesture(TapGesture(count: 2).onEnded { editDate() }
                    .exclusively(before: TapGesture().onEnded { select() }))
            } else {
                face.onTapGesture { select() }
            }
        }
        .onKeyPress(.return) {
            if scheduleConflict {
                reviewConflict(.booking(card.id))
                return .handled
            }
            guard canOpenEditor else { return .ignored }
            editDate()
            return .handled
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(bookingAccessibilityLabel(card, confirmed: confirmed, outcome: outcome, birthday: birthday))
        .accessibilityAddTraits(selectedID == card.id ? .isSelected : [])
        .accessibilityAction { select() }
        .accessibilityActions {
            visitMenu(for: card, appointment: appointment, confirmed: confirmed, outcome: outcome,
                      canOpenEditor: canOpenEditor, editDate: editDate, remove: remove, canDelete: canDelete)
        }
        .contextMenu {
            visitMenu(for: card, appointment: appointment, confirmed: confirmed, outcome: outcome,
                      canOpenEditor: canOpenEditor, editDate: editDate, remove: remove, canDelete: canDelete)
        }
        .help(bookingHelp(for: card, canEdit: canOpenEditor, canDrag: canEdit))
    }

    private func bookingHelp(for card: Card, canEdit: Bool, canDrag: Bool) -> String {
        if conflictIDs.contains(card.id) { return "Double-click or press Return to review the booking conflict." }
        let actions = if canDrag { "Double-click to edit, or drag to move." }
            else if canEdit { "Double-click to edit." }
            else { "" }
        return isRepeating(card) ? "Repeating appointment. \(actions)" : actions
    }

    private func noteRequest(for card: Card) -> SessionNoteRequest {
        SessionNoteRequest(target: card.proposal.map(SessionNoteRequest.Target.proposal) ?? .booking(card.id),
                           name: card.name, time: card.time, note: sessionNotes?.current[card.id],
                           verifiedAccess: requiresVerifiedNoteEditing ? noteComparisonAccess : nil)
    }

    private func canEditNote(for card: Card) -> Bool {
        if requiresVerifiedNoteEditing {
            guard card.appointment != nil, card.proposal == nil, let access = noteComparisonAccess else { return false }
            return access.allowsEdits && access.isAvailable()
        }
        return card.proposal == nil || (card.proposalIssue == nil && !card.isPaused)
    }

    @ViewBuilder
    private func noteAction(for card: Card) -> some View {
        if sessionNotes != nil && canEditNote(for: card) {
            let request = noteRequest(for: card)
            Button(request.title) {
                guard canEditNote(for: card) else { return }
                openNote(request)
            }
        }
    }

    @ViewBuilder
    private func noteButtons(for card: Card) -> some View {
        let current = sessionNotes?.current[card.id]?.text
        let previous = sessionNotes?.previous[card.id]
        if current != nil || previous != nil {
            HStack(spacing: 1) {
                if let current {
                    SessionNoteButton(text: current, edit: canEditNote(for: card) ? {
                        guard canEditNote(for: card) else { return }
                        openNote(noteRequest(for: card))
                    } : nil)
                }
                if let previous {
                    SessionNoteButton(text: previous.text, previousTime: previous.time)
                }
            }
            .fixedSize()
            .padding(.trailing, 6)
        }
    }

    private func removalTitle(for card: Card) -> String {
        if card.isPaused { return card.proposal == nil ? "Cancel Without Charge…" : "Skip This Visit…" }
        return "Delete…"
    }

    private func hasConnectedAttendanceAction(for card: Card) -> Bool {
        !card.isPaused && !conflictIDs.contains(card.id) && !attendanceMoveReviews.contains(card.id) &&
            !prepaidSessionReviews.contains(card.id) && soloAttendanceTrial.access?.isAvailable() == true &&
            soloAttendanceTrialActions[card.id] != nil
    }

    @ViewBuilder
    private func visitReviewActions(for card: Card, inPanel: Bool = false) -> some View {
        let scheduleConflict = conflictIDs.contains(card.id)
        let attendeeConflict = conflictedPlans.contains(card.id)
        if scheduleConflict {
            Button("Review Booking Conflict…") { reviewConflict(.booking(card.id)) }
        }
        if attendeeConflict, let visit = dayVisit(for: card) {
            Button("Review Attendee Plan Conflict…") { reviewConflict(.attendees(visit.target)) }
        }
        if let appointment = card.appointment, card.proposal == nil {
            let moveReview = attendanceMoveReviews.contains(card.id)
            let prepaidReview = prepaidSessionReviews.contains(card.id)
            let soloReview = soloAttendanceReviews.contains(card.id) && !sharedAttendanceIDs.contains(card.id)
            let connectedAction = hasConnectedAttendanceAction(for: card)
            if moveReview, let access = attendanceMoveTrialAccess {
                Button("Review Moved Visit…") {
                    guard access.isAvailable() else { return }
                    reviewConflict(.attendanceMove(appointment, access))
                }
                .accessibilityIdentifier("review-attendance-move")
            }
            #if DEBUG || SLOTIT_CUSTOMER_SYNC
            if prepaidReview, let access = MacPrepaidSessionReview.reviewAccess(for: soloAttendanceTrial.access) {
                Button("Review Prepaid Session…") {
                    guard access.isAvailable() else { return }
                    reviewConflict(.prepaidSession(appointment.id, access))
                }
                .accessibilityIdentifier("review-prepaid-session")
            }
            #endif
            if !soloAttendanceTrial.isScoped && !connectedAction && soloReview && !prepaidReview {
                Button("Review Attendance Conflict…") { reviewConflict(.attendance(appointment.id)) }
            }
            if inPanel {
                if connectedAction {
                    trialAttendanceActions(for: appointment)
                } else if !soloAttendanceTrial.isScoped, !soloReview, !moveReview, !prepaidReview,
                          !card.isPaused, !scheduleConflict, !attendeeConflict, !attendeePlansUnavailable,
                          let status = attendance[card.id]?.status, status == .needsReview || status == .paymentConflict {
                    Button(status == .paymentConflict ? "Review Payment…" : "Review Attendance…") {
                        openGroupAttendance(appointment, .attendance)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func visitMenu(for card: Card, appointment: Appointment, confirmed: Bool, outcome: VisitAttendance?,
                           canOpenEditor: Bool, editDate: @escaping () -> Void, remove: @escaping () -> Void,
                           canDelete: Bool) -> some View {
        attendeeMenuItem(for: card, appointment: appointment, outcome: outcome)
        if canOpenEditor { Button("Edit Appointment…", action: editDate) }
        noteAction(for: card)
        let clientID: UUID? = appointment.group.map { groupOwnerID($0) } ?? appointment.client.id
        if let clientID {
            Button("Open Client") { openVisitClient(clientID, card.id) }
        }
        if !card.isPaused && !conflictIDs.contains(card.id) {
            if let visit = card.proposal, card.proposalIssue == nil {
                Button { lockOccurrence(visit) } label: { Label("Lock Time", systemImage: "lock") }
            } else if card.proposal == nil {
                confirmationAction(for: appointment, confirm: !confirmed)
            }
        }
        visitReviewActions(for: card)
        Divider()
        Button(removalTitle(for: card), role: .destructive, action: remove)
            .disabled(!canDelete)
    }

    @ViewBuilder
    private func attendeeMenuItem(for card: Card, appointment: Appointment, outcome: VisitAttendance?) -> some View {
        let conflict = conflictIDs.contains(card.id) || conflictedPlans.contains(card.id)
        if !card.isPaused, !conflict {
            if let visit = card.proposal {
                Button("Attendees…") { openPlannedAttendees(.proposal(visit), visit.slot) }
            } else if AttendanceKind.attended.canRecord(for: appointment.time, at: .now) {
                Button("Attendees") { openAttendanceRoster(appointment) }
            } else if let slot = bookedStandingStarts[appointment.id]?.slot,
                      PlannedAttendeesSheet.canOpen(for: appointment.time, recurringSlot: slot, outcome: outcome) {
                Button("Attendees…") { openPlannedAttendees(.booking(appointment), slot) }
            } else if PlannedAttendeesSheet.canOpen(for: appointment.time, recurringSlot: nil, outcome: outcome) {
                Button("Attendees…") { openPlannedAttendees(.booking(appointment), nil) }
            }
        }
    }

    @ViewBuilder
    private func visitActions(for card: Card, appointment: Appointment, confirmed: Bool, outcome: VisitAttendance?) -> some View {
        let scheduleConflict = conflictIDs.contains(card.id)
        let attendeeConflict = conflictedPlans.contains(card.id)
        let clientID: UUID? = if let group = appointment.group {
            groupOwnerID(group)
        } else {
            appointment.client.id
        }
        if let clientID {
            Button("Open Client") { openVisitClient(clientID, card.id) }
        }
        visitReviewActions(for: card)
        if let visit = card.proposal {
            if !soloAttendanceTrial.isScoped && !card.isPaused && !attendeeConflict &&
                !attendeePlansUnavailable && card.proposalIssue == nil {
                visitAttendanceActions(for: appointment, outcome: nil, hasAttendeePlan: plannedVisitIDs.contains(visit.id),
                                       corrections: { [] }, record: { recordOccurrenceAttendance($0, visit) },
                                       openGroup: { openOccurrenceAttendance(visit, $0) }, correct: correctAttendance,
                                       prefersEditor: true)
            }
            if !card.isPaused {
                if !attendeeConflict {
                    Button("Attendees…") { openPlannedAttendees(.proposal(visit), visit.slot) }
                }
                if card.proposalIssue == nil {
                    Button { lockOccurrence(visit) } label: { Label("Lock Time", systemImage: "lock") }
                }
            }
        } else {
            let soloReview = soloAttendanceReviews.contains(appointment.id) && !sharedAttendanceIDs.contains(appointment.id)
            let moveReview = attendanceMoveReviews.contains(appointment.id)
            let prepaidReview = prepaidSessionReviews.contains(appointment.id)
            let hasConnectedAction = hasConnectedAttendanceAction(for: card)
            let ordinaryAttendance = !card.isPaused && !scheduleConflict && !soloReview &&
                !moveReview && !prepaidReview && !attendeeConflict && !attendeePlansUnavailable
            if hasConnectedAction {
                trialAttendanceActions(for: appointment)
            } else if !soloAttendanceTrial.isScoped && scheduleConflict && !card.isPaused && !moveReview,
                      sharedAttendanceIDs.contains(appointment.id), let outcome,
                      outcome.status != .needsReview && outcome.status != .paymentConflict {
                Button("Clear Attendance…") { openGroupAttendance(appointment, .attendance) }
            } else if !soloAttendanceTrial.isScoped && ordinaryAttendance {
                if tracksPayments, attendance[appointment.id]?.hasPaymentIssue == true {
                    Button("Review Payment…") { reviewPayment(appointment) }
                }
            } else if tracksPayments && !soloAttendanceTrial.isScoped && !card.isPaused &&
                        outcome?.hasPaymentIssue == true {
                Button("Review Payment…") { reviewPayment(appointment) }
            }
            let recurringSlot = bookedStandingStarts[appointment.id]?.slot
            if !card.isPaused && !scheduleConflict {
                if AttendanceKind.attended.canRecord(for: appointment.time, at: .now) {
                    Button("Attendees") { openAttendanceRoster(appointment) }
                } else if !attendeeConflict && PlannedAttendeesSheet.canOpen(for: appointment.time, recurringSlot: recurringSlot, outcome: outcome) {
                    Button("Attendees…") { openPlannedAttendees(.booking(appointment), recurringSlot) }
                }
                confirmationAction(for: appointment, confirm: !confirmed)
            }
        }
    }

    @ViewBuilder
    private func referenceButtons(for clientID: UUID) -> some View {
        if let references = clientReferences[clientID], !references.isEmpty {
            HStack(spacing: 6) {
                referenceButton("Files", references: references.filter { $0.target == .desktopFile }, clientID: clientID)
                referenceButton("URLs", references: references.filter { $0.target != .desktopFile }, clientID: clientID)
            }
            .controlSize(.mini)
            .fixedSize()
            .padding(.trailing, 10)
        }
    }

    @ViewBuilder
    private func referenceButton(_ title: String, references: [ClientReference], clientID: UUID) -> some View {
        if references.count == 1, let reference = references.first {
            Button(title) { openReference(reference, clientID) }
        } else if !references.isEmpty {
            Menu(title) {
                ForEach(references) { reference in
                    Button(reference.label) { openReference(reference, clientID) }
                }
            }
        }
    }

    private func confirmationAction(for appointment: Appointment, confirm: Bool) -> some View {
        Button {
            setConfirmation(confirm, appointment)
        } label: {
            if confirm { Label("Lock Time", systemImage: "lock") }
            else { Label("Unlock Time", systemImage: "lock.open") }
        }
    }

    @ViewBuilder
    private func trialAttendanceActions(for appointment: Appointment) -> some View {
        if let access = soloAttendanceTrial.access, access.isAvailable() {
            switch soloAttendanceTrialActions[appointment.id] {
            case .record(let choices):
                if choices.contains(.attended) {
                    Button(access.includesFirstSoloPrepaidAttendance ? "Attended" : "Attended (No Charge)") {
                        recordTrialAttendance(.attended, appointment, access)
                    }
                        .accessibilityIdentifier("record-trial-no-charge")
                }
                if choices.contains(.noShow) {
                    Button("No-show") { recordTrialAttendance(.noShow, appointment, access) }
                        .accessibilityIdentifier("record-trial-no-show")
                }
            case .review:
                Button("Review Attendance Conflict…") {
                    guard access.isAvailable() else { return }
                    reviewConflict(.trialAttendance(appointment.id, access))
                }
                .accessibilityIdentifier("review-trial-solo-attendance")
            case .clear(let preview):
                if access.includesSequentialNoShowClear {
                    Button("Clear Attendance…") {
                        guard access.isAvailable() else { return }
                        requestSequentialNoShowClear(SequentialNoShowClearRequest(preview: preview, access: access))
                    }
                    .accessibilityIdentifier("clear-trial-solo-attendance")
                }
            case nil:
                EmptyView()
            }
        }
    }

    private func visibleDropIns(for card: Card, outcome: VisitAttendance?) -> [String] {
        if let outcome, let decision = outcome.decision {
            guard outcome.status != .noShow else { return [] }
            return attendedDropInNames(card, decision)
        }
        return dropInNameList(card.id, card.roster, card.time.duration)
    }

    private func attendedDropInNames(_ card: Card, _ decision: GroupAttendanceDecision) -> [String] {
        let present = decision.presentDropIns(in: card.roster)
        let named = present.people.map { person -> (name: String, label: String) in
            let name = practice.dropInName(.client(person.clientID))
            return (name, person.needsOwnPayment ? "\(name) $!" : name)
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }.map(\.label)
        return named + Array(repeating: "Guest", count: present.guests)
    }

    private func dropInLabel(for names: [String]) -> String? {
        guard !names.isEmpty else { return nil }
        return "Drop-in: \(names.joined(separator: ", "))"
    }

    private func dropInStatus(for card: Card, outcome: VisitAttendance?) -> String? {
        if let outcome, outcome.decision == nil { return nil }
        return dropInLabel(for: visibleDropIns(for: card, outcome: outcome))
    }

    private func bookingStatusLabels(for card: Card, outcome: VisitAttendance?) -> [String] {
        let scheduling: String?
        if conflictIDs.contains(card.id) { scheduling = "Booking conflict" }
        else if card.isPaused { scheduling = "Paused by blackout" }
        else if card.proposalIssue != nil { scheduling = "Needs a new time" }
        else { scheduling = nil }
        let attendance: String? = if let outcome {
            switch outcome.status {
            case .attended, .needsPayment, .attendeeNeedsPayment: nil
            case .overage where !tracksPayments: nil
            case .noShow: "No-show"
            default: outcome.status.rawValue
            }
        } else {
            nil
        }
        let plan = conflictedPlans.contains(card.id) ? "Attendee plan needs review" : nil
        let moveReview = attendanceMoveReviews.contains(card.id) ? "Moved visit needs review" : nil
        return [scheduling, plan, moveReview, attendance, dropInStatus(for: card, outcome: outcome)].compactMap { $0 }
    }

    private func bookedFace(card: Card, compact: Bool, confirmed: Bool = false,
                            outcome: VisitAttendance? = nil, showsAttendanceMark: Bool = true,
                            birthday: String? = nil) -> some View {
        let remaining = remaining(for: card)
        return HStack(spacing: 8) {
            if isRepeating(card) && (card.isPaused || differentiateWithoutColor) {
                CalendarRepeatIcon()
            }
            cardDetails(name: card.name, status: bookingStatusLabels(for: card, outcome: outcome), time: card.time,
                        compact: compact, locked: confirmed, attendedCount: showsAttendanceMark ? outcome?.attendedCount ?? 0 : 0,
                        paymentDue: tracksPayments && outcome?.hasPaymentIssue == true,
                        away: outcome == nil ? awayNames(card.id, card.roster) : nil,
                        dropIns: visibleDropIns(for: card, outcome: outcome), birthday: birthday)
            Spacer(minLength: 0)
            if let remaining {
                Text("\(sessionCountText(remaining)) left")
                    .font(.caption.weight(.semibold))
                    .monospacedDigit()
                    .lineLimit(1)
                    .layoutPriority(1)
            }
        }
        .padding(.horizontal, 10)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }

    private func bookingSurface<Content: View>(for card: Card, @ViewBuilder content: () -> Content) -> some View {
        let tint = card.isPaused ? NSColor.secondaryLabelColor : CalendarAppointmentStyle.color(repeating: isRepeating(card))
        return content()
            .background(
                Color(nsColor: tint).opacity(0.17), in: RoundedRectangle(cornerRadius: 7)
            )
            .overlay(alignment: .leading) {
                Capsule().fill(card.isPaused ? Color(nsColor: tint) : balanceTint(remaining(for: card), tint: tint)).frame(width: 3).padding(.vertical, 5)
                    .allowsHitTesting(false)
            }
    }

    private func isRepeating(_ card: Card) -> Bool {
        card.proposal != nil || repeatingBookingIDs.contains(card.id)
    }

    private func bookingAccessibilityLabel(_ card: Card, confirmed: Bool, outcome: VisitAttendance?, birthday: String?) -> String {
        var status = bookingStatusLabels(for: card, outcome: outcome)
        if confirmed { status.insert(VisitLockIndicator.label, at: 0) }
        if isRepeating(card) { status.insert("Repeating appointment", at: 0) }
        if let birthday { status.append(birthday) }
        if let count = outcome?.attendedCount, count > 0 { status.append(AttendanceIndicator.label(for: count)) }
        if tracksPayments && outcome?.hasPaymentIssue == true { status.append(PaymentDueIndicator.label) }
        var label = ([card.name] + status + [timeRange(card.time)]).joined(separator: ", ")
        switch card.proposalIssue {
        case .overlap(let name): label += ", Overlaps \(name)’s booking"
        case .standingOverlap(let name): label += ", Overlaps \(name)’s repeating visit"
        default: break
        }
        if outcome == nil, let away = awayNames(card.id, card.roster) { label += ", Away: \(away)" }
        guard let remaining = remaining(for: card) else { return label }
        let quantity = sessionCountText(remaining)
        return remaining == 4 ? "\(label), \(quantity) session remaining" : "\(label), \(quantity) sessions remaining"
    }

    private func remaining(for card: Card) -> Int? {
        sessionsRemaining(card.client.id, card.group, card.time.duration, billedPeople(card.id, card.group, card.client.id))
    }

    private func balanceTint(_ remaining: Int?, tint: NSColor) -> Color {
        guard let remaining, remaining < 20 else { return Color(nsColor: tint) }
        guard remaining > 4 else { return Color(nsColor: .systemRed) }
        let fraction = CGFloat(20 - remaining) / 16
        return Color(nsColor: tint.blended(withFraction: fraction, of: .systemRed) ?? tint)
    }

    private func cardDetails(name: String, status: [String], time: AppointmentTime, compact: Bool,
                             locked: Bool, attendedCount: Int, paymentDue: Bool, away: String?,
                             dropIns: [String] = [], birthday: String? = nil) -> some View {
        ViewThatFits(in: .horizontal) {
            if compact && away == nil {
                HStack(spacing: 8) {
                    cardTitle(name, locked: locked, attendedCount: attendedCount, paymentDue: paymentDue, dropIns: dropIns,
                              birthday: birthday)
                    cardStatus(status)
                    Text(timeRange(time)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
                .fixedSize(horizontal: true, vertical: false)
            }
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 8) {
                    cardTitle(name, locked: locked, attendedCount: attendedCount, paymentDue: paymentDue, dropIns: dropIns,
                              birthday: birthday)
                    cardStatus(status)
                }
                HStack(spacing: 8) {
                    Text(timeRange(time)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    if let away {
                        Text("Away: \(away)").font(.caption.weight(.medium)).layoutPriority(1)
                    }
                }
            }
            .lineLimit(1)
        }
    }

    private func cardTitle(_ name: String, locked: Bool, attendedCount: Int, paymentDue: Bool,
                           dropIns: [String] = [], birthday: String? = nil) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            Text(name).font(.callout.weight(.semibold))
            if let birthday { BirthdaySymbol(phrase: birthday).accessibilityHidden(true) }
            if !dropIns.isEmpty {
                Text("+\(dropIns.count)")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .help(dropIns.joined(separator: "\n"))
                    .accessibilityLabel("\(dropIns.count) more: \(dropIns.joined(separator: ", "))")
            }
            if locked {
                VisitLockIndicator.inline
                    .fixedSize()
                    .help(VisitLockIndicator.label)
                    .accessibilityHidden(true)
            }
            if attendedCount > 0 { AttendanceIndicator(count: attendedCount) }
            if paymentDue { PaymentDueIndicator() }
        }
    }

    @ViewBuilder
    private func cardStatus(_ status: [String]) -> some View {
        if !status.isEmpty {
            Text(status.joined(separator: " · "))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func timeRange(_ time: AppointmentTime) -> String {
        "\(time.start.formatted(timeFormat)) – \(time.end.formatted(timeFormat))"
    }

    private func dragGesture(for appointment: Appointment, bounds: DateInterval, gap: AttendanceGap?,
                             apply: @escaping (AppointmentTime) -> Void) -> some Gesture {
        DragGesture(minimumDistance: 5, coordinateSpace: .named(CoordinateSpace.viewport))
            .updating($dragGestureActive) { _, active, _ in active = true }
            .onChanged { value in
                guard !dragWasCancelled else { return }
                var current = drag
                if current?.appointment.id != appointment.id || current?.startLocation != value.startLocation {
                    current = AppointmentDrag(appointment: appointment, startLocation: value.startLocation,
                                              startOffset: scroll.offset, location: value.location)
                }
                guard var current else { return }
                current.location = value.location
                scroll.revealEdge(at: value.location)
                current.target = dropTarget(for: current, in: bounds, gap: gap)
                drag = current
            }
            .onEnded { value in
                guard var current = drag, current.appointment.id == appointment.id else { return }
                drag = nil
                current.location = value.location
                if let target = dropTarget(for: current, in: bounds, gap: gap),
                   target != appointment.time {
                    apply(target)
                }
            }
    }

    private func cancelDrag() {
        guard drag != nil else { return }
        dragWasCancelled = true
        drag = nil
    }

    private func scrollWhileDragging(_ appointmentID: UUID, in bounds: DateInterval, gap: AttendanceGap?) async {
        while !Task.isCancelled, let current = drag, current.appointment.id == appointmentID {
            scroll.revealEdge(at: current.location)
            let target = dropTarget(for: current, in: bounds, gap: gap)
            if current.target != target { drag?.target = target }
            do {
                try await Task.sleep(for: .milliseconds(16))
            } catch {
                return
            }
        }
    }

    private func dropTarget(for drag: AppointmentDrag, in bounds: DateInterval, gap: AttendanceGap?) -> AppointmentTime? {
        let original = position(of: drag.appointment.time.start, from: bounds.start)
        let visual = (gap?.display(original) ?? original) + drag.translation(at: scroll.offset)
        let translated = (gap?.timeline(visual) ?? visual) - original
        guard scroll.contains(drag.location),
              let target = dropTime(for: drag.appointment, translation: translated, in: bounds),
              bounds.start <= target.start, target.start < bounds.end else { return nil }
        return target
    }

    private func dropTime(for appointment: Appointment, translation: CGFloat, in bounds: DateInterval) -> AppointmentTime? {
        guard appointment.time.start >= day.start else { return nil }
        let proposed = appointment.time.start.addingTimeInterval(translation / hourHeight * 3600)
        guard bounds.start <= proposed, proposed < bounds.end else { return nil }
        let components = calendar.dateComponents([.hour, .minute, .second], from: proposed)
        let minute = Double((components.hour ?? 0) * 60 + (components.minute ?? 0)) + Double(components.second ?? 0) / 60
        let snapped = Int((minute / 15).rounded()) * 15
        return try? AppointmentTime(day: day.start, minuteOfDay: snapped,
                                    zone: calendar.timeZone, duration: appointment.time.duration)
    }
}

private struct TimelineBackground: NSViewRepresentable {
    let startMinute: (CGFloat) -> Int
    let newAppointment: ((Int) -> Void)?
    let openClients: () -> Void
    let blockTime: (Int) -> Void

    func makeNSView(context: Context) -> MenuView { MenuView() }

    func updateNSView(_ view: MenuView, context: Context) {
        view.startMinute = startMinute
        view.newAppointment = newAppointment
        view.openClients = openClients
        view.blockTime = blockTime
    }

    final class MenuView: NSView {
        var startMinute: ((CGFloat) -> Int)?
        var newAppointment: ((Int) -> Void)?
        var openClients: (() -> Void)?
        var blockTime: ((Int) -> Void)?

        override var isFlipped: Bool { true }

        override func menu(for event: NSEvent) -> NSMenu? {
            let location = convert(event.locationInWindow, from: nil)
            let menu = NSMenu()
            menu.autoenablesItems = false
            let create = menu.addItem(withTitle: "New Appointment…", action: #selector(createAppointment(_:)), keyEquivalent: "")
            create.target = self
            create.tag = startMinute?(location.y) ?? 0
            create.isEnabled = newAppointment != nil
            let block = menu.addItem(withTitle: "Block Time…", action: #selector(blockTimeFromMenu(_:)), keyEquivalent: "")
            block.target = self
            block.tag = create.tag
            let clients = menu.addItem(withTitle: "Clients", action: #selector(showClients), keyEquivalent: "")
            clients.target = self
            return menu
        }

        @objc private func createAppointment(_ item: NSMenuItem) { newAppointment?(item.tag) }

        @objc private func blockTimeFromMenu(_ item: NSMenuItem) { blockTime?(item.tag) }

        @objc private func showClients() { openClients?() }
    }
}

@MainActor
private final class TimelineScroll {
    weak var anchor: NSView?
    private var lastEdgeScroll: ContinuousClock.Instant?
    private var scrollView: NSScrollView? { anchor?.enclosingScrollView }

    var offset: CGFloat {
        guard let clip = scrollView?.contentView else { return 0 }
        return clip.isFlipped ? clip.bounds.minY : -clip.bounds.minY
    }

    func waitForLayout(minimumHeight: CGFloat = 0) async -> Bool {
        await Task.yield()
        while !Task.isCancelled {
            if let anchor, let scrollView, let document = scrollView.documentView,
               anchor.bounds.height > 0, anchor.bounds.height >= minimumHeight - 1,
               document.bounds.height >= anchor.bounds.height,
               scrollView.contentView.bounds.height > 0 {
                return true
            }
            try? await Task.sleep(for: .milliseconds(16))
        }
        return false
    }

    func position(_ point: CGFloat, at fraction: CGFloat) {
        guard let scrollView, let top = visiblePosition(of: point) else { return }
        scroll(by: top - scrollView.contentView.bounds.height * fraction, in: scrollView)
    }

    func reveal(top: CGFloat, height: CGFloat) {
        guard let scrollView, let top = visiblePosition(of: top) else { return }
        let viewportHeight = scrollView.contentView.bounds.height
        let margin = min(8, max(0, (viewportHeight - height) / 2))
        if top < margin || height > viewportHeight {
            scroll(by: top - margin, in: scrollView)
        } else if top + height > viewportHeight - margin {
            scroll(by: top + height + margin - viewportHeight, in: scrollView)
        }
    }

    func revealPanel(top: CGFloat, height: CGFloat, cardTop: CGFloat) {
        guard let viewportHeight = scrollView?.contentView.bounds.height else { return }
        let visitHeight = top + height - cardTop
        if visitHeight <= viewportHeight {
            reveal(top: cardTop, height: visitHeight)
        } else {
            reveal(top: top, height: height)
        }
    }

    private func visiblePosition(of point: CGFloat) -> CGFloat? {
        guard let anchor, let clip = scrollView?.contentView else { return nil }
        let y = anchor.isFlipped ? anchor.bounds.minY + point : anchor.bounds.maxY - point
        let convertedY = anchor.convert(CGPoint(x: anchor.bounds.midX, y: y), to: clip).y
        return clip.isFlipped ? convertedY - clip.bounds.minY : clip.bounds.maxY - convertedY
    }

    private func scroll(by delta: CGFloat, in scrollView: NSScrollView) {
        let clip = scrollView.contentView
        let proposed = clip.bounds.offsetBy(dx: 0, dy: clip.isFlipped ? delta : -delta)
        let origin = clip.constrainBoundsRect(proposed).origin
        guard origin != clip.bounds.origin else { return }
        clip.scroll(to: origin)
        scrollView.reflectScrolledClipView(clip)
    }

    func contains(_ location: CGPoint) -> Bool {
        guard let clip = scrollView?.contentView else { return true }
        return CGRect(origin: .zero, size: clip.bounds.size).contains(location)
    }

    func revealEdge(at location: CGPoint) {
        guard let scrollView, contains(location) else { return }
        let clip = scrollView.contentView
        let height = clip.bounds.height
        let edge = min(54, height / 3)
        guard edge > 0 else { return }
        let distance = min(location.y, height - location.y)
        guard distance < edge else { return }
        let now = ContinuousClock.now
        if let lastEdgeScroll, now - lastEdgeScroll < .milliseconds(16) { return }
        let speed = 2 + 7 * (1 - distance / edge)
        let down = location.y > height / 2
        let delta = (down == clip.isFlipped ? speed : -speed)
        let proposed = clip.bounds.offsetBy(dx: 0, dy: delta)
        let origin = clip.constrainBoundsRect(proposed).origin
        guard origin != clip.bounds.origin else { return }
        lastEdgeScroll = now
        clip.scroll(to: origin)
        scrollView.reflectScrolledClipView(clip)
    }
}

@MainActor @ViewBuilder
func visitAttendanceActions(for appointment: Appointment, outcome: VisitAttendance?, hasAttendeePlan: Bool,
                            hasSharedOutcome: Bool = false, hasSoloOutcome: Bool = false,
                            corrections: () -> [AttendanceCorrectionPreview],
                            record: @escaping (AttendanceKind) -> Void,
                            openGroup: @escaping (GroupAttendanceEditor.Mode) -> Void,
                            correct: @escaping (AttendanceCorrectionPreview, UUID) -> Void,
                            reviewPayment: (() -> Void)? = nil, prefersEditor: Bool = false) -> some View {
    let now = Date.now
    let attendedIsAvailable = AttendanceKind.attended.canRecord(for: appointment.time, at: now)
    if outcome?.status == .paymentConflict, attendedIsAvailable {
        Button("Review Payment…") { openGroup(.attendance) }
    } else if appointment.group != nil || (!hasSoloOutcome && (hasSharedOutcome || hasAttendeePlan || (prefersEditor && outcome == nil))) {
        if attendedIsAvailable {
            Button(outcome == nil ? "Record Attendance…" : "Edit Attendance…") { openGroup(.attendance) }
        }
    } else if outcome == nil {
        if attendedIsAvailable {
            Button(VisitAttendance.Status.attended.rawValue) { record(.attended) }
        }
        if AttendanceKind.noShow.canRecord(for: appointment.time, at: now) {
            Button(VisitAttendance.Status.noShow.rawValue) { record(.noShow) }
        }
    } else {
        ForEach(corrections(), id: \.replacement?.kind) { preview in
            let id = UUID()
            Button(attendanceCorrectionLabel(preview)) { correct(preview, id) }
        }
    }
    if let reviewPayment, outcome?.hasPaymentIssue == true {
        Button("Review Payment…", action: reviewPayment)
    }
}

func attendanceCorrectionLabel(_ preview: AttendanceCorrectionPreview) -> String {
    let action: String
    if preview.replacement != nil {
        action = "Change to Attended"
    } else if preview.impact.previous?.kind.isCancellation == true {
        action = "Clear cancellation outcome"
    } else {
        action = "Clear attendance"
    }
    let change = preview.impact.balanceChangeInQuarterUnits
    guard change != 0 else { return "\(action) (no session change)" }
    let quantity = sessionCountText(abs(change))
    let sessions = change.magnitude == 4 ? "\(quantity) session" : "\(quantity) sessions"
    return change > 0 ? "\(action) (return \(sessions))" : "\(action) (uses \(sessions))"
}

private struct TimelineScrollProbe: NSViewRepresentable {
    let scroll: TimelineScroll

    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ view: NSView, context: Context) {
        scroll.anchor = view
    }
}

struct RepeatPresetPicker: View {
    private enum Choice: Hashable {
        case preset(StandingRecurrence?)
        case custom
    }

    @Binding var recurrence: StandingRecurrence?
    let day: Date
    let calendar: Calendar
    let allowsNever: Bool

    private var choice: Binding<Choice> {
        Binding(
            get: {
                if case .customWeekly? = recurrence { return .custom }
                return .preset(recurrence == .monthlyWeekday ? .monthlyDate : recurrence)
            },
            set: { choice in
                switch choice {
                case .preset(let preset):
                    if preset == .monthlyDate && recurrence == .monthlyWeekday { return }
                    recurrence = preset
                case .custom:
                    if case .customWeekly? = recurrence { return }
                    setCustomRepeat(weeks: 1, weekdays: [calendar.component(.weekday, from: day)])
                }
            }
        )
    }

    var body: some View {
        Picker("Repeats", selection: choice) {
            if allowsNever { Text("Never").tag(Choice.preset(nil)) }
            Text("Daily").tag(Choice.preset(.daily))
            Text("Weekdays").tag(Choice.preset(.weekdays))
            Text("Weekends").tag(Choice.preset(.weekends))
            Text("Weekly").tag(Choice.preset(.weekly))
            Text("Biweekly").tag(Choice.preset(.everyOtherWeek))
            Text("Monthly").tag(Choice.preset(.monthlyDate))
            Text("Every 3 Months").tag(Choice.preset(.everyThreeMonths))
            Text("Every 6 Months").tag(Choice.preset(.everySixMonths))
            Text("Yearly").tag(Choice.preset(.yearly))
            Divider()
            Text("Custom…").tag(Choice.custom)
        }
        if recurrence == .monthlyDate || recurrence == .monthlyWeekday {
            Picker("Repeat by", selection: $recurrence) {
                Text("Date of the Month").tag(Optional(StandingRecurrence.monthlyDate))
                Text("Weekday of the Month").tag(Optional(StandingRecurrence.monthlyWeekday))
            }
        } else if case .customWeekly(let rule)? = recurrence {
            customFields(rule)
        }
    }

    private func customFields(_ rule: CustomWeeklyRepeat) -> some View {
        let selected = Set(rule.weekdays)
        var displayCalendar = calendar
        displayCalendar.locale = calendar.locale ?? .current
        let shortNames = displayCalendar.shortWeekdaySymbols
        let names = displayCalendar.weekdaySymbols
        return Group {
            Stepper(value: Binding(get: { rule.weeks }, set: { setCustomRepeat(weeks: $0, weekdays: selected) }),
                    in: 1...CustomWeeklyRepeat.maximumWeeks) {
                Text(rule.weeks == 1 ? "Every week" : "Every \(rule.weeks) weeks")
            }
            VStack(alignment: .leading, spacing: 6) {
                Text("Repeat on")
                HStack(spacing: 4) {
                    ForEach(1...7, id: \.self) { weekday in
                        Toggle(shortNames[weekday - 1], isOn: Binding(
                            get: { selected.contains(weekday) },
                            set: { isSelected in
                                var weekdays = selected
                                if isSelected { weekdays.insert(weekday) }
                                else { weekdays.remove(weekday) }
                                setCustomRepeat(weeks: rule.weeks, weekdays: weekdays)
                            }
                        ))
                        .toggleStyle(.button)
                        .controlSize(.small)
                        .accessibilityLabel(names[weekday - 1])
                        .disabled(selected.count == 1 && selected.contains(weekday))
                    }
                }
            }
        }
    }

    private func setCustomRepeat(weeks: Int, weekdays: Set<Int>) {
        if let rule = CustomWeeklyRepeat(weeks: weeks, weekdays: weekdays) {
            recurrence = .customWeekly(rule)
        }
    }
}

struct RepeatPatternSummary: View {
    let recurrence: StandingRecurrence
    let day: Date
    let calendar: Calendar

    var body: some View {
        if !recurrence.acceptsFirstDate(day, calendar: calendar) {
            Text(firstDateMessage).foregroundStyle(.red)
        } else {
            Text(recurrence.label(for: day, calendar: calendar)).foregroundStyle(.secondary)
            if let skippedDateNote {
                Text(skippedDateNote).foregroundStyle(.secondary)
            }
        }
    }

    private var firstDateMessage: String {
        switch recurrence {
        case .weekdays: return "Choose a first date from Monday through Friday."
        case .weekends: return "Choose a Saturday or Sunday for the first date."
        default: return "Choose a first date on one of the selected days."
        }
    }

    private var skippedDateNote: String? {
        let parts = calendar.dateComponents([.month, .day], from: day)
        guard let day = parts.day, day >= 29 else { return nil }
        switch recurrence {
        case .monthlyDate, .everyThreeMonths, .everySixMonths:
            return "Skips months without this date."
        case .monthlyWeekday:
            return "Skips months without a fifth occurrence of this weekday."
        case .yearly where parts.month == 2:
            return "Repeats in leap years."
        default:
            return nil
        }
    }
}

struct BookingEditor: View {
    private enum EditScope: Hashable {
        case thisVisit, repeats
    }

    let practice: CalendarPractice
    @State var draft: BookingDraft
    var didSave: (Date) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var error: String?
    @State private var startTimeText = ""
    @State private var formattedStartTime: String?
    @State private var startTimeError: String?
    @State private var movePreview: BookingMovePreview?
    @State private var standingPreview: StandingRevisionPreview?
    @State private var endPreview: StandingDeletionPreview?
    @State private var choosesParticipant = false
    @State private var participantQuery = ""
    @State private var highlightedParticipant: BookingParticipant.ID?
    @State private var durationEdited = false
    @State private var scope = EditScope.thisVisit
    @State private var revisedRecurrence: StandingRecurrence?
    @State private var stopsRepeating = false
    @FocusState private var focusExactTime: Bool
    @FocusState private var focusParticipantSearch: Bool

    private var title: String {
        if draft.standingRevision != nil { return "Edit Repeating Schedule" }
        if draft.standingMove != nil { return "Move Booked Visit" }
        return draft.isNew ? "New Appointment" : "Edit Appointment"
    }

    private var saveTitle: String {
        if revisionTarget != nil { return "Review Changes" }
        if draft.standingMove != nil { return "Move This Visit" }
        if draft.isNew { return draft.isStanding ? "Save Repeating Appointment" : "Book Appointment" }
        if startsRepeating { return "Start Repeating" }
        return "Save Changes"
    }

    private var isChoosingParticipant: Bool { choosesParticipant || draft.participant == nil }

    private var seriesTarget: StandingVisit? { draft.continuation ?? draft.seriesEdit }

    private var revisionTarget: StandingVisit? {
        draft.standingRevision ?? (scope == .repeats ? seriesTarget : nil)
    }

    private var canConvert: Bool {
        if draft.resolvingBlackout { return false }
        return draft.originalTime.map { $0.start > .now } == true
    }

    private var offersOneOffConversion: Bool { draft.offersOneOffConversion && canConvert }
    private var startsRepeating: Bool { offersOneOffConversion && revisedRecurrence != nil }
    private var endsRepeats: Bool { stopsRepeating && revisionTarget != nil && seriesTarget != nil }

    private var selectedRecurrence: StandingRecurrence? {
        if let revisionTarget { return endsRepeats ? nil : (revisedRecurrence ?? revisionTarget.slot.recurrence) }
        if offersOneOffConversion { return revisedRecurrence }
        return draft.isNew && draft.isStanding ? draft.recurrence : nil
    }

    private var editorWidth: CGFloat {
        if case .customWeekly? = selectedRecurrence { return 470 }
        return draft.isNew ? 470 : 410
    }

    private var recurrenceSelection: Binding<StandingRecurrence?> {
        Binding(get: { selectedRecurrence }, set: { recurrence in
            if draft.isNew {
                draft.isStanding = recurrence != nil
                if let recurrence { draft.recurrence = recurrence }
            } else {
                let wasEnding = endsRepeats
                stopsRepeating = recurrence == nil && revisionTarget != nil
                revisedRecurrence = recurrence
                if startsRepeating || endsRepeats { resetScheduleFields(to: draft.originalTime) }
                else if wasEnding, let continuation = draft.continuation { resetScheduleFields(to: continuation.time) }
            }
        })
    }

    var body: some View {
        if let endPreview {
            StandingSeriesEndReview(preview: endPreview, back: { self.endPreview = nil }) {
                try practice.deleteStandingSchedule(endPreview, id: draft.id)
                didSave(endPreview.keptTime?.start ?? draft.day)
            }
        } else if let standingPreview {
            StandingRevisionReview(preview: standingPreview, back: { self.standingPreview = nil }) {
                try practice.saveStandingRevision(standingPreview, id: draft.id)
                didSave(standingPreview.firstTime.start)
                dismiss()
            }
        } else if let movePreview {
            MoveReview(preview: movePreview, cancel: { self.movePreview = nil }) {
                didSave(try practice.saveMove(movePreview, acceptingSameDayVisits: !movePreview.otherVisits.isEmpty))
                dismiss()
            }
        } else {
            editor
        }
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(title).font(.headline).accessibilityAddTraits(.isHeader)
            if draft.isNew { participantPicker }
            Form {
                if !draft.isNew {
                    if let visit = revisionTarget {
                        LabeledContent(visit.slot.group == nil ? "Client" : "Group", value: visit.slot.displayName)
                    } else if let group = draft.group {
                        LabeledContent("Group", value: group.name)
                    } else if let client = practice.clients.first(where: { $0.id == draft.clientID }) {
                        LabeledContent("Client", value: client.name)
                    }
                }
                if seriesTarget != nil {
                    Picker("Apply Changes To", selection: $scope) {
                        Text("This Visit").tag(EditScope.thisVisit)
                        Text("This and Future Repeats").tag(EditScope.repeats)
                    }
                }
                if draft.isLocked && scope == .thisVisit && !startsRepeating {
                    Text(draft.resolvingBlackout ? "Moving this visit clears its time lock." :
                            "Unlock this visit in Calendar before moving it on its own.")
                        .foregroundStyle(.secondary)
                }
                if draft.isNew || revisionTarget != nil || offersOneOffConversion {
                    RepeatPresetPicker(recurrence: recurrenceSelection, day: draft.day,
                                       calendar: practice.calendar, allowsNever: draft.isNew || offersOneOffConversion ||
                                           (canConvert && seriesTarget != nil))
                }
                if let remaining = sessionsRemaining {
                    LabeledContent(practice.balanceRefreshFailed ? "Sessions remaining (last read)" : "Sessions remaining",
                                   value: sessionCountText(remaining))
                }
                if let current = draft.standingMove?.appointment.time {
                    let format = Date.FormatStyle(calendar: practice.calendar, timeZone: practice.store.timeZone)
                    LabeledContent("Currently booked for",
                                   value: current.start.formatted(format.weekday(.abbreviated).month(.abbreviated).day().year().hour().minute()))
                }
                DatePicker(draft.standingMove != nil ? "New date" :
                               (selectedRecurrence != nil && !startsRepeating ? "First date" : "Date"),
                           selection: $draft.day, displayedComponents: .date)
                    .disabled(startsRepeating || endsRepeats)
                TextField("Start time", text: startTimeField, prompt: Text("e.g. 10 or 7 pm"))
                    .monospacedDigit()
                    .focused($focusExactTime)
                    .disabled(startsRepeating || endsRepeats)
                    .onChange(of: focusExactTime) {
                        if !focusExactTime { _ = commitStartTime() }
                    }
                if let startTimeError {
                    Text(startTimeError)
                        .foregroundStyle(.red)
                }
                LabeledContent("Duration in minutes") {
                    if draft.standingRevision != nil || draft.standingMove != nil {
                        Text(draft.duration)
                    } else {
                        TextField("Duration in minutes", text: Binding(get: { draft.duration }, set: { value in
                            durationEdited = true
                            draft.duration = value
                        }), prompt: Text("Minutes"))
                            .labelsHidden()
                            .disabled(startsRepeating || endsRepeats)
                            .frame(width: 70)
                    }
                }
            }
            if let selectedRecurrence {
                RepeatPatternSummary(recurrence: selectedRecurrence, day: draft.day, calendar: practice.calendar)
            }
            if startsRepeating || endsRepeats {
                Text("This visit keeps its current date, time, and duration.").foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(saveTitle) {
                    guard commitStartTime() else {
                        focusExactTime = true
                        return
                    }
                    do {
                        try save()
                    } catch {
                        if draft.standingMove != nil {
                            self.error = bookedVisitMoveMessage(error)
                        } else {
                            self.error = revisionTarget == nil ? saveMessage(error) : weeklyScheduleSaveMessage(error)
                        }
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled((draft.isNew && isChoosingParticipant) ||
                          (draft.isLocked && scope == .thisVisit && !draft.resolvingBlackout && !startsRepeating) ||
                          selectedRecurrence?.acceptsFirstDate(draft.day, calendar: practice.calendar) == false)
            }
        }
        .padding(22)
        .frame(width: editorWidth)
        .onChange(of: draft.isStanding) {
            guard draft.isNew else { return }
            suggestDuration()
        }
        .onChange(of: scope) {
            stopsRepeating = false
            revisedRecurrence = nil
            if let continuation = draft.continuation {
                resetScheduleFields(to: scope == .repeats ? continuation.time : draft.originalTime)
            }
        }
        .onChange(of: draft.day) {
            if formattedStartTime != nil || startTimeError != nil { _ = commitStartTime() }
        }
        .onAppear {
            if startTimeText.isEmpty {
                let clock = CalendarView.clock.dateComponents([.hour, .minute], from: draft.clockTime)
                startTimeText = String(format: "%02d:%02d", clock.hour ?? 0, clock.minute ?? 0)
            }
            if draft.isNew {
                suggestDuration()
                if isChoosingParticipant { focusParticipantSearch = true }
                else { focusExactTime = true }
            } else {
                focusExactTime = true
            }
        }
        .saveError($error)
    }

    private func resetScheduleFields(to time: AppointmentTime?) {
        guard let time else { return }
        draft.day = time.start
        draft.clockTime = Date(timeIntervalSinceReferenceDate: TimeInterval(time.minuteOfDay * 60))
        draft.duration = String(time.duration)
        startTimeText = String(format: "%02d:%02d", time.minuteOfDay / 60, time.minuteOfDay % 60)
        formattedStartTime = nil
        startTimeError = nil
    }

    private var startTimeField: Binding<String> {
        Binding(get: { formattedStartTime ?? startTimeText }, set: { text in
            startTimeText = text
            formattedStartTime = nil
            startTimeError = nil
        })
    }

    private func commitStartTime() -> Bool {
        let weekday = practice.calendar.component(.weekday, from: draft.day)
        let windows = practice.hours.windows(on: weekday)
        switch AppointmentTime.resolveClockEntry(startTimeText, practiceWindows: windows) {
        case .minute(let minute):
            startTimeError = nil
            formattedStartTime = String(format: "%02d:%02d", minute / 60, minute % 60)
            draft.clockTime = Date(timeIntervalSinceReferenceDate: TimeInterval(minute * 60))
            return true
        case .needsPeriod:
            formattedStartTime = nil
            startTimeError = "Add am or pm to choose a start time."
            return false
        case .invalid:
            formattedStartTime = nil
            startTimeError = "Enter a start time like 10, 7 am, or 20:00."
            return false
        }
    }

    private var sessionsRemaining: Int? {
        let duration = Int(draft.duration)
        if draft.isNew {
            guard !choosesParticipant, let participant = draft.participant else { return nil }
            switch participant {
            case .client(let client):
                return practice.sessionsRemaining(for: client.id, group: nil, duration: duration)
            case .group(let group):
                return practice.sessionsRemaining(for: nil, group: group.roster, duration: duration)
            }
        }
        let group = revisionTarget?.slot.group?.roster ?? draft.group
        let clientID = draft.standingRevision == nil ? draft.clientID : nil
        return practice.sessionsRemaining(for: clientID, group: group, duration: duration)
    }

    private var participantMatches: [BookingParticipant] {
        let active = practice.activeClients
        let activeIDs = Set(active.map(\.id))
        let groups = practice.groups.filter { $0.members.allSatisfy { activeIDs.contains($0.id) } }
        let participants = active.map(BookingParticipant.client) + groups.map(BookingParticipant.group)
        let query = participantQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let details = practice.clientSidebarDetails
        return participants.filter { participant in
            guard !query.isEmpty else { return true }
            let clients: [Client]
            switch participant {
            case .client(let client): clients = [client]
            case .group(let group): clients = group.members
            }
            return participant.name.localizedStandardContains(query) || clients.contains {
                $0.matchesName(query) || details[$0.id]?.localizedStandardContains(query) == true
            }
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    @ViewBuilder
    private var participantPicker: some View {
        let details = practice.clientSidebarDetails
        if !isChoosingParticipant, let participant = draft.participant {
            LabeledContent("Who") {
                HStack {
                    participantName(participant, details: details)
                    Spacer()
                    Button("Change") { beginParticipantSearch() }.accessibilityLabel("Change person or group")
                }
            }
        } else {
            let matches = participantMatches
            VStack(alignment: .leading, spacing: 6) {
                TextField("Search people or groups", text: $participantQuery)
                    .textFieldStyle(.roundedBorder)
                    .focused($focusParticipantSearch)
                    .onChange(of: participantQuery) { highlightedParticipant = nil }
                    .onKeyPress(.downArrow) { stepParticipant(1, matches: matches) }
                    .onKeyPress(.upArrow) { stepParticipant(-1, matches: matches) }
                    .onSubmit {
                        if let match = matches.first(where: { $0.id == highlightedParticipant }) ??
                            (matches.count == 1 ? matches.first : nil) {
                            selectParticipant(match)
                        }
                    }
                if matches.isEmpty {
                    Text("No matching people or groups").foregroundStyle(.secondary)
                } else {
                    ScrollViewReader { scroll in
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 0) {
                                ForEach(matches) { participant in
                                    Button { selectParticipant(participant) } label: {
                                        participantName(participant, details: details)
                                            .frame(maxWidth: .infinity, minHeight: 26, alignment: .leading)
                                            .padding(.horizontal, 6)
                                            .contentShape(Rectangle())
                                            .background(participant.id == highlightedParticipant ? Color.accentColor.opacity(0.18) : Color.clear)
                                    }
                                    .buttonStyle(.plain)
                                    .id(participant.id)
                                    .accessibilityAddTraits(participant.id == highlightedParticipant ? .isSelected : [])
                                }
                            }
                        }
                        .frame(height: CGFloat(min(5, matches.count)) * 26)
                        .onChange(of: highlightedParticipant) {
                            if let highlightedParticipant { scroll.scrollTo(highlightedParticipant) }
                        }
                    }
                }
            }
        }
    }

    private func participantName(_ participant: BookingParticipant, details: [UUID: String]) -> some View {
        let detail: String?
        switch participant {
        case .client(let client):
            detail = details[client.id]
        case .group(let group):
            let members = group.members.compactMap { details[$0.id] }
            detail = (["Group"] + members).joined(separator: " · ")
        }
        return HStack(spacing: 6) {
            Text(participant.name).lineLimit(1)
            if let detail {
                Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private func beginParticipantSearch(query: String = "") {
        participantQuery = query
        highlightedParticipant = nil
        choosesParticipant = true
        focusParticipantSearch = true
    }

    private func selectParticipant(_ participant: BookingParticipant) {
        draft.participant = participant
        choosesParticipant = false
        suggestDuration()
        focusExactTime = true
    }

    private func stepParticipant(_ direction: Int, matches: [BookingParticipant]) -> KeyPress.Result {
        guard !matches.isEmpty else { return .ignored }
        let index = matches.firstIndex { $0.id == highlightedParticipant }
        let next = index.map { min(matches.count - 1, max(0, $0 + direction)) }
            ?? (direction > 0 ? 0 : matches.count - 1)
        highlightedParticipant = matches[next].id
        return .handled
    }

    private func suggestDuration() {
        guard !durationEdited, let participant = draft.participant else { return }
        draft.duration = practice.appointmentDuration(for: participant, weekly: draft.isStanding)
    }

    private func save() throws {
        let savedDate: Date
        if let selection = draft.standingMove {
            savedDate = try practice.saveStandingMove(selection, draft: draft)
        } else if let visit = revisionTarget {
            if endsRepeats {
                let target = draft.originalBooking.map(PlannedAttendeesTarget.booking) ?? .proposal(visit)
                endPreview = try practice.store.previewKeepingOnly(target, from: visit)
                return
            }
            let clock = CalendarView.clock.dateComponents([.hour, .minute], from: draft.clockTime)
            let time = try AppointmentTime(day: draft.day, minuteOfDay: (clock.hour ?? 0) * 60 + (clock.minute ?? 0),
                                           zone: practice.store.timeZone, duration: Int(draft.duration) ?? 0)
            standingPreview = try practice.store.previewStandingRevision(from: visit, startingAt: time,
                                                                       recurrence: selectedRecurrence,
                                                                       movingBookedVisits: seriesTarget != nil)
            return
        } else if startsRepeating, let appointment = draft.originalBooking, let recurrence = selectedRecurrence {
            try practice.startRepeating(appointment, recurrence: recurrence)
            savedDate = appointment.time.start
        } else if draft.appointmentID != nil || draft.occurrenceToMove != nil {
            let preview = try practice.previewMove(draft)
            guard preview.changes.first?.originalTime == draft.originalTime else { throw BookingError.appointmentChanged }
            if preview.needsReview {
                movePreview = preview
                return
            }
            savedDate = try practice.saveMove(preview)
        } else if draft.isStanding {
            savedDate = try practice.saveRepeatingAppointment(draft).time.start
        } else {
            savedDate = try practice.save(draft).time.start
        }
        didSave(savedDate)
        dismiss()
    }
}

private struct StandingRevisionReview: View {
    let preview: StandingRevisionPreview
    let back: () -> Void
    let save: () throws -> Void

    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Review Repeating Schedule").font(.headline).accessibilityAddTraits(.isHeader)
            Text(preview.name)
            if let previous = preview.previousTime {
                reviewDetail("Previous repeat", value: formatted(previous))
            }
            if let time = preview.selected.time, time != preview.firstTime {
                reviewDetail("Changing from", value: formatted(time))
            }
            reviewDetail("Current repeats", value: repeatLabel(preview.selected.slot.recurrence,
                                                              at: preview.selected.slot.firstTime))
            reviewDetail("New repeats", value: repeatLabel(preview.recurrence, at: preview.firstTime))
            reviewDetail("New schedule starts", value: formatted(preview.firstTime))
            if preview.movesBookedVisits {
                Text("Future repeats will follow the new schedule.")
                bookedChanges
                if min(preview.selected.time?.end ?? preview.firstTime.end, preview.firstTime.end) <= .now {
                    Text("Visits that have already ended keep their booked times.").foregroundStyle(.secondary)
                }
            } else {
                Text("Booked visits keep their dates and times.")
            }
            if !preview.movesBookedVisits && preview.firstWeekAlreadyHandled {
                Text("The first repeat already has a saved or skipped visit.")
                    .foregroundStyle(.secondary)
            }
            if !preview.savedVisits.isEmpty {
                Text("Saved Visits to Review").font(.subheadline.weight(.semibold))
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(preview.savedVisits) { visit in
                            LabeledContent(visit.name, value: visit.times.map(formatted).joined(separator: "\n"))
                        }
                    }
                }
                .frame(maxHeight: 160)
            }
            HStack {
                Spacer()
                Button("Back", action: back).keyboardShortcut(.cancelAction)
                Button(preview.movesBookedVisits ? "Save Changes" : "Save Schedule") {
                    do { try save() }
                    catch { self.error = weeklyScheduleSaveMessage(error) }
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(22)
        .frame(width: 510)
        .saveError($error)
    }

    @ViewBuilder
    private var bookedChanges: some View {
        let moves = preview.bookedChanges.filter { $0.originalTime != $0.appointment.time }
        if !moves.isEmpty {
            Text("Booked Visits to Move (\(moves.count))")
                .font(.subheadline.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
            ScrollView {
                VStack(alignment: .leading, spacing: 9) {
                    ForEach(moves) { move in
                        VStack(alignment: .leading, spacing: 2) {
                            Text("From \(formatted(move.originalTime))")
                            Text("To \(formatted(move.appointment.time))").fontWeight(.semibold)
                            if move.wasLocked {
                                Text("The time will unlock.").foregroundStyle(.secondary)
                            }
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(height: min(CGFloat(moves.count) * 74, 205))
        } else {
            Text("No booked visits to move.").foregroundStyle(.secondary)
        }
    }

    private func reviewDetail(_ label: String, value: String) -> some View {
        LabeledContent(label, value: value)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(label))
            .accessibilityValue(Text(value))
    }

    private func repeatLabel(_ recurrence: StandingRecurrence, at time: AppointmentTime) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = time.zone
        return recurrence.label(for: time.start, calendar: calendar)
    }

    private func formatted(_ time: AppointmentTime) -> String {
        time.start.formatted(Date.FormatStyle(timeZone: time.zone).weekday(.abbreviated)
            .month(.abbreviated).day().year().hour().minute())
    }
}

struct StandingSeriesEndReview: View {
    let preview: StandingDeletionPreview
    var back: (() -> Void)? = nil
    let save: () throws -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.calendar) private var calendar
    @Environment(\.timeZone) private var timeZone
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(preview.keptTime == nil ? "End Repeating Schedule" : "Keep This Visit and End Repeats")
                .font(.headline).accessibilityAddTraits(.isHeader)
            Text(preview.slot.displayName)
            if let kept = preview.keptTime {
                LabeledContent("Keep", value: formatted(kept))
                Text("Later repeats will leave the calendar, including their planned attendees.")
                if !preview.cancelledIDs.isEmpty {
                    Text("The visits below will be cancelled without charge. Saved notes stay with the cancelled visits.")
                }
            } else {
                Text("End repeats from \(cutoff).")
            }
            if !preview.visits.isEmpty {
                Text("Booked Visits").font(.subheadline.weight(.semibold))
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(preview.visits) { visit in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(visit.times.map(formatted).joined(separator: " or "))
                                switch visit.disposition {
                                case .cancel:
                                    Text(visit.isConfirmed ? "Cancel locked visit" : "Cancel visit")
                                case .keepAttendance:
                                    Text("Keep visit with recorded attendance")
                                case .needsReview:
                                    Text("Review this visit before ending the series.")
                                }
                                if preview.keptTime != nil {
                                    let details = [
                                        visit.wasMoved ? "Moved visit" : nil,
                                        visit.hasNote ? "Session note" : nil,
                                        visit.hasAttendeeChanges ? "Planned attendee changes" : nil,
                                    ].compactMap { $0 }
                                    if !details.isEmpty { Text(details.joined(separator: " · ")).foregroundStyle(.secondary) }
                                }
                            }
                            .accessibilityElement(children: .combine)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(height: min(CGFloat(preview.visits.count) * (preview.keptTime == nil ? 55 : 70), 240))
            }
            HStack {
                Spacer()
                Button(back == nil ? "Cancel" : "Back", role: .cancel) {
                    if let back { back() } else { dismiss() }
                }.keyboardShortcut(.cancelAction)
                Button(preview.keptTime == nil ? "End Series" : "Keep Visit and End Repeats", role: .destructive) {
                    do {
                        try save()
                        dismiss()
                    } catch {
                        self.error = (error as? BookingError) == .appointmentChanged && back != nil
                            ? "The schedule or a listed visit changed. Go back and review the changes again."
                            : weeklyScheduleSaveMessage(error)
                    }
                }
                .disabled(!preview.canDelete)
            }
        }
        .padding(22)
        .frame(width: 450)
        .saveError($error)
    }

    private var cutoff: String {
        guard let day = try? AppointmentTime(civilDate: preview.effectiveDate, minuteOfDay: 720,
                                            zone: timeZone, duration: 1) else { return preview.effectiveDate }
        return day.start.formatted(Date.FormatStyle(calendar: calendar, timeZone: timeZone).month(.wide).day().year())
    }

    private func formatted(_ time: AppointmentTime) -> String {
        time.start.formatted(Date.FormatStyle(calendar: calendar, timeZone: time.zone)
            .weekday(.abbreviated).month(.abbreviated).day().year().hour().minute())
    }
}

func weeklyScheduleSaveMessage(_ error: Error) -> String {
    switch error as? BookingError {
    case .appointmentChanged:
        return "The repeating schedule or its bookings changed. Open the schedule again to review the latest visits."
    case .unresolvedConflict:
        return "Resolve the booking conflict before changing this schedule."
    case .standingRevisionMissingDate:
        return "The new schedule has no date for a booked visit. Choose a different repeat pattern or first date."
    case .standingRevisionUnchanged:
        return "Choose a different repeat pattern, date, start time, or duration."
    case .standingRevisionDate:
        return "Choose a first date for this repeat or later, before the schedule ends."
    default:
        return saveMessage(error)
    }
}

func bookedVisitMoveMessage(_ error: Error) -> String {
    switch error as? BookingError {
    case .confirmedVisitLocked: return "Unlock this visit’s time in Calendar before moving it."
    case .visitHasRecordedOutcome: return "Clear this visit’s attendance or resolve its attendance review before moving it."
    case .unresolvedConflict: return "Resolve this visit’s booking conflict before moving it."
    case .sameDayVisitNeedsReview: return "A participant already has another standing visit that day. Choose a different date."
    default: return weeklyScheduleSaveMessage(error)
    }
}

private struct MoveReview: View {
    let preview: BookingMovePreview
    let cancel: () -> Void
    let save: () throws -> Void
    @Environment(\.calendar) private var calendar
    @Environment(\.timeZone) private var timeZone
    @State private var error: String?

    private var saveTitle: String {
        switch preview.otherVisits.count {
        case 0: "Save moves"
        case 1: "Move and Keep Both Visits"
        default: "Move and Keep All Visits"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(preview.otherVisits.isEmpty ? "Review visit moves" : "Review visits on the new date").font(.headline)
            ScrollView {
                VStack(alignment: .leading, spacing: 11) {
                    ForEach(preview.changes, id: \.appointment.id) { change in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(change.appointment.displayName).fontWeight(.medium)
                            if preview.otherVisits.isEmpty {
                                Text("\(startLabel(change.originalTime)) → \(startLabel(change.appointment.time))")
                                    .foregroundStyle(.secondary)
                                    .accessibilityLabel("From \(startLabel(change.originalTime)) to \(startLabel(change.appointment.time))")
                            } else {
                                Text("From \(visitLabel(change.originalTime))")
                                Text("Move to \(visitLabel(change.appointment.time))")
                            }
                        }
                    }
                    ForEach(preview.otherVisits) { visit in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(visit.name).fontWeight(.medium)
                            let names = visit.sharedMembers.map(\.name).joined(separator: ", ")
                            if names != visit.name { Text("Also attending: \(names)") }
                            Text(visit.isBooked ? "Keep booked visit \(visitLabel(visit.time))" :
                                    "Keep standing visit \(visitLabel(visit.time))")
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(height: preview.otherVisits.isEmpty ? min(CGFloat(preview.changes.count) * 49, 250) :
                    min(CGFloat(1 + preview.otherVisits.count) * 75, 300))
            HStack {
                Spacer()
                Button("Cancel", role: .cancel, action: cancel).keyboardShortcut(.cancelAction)
                Button(saveTitle) {
                    do { try save() }
                    catch { self.error = saveMessage(error) }
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(22)
        .frame(width: 410)
        .saveError($error)
    }

    private func visitLabel(_ time: AppointmentTime) -> String {
        let format = Date.FormatStyle(calendar: calendar, timeZone: time.zone)
        let dated = format.weekday(.abbreviated).month(.abbreviated).day().hour().minute()
        let endFormat = calendar.isDate(time.start, inSameDayAs: time.end) ? format.hour().minute() : dated
        return "\(time.start.formatted(dated)) – \(time.end.formatted(endFormat))"
    }

    private func startLabel(_ time: AppointmentTime) -> String {
        time.start.formatted(Date.FormatStyle(calendar: calendar, timeZone: timeZone).hour().minute())
    }
}
