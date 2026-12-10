import SlotItDomain
import SlotItStore
import SwiftUI

private struct PhoneClientSyncNowKey: EnvironmentKey {
    static let defaultValue: (@MainActor () async -> Void)? = nil
}

extension EnvironmentValues {
    @Entry var phoneConnectedHistoryCanWrite: (() -> Bool)?

    var phoneClientSyncNow: (@MainActor () async -> Void)? {
        get { self[PhoneClientSyncNowKey.self] }
        set { self[PhoneClientSyncNowKey.self] = newValue }
    }
}

struct PhoneClientHistoryView: View {
    let practice: PhonePractice
    let client: Client
    let canEditVisits: Bool
    @Bindable var reading: ReadingPosition
    let onBookingEdit: (BookingEditReceipt) -> Void
    let onPurchaseEdit: (PhonePurchaseEditReceipt) -> Void
    let didChangeAttention: () -> Void

    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var textSize
    @Environment(\.phoneClientSyncNow) private var syncNow
    @Environment(\.phoneWorkspaceRevision) private var workspaceRevision
    @Environment(\.phoneWorkspaceNavigation) private var navigation
    @Environment(\.phoneConnectedHistoryCanWrite) private var connectedCanWrite
    @Environment(\.sessionNoteComparisonAccess) private var noteAccess
    @Environment(\.tracksPayments) private var tracksPayments
    @State private var hasBillingHistory = false
    @State private var showsBillingHistory = false
    private var showsBilling: Bool { tracksPayments || showsBillingHistory }
    @State private var returnRows: [UUID] = []
    @State private var noteEdit: NoteEdit?
    @State private var deletion: Deletion?
    @State private var deletionFailed = false
    private var filter: Filter { reading.filter }
    private var search: String { reading.search }
    @State private var visits: [SessionVisit]?
    @State private var laterRepeats: [SessionVisit] = []
    @State private var standingSlots: [StandingSlot] = []
    @State private var balance: SessionBalance?
    @State private var loadFailed = false
    @State private var daysAhead = PracticeStore.sessionProjectionDays
    @State private var refresh = 0
    @State private var sleepRequest: SleepRequest?
    @State private var visitNote: VisitNote?
    @State private var chargeDetails: HistoryChargeDetails?
    @State private var reviewRequest: ReviewRequest?
    @State private var visitReview: VisitReview?
    @State private var roster: Appointment?
    @State private var reviewAvailability = ReviewAvailability()
    @State private var loadedRequest: Request?
    @State private var reviewMessage: String?
    @State private var actionMessage: String?
    @State private var restoreFailed = false

    @MainActor
    @Observable
    final class ReadingPosition {
        var filter: Filter
        var search = ""

        init(needsAttention: Bool) {
            filter = needsAttention ? .attention : .history
        }
    }

    enum Filter: String, CaseIterable {
        case history = "History"
        case scheduled = "Scheduled"
        case attention = "Needs Attention"
        case removed = "Skipped and Cancelled"
        case all = "All Sessions"

        var emptyTitle: String {
            switch self {
            case .history: "No attended sessions"
            case .scheduled: "No scheduled sessions"
            case .attention: "No sessions need attention"
            case .removed: "No skipped, cancelled, or missed sessions"
            case .all: "No sessions"
            }
        }

        var includesRepeats: Bool { self != .history && self != .removed }
    }

    private struct Request: Equatable {
        var workspaceRevision: Int
        var refresh: Int
        var daysAhead: Int
        var searchDay: Date?
        var showsBilling: Bool
    }

    private struct SleepRequest: Identifiable {
        let visit: SessionVisit
        let issue: SessionAttention
        var id: UUID { visit.id }
    }

    private struct VisitNote: Identifiable {
        let id: UUID
        let text: String
    }

    private struct NoteEdit: Identifiable {
        let request: PhoneSessionNoteRequest
        let recoveredText: String?
        let developmentAccess: SessionNoteComparisonAccess?
        var id: UUID { request.id }
    }

    private struct Deletion: Sendable {
        let appointment: Appointment
        let revisionIDs: Set<UUID>
    }

    private var writesEnabled: Bool {
        canEditVisits && (connectedCanWrite?() ?? true)
    }

    private var canEditNotes: Bool {
        writesEnabled && (connectedCanWrite == nil ||
            (noteAccess?.allowsEdits == true && noteAccess?.isAvailable() == true))
    }

    private struct ReviewAvailability: Sendable {
        var attendeePlans: Set<UUID> = []
        var attendance: Set<UUID> = []
        var groupPayments: Set<UUID> = []
    }

    private struct ReviewRequest: Identifiable, Sendable {
        enum Kind: Sendable { case recordAttendance, note, delete, payment, booking, attendeePlan, attendance }

        let id = UUID()
        let kind: Kind
        let visit: SessionVisit
        let history: Request
    }

    private enum VisitReview: Identifiable, Sendable {
        case soloAttendance(Appointment)
        case groupAttendance(Appointment)
        case payment(Appointment)
        case groupPayment(Appointment)
        case booking(UUID)
        case attendeePlan(PlannedAttendeesTarget)
        case attendance(UUID)

