import SwiftUI
import SlotItDomain
import SlotItStore
import UIKit

struct DayView: View {
    @Environment(\.tracksPayments) private var tracksPayments
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor
    let practice: PhonePractice
    let selectedVisit: UUID?
    let dataRevision: Int
    let scheduleHistory: PhoneScheduleHistory?
    let developmentSync: Bool
    private let includesScopedRecurringPlanRoots: Bool
    private let canWrite: () -> Bool
    let onLocalEdit: () -> Void
    let onOpenClient: ((UUID, UUID) -> Void)?
    @Binding private var date: Date
    @State private var day: PhoneDay?
    @State private var dayFailed = false
    @State private var reload = 0
    @State private var draft: Draft?
    @State private var note: NoteSheet?
    @State private var checkedDevelopmentNoteDraft = false
    @State private var previousNote: PreviousNoteSheet?
    @State private var visitSheet: VisitSheet?
    @State private var lastAttendeePlans: DayAttendeePlans?
    @State private var scopedRecurringGuestVisits: Set<UUID> = []
    @State private var attendanceMoveReviews: Set<UUID> = []
    @State private var dayAttendance = DayAttendanceState()
    @State private var soloAttendanceTrialActions: [UUID: SoloAttendanceTrialAccess.Action] = [:]
    @State private var sequentialNoShowClear: SequentialNoShowClearRequest?
    @State private var clearAttendanceError = false
    @State private var scheduleSheet: ScheduleSheet?
    @State private var skippedBlackout: TrainerBlock.Occurrence?
    @State private var cancellation: Cancellation?
    @State private var actionError = false
    @State private var moveError: String?
    @State private var movingVisit: PhoneDayMove?
    @State private var moveBounds = CGRect.zero
    @State private var webLinkAddress: URL?
    @Environment(\.phoneWorkspaceShowsMenu) private var showsWorkspaceMenu
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.sessionNoteComparisonAccess) private var noteComparisonAccess
    @Environment(\.attendanceMoveTrialAccess) private var attendanceMoveTrialAccess
    @Environment(\.soloAttendanceTrial) private var soloAttendanceTrial
    #if DEBUG || SLOTIT_CUSTOMER_SYNC
    #if DEBUG
    @Environment(\.phonePrepaidReviewScope) private var prepaidReviewScope
    #endif
    @State private var prepaidReviews: Set<UUID> = []

    private var activePrepaidReviewScope: PhonePrepaidReviewScope? {
        #if DEBUG
        if let prepaidReviewScope { return prepaidReviewScope }
        #endif
        return soloAttendanceAccess.flatMap(PrepaidSessionReviewAccess.connected).map(PhonePrepaidReviewScope.init(access:))
    }
    #endif

    let visibleClientIDs: Set<UUID>

    init(practice: PhonePractice, date: Binding<Date>, selectedVisit: UUID?, visibleClientIDs: Set<UUID> = [],
         dataRevision: Int = 0, scheduleHistory: PhoneScheduleHistory? = nil, developmentSync: Bool = false,
         includesScopedRecurringPlanRoots: Bool = false,
         writesEnabled: @escaping () -> Bool = { true }, onLocalEdit: @escaping () -> Void = {},
         onOpenClient: ((UUID, UUID) -> Void)? = nil) {
        self.practice = practice
        self.selectedVisit = selectedVisit
        self.visibleClientIDs = visibleClientIDs
        self.dataRevision = dataRevision
        self.scheduleHistory = scheduleHistory
        self.developmentSync = developmentSync
        self.includesScopedRecurringPlanRoots = includesScopedRecurringPlanRoots
        self.canWrite = writesEnabled
        self.onLocalEdit = onLocalEdit
        self.onOpenClient = onOpenClient
        _date = date
    }

    private var writesEnabled: Bool { canWrite() }
    private var showsPracticeActions: Bool { !soloAttendanceTrial.isScoped }
    private var offersAttendanceMoveReview: Bool { attendanceMoveTrialAccess?.isAvailable() == true }
    private var showsScopedRecurringGuests: Bool { developmentSync && includesScopedRecurringPlanRoots && writesEnabled }

    private var soloAttendanceAccess: SoloAttendanceTrialAccess? {
        guard developmentSync, let access = soloAttendanceTrial.access, access.isAvailable() else { return nil }
        return access
    }

    private var nextTrialAttendanceChange: Date? {
        guard soloAttendanceTrial.isScoped, soloAttendanceAccess != nil, let currentDay else { return nil }
        let times = currentDay.entries.compactMap { entry -> AppointmentTime? in
            guard case .booked(let booking, let state) = entry.kind,
                  booking.group == nil, state?.phase == .scheduled else { return nil }
            return booking.time
        }
        return SoloAttendanceTrialAccess.nextRecordingChange(for: times, after: practice.now)
    }

    private var developmentNoteAccess: SessionNoteComparisonAccess? {
        guard developmentSync, scenePhase == .active, writesEnabled, let access = noteComparisonAccess,
              access.allowsEdits, access.saveEdit != nil, access.isAvailable() else { return nil }
        return access
    }

    private struct NoteSheet: Identifiable {
        let request: PhoneSessionNoteRequest
        var access: SessionNoteComparisonAccess? = nil
        var recoveredText: String? = nil

        var id: UUID { request.id }
    }

    private struct VisitSheet: Identifiable {
        enum Kind {
            case soloAttendance(Appointment)
            case roster(Appointment)
            case groupAttendance(PlannedAttendeesTarget)
            case plan(PlannedAttendeesTarget, StandingSlot?, PhoneAttendeeRosterState)
            case payment(Appointment)
            case bookingConflict(UUID)
            case rosterConflict(PlannedAttendeesTarget)
            case attendanceConflict(UUID)
            case trialSoloAttendance(Appointment, SoloAttendanceTrialAccess)
            case trialAttendanceConflict(UUID, SoloAttendanceTrialAccess)
            case attendanceMove(Appointment, AttendanceMoveTrialAccess)
            #if DEBUG || SLOTIT_CUSTOMER_SYNC
            case prepaidSession(PhonePrepaidReviewScope.Candidate, PhonePrepaidReviewScope)
            #endif
        }

        let id = UUID()
        let kind: Kind
    }

    private struct Load: Equatable {
        let date: Date
        let reload: Int
        let dataRevision: Int
        let reviewsAttendanceMoves: Bool
        let showsScopedRecurringGuests: Bool
        let soloAttendanceBinding: PracticeSyncBinding?
    }

    private struct PreviousNoteSheet: Identifiable {
        let id: UUID
        let note: PreviousSessionNote
    }

    private struct Draft: Identifiable {
        let id = UUID()
        let day: Date
        let opening: AppointmentTime?
        let clients: [Client]
        let groups: [ClientGroup]
    }

    private struct ScheduleSheet: Identifiable {
        enum Kind {
            case edit(PhoneStandingTimeEditor.Purpose, reviewingMove: BookingMovePreview? = nil)
            case end(StandingVisit)
            case skip(StandingVisit)
            case skipped
            case blackout(TrainerBlock.Occurrence?)
        }
        let id = UUID()
        let kind: Kind
    }

    private struct Cancellation {
        let appointment: Appointment
        let revisions: Set<UUID>
        var fromBlackout = false
    }

    private var scheduleContent: some View {
        let nextAttendanceChange = nextTrialAttendanceChange
        return ScrollViewReader { scroll in
            TimelineView(.everyMinute) { _ in
                List {
                    schedule(scroll: scroll)
                }
                .onChange(of: selectedRowID) {
                    if let selectedRowID { scroll.scrollTo(selectedRowID, anchor: .center) }
                }
                .onAppear {
                    reload += 1
                    if let selectedRowID { scroll.scrollTo(selectedRowID, anchor: .center) }
                }
            }
        }
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame in
            if moveBounds != frame { movingVisit = nil }
            moveBounds = frame
        }
        .overlay {
            if let movingVisit { PhoneDayMoveGrid(move: movingVisit) }
        }
        .task(id: movingVisit?.entryID) {
            if let entryID = movingVisit?.entryID { await scrollWhileMoving(entryID) }
        }
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button("Add", systemImage: "plus") { openEditor(at: currentDay?.firstOpening) }
                    .labelStyle(.titleAndIcon)
                    .disabled(!writesEnabled || currentDay?.clients.isEmpty != false)
                    .accessibilityLabel("Add visit")
                    .accessibilityIdentifier("day.add")
                if showsPracticeActions { scheduleMenu }
            }
        }
        .task(id: Load(date: date, reload: reload, dataRevision: dataRevision,
                       reviewsAttendanceMoves: offersAttendanceMoveReview,
                       showsScopedRecurringGuests: showsScopedRecurringGuests,
                       soloAttendanceBinding: soloAttendanceAccess?.binding)) { await loadDay(for: date) }
        .task(id: nextAttendanceChange) {
            guard let next = nextAttendanceChange else { return }
            do {
                try await Task.sleep(for: .seconds(max(0, next.timeIntervalSince(practice.now))))
                if practice.now >= next { reload += 1 }
            } catch {}
        }
        .task(id: developmentNoteAccess != nil) { await restoreDevelopmentNoteDraft() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { reload += 1 }
            else { movingVisit = nil }
        }
        .onChange(of: date) {
            movingVisit = nil
            dayAttendance.close()
            dayAttendance.refreshed()
        }
        .onChange(of: dataRevision) { movingVisit = nil }
        .onChange(of: showsWorkspaceMenu) { if !showsWorkspaceMenu { movingVisit = nil } }
        .onChange(of: writesEnabled) { if !writesEnabled { movingVisit = nil } }
    }

    var body: some View {
        scheduleContent
        .onChange(of: soloAttendanceAccess?.binding) { _, binding in
            if sequentialNoShowClear?.access.binding != binding { sequentialNoShowClear = nil }
        }
        .onChange(of: showsScopedRecurringGuests) { _, visible in
            if !visible { scopedRecurringGuestVisits = [] }
        }
        .sheet(item: $draft) { draft in
            BookingEditor(practice: practice, clients: draft.clients, groups: draft.groups, date: draft.day, opening: draft.opening,
                          recording: { scheduleHistory?.record($0, title: "Book Visit") },
                          recordingStanding: { scheduleHistory?.record($0, title: "Book Repeating Visit") },
                          allowsRepeats: showsPracticeActions, writesEnabled: canWrite) { saved in
                date = practice.calendar.startOfDay(for: saved.time.start)
                didEdit()
            }
        }
        .sheet(item: $note) { sheet in
            PhoneSessionNoteEditor(practice: practice, request: sheet.request, recoveredText: sheet.recoveredText,
                                   developmentAccess: sheet.access, didSave: didEdit)
        }
        .sheet(item: $previousNote) { PhonePreviousSessionNoteView(note: $0.note) }
        .sheet(item: $visitSheet) { sheet in visitEditor(sheet.kind) }
        .sheet(item: $scheduleSheet) { sheet in scheduleEditor(sheet.kind) }
        .confirmSkippedBlackoutRestore($skippedBlackout) { occurrence in
            guard writesEnabled else { return }
            do {
                try practice.store.restoreSkippedBlackout(occurrence)
                didEdit()
            } catch { actionError = true }
        }
        .confirmationDialog(cancellation?.fromBlackout == true ? "Cancel this visit?" : "Delete Visit?", isPresented: Binding(
            get: { cancellation != nil }, set: { if !$0 { cancellation = nil } }
        ), presenting: cancellation) { request in
            Button(request.fromBlackout ? "Cancel Without Charge" : "Delete Visit", role: .destructive) { cancelVisit(request) }
            Button("Keep Visit", role: .cancel) {}
        } message: { request in
            if request.fromBlackout {
                if tracksPayments {
                    Text("Cancel \(request.appointment.displayName)’s visit. Their session balance stays the same.")
                } else {
                    Text("Cancel \(request.appointment.displayName)’s visit.")
                }
            } else {
                Text("\(request.appointment.displayName) will keep the deleted visit in History.")
            }
        }
        .confirmSequentialNoShowClear($sequentialNoShowClear, save: clearSequentialNoShow)
        .alert("Couldn’t clear attendance", isPresented: $clearAttendanceError) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Open the visit’s menu again to check the latest attendance.")
        }
        .alert("Couldn’t change the schedule", isPresented: $actionError) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("The visit or available time may have changed. Review the calendar and try again.")
        }
        .alert("Couldn’t move the visit", isPresented: Binding(
            get: { moveError != nil }, set: { if !$0 { moveError = nil } }
        ), presenting: moveError) { _ in
            Button("OK", role: .cancel) {}
        } message: { message in
            Text(message)
        }
        .alert("Web Link", isPresented: Binding(
            get: { webLinkAddress != nil }, set: { if !$0 { webLinkAddress = nil } }
        ), presenting: webLinkAddress) { address in
            Button("Copy Address") { UIPasteboard.general.string = address.absoluteString }
            Button("Done", role: .cancel) {}
        } message: { address in
            Text(address.absoluteString)
        }
    }

    @ViewBuilder
    private func visitEditor(_ kind: VisitSheet.Kind) -> some View {
        switch kind {
        case .soloAttendance(let visit):
            PhoneSoloAttendanceEditor(practice: practice, appointment: visit, allowsClearingAttendance: false,
                                      writesEnabled: canWrite, didSave: didEdit)
        case .roster(let visit):
            AttendanceRosterEditor(store: practice.store, appointment: visit, didSave: didEdit)
        case .groupAttendance(let target):
            PhoneGroupAttendanceEditor(practice: practice, target: target, allowsClearingAttendance: false,
                                       writesEnabled: canWrite, didSave: didEdit)
        case .plan(let target, let standing, let roster):
            PhonePlannedAttendeesEditor(practice: practice, target: target, recurringSlot: standing, lastRoster: roster,
                onOpenClient: { client in
                    visitSheet = nil
                    onOpenClient?(client, target.id)
                }, onEdit: { scheduleHistory?.record($0) }, didSave: didEdit)
        case .payment(let visit):
            PhonePaymentReview(practice: practice, appointment: visit, onPurchaseEdit: { scheduleHistory?.record($0) }, didSave: didEdit)
        case .bookingConflict(let id):
            BookingConflictReview(store: practice.store, reader: practice.reader, bookingID: id, writesEnabled: canWrite) {
                scheduleHistory?.invalidate(bookings: [id])
                didEdit()
            }
        case .rosterConflict(let target):
            PlannedAttendeeConflictReview(store: practice.store, reader: practice.reader, target: target) {
                scheduleHistory?.invalidate(attendeePlans: [target.id])
                didEdit()
            }
        case .attendanceConflict(let id):
            SoloAttendanceConflictReview(store: practice.store, reader: practice.reader, bookingID: id, onResolved: didEdit)
        case .trialSoloAttendance(let visit, let access):
            PhoneSoloAttendanceEditor(practice: practice, appointment: visit, trialAccess: access,
                                      allowsOrdinaryNoShow: !soloAttendanceTrial.isScoped, writesEnabled: canWrite, didSave: didEdit)
        case .trialAttendanceConflict(let id, let access):
            SoloAttendanceConflictReview(store: practice.store, reader: practice.reader, bookingID: id,
                                         trialAccess: access, dataRevision: dataRevision, onResolved: didEdit)
        case .attendanceMove(let visit, let access):
            AttendanceMoveConflictReview(appointment: visit, reader: practice.reader,
                                         access: access, dataRevision: dataRevision) {
                reload += 1
            }
        #if DEBUG || SLOTIT_CUSTOMER_SYNC
        case .prepaidSession(let candidate, let scope):
            PhonePrepaidSessionReview(practice: practice, candidate: candidate, scope: scope,
                                      dataRevision: dataRevision, writesEnabled: canWrite, onSaved: didEdit)
        #endif
        }
    }

    private var scheduleMenu: some View {
        Menu {
            Button("New Standing Appointment…") {
                guard let day = currentDay else { return }
                scheduleSheet = ScheduleSheet(kind: .edit(.create(date: day.date, clients: day.clients,
                                                                 opening: day.firstOpening)))
            }
            .disabled(currentDay?.clients.isEmpty != false)
            Button("Skipped Repeats…") { scheduleSheet = ScheduleSheet(kind: .skipped) }
            Button("Add Blackout…") { scheduleSheet = ScheduleSheet(kind: .blackout(nil)) }
            SkippedBlackoutMenu(occurrences: currentDay?.skippedBlackouts ?? []) { skippedBlackout = $0 }
            if let undo = scheduleHistory?.undoTitle {
                Button("Undo \(undo)") { reverse(.undo) }
            }
            if let redo = scheduleHistory?.redoTitle {
                Button("Redo \(redo)") { reverse(.redo) }
            }
        } label: {
            Label("Calendar actions", systemImage: "ellipsis.circle")
        }
        .accessibilityIdentifier("day.schedule-actions")
        .disabled(!writesEnabled)
    }

    @ViewBuilder
    private func scheduleEditor(_ kind: ScheduleSheet.Kind) -> some View {
        switch kind {
        case .edit(let purpose, let review):
            PhoneStandingTimeEditor(practice: practice, purpose: purpose, writesEnabled: canWrite,
                                    allowsRepeatEdits: showsPracticeActions, reviewingMove: review, onSave: apply)
        case .end(let visit):
            PhoneStandingEndReview(practice: practice, visit: visit, writesEnabled: canWrite, onSave: apply)
        case .skip(let visit):
            PhoneStandingSkipReview(practice: practice, action: .skip(visit), onSave: apply)
        case .skipped:
            PhoneSkippedVisitsView(practice: practice, date: date, onSave: apply)
        case .blackout(let occurrence):
            PhoneBlackoutEditor(practice: practice, date: date, occurrence: occurrence, onSave: { day in
                date = day
                didEdit()
            }, onVisitChange: apply)
        }
    }

    private var currentDay: PhoneDay? {
        guard let day, practice.calendar.isDate(day.date, inSameDayAs: date) else { return nil }
        return day
    }

    private var selectedRowID: String? {
        guard let selectedVisit else { return nil }
        return currentDay?.entries.first { entry in
            switch entry.kind {
            case .booked(let booking, _): booking.id == selectedVisit
            case .standing(let visit, _): visit.id == selectedVisit
            default: false
            }
        }?.id
    }

    private func displayedEntries(_ day: PhoneDay) -> [PhoneDay.Entry] {
        guard !visibleClientIDs.isEmpty else { return day.entries }
        func matches(_ id: UUID, _ primary: [UUID]) -> Bool {
            let roster = PhoneAttendeeRosterState.day(day.attendeePlans, lastSeen: lastAttendeePlans, for: id)
            let clients = ClientViewFilter.visitClients(primary, dropIns: roster.dropIns,
                                                        attended: day.attendance?.shared[id]?.decision?.attendeeIDs ?? [])
            return !visibleClientIDs.isDisjoint(with: clients)
        }
        return day.entries.filter { entry in
            switch entry.kind {
            case .available, .blackout:
                true
            case .booked(let appointment, _):
                matches(appointment.id, appointment.participantIDs)
            case .standing(let visit, _):
                matches(visit.id, visit.slot.participantIDs)
            case .hold(let state, _):
                matches(state.id, state.participantIDs)
            }
        }
    }

    private func emptyScheduleMessage(_ day: PhoneDay) -> String {
        if !visibleClientIDs.isEmpty { return "No visits for the selected clients." }
        return day.clients.isEmpty ? "There are no clients to book yet." : "No visits scheduled."
    }

    private func schedule(scroll: ScrollViewProxy) -> some View {
        Section {
            if dayFailed {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Couldn’t load this day.")
                    Button("Try Again") { reload += 1 }
                }
            } else if let day = currentDay {
                let entries = displayedEntries(day)
                let birthdays = birthdayPlacement(for: day, entries: entries)
                if !birthdays.isEmpty {
                    BirthdayBanner(phrase: ClientBirthday.phrase(for: birthdays.people))
                        .listRowInsets(EdgeInsets(top: 7, leading: 20, bottom: 7, trailing: 20))
                }
                if entries.isEmpty {
                    Text(emptyScheduleMessage(day))
                        .foregroundStyle(.secondary)
                }
                ForEach(entries) { entry in
                    row(entry, birthdays: birthdays, scroll: scroll)
                        .id(entry.id)
                        .listRowInsets(EdgeInsets(top: 7, leading: 20, bottom: 7, trailing: 20))
                }
            } else {
                ProgressView("Loading day…")
            }
        } header: {
            if showsSampleLabel { Text("Sample data") }
        }
    }

    private var showsSampleLabel: Bool {
        #if (DEBUG && SLOTIT_DEVELOPMENT_SYNC) || SLOTIT_CUSTOMER_SYNC
        return false
        #else
        return practice.isFake
        #endif
    }

    private func birthdayPlacement(for day: PhoneDay, entries: [PhoneDay.Entry]) -> ClientBirthday.Placement {
        let people = ClientBirthday.matching(on: AppointmentTime.dayKey(day.date, in: practice.calendar),
                                             candidates: day.birthdayCandidates, included: visibleClientIDs)
        let visits = entries.compactMap { entry -> ClientBirthday.Visit? in
            switch entry.kind {
            case .booked(let appointment, _):
                let roster = PhoneAttendeeRosterState.day(day.attendeePlans, lastSeen: lastAttendeePlans, for: appointment.id)
                return .init(id: appointment.id, participantIDs: ClientBirthday.sessionIDs(appointment.participantIDs, dropIns: roster.dropIns))
            case .standing(let visit, _):
                let roster = PhoneAttendeeRosterState.day(day.attendeePlans, lastSeen: lastAttendeePlans, for: visit.id)
                return .init(id: visit.id, participantIDs: ClientBirthday.sessionIDs(visit.slot.participantIDs, dropIns: roster.dropIns))
            case .hold(let state, _):
                return .init(id: state.id, participantIDs: state.participantIDs)
            case .available, .blackout:
                return nil
            }
        }
        return .place(people, on: visits)
    }

    @ViewBuilder
    private func row(_ entry: PhoneDay.Entry, birthdays: ClientBirthday.Placement, scroll: ScrollViewProxy) -> some View {
        switch entry.kind {
        case .available(let time):
            let range = timeLabel(entry.interval)
            Button { openEditor(at: time) } label: {
                trailingRow {
                    Text(range).monospacedDigit()
                } action: {
                    PhoneRowActionIcon(systemName: "plus.circle")
                        .accessibilityHidden(true)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Available, \(range)")
            .accessibilityHint("Opens a new visit at this time.")
            .accessibilityIdentifier(entry.id)
            .disabled(!writesEnabled)
        case .booked(let booking, let state):
            let paused = currentDay?.pausedBookingIDs.contains(booking.id) == true
            let hasOverlap = state?.overlappingBookingIDs.isEmpty == false
            let offersNoteEdit = !hasOverlap && (!developmentSync || (state?.canEdit == true && developmentNoteAccess != nil))
            let roster = attendeeRoster(for: booking.id)
            let moveNeedsReview = offersAttendanceMoveReview && attendanceMoveReviews.contains(booking.id)
            let prepaidNeedsReview = hasPrepaidReview(for: booking.id)
            let soloAttendance = currentDay?.attendance?.solo[booking.id]
            let groupAttendance = currentDay?.attendance?.shared[booking.id]
            let hasPaymentDue = paymentDue(for: booking.id)
            let repeating = currentDay?.repeatingBookingIDs.contains(booking.id) == true
            let locked = state?.phase == .confirmed
            let connectedAccess = !paused && !hasOverlap && !moveNeedsReview && !prepaidNeedsReview && state?.canEdit == true &&
                soloAttendanceTrialActions[booking.id] != nil ? soloAttendanceAccess : nil
            let scheduling: String? = if hasOverlap { "Booking conflict" }
                else if paused { "Paused by blackout" }
                else { nil }
            let attendanceReview: String? = if moveNeedsReview { "Moved visit needs review" }
                else if prepaidNeedsReview { "Prepaid session needs review" }
                else if groupAttendance?.requiresPaymentChoice == true { "Payment needs review" }
                else if soloAttendance?.hasLedgerConflict == true || soloAttendance?.hasPendingOutcome == true ||
                    soloAttendance?.hasActiveCancellation == true || groupAttendance?.needsReview == true {
                    "Attendance needs review"
                }
                else { nil }
            let groupCount = groupAttendance?.decision?.headcount
            let soloOutcome = soloAttendance?.decision?.kind
            let attendedCount = attendanceReview == nil ? (groupCount ?? (soloOutcome == .attended ? 1 : 0)) : 0
            let noShow = groupCount.map { $0 == 0 } ?? (soloOutcome == .noShow)
            let attendance = attendanceReview ?? (noShow ? "No-show" : nil)
            let status = [scheduling, attendance].compactMap { $0 }
            let target = PlannedAttendeesTarget.booking(booking)
            let visit = DayAttendanceVisit(target: target, time: booking.time,
                recordedCount: groupCount ?? soloOutcome.map { $0 == .attended ? 1 : 0 },
                reviewsRoster: !roster.dropIns.isEmpty || !roster.away.isEmpty)
            let allowsAttendance = showsPracticeActions && writesEnabled && connectedAccess == nil &&
                !paused && !hasOverlap && attendanceReview == nil && state?.canEdit == true &&
                roster.canRecordAttendance && currentDay?.attendance != nil
            let review = bookedVisitReview(booking, hasOverlap: hasOverlap, paused: paused,
                                           moveNeedsReview: moveNeedsReview, includesAttendance: connectedAccess == nil)
            let rosterReview = roster.status == .disputed && !paused && !hasOverlap
                ? VisitReview(title: "Review Attendee Plan…", kind: .rosterConflict(target)) : nil
            let canPlan = showsPracticeActions && writesEnabled && !paused && !hasOverlap && roster.status != .disputed &&
                state?.canEdit == true && groupCount == nil && soloOutcome == nil && booking.time.end > practice.now
            visitRow(entry, name: booking.displayName, status: status, attendedCount: attendedCount,
                     noteRequest: offersNoteEdit ? PhoneSessionNoteRequest(target: .booking(booking.id), name: booking.displayName,
                                     time: booking.time, note: currentDay?.notes.current[booking.id]) : nil,
                     visitID: booking.id, clientID: booking.client.id, roster: roster, group: booking.group, isPaused: paused,
                     isRepeating: repeating, isLocked: locked, paymentDue: hasPaymentDue,
                     birthday: birthdays.phrase(for: booking.id),
                     visit: visit, allowsAttendance: allowsAttendance, scroll: scroll,
                     editVisit: writesEnabled && state?.canEdit == true && !hasOverlap &&
                        (paused || !locked || repeating || booking.time.start > practice.now) ? {
                         scheduleSheet = ScheduleSheet(kind: .edit(.visit(target, resolvingBlackout: paused)))
                     } : nil,
                     correctRoster: writesEnabled && !paused && !hasOverlap &&
                        (AttendanceKind.attended.canRecord(for: booking.time, at: practice.now) ||
                         groupCount != nil || soloOutcome != nil) ? {
                         visitSheet = VisitSheet(kind: .roster(booking))
                     } : nil,
                     planVisit: canPlan ? {
                         visitSheet = VisitSheet(kind: .plan(target, nil, roster))
                     } : nil, reviews: [review, rosterReview].compactMap { $0 }) {
                if let connectedAccess {
                    trialAttendanceActions(for: booking, access: connectedAccess)
                }
                if moveNeedsReview, let access = attendanceMoveTrialAccess {
                    Button("Review Moved Visit…") {
                        guard access.isAvailable() else { return }
                        visitSheet = VisitSheet(kind: .attendanceMove(booking, access))
                    }
                    .accessibilityIdentifier("review-attendance-move")
                }
                if hasOverlap {
                    if let review { visitReviewAction(review) }
                    if showsPracticeActions, !moveNeedsReview,
                       let shared = currentDay?.attendance?.shared[booking.id], shared.decision != nil, !shared.needsReview {
                        Button("Resolve Overlapping Attendance…") {
                            visitSheet = VisitSheet(kind: .groupAttendance(target))
                        }
                    }
                } else if paused, let state, state.canEdit {
                    Divider()
                    Button("Cancel Without Charge…", role: .destructive) {
                        cancellation = Cancellation(appointment: booking, revisions: state.headIDs.union(state.confirmationIDs),
                                                    fromBlackout: true)
                    }
                } else if let state, state.canEdit {
                    Button(state.phase == .confirmed ? "Unlock Time" : "Lock Time") { setLock(for: booking, state: state) }
                    if showsPracticeActions, !prepaidNeedsReview, hasPaymentDue,
                       groupAttendance?.requiresPaymentChoice != true {
                        Button("Review Payment…") { visitSheet = VisitSheet(kind: .payment(booking)) }
                    }
                    #if DEBUG || SLOTIT_CUSTOMER_SYNC
                    if prepaidNeedsReview, let scope = activePrepaidReviewScope,
                       let candidate = PhonePrepaidReviewScope.Candidate(state) {
                        Button("Review Prepaid Session…") {
                            guard canWrite() else { return }
                            visitSheet = VisitSheet(kind: .prepaidSession(candidate, scope))
                        }
                        .accessibilityIdentifier("review-prepaid-session")
                    }
                    #endif
                    if showsPracticeActions, !prepaidNeedsReview, let review { visitReviewAction(review) }
                    Divider()
                    Button("Delete…", role: .destructive) {
                        cancellation = Cancellation(appointment: booking, revisions: state.headIDs.union(state.confirmationIDs))
                    }
                }
            }
        case .standing(let visit, let needsNewTime):
            let paused = visit.time.map { time in currentDay?.trainerBlocks.contains { $0.overlaps(time) } == true } ?? false
            let roster = attendeeRoster(for: visit.id)
            let request = needsNewTime || !showsPracticeActions ? nil : visit.time.map {
                PhoneSessionNoteRequest(target: .proposal(visit), name: visit.slot.displayName,
                                        time: $0, note: currentDay?.notes.current[visit.id])
            }
            let status = if paused { ["Paused by blackout"] }
                else if needsNewTime { ["Needs a new time"] }
                else { [String]() }
            let target = PlannedAttendeesTarget.proposal(visit)
            let details = visit.time.map { DayAttendanceVisit(target: target, time: $0, recordedCount: nil,
                reviewsRoster: !roster.dropIns.isEmpty || !roster.away.isEmpty) }
            let allowsAttendance = showsPracticeActions && writesEnabled && !paused && !needsNewTime && roster.canRecordAttendance
            let reviews = roster.status == .disputed
                ? [VisitReview(title: "Review Attendee Plan…", kind: .rosterConflict(target))] : []
            visitRow(entry, name: visit.slot.displayName, status: status,
                     noteRequest: request, visitID: visit.id, clientID: visit.slot.client.id,
                     roster: roster, group: visit.slot.group?.roster,
                     showsActions: showsPracticeActions, isPaused: paused, isRepeating: true,
                     birthday: birthdays.phrase(for: visit.id),
                     visit: details, allowsAttendance: allowsAttendance, scroll: scroll,
                     editVisit: writesEnabled && showsPracticeActions ? {
                         scheduleSheet = ScheduleSheet(kind: .edit(.visit(target, resolvingBlackout: paused)))
                     } : nil, planVisit: writesEnabled && showsPracticeActions && !paused && roster.status != .disputed ? {
                         visitSheet = VisitSheet(kind: .plan(target, visit.slot, roster))
                     } : nil, reviews: reviews) {
                if showsPracticeActions {
                    Button("Skip This Visit…") { scheduleSheet = ScheduleSheet(kind: .skip(visit)) }
                    Divider()
                    Button("End Repeats…", role: .destructive) { scheduleSheet = ScheduleSheet(kind: .end(visit)) }
                }
            }
        case .blackout(let block):
            entryLabel(block.displayName, time: entry.interval, status: block.isAllDay ? "All day" : nil,
                       titleIcon: "lock.fill")
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(PhoneCalendarVisitSurface.blackoutTint, in: .rect(cornerRadius: 7))
                .accessibilityIdentifier(entry.id)
                .contextMenu {
                    if showsPracticeActions, writesEnabled, let occurrence = block.occurrence(on: date) {
                        Button("Edit Blackout…") { scheduleSheet = ScheduleSheet(kind: .blackout(occurrence)) }
                    }
                }
        case .hold(let state, let name):
            HStack(spacing: 0) {
                Button { visitSheet = VisitSheet(kind: .bookingConflict(state.id)) } label: {
                    trailingRow {
                        entryLabel(name, time: entry.interval, status: "Time held for review",
                                   birthday: birthdays.phrase(for: state.id))
                    } action: {
                        PhoneRowActionIcon(systemName: "exclamationmark.circle").accessibilityHidden(true)
                    }
                }
                .buttonStyle(.plain)
                .accessibilityHint("Reviews the competing booking changes")
                .accessibilityIdentifier(entry.id)
                #if DEBUG || SLOTIT_CUSTOMER_SYNC
                if hasPrepaidReview(for: state.id), let scope = activePrepaidReviewScope,
                   let candidate = PhonePrepaidReviewScope.Candidate(state) {
                    Menu {
                        Button("Review Prepaid Session…") {
                            guard canWrite() else { return }
                            visitSheet = VisitSheet(kind: .prepaidSession(candidate, scope))
                        }
                    } label: {
                        PhoneRowActionIcon(systemName: "ellipsis.circle")
                    }
                    .accessibilityLabel("More actions for \(name)")
                    .accessibilityIdentifier("held-booking-actions")
                }
                #endif
            }
            .disabled(!writesEnabled)
        }
    }

    private func attendeeRoster(for visitID: UUID) -> PhoneAttendeeRosterState {
        PhoneAttendeeRosterState.day(currentDay?.attendeePlans, lastSeen: lastAttendeePlans, for: visitID)
    }

    private struct VisitReview: Identifiable {
        let title: String
        let kind: VisitSheet.Kind
        var id: String { title }
    }

    private func bookedVisitReview(_ booking: Appointment, hasOverlap: Bool,
                                   paused: Bool, moveNeedsReview: Bool, includesAttendance: Bool) -> VisitReview? {
        if hasOverlap { return VisitReview(title: "Review Booking Conflict…", kind: .bookingConflict(booking.id)) }
        guard !paused, !moveNeedsReview else { return nil }
        guard includesAttendance, let attendance = currentDay?.attendance else { return nil }
        let solo = attendance.solo[booking.id]
        let shared = attendance.shared[booking.id]
        if solo?.hasLedgerConflict == true || solo?.hasPendingOutcome == true {
            return VisitReview(title: "Review Attendance Conflict…", kind: .attendanceConflict(booking.id))
        }
        if solo?.hasActiveCancellation == true {
            return VisitReview(title: "Review Cancellation Outcome…", kind: .soloAttendance(booking))
        }
        if shared?.requiresPaymentChoice == true {
            return VisitReview(title: "Review Payment…", kind: .groupAttendance(.booking(booking)))
        }
        if shared?.needsReview == true {
            return VisitReview(title: "Review Attendance Conflict…", kind: .groupAttendance(.booking(booking)))
        }
        return nil
    }

    private func visitReviewAction(_ review: VisitReview) -> some View {
        Button(review.title) { visitSheet = VisitSheet(kind: review.kind) }
    }

    @ViewBuilder
    private func trialAttendanceActions(for booking: Appointment, access: SoloAttendanceTrialAccess) -> some View {
        switch soloAttendanceTrialActions[booking.id] {
        case .record:
            Button("Attendance…") {
                guard access.isAvailable() else { return }
                visitSheet = VisitSheet(kind: .trialSoloAttendance(booking, access))
            }
            .accessibilityIdentifier("record-trial-solo-attendance")
        case .review:
            Button("Review Attendance Conflict…") {
                guard access.isAvailable() else { return }
                visitSheet = VisitSheet(kind: .trialAttendanceConflict(booking.id, access))
            }
            .accessibilityIdentifier("review-trial-solo-attendance")
        case .clear(let preview):
            if access.includesSequentialNoShowClear {
                Button("Clear Attendance…") {
                    guard writesEnabled, access.isAvailable() else { return }
                    sequentialNoShowClear = SequentialNoShowClearRequest(preview: preview, access: access)
                }
                .accessibilityIdentifier("clear-trial-solo-attendance")
            }
        case nil:
            EmptyView()
        }
    }

    private func paymentDue(for visitID: UUID) -> Bool {
        guard tracksPayments, let attendance = currentDay?.attendance else { return false }
        if attendance.solo[visitID]?.decision?.packagePayment == .needsPayment { return true }
        guard let decision = attendance.shared[visitID]?.decision else { return false }
        if case .open = decision.overage { return true }
        return decision.needsPayment || !decision.attendeesNeedingPayment.isEmpty
    }

    private func attendeePlanAction(_ target: PlannedAttendeesTarget, standing: StandingSlot?,
                                    roster: PhoneAttendeeRosterState) -> some View {
        Button(roster.status == .disputed ? "Review Attendee Plan…" : "Attendees…") {
            let choice: VisitSheet.Kind = roster.status == .disputed ? .rosterConflict(target) : .plan(target, standing, roster)
            visitSheet = VisitSheet(kind: choice)
        }
    }

    private func visitRow<Actions: View>(_ entry: PhoneDay.Entry, name: String, status: [String], attendedCount: Int = 0,
                                        noteRequest: PhoneSessionNoteRequest?, visitID: UUID, clientID: UUID,
                                        roster: PhoneAttendeeRosterState,
                                        group: GroupRoster?, showsActions: Bool = true, isPaused: Bool = false,
                                        isRepeating: Bool, isLocked: Bool = false, paymentDue: Bool = false,
                                        birthday: String? = nil,
                                        visit: DayAttendanceVisit?, allowsAttendance: Bool, scroll: ScrollViewProxy,
                                        editVisit: (() -> Void)?, correctRoster: (() -> Void)? = nil,
                                        planVisit: (() -> Void)?, reviews: [VisitReview],
                                        @ViewBuilder actions: () -> Actions) -> some View {
        let previous = currentDay?.notes.previous[visitID]
        let current = currentDay?.notes.current[visitID]?.text
        let profileID = group == nil ? clientID : group.flatMap { currentDay?.groupOwners[$0.id] }
        let canOpenProfile = showsPracticeActions && onOpenClient != nil && profileID != nil
        let links = showsPracticeActions && group == nil ? currentDay?.clientWebLinks[clientID] ?? [] : []
        let hasDetails = showsPracticeActions && visit != nil
        let isOpen = hasDetails && dayAttendance.opened?.id == visitID
        let remaining = visit.flatMap { remainingCredit(for: $0.time, clientID: clientID, group: group, roster: roster) }
        let hasMenu = (writesEnabled && showsActions) || canOpenProfile || !links.isEmpty
        let hasCurrentNote = writesEnabled && noteRequest != nil && current != nil
        let hasAttendance = allowsAttendance && visit != nil
        let iconCount = (previous == nil ? 0 : 1) + (hasCurrentNote ? 1 : 0) + (hasMenu ? 1 : 0) + (hasAttendance ? 1 : 0)
        let stackIcons = iconCount > 3
        let face = HStack(spacing: 4) {
            VStack(alignment: .leading, spacing: 2) {
                entryLabel(name, time: entry.interval, status: status.isEmpty ? nil : status.joined(separator: " · "),
                           isPaused: isPaused, isRepeating: isRepeating, isLocked: isLocked,
                           attendedCount: attendedCount, paymentDue: paymentDue, birthday: birthday,
                           showsAttendanceMark: !allowsAttendance,
                           remainingCredit: remaining, singleLine: stackIcons)
                if showsPracticeActions {
                    let clientNames = Dictionary(uniqueKeysWithValues: (currentDay?.clients ?? []).map { ($0.id, $0.name) })
                    let listingRoster = group ?? GroupRoster(id: clientID, members: [.init(id: clientID, name: "")])
                    let attendedReview = currentDay?.attendance?.shared[visitID]
                    let attendedDecision = attendedReview?.needsReview == true ? nil : attendedReview?.decision
                    let present = attendedDecision?.presentDropIns(in: listingRoster)
                    if let present, !present.isEmpty {
                        PhoneAttendeeRosterSummary(state: roster, group: listingRoster, names: clientNames,
                                                   attended: attendedDecision)
                    } else if let group, attendedDecision == nil,
                              roster.status != .current || !roster.away.isEmpty || !roster.dropIns.isEmpty {
                        PhoneAttendeeRosterSummary(state: roster, group: group, names: clientNames)
                    } else if let group, attendedDecision != nil, roster.status != .current {
                        PhoneAttendeeRosterSummary(state: roster, group: group, names: clientNames, attended: attendedDecision)
                    } else if attendedDecision == nil, let label = roster.status.label {
                        Text(label).font(.subheadline).foregroundStyle(.secondary)
                    }
                } else if showsScopedRecurringGuests, scopedRecurringGuestVisits.contains(visitID) {
                    Text("1 planned guest")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier(entry.id)
            .frame(maxWidth: .infinity, alignment: .leading)
            .overlay {
                if let source = moveSource(for: entry) {
                    PhoneVisitPress { state, point in
                        handleMovePress(state, at: point, entry: entry, source: source, name: name, isRepeating: isRepeating)
                    }
                    .accessibilityHidden(true)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture {
                guard hasDetails, let visit else { return }
                dayAttendance.toggle(visit, store: practice.store, now: practice.now, allowsAttendance: allowsAttendance)
            }
            .accessibilityActions {
                if hasDetails, let visit {
                    Button(isOpen ? "Close Visit Details" : "Open Visit Details") {
                        dayAttendance.toggle(visit, store: practice.store, now: practice.now, allowsAttendance: allowsAttendance)
                    }
                }
            }
            if stackIcons {
                VStack(spacing: 0) {
                    HStack(spacing: 0) {
                        visitActionsMenu(name: name, time: entry.interval, visitID: visitID, current: current,
                                         noteRequest: noteRequest, correctRoster: correctRoster, planVisit: planVisit,
                                         roster: roster, editVisit: editVisit, profileID: profileID,
                                         canOpenProfile: canOpenProfile, links: links, actions: actions)
                        if hasAttendance, let visit { attendanceControl(visit) }
                    }
                    HStack(spacing: 0) {
                        if let previous { previousNoteControl(visitID: visitID, note: previous) }
                        if hasCurrentNote, let noteRequest { currentNoteControl(visitID: visitID, request: noteRequest) }
                    }
                }
            } else {
                if let previous { previousNoteControl(visitID: visitID, note: previous) }
                if hasCurrentNote, let noteRequest { currentNoteControl(visitID: visitID, request: noteRequest) }
                if hasMenu {
                    visitActionsMenu(name: name, time: entry.interval, visitID: visitID, current: current,
                                     noteRequest: noteRequest, correctRoster: correctRoster, planVisit: planVisit,
                                     roster: roster, editVisit: editVisit, profileID: profileID,
                                     canOpenProfile: canOpenProfile, links: links, actions: actions)
                }
                if hasAttendance, let visit { attendanceControl(visit) }
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .modifier(PhoneCalendarVisitSurface(isRepeating: isRepeating, isPaused: isPaused, showsLeadingEdge: true))
        return VStack(spacing: 0) {
            face
            if isOpen, let visit {
                if writesEnabled {
                    ForEach(reviews) { review in
                        visitReviewAction(review).buttonStyle(.borderless).padding(.top, 8)
                    }
                }
                DayAttendancePanel(visit: visit, state: dayAttendance, store: practice.store, now: practice.now,
                    openClient: onOpenClient.map { open in { open($0, visitID) } },
                    editVisit: editVisit, plannedAttendees: correctRoster == nil ? planVisit : nil,
                    correctRoster: correctRoster,
                    editNote: writesEnabled ? noteRequest.map { request in { openNote(request) } } : nil,
                    allowsAttendance: allowsAttendance)
                    .id(visitID)
            }
        }
        .background {
            if isOpen {
                GeometryReader { geometry in
                    Color.clear.task(id: geometry.size.height) {
                        await Task.yield()
                        guard !Task.isCancelled, dayAttendance.opened?.id == visitID else { return }
                        revealVisit(entry.id, frame: geometry.frame(in: .global), using: scroll)
                    }
                }
            }
        }
    }

    private func remainingCredit(for time: AppointmentTime, clientID: UUID, group: GroupRoster?,
                                 roster: PhoneAttendeeRosterState) -> Int? {
        guard tracksPayments, showsPracticeActions, let day = currentDay, let balances = day.balances else { return nil }
        let owner = group.flatMap { day.groupOwners[$0.id] }
        if group != nil, owner == nil { return nil }
        guard group != nil || !day.noChargeClientIDs.contains(clientID) else { return nil }
        let additions = roster.dropIns.filter { !roster.away.contains($0.attendeeID) && !$0.usesOwnSessions }.count
        let members = group?.members.filter { !roster.away.contains(.client($0.id)) }.count
            ?? (roster.away.contains(.client(clientID)) ? 0 : 1)
        let remaining = balances.remainingQuarterUnits(clientID: clientID, group: group, ownerID: owner,
                                                       duration: time.duration, people: members + additions)
        return max(0, remaining ?? 0)
    }

    private func revealVisit(_ id: String, frame: CGRect, using scroll: ScrollViewProxy) {
        guard moveBounds.height > 0, frame.height > 0 else { return }
        if frame.minY < moveBounds.minY {
            scroll.scrollTo(id, anchor: .top)
        } else if frame.maxY > moveBounds.maxY {
            scroll.scrollTo(id, anchor: frame.height > moveBounds.height ? .top : .bottom)
        }
    }

    private func trailingRow<Content: View, Action: View>(@ViewBuilder content: () -> Content,
                                                          @ViewBuilder action: () -> Action) -> some View {
        HStack(spacing: 12) {
            content().frame(maxWidth: .infinity, alignment: .leading)
            action().frame(width: PhoneRowActionIcon.width)
        }
    }

    private func moveSource(for entry: PhoneDay.Entry) -> (visit: PlannedAttendeesTarget, time: AppointmentTime)? {
        guard showsPracticeActions, writesEnabled, scheduleHistory != nil, let day = currentDay else { return nil }
        switch entry.kind {
        case .booked(let booking, let state):
            guard state?.phase == .scheduled, state?.overlappingBookingIDs.isEmpty == true,
                  !day.pausedBookingIDs.contains(booking.id),
                  let attendance = day.attendance else { return nil }
            let solo = attendance.solo[booking.id]
            guard solo?.decision == nil, solo?.hasLedgerConflict != true, solo?.hasPendingOutcome != true,
                  solo?.hasActiveCancellation != true, attendance.shared[booking.id]?.blocksBookingEdit != true,
                  !attendanceMoveReviews.contains(booking.id), !hasPrepaidReview(for: booking.id) else { return nil }
            return (.booking(booking), booking.time)
        case .standing(let visit, let needsNewTime):
            guard !needsNewTime, let time = visit.time,
                  !day.trainerBlocks.contains(where: { $0.overlaps(time) }) else { return nil }
            return (.proposal(visit), time)
        default: return nil
        }
    }

    private func handleMovePress(_ state: UIGestureRecognizer.State, at point: CGPoint, entry: PhoneDay.Entry,
                                 source: (visit: PlannedAttendeesTarget, time: AppointmentTime),
                                 name: String, isRepeating: Bool) {
        if state == .began {
            guard movingVisit == nil, scenePhase == .active, writesEnabled, moveBounds.contains(point),
                  let currentDay, let bounds = practice.calendar.dateInterval(of: .day, for: date),
                  bounds.contains(source.time.start), source.time.start < bounds.end else { return }
            movingVisit = PhoneDayMove(entry: entry, visit: source.visit, original: source.time, name: name,
                                       isRepeating: isRepeating, calendar: practice.calendar, day: bounds,
                                       bounds: moveBounds, origin: point, entries: currentDay.entries)
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            return
        }
        guard var move = movingVisit, move.entryID == entry.id else { return }
        switch state {
        case .changed:
            move.updateLocation(point)
            movingVisit = move
        case .ended:
            movingVisit = nil
            move.updateLocation(point)
            if let target = move.dropTime { moveVisit(move, to: target) }
        case .cancelled, .failed:
            movingVisit = nil
        default: break
        }
    }

    private func scrollWhileMoving(_ entryID: String) async {
        while !Task.isCancelled, var move = movingVisit, move.entryID == entryID {
            if move.scrollAtEdge() { movingVisit = move }
            do { try await Task.sleep(for: .milliseconds(16)) }
            catch { return }
        }
    }

    private func moveVisit(_ move: PhoneDayMove, to time: AppointmentTime) {
        guard writesEnabled, scenePhase == .active,
              let entry = currentDay?.entries.first(where: { $0.id == move.entryID }),
              let source = moveSource(for: entry), source.visit == move.visit,
              source.time == move.original else { return }
        do {
            let preview = switch move.visit {
            case .booking(let booking): try practice.store.previewBookingMove(appointmentID: booking.id, to: time)
            case .proposal(let visit): try practice.store.previewStandingVisitMove(visit, to: time)
            }
            guard preview.changes.first?.originalTime == move.original else { throw BookingError.appointmentChanged }
            if let displaced = preview.changes.dropFirst().first {
                throw ScheduleError.overlap(client: displaced.appointment.displayName)
            }
            if preview.needsReview {
                scheduleSheet = ScheduleSheet(kind: .edit(.visit(move.visit), reviewingMove: preview))
            } else {
                apply(try PhoneStandingChange.saveMove(preview, in: practice.store))
            }
        } catch {
            moveError = error as? BookingError == .appointmentChanged
                ? "The visit changed. Check its time before trying again."
                : PhoneStandingFormatting.error(error)
            reload += 1
        }
    }

    private func setLock(for appointment: Appointment, state: BookingState) {
        guard writesEnabled else { return }
        let lock = state.phase != .confirmed
        do {
            try practice.store.setBookingConfirmation(lock, for: appointment,
                expectedRevisionIDs: state.headIDs.union(state.confirmationIDs)) {
                scheduleHistory?.record($0, title: lock ? "Lock Time" : "Unlock Time")
            }
            didEdit()
        } catch { actionError = true }
    }

    private func cancelVisit(_ request: Cancellation) {
        guard writesEnabled else { return }
        do {
            try practice.store.cancelUnrecordedBooking(request.appointment, expectedRevisionIDs: request.revisions,
                                                       reason: request.fromBlackout ? "Time blocked" : "Cancelled by practice",
                                                       requiringBlackout: request.fromBlackout) {
                scheduleHistory?.record($0, title: "Cancel Visit")
            }
            didEdit()
        } catch { actionError = true }
    }

    private func reverse(_ direction: PhoneScheduleHistory.Direction) {
        do {
            if try scheduleHistory?.perform(direction, in: practice.store) == true { didEdit() }
        } catch {
            actionError = true
            reload += 1
        }
    }

    private func apply(_ change: PhoneStandingChange) {
        switch change.receipt {
        case .booking(let receipt): scheduleHistory?.record(receipt, title: change.title)
        case .standing(let receipt): scheduleHistory?.record(receipt, title: change.title)
        case nil: break
        }
        date = practice.calendar.startOfDay(for: change.date)
        didEdit()
    }

    private func didEdit() {
        reload += 1
        onLocalEdit()
    }

    private func clearSequentialNoShow(_ request: SequentialNoShowClearRequest) {
        do {
            guard writesEnabled else { throw PracticeSyncError.headChanged }
            try request.save(in: practice.store)
            didEdit()
        } catch {
            reload += 1
            clearAttendanceError = true
        }
    }

    private func previousNoteControl(visitID: UUID, note: PreviousSessionNote) -> some View {
        Button {
            previousNote = PreviousNoteSheet(id: visitID, note: note)
        } label: {
            PhoneRowActionIcon(systemName: "clock.arrow.circlepath", tint: .secondary)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Previous Visit Note")
        .accessibilityIdentifier("previous-visit-note-\(visitID.uuidString)")
    }

    private func currentNoteControl(visitID: UUID, request: PhoneSessionNoteRequest) -> some View {
        Button { openNote(request) } label: {
            PhoneRowActionIcon(systemName: "note.text")
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Edit Note")
        .accessibilityIdentifier("visit-note-\(visitID.uuidString)")
    }

    private func attendanceControl(_ visit: DayAttendanceVisit) -> some View {
        DayAttendanceCircle(visit: visit, state: dayAttendance, now: practice.now) {
            guard writesEnabled else { return }
            dayAttendance.press(visit, store: practice.store, now: practice.now) { _ in didEdit() }
        }
    }

    @ViewBuilder
    private func visitActionsMenu<Actions: View>(name: String, time: Range<Date>, visitID: UUID, current: String?,
                                                 noteRequest: PhoneSessionNoteRequest?, correctRoster: (() -> Void)?,
                                                 planVisit: (() -> Void)?, roster: PhoneAttendeeRosterState,
                                                 editVisit: (() -> Void)?, profileID: UUID?, canOpenProfile: Bool,
                                                 links: [ClientReference], @ViewBuilder actions: () -> Actions) -> some View {
        Menu {
            if writesEnabled {
                if let correctRoster {
                    Button("Attendees", action: correctRoster)
                } else if let planVisit {
                    Button(roster.status == .disputed ? "Review Attendee Plan…" : "Attendees…", action: planVisit)
                }
                if let editVisit { Button("Edit Appointment…", action: editVisit) }
            }
            if writesEnabled, let noteRequest {
                Button(current == nil ? "Add Note…" : "Edit Note…") { openNote(noteRequest) }
            }
            if canOpenProfile, let profileID {
                Button("Open Client") { onOpenClient?(profileID, visitID) }
            }
            if !links.isEmpty {
                Menu("Web Links", systemImage: "link") {
                    ForEach(links) { reference in
                        if case .web(let url) = reference.target {
                            if url.scheme?.lowercased() == "https" {
                                Link(reference.label, destination: url)
                            } else {
                                Button(reference.label) { webLinkAddress = url }
                            }
                        }
                    }
                }
            }
            if writesEnabled { actions() }
        } label: {
            PhoneRowActionIcon(systemName: "ellipsis.circle")
        }
        .menuIndicator(.hidden)
        .buttonStyle(.plain)
        .accessibilityLabel("Actions for \(name), \(timeLabel(time))")
        .accessibilityIdentifier("visit-actions-\(visitID.uuidString)")
    }

    private func entryLabel(_ name: String, time: Range<Date>, status: String? = nil,
                            isPaused: Bool = false, isRepeating: Bool = false, isLocked: Bool = false,
                            attendedCount: Int = 0, paymentDue: Bool = false, birthday: String? = nil,
                            titleIcon: String? = nil,
                            showsAttendanceMark: Bool = true, remainingCredit: Int? = nil, singleLine: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                if isRepeating && (isPaused || differentiateWithoutColor) {
                    PhoneCalendarRepeatIcon()
                }
                if let titleIcon { Image(systemName: titleIcon).accessibilityHidden(true) }
                if let birthday { BirthdaySymbol(phrase: birthday).font(.caption) }
                entryTitle(name, isRepeating: isRepeating, isLocked: isLocked,
                           attendedCount: attendedCount, paymentDue: paymentDue,
                           showsAttendanceMark: showsAttendanceMark)
            }
            .font(.headline)
            .foregroundStyle(isPaused ? .secondary : .primary)
            .lineLimit(singleLine ? 1 : nil)
            visitTimeLabel(time, remainingCredit: remainingCredit)
                .monospacedDigit().foregroundStyle(.secondary)
                .lineLimit(singleLine ? 1 : nil)
            if let status {
                Text(status)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private func visitTimeLabel(_ time: Range<Date>, remainingCredit: Int?) -> some View {
        let range = timeLabel(time)
        guard let remainingCredit else { return Text(range).accessibilityLabel(range) }
        let count = phoneSessionCount(remainingCredit)
        let quantity = Text("\(count) left").font(.caption.weight(.semibold))
        let units = remainingCredit == 4 ? "session" : "sessions"
        return Text("\(range) · \(quantity)").accessibilityLabel("\(range), \(count) \(units) remaining")
    }

    private func entryTitle(_ name: String, isRepeating: Bool, isLocked: Bool, attendedCount: Int,
                            paymentDue: Bool, showsAttendanceMark: Bool) -> some View {
        var title = Text(name)
        var spoken = [name]
        if isRepeating { spoken.append(PhoneCalendarRepeatIcon.label) }
        if isLocked {
            title = Text("\(title) \(VisitLockIndicator.inline)")
            spoken.append(VisitLockIndicator.label)
        }
        if attendedCount > 0 {
            if showsAttendanceMark { title = Text("\(title) \(AttendanceIndicator(count: attendedCount).inline)") }
            spoken.append(AttendanceIndicator.label(for: attendedCount))
        }
        if paymentDue {
            title = Text("\(title) \(PaymentDueIndicator.inline)")
            spoken.append(PaymentDueIndicator.label)
        }
        return title.accessibilityLabel(spoken.joined(separator: ", "))
    }

    private func timeLabel(_ span: Range<Date>) -> String {
        var format = Date.FormatStyle(date: .omitted, time: .shortened)
        format.timeZone = practice.store.timeZone
        let nextDay = practice.calendar.startOfDay(for: span.upperBound) != practice.calendar.startOfDay(for: span.lowerBound)
        return nextDay
            ? "\(span.lowerBound.formatted(format)) to midnight"
            : "\(span.lowerBound.formatted(format)) – \(span.upperBound.formatted(format))"
    }

    private func openEditor(at opening: AppointmentTime?) {
        guard writesEnabled, let day = currentDay else { return }
        draft = Draft(day: day.date, opening: opening, clients: day.clients, groups: showsPracticeActions ? day.groups : [])
    }

    private func openNote(_ request: PhoneSessionNoteRequest) {
        guard writesEnabled else { return }
        guard developmentSync else {
            note = NoteSheet(request: request)
            return
        }
        if case .proposal = request.target, showsPracticeActions {
            note = NoteSheet(request: request)
            return
        }
        guard let access = developmentNoteAccess, case .booking = request.target else { return }
        let recovered = try? request.recoveringBookingDraft(in: practice.store)
        guard access.isAvailable() else { return }
        note = NoteSheet(request: recovered?.request ?? request, access: access, recoveredText: recovered?.text)
    }

    private func developmentNoteDraft() throws -> (LocalPracticeDraft, PhoneNoteDraftRecovery)? {
        guard let draft = try practice.store.localDraft(), draft.kind == .sessionNote else { return nil }
        let recovery = try JSONDecoder().decode(PhoneNoteDraftRecovery.self, from: draft.payload)
        guard recovery.slotID == nil else { return nil }
        return (draft, recovery)
    }

    private func restoreDevelopmentNoteDraft() async {
        guard !checkedDevelopmentNoteDraft, note == nil, let access = developmentNoteAccess else { return }
        do {
            guard let (draft, recovery) = try developmentNoteDraft() else {
                checkedDevelopmentNoteDraft = true
                return
            }
            let request = try await recovery.resolve(id: draft.id, in: practice, bookedOnly: true)
            try Task.checkCancellation()
            guard access.isAvailable(), writesEnabled else { return }
            checkedDevelopmentNoteDraft = true
            guard let request, note == nil else { return }
            note = NoteSheet(request: request, access: access, recoveredText: recovery.text)
        } catch {
            // Keep the stored draft for a later verified read.
        }
    }

    private func loadDay(for requestedDate: Date) async {
        let start = PhoneVerificationLoadTiming.begin()
        dayFailed = false
        do {
            let access = soloAttendanceAccess
            let loaded = try await practice.day(on: requestedDate, includesVisitDetails: showsPracticeActions || access != nil)
            let recurringGuests = await loadScopedRecurringGuestVisits(in: loaded)
            let moveReviews = await loadAttendanceMoveReviews(in: loaded)
            let trialActions = await loadSoloAttendanceTrialActions(in: loaded, access: access)
            #if DEBUG || SLOTIT_CUSTOMER_SYNC
            let paymentReviews = await loadPrepaidReviews(in: loaded)
            #endif
            try Task.checkCancellation()
            scopedRecurringGuestVisits = recurringGuests
            attendanceMoveReviews = moveReviews
            soloAttendanceTrialActions = trialActions
            #if DEBUG || SLOTIT_CUSTOMER_SYNC
            prepaidReviews = paymentReviews
            #endif
            if let plans = loaded.attendeePlans { lastAttendeePlans = plans }
            day = loaded
            dayAttendance.refreshed()
            PhoneVerificationLoadTiming.record(.day, since: start)
        } catch is CancellationError {
            return
        } catch {
            if !Task.isCancelled { dayFailed = true }
        }
    }

    private func loadScopedRecurringGuestVisits(in day: PhoneDay) async -> Set<UUID> {
        guard showsScopedRecurringGuests else { return [] }
        let candidates = day.entries.compactMap { entry -> (Appointment, BookingOperation)? in
            guard case .booked(let appointment, let state?) = entry.kind, appointment.group == nil,
                  state.phase == .scheduled, state.overlappingBookingIDs.isEmpty, state.heads.count == 1,
                  let booking = state.heads.first, booking.kind == .create, booking.standingSlotID != nil,
                  booking.predecessors.isEmpty
            else { return nil }
            return (appointment, booking)
        }
        guard !candidates.isEmpty else { return [] }
        return (try? await practice.reader.read { store in
            Set(candidates.compactMap { appointment, booking -> UUID? in
                guard let review = try? store.reviewPlannedAttendees(for: .booking(appointment)),
                      let slot = review.standingStart?.slot, slot.group == nil,
                      let occurrence = slot.visit(on: booking.time.start), occurrence.id == appointment.id,
                      occurrence.civilDate == booking.occurrenceDate, occurrence.time == appointment.time,
                      review.oneTimeDropIns.isEmpty, review.away.isEmpty
                else { return nil }
                let guests = review.recurringDropIns
                return guests.count == 1 && guests.first?.person == .guest ? appointment.id : nil
            })
        }) ?? []
    }

    private func hasPrepaidReview(for id: UUID) -> Bool {
        #if DEBUG || SLOTIT_CUSTOMER_SYNC
        activePrepaidReviewScope != nil && prepaidReviews.contains(id)
        #else
        false
        #endif
    }

    #if DEBUG || SLOTIT_CUSTOMER_SYNC
    private func loadPrepaidReviews(in day: PhoneDay) async -> Set<UUID> {
        guard let scope = activePrepaidReviewScope else { return [] }
        let candidates = day.entries.compactMap { entry -> PhonePrepaidReviewScope.Candidate? in
            switch entry.kind {
            case .booked(let booking, let state?):
                if developmentSync {
                    guard let attendance = day.attendance?.solo[booking.id],
                          attendance.hasLedgerConflict || attendance.hasPendingOutcome ||
                              attendance.decision?.packagePayment?.purchaseID != nil else { return nil }
                }
                return PhonePrepaidReviewScope.Candidate(state)
            case .hold(let state, _):
                return PhonePrepaidReviewScope.Candidate(state)
            default:
                return nil
            }
        }
        return (try? await practice.reader.read { try scope.affectedVisits(candidates, in: $0) }) ?? []
    }
    #endif

    private func loadSoloAttendanceTrialActions(in day: PhoneDay, access: SoloAttendanceTrialAccess?) async
        -> [UUID: SoloAttendanceTrialAccess.Action] {
        guard let access else { return [:] }
        let ids = Set(day.entries.compactMap { entry -> UUID? in
            guard case .booked(let booking, let state) = entry.kind, booking.group == nil,
                  state?.phase == .scheduled, AttendanceKind.attended.canRecord(for: booking.time, at: practice.now)
            else { return nil }
            return booking.id
        })
        guard !ids.isEmpty else { return [:] }
        let includesRecording = soloAttendanceTrial.isScoped
        return (try? await practice.reader.read { SoloAttendanceTrialAccess.actions(for: ids, in: $0, binding: access.binding,
            includesFirstSoloPrepaidAttendance: access.includesFirstSoloPrepaidAttendance,
            includesSequentialNoShowClear: access.includesSequentialNoShowClear, includesRecording: includesRecording) }) ?? [:]
    }

    private func loadAttendanceMoveReviews(in day: PhoneDay) async -> Set<UUID> {
        guard offersAttendanceMoveReview, let access = attendanceMoveTrialAccess else { return [] }
        let includesScopedReview = access.includesScopedReview
        let ids = Set(day.entries.compactMap { entry -> UUID? in
            guard case .booked(let booking, let state) = entry.kind, state?.canEdit == true
            else { return nil }
            return booking.id
        })
        return (try? await practice.reader.read {
            try AttendanceMoveConflictReview.affectedVisits(ids, includesScopedReview: includesScopedReview, in: $0)
        }) ?? []
    }
}

struct PhoneRowActionIcon: View {
    static let width: CGFloat = 44
    let systemName: String
    var tint: Color = .accentColor

    var body: some View {
        Image(systemName: systemName)
            .font(.body)
            .foregroundStyle(tint)
            .frame(width: Self.width, height: Self.width)
            .contentShape(Rectangle())
    }
}
