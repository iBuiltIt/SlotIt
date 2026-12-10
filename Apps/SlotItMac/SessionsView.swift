import AppKit
import SwiftUI
import SlotItDomain
import SlotItStore

struct AttentionDot: View {
    var body: some View {
        Circle().fill(.red).frame(width: 6, height: 6).accessibilityHidden(true)
    }
}

struct GroupMembersView: View {
    let practice: CalendarPractice
    let groupID: UUID
    let openPerson: (UUID) -> Void

    @State private var metadataReview: GroupMetadataReview?
    @State private var showingMetadataReview = false

    var body: some View {
        if let group = practice.groups.first(where: { $0.id == groupID }) {
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text(group.roster.name)
                        .font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
                    Spacer()
                    if metadataReview != nil {
                        Button("Review Group Conflict…") { showingMetadataReview = true }
                    }
                }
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
            .task(id: group.revisionID) { await reloadReview() }
            .onChange(of: practice.packageBalanceRevision) { Task { await reloadReview() } }
            .sheet(isPresented: $showingMetadataReview) {
                if let metadataReview {
                    MacGroupMetadataReview(practice: practice, group: group, review: metadataReview) {
                        Task { await reloadReview() }
                    }
                }
            }
        } else {
            ContentUnavailableView("Group unavailable", systemImage: "person.2")
        }
    }

    private func reloadReview() async {
        let result = try? await practice.reader.read { try $0.reviewGroupMetadata(for: groupID) }
        if !Task.isCancelled { metadataReview = result }
    }
}

struct PastGroupView: View {
    let practice: CalendarPractice
    let groupID: UUID
    let openPerson: (UUID) -> Void
    let openHistory: () -> Void

    var body: some View {
        if practice.groups.contains(where: { $0.id == groupID }) {
            GroupMembersView(practice: practice, groupID: groupID, openPerson: openPerson)
        } else if let group = practice.disbandedGroups.first(where: { $0.id == groupID }),
           let member = group.members.first {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text(group.roster.name).font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
                    Text("Disbanded group").foregroundStyle(.secondary)
                    GroupOwnerRow(practice: practice, group: group, canTransfer: group.ownerID == nil)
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
    @Bindable var reading: ReadingPosition
    let openPlanning: (PlannedAttendeesSheet) -> Void
    let openCalendar: (UUID, Date) -> Void

    @Observable
    final class ReadingPosition: Equatable {
        var filter: VisitFilter
        var search = ""

        init(needsAttention: Bool) {
            filter = needsAttention ? .attention : .history
        }

        static func == (lhs: ReadingPosition, rhs: ReadingPosition) -> Bool { lhs === rhs }
    }

    private struct SessionRequest: Equatable {
        let clientID: UUID
        let daysAhead: Int
        let searchDay: Date?
        let planning: Int
        let notes: Int
        let ledger: Int
        let refresh: Int
        let showsBilling: Bool
        #if DEBUG || SLOTIT_CUSTOMER_SYNC
        var canReviewPrepaid = false
        var prepaidBinding: PracticeSyncBinding?
        #endif
    }

    #if DEBUG || SLOTIT_CUSTOMER_SYNC
    @Environment(\.soloAttendanceTrial) private var soloAttendanceTrial
    @State private var prepaidSessionReviews: Set<UUID> = []

    private var prepaidReviewAccess: PrepaidSessionReviewAccess? {
        MacPrepaidSessionReview.reviewAccess(for: soloAttendanceTrial.access)
    }
    #endif

    @State private var refresh = 0
    @State private var visits: [SessionVisit]?
    @State private var corrections: [UUID: [AttendanceCorrectionPreview]] = [:]
    @State private var daysAhead = PracticeStore.sessionProjectionDays
    @State private var loadFailed = false
    @State private var draft: BookingDraft?
    @State private var attendance: GroupAttendanceSession?
    @State private var attendanceRoster: Appointment?
    @State private var conflictReview: MacVisitConflictReview?
    @State private var attendeePlans: DayAttendeePlans?
    @State private var attendeePlansUnavailable = true
    @State private var soloAttendanceReviews: Set<UUID> = []
    @State private var noteRequest: SessionNoteRequest?
    @State private var chargeDetails: HistoryChargeDetails?
    @State private var payment: Appointment?
    @State private var deletion: SessionVisit?
    @State private var seriesEnd: StandingDeletionPreview?
    @State private var sleepRequest: SleepRequest?
    @State private var blackoutCancellation: BlackoutCancellation?
    @State private var soloAttendance: SoloAttendanceChoice?
    @State private var error: String?

    private struct SleepRequest: Identifiable {
        let row: SessionVisit
        let issue: SessionAttention
        var id: SessionAttention.Kind { issue.kind }
    }

    private struct BlackoutCancellation: Identifiable {
        let appointment: Appointment
        let revisionIDs: Set<UUID>
        var id: UUID { appointment.id }
    }

    enum VisitFilter: String, CaseIterable {
        case history = "History"
        case scheduled = "Scheduled"
        case attention = "Needs Attention"
        case removed = "Skipped and Cancelled"
        case all = "All Sessions"
    }

    private enum TextColumn: String {
        case date = "Date"
        case start = "Start"
        case duration = "Duration"
        case group = "Group"
        case status = "Status"
    }

    private static let groupSpacing: CGFloat = 4
    private static let statusSpacing: CGFloat = 2
    private static let dateIconSpacing: CGFloat = 4
    private static let dateIconWidth: CGFloat = 16

    private var filter: VisitFilter { reading.filter }
    private var search: String { reading.search }
    @State private var hasBillingHistory = false
    @State private var showsBillingHistory = false
    private var showsBilling: Bool { practice.tracksPayments || showsBillingHistory }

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
                    Text("History: \(client.name)")
                } else {
                    Text("History")
                }
            }
            .font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
            .padding(.horizontal, 22).padding(.vertical, 12)