        var id: String {
            switch self {
            case .soloAttendance(let visit): "record-solo-\(visit.id)"
            case .groupAttendance(let visit): "record-group-\(visit.id)"
            case .payment(let visit): "payment-\(visit.id)"
            case .groupPayment(let visit): "group-payment-\(visit.id)"
            case .booking(let id): "booking-\(id)"
            case .attendeePlan(let target): "roster-\(target.id)"
            case .attendance(let id): "attendance-\(id)"
            }
        }
    }

    var body: some View {
        ScrollViewReader { scroll in
            TimelineView(.everyMinute) { _ in
                historyList(asOf: practice.now)
            }
            .onChange(of: navigation?.page) { restoreReadingPosition(scroll) }
            .onChange(of: loadedRequest) { restoreReadingPosition(scroll) }
        }
        .navigationTitle("History")
        .phoneWorkspaceMenu()
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $reading.search, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search sessions")
        .task(id: request) { await load(request) }
        .task(id: reviewRequest?.id) {
            if let reviewRequest { await openReview(reviewRequest) }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { refresh += 1 }
        }
        .refreshable {
            await syncNow?()
            await load(request)
        }
        .sheet(item: $sleepRequest) { request in
            PhoneAttentionWakeDate(calendar: practice.calendar, now: practice.now) { date in
                try saveAttention(request.issue, on: request.visit, sleepUntil: date)
            }
        }
        .sheet(item: $visitNote) { note in
            NavigationStack {
                ScrollView {
                    Text(note.text).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding()
                }
                .navigationTitle("Visit Note")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { visitNote = nil }
                    }
                }
            }
        }
        .sheet(item: $visitReview) { review in
            reviewSheet(review)
        }
        .sheet(item: $roster) { appointment in
            AttendanceRosterEditor(store: practice.store, appointment: appointment) { reviewSaved() }
        }
        .sheet(item: $chargeDetails) { $0 }
        .sheet(item: $noteEdit) { edit in
            PhoneSessionNoteEditor(practice: practice, request: edit.request, recoveredText: edit.recoveredText,
                                   developmentAccess: edit.developmentAccess, didSave: reviewSaved)
        }
        .alert("Delete this visit?", isPresented: Binding(
            get: { deletion != nil }, set: { if !$0 { deletion = nil } }
        ), presenting: deletion) { request in
            Button("Delete This Visit", role: .destructive) { deleteVisit(request) }
            Button("Keep Visit", role: .cancel) {}
        } message: { request in
            Text("\(request.appointment.displayName)’s visit will appear under Skipped and Cancelled. Their session balance stays the same.")
        }
        .alert("Couldn’t delete the visit", isPresented: $deletionFailed) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("The visit may have changed. Check the updated session and try again.")
        }
        .alert("Couldn’t restore the visit", isPresented: $restoreFailed) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("The visit may have changed. Check the updated session and try again.")
        }
        .alert("Couldn’t open visit action", isPresented: Binding(
            get: { reviewMessage != nil }, set: { if !$0 { reviewMessage = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(reviewMessage ?? "")
        }
        .alert("Couldn’t update attention", isPresented: Binding(
            get: { actionMessage != nil }, set: { if !$0 { actionMessage = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(actionMessage ?? "")
        }
    }

    private var format: Date.FormatStyle {
        Date.FormatStyle(calendar: practice.calendar, timeZone: practice.calendar.timeZone)
    }

    private var request: Request {
        Request(workspaceRevision: workspaceRevision, refresh: refresh, daysAhead: filter.includesRepeats ? daysAhead : 0,
                searchDay: filter.includesRepeats ? searchDay : nil, showsBilling: showsBilling)
    }

    private var searchDay: Date? {
        if let match = search.firstMatch(of: /[0-9]{4}-[0-9]{2}-[0-9]{2}/),
           let day = try? AppointmentTime(civilDate: String(match.output), minuteOfDay: 720,
                                          zone: practice.calendar.timeZone, duration: 1) {
            return practice.calendar.startOfDay(for: day.start)
        }
        if let match = search.firstMatch(of: /[0-9]{1,2}\/[0-9]{1,2}\/[0-9]{2,4}/),
           let date = try? Date(String(match.output), strategy: format.year(.defaultDigits).month(.defaultDigits).day()) {
            return practice.calendar.startOfDay(for: date)
        }
        return nil
    }

    private var filterPicker: some View {
        Picker("Show sessions", selection: $reading.filter) {
            ForEach(Filter.allCases, id: \.self) { Text($0.rawValue).tag($0) }
        }
    }

    private var filterControl: some View {
        Group {
            if textSize.isAccessibilitySize {
                Menu {
                    filterPicker.pickerStyle(.inline).labelsHidden()
                } label: {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Show sessions").foregroundStyle(.primary)
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(filter.rawValue)
                                .lineLimit(nil)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.callout.weight(.medium))
                                .accessibilityHidden(true)
                        }
                        .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .menuIndicator(.hidden)
                .accessibilityLabel("Show sessions")
                .accessibilityValue(filter.rawValue)
            } else {
                filterPicker
            }
        }
        .accessibilityIdentifier("session-log-filter")
    }

    private func historyList(asOf now: Date) -> some View {
        List {
            Section {
                filterControl
                if showsBilling, let balance {
                    LabeledContent("Sessions left", value: phoneSessionCount(balance.remainingQuarterUnits))
                }
                if !tracksPayments && hasBillingHistory {
                    Toggle("Billing history", isOn: $showsBillingHistory)
                }
            } header: {
                Text(client.name)
            }
            if loadFailed {
                Section {
                    Text("Couldn’t load sessions.").foregroundStyle(.secondary)
                    Button("Try Again") { refresh += 1 }
                }
            }
            if let visits {
                let shown = visible(visits, asOf: now)
                if shown.isEmpty && !loadFailed {
                    let title = search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? filter.emptyTitle : "No matching sessions"
                    ContentUnavailableView(title, systemImage: "clock")
                }
                ForEach(shown) { visit in
                    visitRow(visit, asOf: now)
                        .id(visit.id)
                }
                if showsLaterRepeats(asOf: now) {
                    Button("Show Later Repeats") { daysAhead += PracticeStore.sessionProjectionDays }
                }
            } else if !loadFailed {
                ProgressView("Loading sessions")
            }
        }
    }

    private func visitRow(_ visit: SessionVisit, asOf now: Date) -> some View {
        let date = visit.time.start.formatted(format.weekday(.abbreviated).month(.abbreviated).day().year())
        let time = visit.time.start.formatted(format.hour().minute())
        return HStack(spacing: 8) {
            Button {
                showInCalendar(visit)
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    visitDate(date, for: visit, asOf: now)
                    visitTiming(time, for: visit, asOf: now)
                    if let name = visit.groupName {
                        if visit.attendedDropIns > 0 {
                            Text("\(name) +\(visit.attendedDropIns)")
                                .accessibilityLabel("\(name), \(visit.attendedDropIns) attended drop-ins")
                        } else {
                            Text(name)
                        }
                    }
                    ForEach(statusLabels(for: visit, asOf: now, includesIndicators: false), id: \.self) { status in
                        Text(status).foregroundStyle(.secondary)
                    }
                }
                .font(.subheadline)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .combine)
            .accessibilityHint("Shows the visit in Calendar")
            .accessibilityIdentifier("history-visit-\(visit.id.uuidString)")
            HStack(spacing: 0) {
                if let text = visit.note?.text {
                    Button {
                        visitNote = VisitNote(id: visit.id, text: text)
                    } label: {
                        PhoneRowActionIcon(systemName: "note.text")
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Read Note for \(date), \(time)")
                    .accessibilityIdentifier("history-visit-note-\(visit.id.uuidString)")
                }
                if let details = chargeDetails(for: visit, asOf: now) {
                    Button {
                        chargeDetails = details
                    } label: {
                        PhoneRowActionIcon(systemName: "dollarsign")
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Charge Details")
                    .accessibilityIdentifier("history-charge-\(visit.id.uuidString)")
                }
                if showsActionMenu(visit, asOf: now) {
                    Menu {
                        attendanceAction(visit, asOf: now)
                        paymentAction(visit)
                        conflictActions(visit)
                        restoreAction(visit)
                        deleteAction(visit)
                        noteAction(visit)
                        if filter == .attention || filter == .all {
                            attentionActions(visit, asOf: now)
                        }
                    } label: {
                        PhoneRowActionIcon(systemName: "ellipsis.circle")
                    }
                    .menuIndicator(.hidden)
                    .buttonStyle(.plain)
                    .accessibilityLabel("Actions for \(date), \(time)")
                    .accessibilityIdentifier("history-visit-actions-\(visit.id.uuidString)")
                }
            }
        }
    }

    private func visitDate(_ date: String, for visit: SessionVisit, asOf now: Date) -> some View {
        var title = Text(verbatim: date)
        var spoken = [date]
        if visit.isRepeating && visit.outcome == nil && !visit.wasRemoved {
            title = Text("\(title) \(PhoneCalendarRepeatIcon.inline(for: colorScheme))")
            spoken.append(PhoneCalendarRepeatIcon.label)
        }
        if VisitLockIndicator.showsInHistory(for: visit, at: now) {
            title = Text("\(title) \(VisitLockIndicator.inline)")
            spoken.append(VisitLockIndicator.label)
        }
        return title.font(.headline).accessibilityLabel(spoken.joined(separator: ", "))
    }

    private func visitTiming(_ time: String, for visit: SessionVisit, asOf now: Date) -> some View {
        let timing = "\(time) · \(visit.time.duration) min"
        var title = Text(verbatim: timing).foregroundColor(.secondary)
        var spoken = [timing]
        if showsBilling, !visit.charges.isEmpty {
            let units = visit.charges.reduce(0) { $0 + $1.quarterUnits }
            let count = phoneSessionCount(units)
            let amount = units == 4 ? "\(count) session" : "\(count) sessions"
            title = Text("\(title) · \(Text(verbatim: amount).foregroundColor(.secondary))")
            spoken.append("Charged \(amount)")
        }
        if PaymentDueIndicator.isDue(for: visit, at: now) {
            title = Text("\(title) \(PaymentDueIndicator.inline)")
            spoken.append(PaymentDueIndicator.label)
        }
        return title.accessibilityLabel(spoken.joined(separator: ", "))
    }

    private func chargeDetails(for visit: SessionVisit, asOf now: Date) -> HistoryChargeDetails? {
        guard showsBilling else { return nil }
        let expected = categories(of: visit, asOf: now).contains(.scheduled)
        let charges = expected ? visit.expectedCharges : visit.charges
        guard !charges.isEmpty else { return nil }
        return HistoryChargeDetails(visit: visit, expected: expected)
    }

    @ViewBuilder
    private func attendanceAction(_ visit: SessionVisit, asOf now: Date) -> some View {
        if offersAttendance(visit, asOf: now) {
            Button("Attendees") {
                if let appointment = try? practice.store.appointments().first(where: { $0.id == visit.id }) {
                    roster = appointment
                }
            }
        }
    }

    private func showsActionMenu(_ visit: SessionVisit, asOf now: Date) -> Bool {
        guard writesEnabled else { return false }
        return offersAttendance(visit, asOf: now) || offersPayment(visit) || offersConflictReview(visit)
            || restoreOffer(visit) != nil || offersDelete(visit) || offersNote(visit)
            || offersAttention(visit, asOf: now)
    }

    private func offersPayment(_ visit: SessionVisit) -> Bool {
        guard loadedRequest == request, !loadFailed, case .booking(let booking) = visit.source,
              booking.canEdit, booking.overlappingBookingIDs.isEmpty else { return false }
        return reviewAvailability.groupPayments.contains(visit.id) ||
            (visit.outcome == .attended && (visit.issues.contains(.needsPayment) || visit.issues.contains(.overage)))
    }

    private func offersConflictReview(_ visit: SessionVisit) -> Bool {
        guard loadedRequest == request, !loadFailed else { return false }
        if case .booking(let booking) = visit.source {
            if booking.phase == .conflict || !booking.overlappingBookingIDs.isEmpty { return true }
            if reviewAvailability.attendance.contains(visit.id) { return true }
        }
        return reviewAvailability.attendeePlans.contains(visit.id) && canReviewAttendeePlan(visit)
    }

    private func offersDelete(_ visit: SessionVisit) -> Bool {
        guard loadedRequest == request, !loadFailed,
              case .booking(let booking) = visit.source, booking.canEdit,
              booking.overlappingBookingIDs.isEmpty, booking.time != nil,
              visit.outcome == nil, visit.blackouts.isEmpty, !visit.issues.contains(.attendanceReview) else { return false }
        return true
    }

    private func offersNote(_ visit: SessionVisit) -> Bool {
        guard loadedRequest == request, !loadFailed, canEditNotes,
              case .booking(let booking) = visit.source, booking.canEdit,
              booking.overlappingBookingIDs.isEmpty, booking.time != nil else { return false }
        return true
    }

    private func offersAttention(_ visit: SessionVisit, asOf now: Date) -> Bool {
        guard filter == .attention || filter == .all else { return false }
        return visit.attentionIssues(at: now).contains { $0.kind.canSleep }
    }

    @ViewBuilder
    private func paymentAction(_ visit: SessionVisit) -> some View {
        if offersPayment(visit) {
            reviewButton("Review Payment", kind: .payment, visit: visit)
        }
    }

    @ViewBuilder
    private func conflictActions(_ visit: SessionVisit) -> some View {
        if offersConflictReview(visit) {
            if case .booking(let booking) = visit.source {
                if booking.phase == .conflict || !booking.overlappingBookingIDs.isEmpty {
                    reviewButton("Review Booking Conflict", kind: .booking, visit: visit)
                }
                if reviewAvailability.attendance.contains(visit.id) {
                    reviewButton("Review Attendance Conflict", kind: .attendance, visit: visit)
                }
            }
            if reviewAvailability.attendeePlans.contains(visit.id), canReviewAttendeePlan(visit) {
                reviewButton("Review Attendee Plan Conflict", kind: .attendeePlan, visit: visit)
            }
        }
    }

    @ViewBuilder
    private func restoreAction(_ visit: SessionVisit) -> some View {
        if let offer = restoreOffer(visit) {
            switch offer {
            case .visit(let skip, let heads):
                Button("Restore Visit") { restoreSkippedVisit(skip, expectedHeads: heads) }
            case .booking(let booking, let head):
                Button("Restore Booking") { restoreCancelledBooking(booking, head: head) }
            }
        }
    }

    @ViewBuilder
    private func deleteAction(_ visit: SessionVisit) -> some View {
        if offersDelete(visit) {
            Button("Delete Visit…", role: .destructive) {
                requestReview(.delete, visit: visit)
            }
            .disabled(reviewRequest != nil)
        }
    }

    @ViewBuilder
    private func noteAction(_ visit: SessionVisit) -> some View {
        if offersNote(visit) {
            reviewButton(visit.note?.text == nil ? "Add Note…" : "Edit Note…", kind: .note, visit: visit)
        }
    }

    private func offersAttendance(_ visit: SessionVisit, asOf now: Date) -> Bool {
        guard loadedRequest == request, !loadFailed,
              case .booking(let booking) = visit.source, booking.canEdit,
              booking.overlappingBookingIDs.isEmpty, booking.time != nil,
              !Self.blockedForAttendance(visit),
              !reviewAvailability.attendeePlans.contains(visit.id) else { return false }
        if visit.outcome == .attended || visit.outcome == .noShow { return true }
        return visit.attentionIssues(at: now).contains { $0.kind == .needsAttendance }
    }

    private nonisolated static func blockedForAttendance(_ visit: SessionVisit) -> Bool {
        !visit.blackouts.isEmpty || visit.issues.contains(.attendanceReview) || visit.issues.contains(.bookingConflict)
    }

    private func canReviewAttendeePlan(_ visit: SessionVisit) -> Bool {
        switch visit.source {
        case .booking(let booking): booking.canEdit && booking.time != nil
        case .proposal(let standing): standing.time != nil
        }
    }

    private func reviewButton(_ title: String, kind: ReviewRequest.Kind, visit: SessionVisit) -> some View {
        Button(title) { requestReview(kind, visit: visit) }
            .disabled(reviewRequest != nil)
    }

    private func requestReview(_ kind: ReviewRequest.Kind, visit: SessionVisit) {
        guard writesEnabled, reviewRequest == nil, loadedRequest == request, !loadFailed else { return }
        reviewRequest = ReviewRequest(kind: kind, visit: visit, history: request)
    }

    @ViewBuilder
    private func reviewSheet(_ review: VisitReview) -> some View {
        switch review {
        case .soloAttendance(let visit):
            PhoneSoloAttendanceEditor(practice: practice, appointment: visit, presentationTitle: "Attendance",
                                      writesEnabled: { writesEnabled }, didSave: reviewSaved)
        case .groupAttendance(let visit):
            PhoneGroupAttendanceEditor(practice: practice, target: .booking(visit), presentationTitle: "Attendance",
                                       writesEnabled: { writesEnabled }, didSave: reviewSaved)
        case .payment(let appointment):
            PhonePaymentReview(practice: practice, appointment: appointment, onPurchaseEdit: onPurchaseEdit, didSave: reviewSaved)
        case .groupPayment(let appointment):
            PhoneGroupAttendanceEditor(practice: practice, target: .booking(appointment), didSave: reviewSaved)
        case .booking(let id):
            BookingConflictReview(store: practice.store, reader: practice.reader, bookingID: id, onResolved: reviewSaved)
        case .attendeePlan(let target):
            PlannedAttendeeConflictReview(store: practice.store, reader: practice.reader, target: target, onResolved: reviewSaved)
        case .attendance(let id):
            SoloAttendanceConflictReview(store: practice.store, reader: practice.reader, bookingID: id, onResolved: reviewSaved)
        }
    }

    private func reviewSaved() {
        refresh += 1
        didChangeAttention()
    }

    private enum PreparedAction: Sendable {
        case review(VisitReview)
        case note(PhoneSessionNoteRequest)
        case delete(Deletion)
    }

    private func openReview(_ selected: ReviewRequest) async {
        defer {
            if reviewRequest?.id == selected.id { reviewRequest = nil }
        }
        do {
            let clientID = client.id
            let now = practice.now
            let current = try await practice.reader.read {
                try Self.prepareReview(selected, clientID: clientID, asOf: now, in: $0)
            }
            guard !Task.isCancelled, writesEnabled, selected.history == request,
                  reviewRequest?.id == selected.id else { return }
            guard let current else {
                reviewMessage = "This visit changed. Check the updated session and try again."
                refresh += 1
                return
            }
            switch current {
            case .review(let review): visitReview = review
            case .note(let note):
                guard canEditNotes else { return }
                let recovered = try note.recoveringBookingDraft(in: practice.store)
                noteEdit = NoteEdit(request: recovered.request, recoveredText: recovered.text, developmentAccess: noteAccess)
            case .delete(let request): deletion = request
            }
        } catch {
            guard !Task.isCancelled, selected.history == request, reviewRequest?.id == selected.id else { return }
            if selected.kind == .payment {
                reviewMessage = phonePaymentError(error)
            } else {
                reviewMessage = "SlotIt couldn’t check the latest visit records. Try again."
            }
            refresh += 1
        }
    }

    private nonisolated static func prepareReview(_ selected: ReviewRequest, clientID: UUID, asOf now: Date,
                                                   in store: PracticeStore) throws -> PreparedAction? {
        let visit = selected.visit
        let booking = try store.bookingStates().first { $0.id == visit.id }
        if case .booking(let expected) = visit.source, booking != expected { return nil }
        switch selected.kind {
        case .note:
            guard let booking, booking.canEdit, booking.overlappingBookingIDs.isEmpty,
                  let appointment = try currentAppointment(for: booking, in: store) else { return nil }
            return .note(PhoneSessionNoteRequest(target: .booking(visit.id), name: appointment.displayName,
                                                time: appointment.time, note: visit.note))
        case .recordAttendance, .delete:
            guard let booking, booking.canEdit, booking.overlappingBookingIDs.isEmpty,
                  let current = try store.sessionVisits(for: clientID, projecting: []).first(where: { $0.id == visit.id }),
                  !blockedForAttendance(current),
                  let appointment = try currentAppointment(for: booking, in: store) else { return nil }
            if selected.kind == .delete {
                guard current.outcome == nil else { return nil }
                return .delete(Deletion(appointment: appointment, revisionIDs: booking.headIDs.union(booking.confirmationIDs)))
            }
            if current.outcome != .attended && current.outcome != .noShow,
               !current.attentionIssues(at: now).contains(where: { $0.kind == .needsAttendance }) { return nil }
            let plans = try store.dayAttendeePlans()
            guard !plans.conflicts.contains(visit.id) else { return nil }
            if appointment.group != nil || plans.away[visit.id]?.isEmpty == false ||
                plans.dropIns[visit.id]?.isEmpty == false {
                return .review(.groupAttendance(appointment))
            }
            return .review(.soloAttendance(appointment))
        case .payment:
            guard let booking, let appointment = try currentAppointment(for: booking, in: store) else { return nil }
            if visit.issues.contains(.attendanceReview),
               try store.groupAttendanceReviews()[visit.id]?.requiresPaymentChoice == true {
                return .review(.groupPayment(appointment))
            }
            guard try store.reviewVisitPayment(for: appointment).contains(where: { $0.status == .needsPayment || $0.status == .overage })
            else { return nil }
            return .review(.payment(appointment))
        case .booking:
            guard let booking, booking.phase == .conflict || !booking.overlappingBookingIDs.isEmpty else { return nil }
            return .review(.booking(visit.id))
        case .attendeePlan:
            guard try store.dayAttendeePlans().conflicts.contains(visit.id) else { return nil }
            switch visit.source {
            case .booking:
                guard let booking, let appointment = try currentAppointment(for: booking, in: store) else { return nil }
                return .review(.attendeePlan(.booking(appointment)))
            case .proposal(let proposal):
                guard booking == nil, let date = proposal.time?.start,
                      try store.standingSlots().first(where: { $0.id == proposal.slot.id })?.visit(on: date) == proposal else { return nil }
                return .review(.attendeePlan(.proposal(proposal)))
            }
        case .attendance:
            guard let booking, booking.group == nil else { return nil }
            let attendance = try store.attendanceReview(appointmentID: visit.id)
            guard attendance.hasLedgerConflict || attendance.hasPendingOutcome else { return nil }
            return .review(.attendance(visit.id))
        }
    }

    private func deleteVisit(_ request: Deletion) {
        guard writesEnabled else { return }
        do {
            try practice.store.cancelUnrecordedBooking(request.appointment, expectedRevisionIDs: request.revisionIDs,
                                                       reason: "Removed from calendar", recording: onBookingEdit)
            reviewSaved()
        } catch {
            refresh += 1
            deletionFailed = true
        }
    }

    private enum RestoreOffer {
        case visit(StandingVisit, Set<UUID>)
        case booking(BookingState, BookingOperation)
    }

    private static let unrestorableCancellationReasons: Set<String> = [
        "Repeating schedule ended", "Weekly appointment deleted", "Group disbanded"
    ]

    private func restoreOffer(_ visit: SessionVisit) -> RestoreOffer? {
        guard loadedRequest == request, !loadFailed,
              case .booking(let booking) = visit.source, booking.phase == .cancelled else { return nil }
        if booking.canRestoreStandingProposal, let skip = restorableSkip(booking) {
            return .visit(skip, booking.headIDs)
        }
        guard !booking.canRestoreStandingProposal, visit.outcome == nil, let head = booking.heads.first,
              !Self.unrestorableCancellationReasons.contains(head.reason ?? "") else { return nil }
        return .booking(booking, head)
    }

    private func restorableSkip(_ booking: BookingState) -> StandingVisit? {
        guard let slotID = booking.heads.first?.standingSlotID,
              let origin = standingSlots.first(where: { $0.id == slotID }),
              let date = booking.heads.first?.occurrenceDate.flatMap(civilDay) else { return nil }
        let cycle = origin.cycleIndex(on: date)
        return standingSlots.lazy.filter { $0.seriesID == origin.seriesID }.compactMap { slot in
            slot.occurrence(inCycle: cycle).flatMap { slot.visit(on: $0) }
        }.first { visit in
            visit.id == booking.id && visit.slot.isActive(on: visit.civilDate) &&
                visit.slot.group?.id == booking.group?.id
        }
    }

    private func civilDay(_ date: String) -> Date? {
        (try? AppointmentTime(civilDate: date, minuteOfDay: 720, zone: practice.store.timeZone, duration: 1))
            .map { practice.calendar.startOfDay(for: $0.start) }
    }

    private func restoreSkippedVisit(_ visit: StandingVisit, expectedHeads: Set<UUID>) {
        guard writesEnabled else { return }
        do {
            try practice.store.restoreSkippedStandingVisit(visit, expectedHeads: expectedHeads, recording: onBookingEdit)
            reviewSaved()
        } catch {
            refresh += 1
            restoreFailed = true
        }
    }

    private func restoreCancelledBooking(_ booking: BookingState, head: BookingOperation) {
        guard writesEnabled else { return }
        do {
            guard let host = try practice.store.clients().first(where: { $0.id == booking.clientID }) else {
                throw BookingError.appointmentChanged
            }
            let appointment = Appointment(id: booking.id, client: host, time: head.time, group: head.group)
            if head.standingSlotID != nil {
                try practice.store.restoreCancelledStandingBooking(appointment, expectedHeads: booking.headIDs,
                                                                   recording: onBookingEdit)
            } else {
                try practice.store.restoreCancelledOneOff(appointment, expectedHeads: booking.headIDs,
                                                          recording: onBookingEdit)
            }
            reviewSaved()
        } catch {
            refresh += 1
            restoreFailed = true
        }
    }

    private nonisolated static func currentAppointment(for booking: BookingState, in store: PracticeStore) throws -> Appointment? {
        try store.appointments().first {
            $0.id == booking.id && $0.time == booking.time && $0.client.id == booking.clientID && $0.group == booking.group
        }
    }

    @ViewBuilder
    private func attentionActions(_ visit: SessionVisit, asOf now: Date) -> some View {
        let issues = visit.attentionIssues(at: now).filter { $0.kind.canSleep }
        ForEach(issues, id: \.kind) { issue in
            let title = phoneAttentionTitle(issue.kind)
            if issue.isSleeping(at: now) {
                Button(issues.count == 1 ? "Wake Now" : "Wake \(title)") {
                    do { try saveAttention(issue, on: visit, sleepUntil: nil) }
                    catch { actionMessage = phoneAttentionError(error) }
                }
            } else {
                Button(issues.count == 1 ? "Sleep Until…" : "Sleep \(title)…") {
                    sleepRequest = SleepRequest(visit: visit, issue: issue)
                }
            }
        }
    }

    private func statusLabels(for visit: SessionVisit, asOf now: Date, includesIndicators: Bool = true) -> [String] {
        let issues = visit.attentionIssues(at: now)
        var labels = issues.compactMap { issue -> String? in
            if issue.isSleeping(at: now) {
                guard filter == .all, let wake = issue.sleepUntil else { return nil }
                let date = wake.formatted(format.month(.abbreviated).day().year())
                return "\(phoneAttentionTitle(issue.kind)) sleeps until \(date)"
            }
            return issue.kind == .needsPayment && !includesIndicators ? nil : phoneAttentionTitle(issue.kind)
        }
        if !visit.blackouts.isEmpty { labels.append("Paused by blackout") }
        if visit.outcome == .noShow {
            labels.append("No-show")
        } else if visit.wasRemoved {
            if case .booking(let booking) = visit.source, booking.canRestoreStandingProposal {
                labels.append("Skipped")
            } else {
                labels.append("Cancelled")
            }
        }
        if includesIndicators && VisitLockIndicator.showsInHistory(for: visit, at: now) {
            labels.append(VisitLockIndicator.label)
        }
        return labels
    }

    private func showsLaterRepeats(asOf now: Date) -> Bool {
        guard filter == .scheduled || filter == .all else { return false }
        return !visible(laterRepeats, asOf: now).isEmpty
    }

    private func categories(of visit: SessionVisit, asOf now: Date) -> Set<Filter> {
        if case .proposal = visit.source, visit.time.end <= now { return [] }
        var matches: Set<Filter> = [.all]
        if visit.attended { matches.insert(.history) }
        if visit.wasRemoved && visit.isParticipant { matches.insert(.removed) }
        let attention = visit.attentionIssues(at: now)
        if visit.isParticipant && visit.outcome == nil && !visit.wasRemoved && visit.time.end > now &&
            visit.blackouts.isEmpty && !attention.contains(where: { $0.kind == .bookingConflict || $0.kind == .needsNewTime }) {
            matches.insert(.scheduled)
        }
        if attention.contains(where: { !$0.isSleeping(at: now) }) { matches.insert(.attention) }
        return matches
    }

    private func visible(_ visits: [SessionVisit], asOf now: Date) -> [SessionVisit] {
        let words = search.split(whereSeparator: { $0.isWhitespace || $0 == "," })
        return visits.filter { visit in
            let groups = categories(of: visit, asOf: now)
            guard groups.contains(filter) else { return false }
            if words.isEmpty { return true }
            let start = visit.time.start
            let calendar = practice.calendar
            let dayOffset = calendar.dateComponents([.day], from: calendar.startOfDay(for: now),
                                                    to: calendar.startOfDay(for: start)).day
            let relativeDays = [-1: "yesterday", 0: "today", 1: "tomorrow"]
            let dates = [
                visit.time.civilDate,
                start.formatted(format.weekday(.wide).month(.wide).day().year()),
                start.formatted(format.weekday(.abbreviated).month(.abbreviated).day().year()),
                start.formatted(format.month(.defaultDigits).day().year()),
                start.formatted(format.month(.defaultDigits).day().year(.twoDigits)),
                start.formatted(format.hour().minute()),
                dayOffset.flatMap { relativeDays[$0] } ?? ""
            ]
            let subjects = [visit.groupName ?? "Solo personal", client.name,
                            visit.isRepeating ? "Repeating recurring repeat" : "One-off one off one-time once",
                            visit.guestCount > 0 ? "Guest guests" : ""]
            let fields = dates + subjects + visit.attendeeNames + groups.map(\.rawValue) + statusLabels(for: visit, asOf: now)
            let text = fields.joined(separator: " ")
            return words.allSatisfy { text.localizedStandardContains(String($0)) }
        }.sorted { first, second in
            if first.time.start == second.time.start { return first.id.uuidString < second.id.uuidString }
            return filter == .scheduled ? first.time.start < second.time.start : first.time.start > second.time.start
        }
    }

    private func showInCalendar(_ visit: SessionVisit) {
        let shown = visible(visits ?? [], asOf: practice.now)
        if let index = shown.firstIndex(where: { $0.id == visit.id }) {
            returnRows = shown.indices.sorted { abs($0 - index) < abs($1 - index) }.map { shown[$0].id }
        }
        let date: Date
        if case .booking(let booking) = visit.source, let time = booking.time { date = time.start }
        else { date = visit.time.start }
        navigation?.openCalendar(PhoneCalendarJump(visitID: visit.id, date: date), in: practice.calendar)
    }

    private func restoreReadingPosition(_ scroll: ScrollViewProxy) {
        guard navigation?.page == .clients, loadedRequest == request, !loadFailed,
              let original = returnRows.first, let visits else { return }
        let visibleIDs = Set(visible(visits, asOf: practice.now).map(\.id))
        if !visibleIDs.contains(original), let nearest = returnRows.first(where: visibleIDs.contains) {
            scroll.scrollTo(nearest, anchor: .center)
        }
        returnRows = []
    }

    private func load(_ request: Request) async {
        let start = PhoneVerificationLoadTiming.begin()
        let cutoff = practice.now
        let clientID = client.id
        do {
            let (visits, laterRepeats, balance, availability, hasBillingHistory, standingSlots) = try await practice.reader.read { store in
                let list = try store.sessionVisitList(for: clientID, daysAhead: request.daysAhead,
                    searchDay: request.searchDay, includingBilling: request.showsBilling, asOf: cutoff)
                let visits = list.visits
                let plans = visits.isEmpty ? [] : (try? store.dayAttendeePlans().conflicts) ?? []
                let conflicts = visits.compactMap { visit -> UUID? in
                    guard visit.issues.contains(.attendanceReview), case .booking(let booking) = visit.source,
                          booking.group == nil, let review = try? store.attendanceReview(appointmentID: visit.id),
                          review.hasLedgerConflict || review.hasPendingOutcome else { return nil }
                    return visit.id
                }
                let reviewIDs = Set(visits.filter { $0.issues.contains(.attendanceReview) }.map(\.id))
                let paymentIDs = try reviewIDs.isEmpty ? [] : store.groupAttendanceReviews().compactMap { id, review in
                    reviewIDs.contains(id) && review.requiresPaymentChoice ? id : nil
                }
                return (visits, list.laterRepeats, try store.sessionBalance(for: clientID),
                        ReviewAvailability(attendeePlans: plans, attendance: Set(conflicts), groupPayments: Set(paymentIDs)),
                        try store.hasBillingHistory(for: clientID),
                        try store.standingSlots())
            }
            guard !Task.isCancelled, request == self.request else { return }
            self.visits = visits
            self.laterRepeats = laterRepeats
            self.standingSlots = standingSlots
            self.balance = balance
            self.hasBillingHistory = hasBillingHistory
            reviewAvailability = availability
            loadedRequest = request
            loadFailed = false
            PhoneVerificationLoadTiming.record(.history, since: start)
        } catch {
            guard !Task.isCancelled, request == self.request else { return }
            laterRepeats = []
            loadFailed = true
        }
    }

    private func saveAttention(_ issue: SessionAttention, on visit: SessionVisit, sleepUntil date: Date?) throws {
        do {
            try practice.store.setSessionAttention(issue, for: client.id, on: visit, sleepUntil: date)
            didChangeAttention()
            refresh += 1
        } catch {
            refresh += 1
            throw error
        }
    }
}

private struct PhoneAttentionWakeDate: View {
    let calendar: Calendar
    let now: Date
    let save: (Date) throws -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var date: Date
    @State private var actionMessage: String?
    @State private var saving = false

    init(calendar: Calendar, now: Date, save: @escaping (Date) throws -> Void) {
        self.calendar = calendar
        self.now = now
        self.save = save
        _date = State(initialValue: calendar.startOfDay(for: calendar.date(byAdding: .day, value: 1, to: now) ?? now))
    }

    private var earliest: Date {
        calendar.startOfDay(for: calendar.date(byAdding: .day, value: 1, to: now) ?? now)
    }

    var body: some View {
        NavigationStack {
            Form {
                DatePicker("Wake date", selection: $date, in: earliest..., displayedComponents: .date)
                    .environment(\.calendar, calendar)
                    .environment(\.timeZone, calendar.timeZone)
            }
            .navigationTitle("Sleep Until")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save", action: saveDate).disabled(saving)
                }
            }
        }
        .alert("Couldn’t save the wake date", isPresented: Binding(
            get: { actionMessage != nil }, set: { if !$0 { actionMessage = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(actionMessage ?? "")
        }
    }

    private func saveDate() {
        guard !saving else { return }
        saving = true
        do {
            try save(date)
            dismiss()
        } catch {
            saving = false
            actionMessage = phoneAttentionError(error)
        }
    }
}

private func phoneAttentionTitle(_ kind: SessionAttention.Kind) -> String {
    switch kind {
    case .bookingConflict: "Booking conflict"
    case .needsNewTime: "Needs a new time"
    case .blackout: "Paused by blackout"
    case .attendanceReview: "Attendance needs review"
    case .needsPayment: "Needs Payment"
    case .overage: "Overage"
    case .needsAttendance: "Needs Attendance"
    }
}

private func phoneAttentionError(_ error: Error) -> String {
    switch error as? SessionAttentionError {
    case .chooseFutureDate: "Choose tomorrow or a later date."
    case .issueChanged: "This issue changed. Open the visit’s Actions menu again."
    case nil: "Try again."
    }
}