            HStack(spacing: 12) {
                Picker("Filter sessions", selection: $reading.filter) {
                    ForEach(VisitFilter.allCases, id: \.self) { option in Text(option.rawValue).tag(option) }
                }
                .labelsHidden()
                .fixedSize()
                HStack(spacing: 5) {
                    Image(systemName: "magnifyingglass").accessibilityHidden(true)
                    TextField("Search sessions", text: $reading.search)
                        .textFieldStyle(.plain)
                        .accessibilityLabel("Search sessions")
                    if !search.isEmpty {
                        Button { reading.search = "" } label: {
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
                if !practice.tracksPayments && hasBillingHistory {
                    Toggle("Billing history", isOn: $showsBillingHistory).toggleStyle(.checkbox)
                }
                Button("New Appointment") {
                    draft = .new(day: .now, participant: client.map(BookingParticipant.client))
                }
                .disabled(client.map(practice.isArchived) ?? true)
            }
            .padding(.horizontal, 22).padding(.vertical, 6)
            Divider()

            if visits != nil && attendeePlansUnavailable {
                RefreshNotice(attendeePlans == nil ? "Planned attendees are unavailable." : "Planned attendees may be out of date.",
                              action: "Retry Attendees", retry: reload)
            }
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
        .task(id: request) { await load(request) }
        .sheet(item: $draft, onDismiss: reload) { value in
            BookingEditor(practice: practice, draft: value) { _ in reload() }
        }
        .sheet(item: $blackoutCancellation, onDismiss: reload) { request in
            BlackoutCancellationSheet(appointment: request.appointment) {
                try practice.cancelBlackoutBooking(request.appointment, expectedRevisionIDs: request.revisionIDs)
            }
        }
        .sheet(item: $attendanceRoster, onDismiss: reload) { appointment in
            AttendanceRosterEditor(store: practice.store, appointment: appointment, didSave: {})
        }
        .sheet(item: $attendance, onDismiss: reload) { session in
            GroupAttendanceEditor(practice: practice, session: session, mode: .attendance, heading: "Attendance") { kind in
                recordAttendance(kind, for: session.appointment)
            }
        }
        .sheet(item: $soloAttendance, onDismiss: reload) { choice in
            SoloAttendanceSheet(choice: choice) { preview in
                soloAttendance = nil
                perform { try practice.correctAttendance(preview, id: UUID()) }
            }
        }
        .sheet(item: $conflictReview, onDismiss: reload) { $0.content(practice: practice) }
        .sheet(item: $payment, onDismiss: reload) { appointment in
            VisitPaymentReview(practice: practice, appointment: appointment)
        }
        .sheet(item: $noteRequest) { SessionNoteEditor(practice: practice, request: $0) }
        .sheet(item: $chargeDetails) { $0 }
        .sheet(item: $seriesEnd, onDismiss: reload) { preview in
            StandingSeriesEndReview(preview: preview) { try practice.deleteStandingSchedule(preview, id: UUID()) }
        }
        .sheet(item: $sleepRequest, onDismiss: reload) { request in
            SessionSleepSheet(issue: attentionLabel(request.issue.kind), calendar: calendar) { date in
                try practice.setSessionAttention(request.issue, for: clientID, on: request.row, sleepUntil: date)
            }
        }
        .confirmationDialog(deletionTitle,
                            isPresented: Binding(get: { deletion != nil }, set: { if !$0 { deletion = nil } }),
                            titleVisibility: .visible, presenting: deletion) { row in
            if row.outcome == nil && !row.issues.contains(.attendanceReview) {
                Button(row.blackouts.isEmpty ? "Delete This Visit" : "Skip This Visit", role: .destructive) { remove(row) }
            }
            if row.blackouts.isEmpty, let slot = standingSlot(for: row), slot.deletedOn == nil {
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

    private var deletionTitle: String {
        if deletion?.blackouts.isEmpty == false { return "Skip this visit?" }
        return deletion.flatMap(standingSlot(for:)) == nil ? "Delete this visit?" : "Delete this visit or end the series?"
    }

    private func visitTable(_ visits: [SessionVisit], asOf now: Date) -> some View {
        let rows = visits.filter { row in
            let categories = categories(for: row, asOf: now)
            let isVisible = filter == .all
                ? !categories.isEmpty || !row.attentionIssues(at: now).isEmpty
                : categories.contains(filter)
            return isVisible &&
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

            if filter == .scheduled || filter == .all {
                HStack {
                    Spacer()
                    Button("Show Later Repeats") {
                        daysAhead += PracticeStore.sessionProjectionDays
                        reload()
                    }
                }
                .padding(.horizontal, 22).padding(.vertical, 5)
            }
        }
    }

    private func visitColumns(_ rows: [SessionVisit], width: CGFloat, asOf now: Date) -> some View {
        let showsChargeColumn = showsBilling && filter != .scheduled
        let chargeWidth: CGFloat = 88
        let actionsWidth: CGFloat = 36
        let dateWidth = max(96, ceil(fittedContentWidth(for: TextColumn.date.rawValue, rows: rows, asOf: now)) + 4)
        let startWidth = max(62, ceil(fittedContentWidth(for: TextColumn.start.rawValue, rows: rows, asOf: now)) + 4)
        // Allow room for the divider insets and scroller.
        let remaining = max(128, width - dateWidth - startWidth - 52 - (showsChargeColumn ? chargeWidth : 0) - actionsWidth - 133)
        return Group {
            if showsChargeColumn {
                Table(rows) {
                    visitDetailsColumns(dateWidth: dateWidth, startWidth: startWidth, remaining: remaining, asOf: now)
                    TableColumn("Charged") { row in chargeCell(for: row, asOf: now) }
                        .width(min: chargeWidth, ideal: chargeWidth, max: 170)
                    visitActionsColumn(width: actionsWidth, asOf: now)
                }
            } else {
                Table(rows) {
                    visitDetailsColumns(dateWidth: dateWidth, startWidth: startWidth, remaining: remaining, asOf: now)
                    visitActionsColumn(width: actionsWidth, asOf: now)
                }
            }
        }
        .background(SessionColumnFitting(contentWidth: { title in
            fittedContentWidth(for: title, rows: rows, asOf: now)
        }, onDoubleClick: { index in
            guard rows.indices.contains(index) else { return }
            openVisit(rows[index])
        }))
    }

    @TableColumnBuilder<SessionVisit, Never>
    private func visitDetailsColumns(
        dateWidth: CGFloat, startWidth: CGFloat, remaining: CGFloat, asOf now: Date
    ) -> some TableColumnContent<SessionVisit, Never> {
        let groupWidth = remaining * 0.54
        TableColumn(TextColumn.date.rawValue) { row in
            let date = cellText(.date, for: row, asOf: now)
            let repeating = row.isRepeating && row.outcome == nil && !row.wasRemoved
            let locked = VisitLockIndicator.showsInHistory(for: row, at: now)
            HStack(alignment: .firstTextBaseline, spacing: Self.dateIconSpacing) {
                SessionCellText(date)
                if repeating { CalendarRepeatIcon().help("Repeating appointment") }
                if locked {
                    VisitLockIndicator.inline.fixedSize().help(VisitLockIndicator.label)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(([date] + (repeating ? ["Repeating appointment"] : []) +
                                 (locked ? [VisitLockIndicator.label] : [])).joined(separator: ", "))
            .accessibilityAction(named: "Show in Calendar") { openVisit(row) }
        }
        .width(min: dateWidth, ideal: dateWidth, max: max(180, dateWidth))
        TableColumn(TextColumn.start.rawValue) { row in
            SessionCellText(cellText(.start, for: row, asOf: now))
        }
        .width(min: startWidth, ideal: startWidth, max: max(120, startWidth))
        TableColumn(TextColumn.duration.rawValue) { row in
            SessionCellText(cellText(.duration, for: row, asOf: now))
        }
        .width(min: 52, ideal: 52, max: 110)
        TableColumn(TextColumn.group.rawValue) { row in
            if let name = row.groupName {
                let count = row.attendedDropIns
                let label = count == 0 ? name : "\(name), \(count) \(count == 1 ? "drop-in" : "drop-ins") attended"
                HStack(spacing: Self.groupSpacing) {
                    SessionCellText(name)
                    if count > 0 { Text("+\(count)").fixedSize().help(label) }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(label)
            }
        }
        .width(min: 55, ideal: groupWidth)
        TableColumn(TextColumn.status.rawValue) { row in
            let compact = cellText(.status, for: row, asOf: now)
            HStack(spacing: Self.statusSpacing) {
                if PaymentDueIndicator.isDue(for: row, at: now) { PaymentDueIndicator() }
                if !compact.isEmpty {
                    SessionCellText(compact, detail: status(for: row, asOf: now, includesIndicators: false))
                }
                if showsBilling && filter == .scheduled, let details = chargeDetails(for: row, asOf: now) {
                    chargeButton(details, visitID: row.id)
                }
                if let text = row.note?.text {
                    SessionNoteButton(text: text) { noteRequest = sessionNoteRequest(for: row) }
                }
            }
        }
        .width(min: 58, ideal: remaining - groupWidth)
    }

    private func visitActionsColumn(width: CGFloat, asOf now: Date) -> some TableColumnContent<SessionVisit, Never> {
        TableColumn("") { row in
            Menu {
                actions(for: row, asOf: now)
            } label: {
                Image(systemName: "ellipsis.circle").padding(.horizontal, 4)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Visit actions")
            .accessibilityLabel("Actions for \(row.time.start.formatted(format.month().day().year().hour().minute()))")
        }
        .width(width)
    }

    private func cellText(_ column: TextColumn, for row: SessionVisit, asOf now: Date) -> String {
        switch column {
        case .date: row.time.start.formatted(format.month(.abbreviated).day().year())
        case .start: row.time.start.formatted(format.hour().minute())
        case .duration: "\(row.time.duration) min"
        case .group: row.groupName ?? ""
        case .status: status(for: row, asOf: now, compact: true, includesIndicators: false)
        }
    }

    private func fittedContentWidth(for title: String, rows: [SessionVisit], asOf now: Date) -> CGFloat {
        // The Charge and Actions columns already have minimum widths that fit their controls.
        guard let column = TextColumn(rawValue: title) else { return 0 }
        let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: NSFont.systemFontSize)]
        func width(of text: String) -> CGFloat {
            (text as NSString).size(withAttributes: attributes).width
        }
        return rows.lazy.map { row in
            let textWidth = width(of: cellText(column, for: row, asOf: now))
            switch column {
            case .date:
                let repeating = row.isRepeating && row.outcome == nil && !row.wasRemoved
                let locked = VisitLockIndicator.showsInHistory(for: row, at: now)
                let count = (repeating ? 1 : 0) + (locked ? 1 : 0)
                return textWidth + CGFloat(count) * (Self.dateIconSpacing + Self.dateIconWidth)
            case .group where row.groupName != nil && row.attendedDropIns > 0:
                return textWidth + Self.groupSpacing + width(of: "+\(row.attendedDropIns)")
            case .status:
                var parts = textWidth > 0 ? [textWidth] : []
                if PaymentDueIndicator.isDue(for: row, at: now) { parts.append(18) }
                if row.note != nil { parts.append(SessionNoteButton.iconWidth) }
                if showsBilling && filter == .scheduled, chargeDetails(for: row, asOf: now) != nil { parts.append(18) }
                return parts.reduce(0, +) + CGFloat(max(0, parts.count - 1)) * Self.statusSpacing
            default:
                return textWidth
            }
        }.max() ?? 0
    }

    @ViewBuilder
    private func chargeCell(for row: SessionVisit, asOf now: Date) -> some View {
        let recorded = !row.charges.isEmpty
            ? HistoryChargeDetails(visit: row, expected: false).lines.joined(separator: "\n") : nil
        HStack(spacing: 6) {
            if let recorded {
                Text("Yes").help(recorded).accessibilityValue(recorded)
            } else if !categories(for: row, asOf: now).contains(.scheduled),
                      !PaymentDueIndicator.isDue(for: row, at: now) {
                SessionCellText("No")
            }
            if let details = chargeDetails(for: row, asOf: now) {
                chargeButton(details, visitID: row.id)
            }
        }
    }

    private func chargeDetails(for row: SessionVisit, asOf now: Date) -> HistoryChargeDetails? {
        guard showsBilling else { return nil }
        let expected = categories(for: row, asOf: now).contains(.scheduled)
        let charges = expected ? row.expectedCharges : row.charges
        guard !charges.isEmpty else { return nil }
        return HistoryChargeDetails(visit: row, expected: expected)
    }

    private func chargeButton(_ details: HistoryChargeDetails, visitID: UUID) -> some View {
        Button {
            chargeDetails = details
        } label: {
            Image(systemName: "dollarsign")
                .font(.caption.weight(.semibold))
                .accessibilityHidden(true)
        }
        .buttonStyle(.borderless)
        .help(details.lines.joined(separator: "\n"))
        .accessibilityLabel("Charge Details")
        .accessibilityIdentifier("history-charge-\(visitID.uuidString)")
    }

    private func openVisit(_ row: SessionVisit) {
        if case .booking(let booking) = row.source, let time = booking.time { openCalendar(row.id, time.start) }
        else { openCalendar(row.id, row.time.start) }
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
        if case .proposal = row.source, row.time.end <= now { return [] }
        var filters: Set<VisitFilter> = []
        if row.attended { filters.insert(.history) }
        if row.wasRemoved && row.isParticipant { filters.insert(.removed) }
        let unrecorded = row.isParticipant && row.outcome == nil && !row.wasRemoved
        let attention = row.attentionIssues(at: now)
        if unrecorded && row.time.end > now && row.blackouts.isEmpty && !attention.contains(where: {
            $0.kind == .bookingConflict || $0.kind == .needsNewTime
        }) {
            filters.insert(.scheduled)
        }
        if attention.contains(where: { !$0.isSleeping(at: now) }) { filters.insert(.attention) }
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

    private func status(for row: SessionVisit, asOf now: Date, compact: Bool = false, includesIndicators: Bool = true) -> String {
        let attention = row.attentionIssues(at: now)
        var labels = attention.filter {
            !$0.isSleeping(at: now) && (includesIndicators || $0.kind != .needsPayment)
        }.map { attentionLabel($0.kind) }
        if !row.blackouts.isEmpty { labels.append("Paused by blackout") }
        if filter == .all {
            for issue in attention where issue.isSleeping(at: now) {
                if let date = issue.sleepUntil {
                    let monthAndDay = format.month(.abbreviated).day()
                    let includeYear = !compact || !calendar.isDate(date, equalTo: now, toGranularity: .year)
                    let wakeDay = date.formatted(includeYear ? monthAndDay.year() : monthAndDay)
                    labels.append(compact ? "Asleep until \(wakeDay)" : "\(attentionLabel(issue.kind)) sleeps until \(wakeDay)")
                }
            }
        }
        if row.outcome == .noShow {
            labels.append("No-show")
        } else if row.wasRemoved {
            if case .booking(let booking) = row.source, booking.canRestoreStandingProposal { labels.append("Skipped") }
            else { labels.append("Cancelled") }
        }
        if includesIndicators && VisitLockIndicator.showsInHistory(for: row, at: now) {
            labels.append(VisitLockIndicator.label)
        }
        return labels.joined(separator: " · ")
    }

    private func attentionLabel(_ kind: SessionAttention.Kind) -> String {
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
            proposalActions(visit, row: row)
        case .booking(let booking):
            bookingActions(booking, row: row, asOf: now)
        }
        if let request = sessionNoteRequest(for: row) {
            Button(request.title) { noteRequest = request }
        }
        if filter == .attention || filter == .all {
            attentionActions(for: row, asOf: now)
        }
    }

    @ViewBuilder
    private func proposalActions(_ visit: StandingVisit, row: SessionVisit) -> some View {
        let attendeeConflict = attendeePlans?.conflicts.contains(row.id) == true
        if attendeeConflict {
            Button("Review Attendee Plan Conflict…") { conflictReview = .attendees(.proposal(visit)) }
        }
        if !row.blackouts.isEmpty {
            Button("Edit Appointment…") { draft = .edit(visit) }
            Button("Skip This Visit…", role: .destructive) { deletion = row }
        } else if row.issues.contains(.needsNewTime) {
            Button("Edit Appointment…") { draft = .edit(visit) }
            Button("Delete…", role: .destructive) { deletion = row }
        } else {
            Button("Edit Appointment…") { draft = .edit(visit) }
            if !attendeeConflict {
                Button("Planned Attendees…") { openAttendees(.proposal(visit), slot: visit.slot) }
            }
            Button("Book This Visit") { perform { try practice.bookStandingVisit(visit) } }
            Button("Lock Time") { perform { try practice.lockTime(for: visit) } }
            Button("Delete…", role: .destructive) { deletion = row }
        }
    }

    @ViewBuilder
    private func bookingActions(_ booking: BookingState, row: SessionVisit, asOf now: Date) -> some View {
        let bookingConflict = row.issues.contains(.bookingConflict)
        let soloConflict = soloAttendanceReviews.contains(booking.id)
        let attendeeConflict = attendeePlans?.conflicts.contains(row.id) == true
        let appointment = practice.appointments.first { $0.id == booking.id }
        let canChange = appointment != nil && booking.canEdit && !bookingConflict && booking.phase != .cancelled
        if canChange, let appointment {
            attendanceMenuItem(for: appointment, row: row, soloConflict: soloConflict, attendeeConflict: attendeeConflict, asOf: now)
            paymentMenuItem(for: appointment, row: row, asOf: now)
        }
        if bookingConflict {
            Button("Review Booking Conflict…") { conflictReview = .booking(booking.id) }
        }
        attendanceConflictAction(for: booking.id, hasConflict: soloConflict)
        if canChange, let appointment, attendeeConflict {
            Button("Review Attendee Plan Conflict…") { conflictReview = .attendees(.booking(appointment)) }
        }
        if booking.phase == .cancelled {
            restoreActions(for: booking, row: row)
        } else if canChange, let appointment {
            scheduleActions(for: appointment, booking: booking, row: row, attendeeConflict: attendeeConflict, asOf: now)
        }
    }

    @ViewBuilder
    private func attendanceMenuItem(for appointment: Appointment, row: SessionVisit, soloConflict: Bool,
                                    attendeeConflict: Bool, asOf now: Date) -> some View {
        let outcome = practice.visitAttendance[appointment.id]
        let eligible = row.blackouts.isEmpty && !soloConflict && !attendeeConflict && !attendeePlansUnavailable
            && outcome?.status != .paymentConflict
        if eligible {
            let hasPlan = attendeePlans?.away[appointment.id] != nil || attendeePlans?.dropIns[appointment.id] != nil
            let hasSharedOutcome = practice.sharedAttendanceIDs.contains(appointment.id)
            let hasSoloOutcome = practice.legacySoloAttendanceIDs.contains(appointment.id)
            let attendedIsAvailable = AttendanceKind.attended.canRecord(for: appointment.time, at: now)
            let opensEditor = appointment.group != nil || (!hasSoloOutcome && (hasSharedOutcome || hasPlan || outcome == nil))
            if opensEditor || outcome == nil {
                if attendedIsAvailable || (outcome == nil && AttendanceKind.noShow.canRecord(for: appointment.time, at: now)) {
                    Button("Attendance") { openGroupAttendance(appointment) }
                }
            }
            if attendedIsAvailable || outcome != nil {
                Button("Attendees") { attendanceRoster = appointment }
            }
        }
    }

    @ViewBuilder
    private func paymentMenuItem(for appointment: Appointment, row: SessionVisit, asOf now: Date) -> some View {
        let outcome = practice.visitAttendance[appointment.id]
        if row.blackouts.isEmpty {
            if outcome?.status == .paymentConflict,
               AttendanceKind.attended.canRecord(for: appointment.time, at: now) {
                Button("Review Payment…") { openGroupAttendance(appointment) }
            } else if (row.issues.contains(.needsPayment) || row.issues.contains(.overage)), outcome?.hasPaymentIssue == true {
                Button("Review Payment…") { payment = appointment }
            }
        }
    }

    @ViewBuilder
    private func scheduleActions(for appointment: Appointment, booking: BookingState, row: SessionVisit,
                                 attendeeConflict: Bool, asOf now: Date) -> some View {
        if !row.blackouts.isEmpty {
            Button("Edit Appointment…") { perform { draft = try practice.blackoutMoveDraft(for: appointment) } }
            Button("Cancel Without Charge…", role: .destructive) {
                blackoutCancellation = .init(appointment: appointment,
                    revisionIDs: booking.headIDs.union(booking.confirmationIDs))
            }
        } else if !row.issues.contains(.attendanceReview) {
            let slot = standingSlot(for: row)
            if row.outcome == nil, appointment.time.end > now,
               booking.phase != .confirmed || slot != nil || appointment.time.start > now {
                Button("Edit Appointment…") {
                    perform { draft = try practice.editAppointmentDraft(for: appointment) }
                }
            }
            if !attendeeConflict && PlannedAttendeesSheet.canOpen(for: appointment.time, recurringSlot: slot,
                                             outcome: practice.visitAttendance[appointment.id]) {
                Button("Planned Attendees…") { openAttendees(.booking(appointment), slot: slot) }
            }
            if row.outcome == nil, appointment.time.end > now {
                Button(booking.phase == .confirmed ? "Unlock Time" : "Lock Time") {
                    perform {
                        try practice.setConfirmation(booking.phase != .confirmed, for: appointment,
                            expectedRevisionIDs: booking.headIDs.union(booking.confirmationIDs))
                    }
                }
            }
            if row.outcome == nil {
                Button("Delete…", role: .destructive) { deletion = row }
            }
        }
    }

    private func sessionNoteRequest(for row: SessionVisit) -> SessionNoteRequest? {
        switch row.source {
        case .booking(let booking):
            guard booking.time != nil || row.note?.text != nil else { return nil }
            let name = row.groupName ?? practice.clients.first { $0.id == booking.clientID }?.name ?? "Visit"
            return SessionNoteRequest(target: .booking(row.id), name: name, time: row.time, note: row.note)
        case .proposal(let visit):
            guard row.blackouts.isEmpty, !row.issues.contains(.needsNewTime) else { return nil }
            return SessionNoteRequest(target: .proposal(visit), name: visit.slot.displayName, time: row.time, note: row.note)
        }
    }

    @ViewBuilder
    private func attentionActions(for row: SessionVisit, asOf now: Date) -> some View {
        let attention = row.attentionIssues(at: now).filter { $0.kind.canSleep }
        let awake = attention.filter { !$0.isSleeping(at: now) }
        let asleep = attention.filter { $0.isSleeping(at: now) }
        if awake.count == 1, let issue = awake.first {
            Button("Sleep Until…") { sleepRequest = SleepRequest(row: row, issue: issue) }
        } else if !awake.isEmpty {
            Menu("Sleep Until…") {
                ForEach(awake, id: \.kind) { issue in
                    Button(attentionLabel(issue.kind)) { sleepRequest = SleepRequest(row: row, issue: issue) }
                }
            }
        }
        if asleep.count == 1, let issue = asleep.first {
            Button("Wake Now") { wake(issue, on: row) }
        } else if !asleep.isEmpty {
            Menu("Wake Now") {
                ForEach(asleep, id: \.kind) { issue in
                    Button(attentionLabel(issue.kind)) { wake(issue, on: row) }
                }
            }
        }
    }

    private func wake(_ issue: SessionAttention, on row: SessionVisit) {
        perform { try practice.setSessionAttention(issue, for: clientID, on: row, sleepUntil: nil) }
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

    private func recordAttendance(_ kind: AttendanceKind, for appointment: Appointment) {
        do {
            try practice.recordAttendance(kind, for: appointment)
            reload()
        } catch AttendanceError.attendeesNeedReview {
            openGroupAttendance(appointment)
        } catch PracticeRevisionConflict.attendees {
            conflictReview = .attendees(.booking(appointment))
        } catch {
            self.error = saveMessage(error)
            reload()
        }
    }

    private func openGroupAttendance(_ appointment: Appointment) {
        do {
            attendance = try practice.store.groupAttendanceSession(for: appointment)
        } catch PracticeRevisionConflict.attendees {
            conflictReview = .attendees(.booking(appointment))
        } catch {
            self.error = saveMessage(error)
            reload()
        }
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
        do {
            openPlanning(try PlannedAttendeesSheet.open(target, recurringSlot: slot, practice: practice))
        } catch PracticeRevisionConflict.attendees {
            conflictReview = .attendees(target)
        } catch {
            self.error = saveMessage(error)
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

    @ViewBuilder
    private func attendanceConflictAction(for id: UUID, hasConflict: Bool) -> some View {
        #if DEBUG || SLOTIT_CUSTOMER_SYNC
        if prepaidSessionReviews.contains(id), let access = prepaidReviewAccess, access.isAvailable() {
            Button("Review Prepaid Session…") {
                guard access.isAvailable() else { return }
                conflictReview = .prepaidSession(id, access)
            }
            .accessibilityIdentifier("review-prepaid-session")
        } else if hasConflict {
            Button("Review Attendance Conflict…") { conflictReview = .attendance(id) }
        }
        #else
        if hasConflict {
            Button("Review Attendance Conflict…") { conflictReview = .attendance(id) }
        }
        #endif
    }

    private var request: SessionRequest {
        let request = SessionRequest(clientID: clientID, daysAhead: includesProjections ? daysAhead : 0,
            searchDay: includesProjections ? searchDay : nil, planning: practice.visitPlanningRevision,
            notes: practice.sessionNotesRevision, ledger: practice.ledgerRevision, refresh: refresh,
            showsBilling: showsBilling)
        #if DEBUG || SLOTIT_CUSTOMER_SYNC
        var query = request
        query.canReviewPrepaid = prepaidReviewAccess?.isAvailable() == true
        query.prepaidBinding = soloAttendanceTrial.access?.binding
        return query
        #else
        return request
        #endif
    }

    private func reload() { refresh += 1 }

    private func load(_ query: SessionRequest) async {
        do {
            #if DEBUG || SLOTIT_CUSTOMER_SYNC
            let prepaidAccess = query.canReviewPrepaid ? prepaidReviewAccess : nil
            #endif
            let (rows, menus, plans, conflicts, prepaidReviews, hasBillingHistory) = try await practice.reader.read { store in
                var days: [Date] = []
                if query.daysAhead > 0 {
                    days = store.sessionProjectionDates(asOf: .now, daysAhead: query.daysAhead)
                    if let date = query.searchDay, let first = days.first, date >= first { days.append(date) }
                }
                let visits = try store.sessionVisits(for: query.clientID, projecting: days, includingBilling: query.showsBilling)
                let recorded = Set(visits.filter { $0.outcome != nil }.map(\.id))
                let soloConflicts = Set(visits.compactMap { row -> UUID? in
                    guard row.issues.contains(.attendanceReview), case .booking(let booking) = row.source,
                          booking.group == nil, let review = try? store.attendanceReview(appointmentID: booking.id),
                          review.hasLedgerConflict || review.hasPendingOutcome else { return nil }
                    return booking.id
                })
                var prepaidReviews: Set<UUID> = []
                #if DEBUG || SLOTIT_CUSTOMER_SYNC
                if let prepaidAccess {
                    prepaidReviews = soloConflicts.filter {
                        (try? MacPrepaidSessionReview.comparison(for: $0, access: prepaidAccess, in: store)) != nil
                    }
                }
                #endif
                return (visits, try store.attendanceCorrectionMenus(for: recorded), try? store.dayAttendeePlans(),
                        soloConflicts, prepaidReviews, try store.hasBillingHistory(for: query.clientID))
            }
            guard !Task.isCancelled, query == request else { return }
            visits = rows
            self.hasBillingHistory = hasBillingHistory
            corrections = menus
            if let plans { attendeePlans = plans }
            attendeePlansUnavailable = plans == nil
            soloAttendanceReviews = conflicts
            #if DEBUG || SLOTIT_CUSTOMER_SYNC
            prepaidSessionReviews = prepaidReviews
            #endif
            loadFailed = false
        } catch {
            guard !Task.isCancelled, query == request else { return }
            loadFailed = true
        }
    }

    private func perform(_ action: () throws -> Void) {
        do { try action() }
        catch { self.error = saveMessage(error) }
        reload()
    }
}

private struct SessionColumnFitting: NSViewRepresentable {
    let contentWidth: (String) -> CGFloat
    let onDoubleClick: (Int) -> Void

    func makeNSView(context: Context) -> DividerMonitor { DividerMonitor() }

    func updateNSView(_ view: DividerMonitor, context: Context) {
        view.contentWidth = contentWidth
        view.onDoubleClick = onDoubleClick
    }

    final class DividerMonitor: NSView {
        var contentWidth: ((String) -> CGFloat)?
        var onDoubleClick: ((Int) -> Void)?
        private var eventMonitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let eventMonitor { NSEvent.removeMonitor(eventMonitor) }
            eventMonitor = nil
            guard window != nil else { return }
            // Observe the native header without taking over SwiftUI's table delegate or its drag handling.
            eventMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
                guard let self else { return event }
                if self.fitColumn(for: event) || self.openRow(for: event) { return nil }
                return event
            }
        }

        private func openRow(for event: NSEvent) -> Bool {
            guard event.clickCount == 2, event.window === window, let onDoubleClick, let table = enclosingTable() else { return false }
            let point = table.convert(event.locationInWindow, from: nil)
            guard table.visibleRect.contains(point) else { return false }
            let row = table.row(at: point)
            let column = table.column(at: point)
            guard row >= 0, column >= 0, !table.tableColumns[column].title.isEmpty else { return false }
            if buttonClick(table.hitTest(point)) { return false }
            onDoubleClick(row)
            return true
        }

        private func buttonClick(_ view: NSView?) -> Bool {
            var current = view
            var depth = 0
            while let view = current, depth < 8 {
                if view is NSButton { return true }
                if view is NSTableRowView || view is NSTableView { return false }
                current = view.superview
                depth += 1
            }
            return false
        }

        private func fitColumn(for event: NSEvent) -> Bool {
            guard event.clickCount == 2, let window, event.window === window,
                  let contentWidth, let table = enclosingTable(), table.allowsColumnResizing,
                  let header = table.headerView else { return false }
            let point = header.convert(event.locationInWindow, from: nil)
            guard header.visibleRect.contains(point) else { return false }
            for (index, column) in table.tableColumns.enumerated() where !column.isHidden {
                let divider = header.headerRect(ofColumn: index).maxX
                guard abs(divider - point.x) <= 4, column.resizingMask.contains(.userResizingMask) else { continue }
                let fitted = ceil(max(column.headerCell.cellSize.width, contentWidth(column.title) + 10))
                let resizing = table.columnAutoresizingStyle
                table.columnAutoresizingStyle = .noColumnAutoresizing
                column.width = min(column.maxWidth, max(column.minWidth, fitted))
                table.tile()
                table.columnAutoresizingStyle = resizing
                return true
            }
            return false
        }

        private func enclosingTable() -> NSTableView? {
            var ancestor = superview
            while let view = ancestor {
                if let table = Self.firstTable(in: view) { return table }
                ancestor = view.superview
            }
            return nil
        }

        private static func firstTable(in view: NSView) -> NSTableView? {
            (view as? NSTableView) ?? view.subviews.lazy.compactMap { firstTable(in: $0) }.first
        }
    }
}

private struct SoloAttendanceChoice: Identifiable {
    let appointment: Appointment
    let corrections: [AttendanceCorrectionPreview]
    var id: UUID { appointment.id }
}

private struct SoloAttendanceSheet: View {
    let choice: SoloAttendanceChoice
    let correct: (AttendanceCorrectionPreview) -> Void

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Attendance").font(.headline).accessibilityAddTraits(.isHeader)
            Text(choice.appointment.displayName).foregroundStyle(.secondary)
            ForEach(Array(choice.corrections.enumerated()), id: \.offset) { _, preview in
                Button(attendanceCorrectionLabel(preview)) { correct(preview) }
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(22)
        .frame(width: 360)
    }
}

private struct SessionCellText: View {
    let text: String
    let detail: String?

    init(_ text: String, detail: String? = nil) {
        self.text = text
        self.detail = detail
    }

    var body: some View {
        let label = Text(verbatim: text).lineLimit(1)
        if let detail, detail != text {
            label.help(detail).accessibilityLabel(detail)
        } else {
            ViewThatFits(in: .horizontal) {
                label.fixedSize(horizontal: true, vertical: false)
                label.help(text)
            }
        }
    }
}

private struct SessionSleepSheet: View {
    let issue: String
    let onSave: (Date) throws -> Void
    private let earliestDate: Date
    @Environment(\.dismiss) private var dismiss
    @State private var date: Date
    @State private var error: String?

    init(issue: String, calendar: Calendar, onSave: @escaping (Date) throws -> Void) {
        let now = Date.now
        let tomorrow = calendar.dateInterval(of: .day, for: now)?.end ?? now
        self.issue = issue
        self.onSave = onSave
        earliestDate = tomorrow
        _date = State(initialValue: tomorrow)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Sleep Until").font(.headline).accessibilityAddTraits(.isHeader)
            Text(issue).foregroundStyle(.secondary)
            DatePicker("Wake date", selection: $date, in: earliestDate..., displayedComponents: .date)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Sleep", action: save).keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(minWidth: 300)
        .saveError($error)
    }

    private func save() {
        do {
            try onSave(date)
            dismiss()
        } catch {
            self.error = saveMessage(error)
        }
    }
}
