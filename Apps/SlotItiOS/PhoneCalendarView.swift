import SlotItDomain
import SlotItStore
import SwiftUI

struct PhoneCalendarJump: Equatable {
    let visitID: UUID
    let date: Date
}

struct PhoneCalendarPosition {
    struct Page {
        let id = UUID()
        var period: PhoneCalendarPeriod
        var date: Date
        var visitID: UUID? = nil
        var scrollMark: String? = nil
        var showsAllVisits = false
    }

    var page: Page

    init(date: Date) {
        page = Page(period: .day, date: date)
    }
}

struct PhoneCalendarDaySelection {
    let date: Binding<Date>
    let visitID: UUID?
    var visibleClientIDs: Set<UUID> = []
}

struct PhoneCalendarView<DayContent: View>: View {
    let practice: PhonePractice
    let pendingJump: PhoneCalendarJump?
    let dataRevision: Int
    private let scheduleHistory: PhoneScheduleHistory?
    private let writesEnabled: () -> Bool
    private let onLocalEdit: () -> Void
    private let dayContent: (PhoneCalendarDaySelection) -> DayContent

    @State private var standaloneNavigation = PhoneWorkspaceNavigation()
    @State private var display: PhoneCalendarProjection?
    @State private var displayedKey: LoadKey?
    @State private var failure: LoadKey?
    @State private var reload = 0
    @State private var removal: PhoneCalendarProjection.Visit?
    @State private var scheduleError: String?
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.locale) private var locale
    @Environment(\.phoneWorkspaceNavigation) private var navigation

    private var history: PhoneWorkspaceNavigation { navigation ?? standaloneNavigation }

    private var position: PhoneCalendarPosition {
        get { history.calendar ?? PhoneCalendarPosition(date: initialDate) }
        nonmutating set { history.calendar = newValue }
    }

    private var initialDate: Date { practice.calendar.startOfDay(for: practice.now) }
    private var canEditSchedule: Bool { scheduleHistory != nil && writesEnabled() }

    private var page: PhoneCalendarPosition.Page {
        get { position.page }
        nonmutating set { position.page = newValue }
    }

    private var clientFilter: Binding<ClientViewFilter> {
        Binding(get: { history.clientFilter }, set: { history.clientFilter = $0 })
    }

    private struct LoadKey: Equatable {
        let period: PhoneCalendarPeriod
        let start: Date
    }

    private struct LoadRequest: Equatable {
        let key: LoadKey
        let reload: Int
        let dataRevision: Int
    }

    init(practice: PhonePractice, pendingJump: PhoneCalendarJump? = nil, dataRevision: Int = 0,
         scheduleHistory: PhoneScheduleHistory? = nil, writesEnabled: @escaping () -> Bool = { true },
         onLocalEdit: @escaping () -> Void = {},
         @ViewBuilder dayContent: @escaping (PhoneCalendarDaySelection) -> DayContent) {
        self.practice = practice
        self.pendingJump = pendingJump
        self.dataRevision = dataRevision
        self.scheduleHistory = scheduleHistory
        self.writesEnabled = writesEnabled
        self.onLocalEdit = onLocalEdit
        self.dayContent = dayContent
    }

    var body: some View {
        NavigationStack {
            content
                .navigationTitle(page.period.rawValue)
                .navigationBarTitleDisplayMode(.inline)
                .safeAreaInset(edge: .top, spacing: 0) {
                    VStack(spacing: 0) {
                        picker
                        controls
                        if failure == key && displayedKey == key { retryRow }
                    }
                }
                .toolbar {
                    PhoneWorkspaceMenuItem()
                    ToolbarItem(placement: .topBarLeading) {
                        Button("Today", action: showToday)
                            .accessibilityIdentifier(pagingID("today"))
                    }
                    ToolbarItem(placement: .topBarTrailing) {
                        ClientFilterButtons(filter: clientFilter)
                    }
                    if page.period == .week || page.period == .month {
                        if canEditSchedule, let scheduleHistory, scheduleHistory.undoTitle != nil || scheduleHistory.redoTitle != nil {
                            ToolbarItem(placement: .topBarTrailing) {
                                scheduleActions(scheduleHistory)
                            }
                        }
                    }
                }
                .task(id: LoadRequest(key: key, reload: reload, dataRevision: dataRevision)) { await load(key) }
                .onChange(of: scenePhase) { _, phase in if phase == .active { reload += 1 } }
                .onChange(of: pendingJump, initial: true) {
                    if let pendingJump { openDay(pendingJump.date, visitID: pendingJump.visitID) }
                }
                .onAppear {
                    if history.calendar == nil { history.calendar = PhoneCalendarPosition(date: initialDate) }
                }
        }
        .alert("Remove this visit?", isPresented: Binding(
            get: { removal != nil }, set: { if !$0 { removal = nil } }
        ), presenting: removal) { visit in
            Button("Keep Visit", role: .cancel) {}
            Button("Remove This Visit", role: .destructive) { removeVisit(visit) }
        } message: { visit in
            if let time = visit.time { Text("\(visit.name) · \(PhoneStandingFormatting.dateTime(time))") }
        }
        .alert("Couldn’t update the calendar", isPresented: Binding(
            get: { scheduleError != nil }, set: { if !$0 { scheduleError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(scheduleError ?? "")
        }
        .safeAreaInset(edge: .bottom, alignment: .leading, spacing: 0) {
            if navigation == nil {
                PhoneNavigationControls(canGoBack: history.canGoBack, canGoForward: history.canGoForward,
                                        back: history.back, forward: history.forward)
            }
        }
        .environment(\.calendar, calendar)
        .environment(\.timeZone, calendar.timeZone)
    }

    private func scheduleActions(_ scheduleHistory: PhoneScheduleHistory) -> some View {
        Menu {
            if let undo = scheduleHistory.undoTitle {
                Button("Undo \(undo)") { reverse(.undo) }
            }
            if let redo = scheduleHistory.redoTitle {
                Button("Redo \(redo)") { reverse(.redo) }
            }
        } label: {
            Label("Calendar actions", systemImage: "ellipsis.circle")
        }
        .accessibilityIdentifier("calendar.schedule-actions")
    }

    private var picker: some View {
        VStack(spacing: 0) {
            Picker("Calendar view", selection: Binding(get: { page.period }, set: switchPeriod)) {
                ForEach(PhoneCalendarPeriod.allCases) { period in Text(period.rawValue).tag(period) }
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("calendar.period")
            .padding(.horizontal)
            .padding(.vertical, 8)
            if clientFilter.wrappedValue.chooserOpen {
                PhoneClientFilterChooser(practice: practice, filter: clientFilter, dataRevision: dataRevision)
            }
            Divider()
        }
        .background(.regularMaterial)
    }

    private var controls: some View {
        PhoneDatePager {
            Button { shift(by: -1) } label: {
                Label("Previous \(page.period.rawValue.lowercased())", systemImage: "chevron.left")
                    .labelStyle(.iconOnly)
                    .frame(minWidth: 44, minHeight: 44)
            }
            .keyboardShortcut(.leftArrow, modifiers: .option)
            .accessibilityIdentifier(pagingID("previous"))
        } date: {
            if page.period == .day {
                ViewThatFits(in: .horizontal) {
                    dayDate
                    dayDate.dynamicTypeSize(...DynamicTypeSize.accessibility4)
                    dayDate.dynamicTypeSize(...DynamicTypeSize.accessibility3)
                    dayDate.dynamicTypeSize(...DynamicTypeSize.accessibility2)
                    dayDate.dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                }
            } else {
                datePicker
            }
        } next: {
            Button { shift(by: 1) } label: {
                Label("Next \(page.period.rawValue.lowercased())", systemImage: "chevron.right")
                    .labelStyle(.iconOnly)
                    .frame(minWidth: 44, minHeight: 44)
            }
            .keyboardShortcut(.rightArrow, modifiers: .option)
            .accessibilityIdentifier(pagingID("next"))
        }
        .padding(.horizontal)
        .background(.regularMaterial)
    }

    private var dayDate: some View {
        let format = Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone)
        return HStack(spacing: 8) {
            Text(page.date.formatted(format.weekday(.abbreviated)))
                .accessibilityLabel(page.date.formatted(format.weekday(.wide)))
                .accessibilityIdentifier("day.weekday")
            datePicker
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private var datePicker: some View {
        DatePicker("Calendar date", selection: Binding(get: { page.date }, set: selectDateAndReveal), displayedComponents: .date)
            .labelsHidden()
            .accessibilityIdentifier(pagingID("date"))
    }

    private func pagingID(_ control: String) -> String {
        (page.period == .day ? "day." : "calendar.") + control
    }

    private var retryRow: some View {
        HStack {
            Text("Couldn’t refresh the calendar.")
            Spacer()
            Button("Try Again") { reload += 1 }
        }
        .font(.subheadline)
        .padding(.horizontal)
        .padding(.vertical, 6)
        .background(.regularMaterial)
    }

    @ViewBuilder
    private var content: some View {
        switch page.period {
        case .day:
            dayContent(PhoneCalendarDaySelection(date: Binding(get: { page.date }, set: setDate), visitID: page.visitID,
                                                 visibleClientIDs: clientFilter.wrappedValue.applied))
        case .week, .month:
            if let display, displayedKey == key {
                let days = display.days.map { $0.matching(clientFilter.wrappedValue.applied) }
                let requestRemoval: ((PhoneCalendarProjection.Visit) -> Void)? = canEditSchedule ? { removal = $0 } : nil
                if page.period == .week {
                    PhoneCalendarWeekView(days: days, selected: page.date, calendar: calendar,
                                          scrollMark: scrollBinding, clock: { practice.now },
                                          birthdayCandidates: display.birthdayCandidates,
                                          includedClientIDs: clientFilter.wrappedValue.applied,
                                          openDay: { openDay($0, visitID: $1) }, removeVisit: requestRemoval)
                        .refreshable { await load(key) }
                } else {
                    PhoneCalendarMonthView(days: days, selected: page.date, calendar: calendar,
                                           scrollMark: scrollBinding, showsAll: Binding(get: { page.showsAllVisits }, set: { page.showsAllVisits = $0 }),
                                           clock: { practice.now },
                                           birthdayCandidates: display.birthdayCandidates,
                                           includedClientIDs: clientFilter.wrappedValue.applied,
                                           selectDay: setDate,
                                           openDay: { openDay($0, visitID: $1) }, removeVisit: requestRemoval)
                        .refreshable { await load(key) }
                }
            } else if failure == key {
                ContentUnavailableView {
                    Label("Couldn’t load the calendar", systemImage: "calendar.badge.exclamationmark")
                } actions: {
                    Button("Try Again") { reload += 1 }
                }
            } else {
                ProgressView("Loading the calendar…")
            }
        case .year:
            PhoneCalendarYearView(selected: page.date, calendar: calendar, scrollMark: scrollBinding,
                                  clock: { practice.now }, openMonth: openMonth)
        }
    }

    private var calendar: Calendar {
        var calendar = practice.calendar
        calendar.firstWeekday = 1
        return calendar
    }

    private var key: LoadKey {
        LoadKey(period: page.period, start: page.period.start(containing: page.date, calendar: calendar))
    }

    private var scrollBinding: Binding<String?> {
        let id = page.id
        return Binding(get: { page.id == id ? page.scrollMark : nil }, set: { mark in
            if page.id == id { page.scrollMark = mark }
        })
    }

    private func load(_ requested: LoadKey) async {
        guard requested.period == .week || requested.period == .month else { return }
        let days = requested.period.days(containing: requested.start, calendar: calendar)
        let includesRemoval = scheduleHistory != nil
        failure = nil
        do {
            let snapshot = try await practice.reader.read {
                try PhoneCalendarProjection.read(days, from: $0, includesRemoval: includesRemoval)
            }
            guard !Task.isCancelled, requested == key else { return }
            display = snapshot
            displayedKey = requested
        } catch {
            if !Task.isCancelled, requested == key { failure = requested }
        }
    }

    private func removeVisit(_ visit: PhoneCalendarProjection.Visit) {
        guard canEditSchedule, let scheduleHistory, let target = visit.removal, let time = visit.time else { return }
        guard time.start > practice.now else {
            scheduleError = "This visit has already started."
            return
        }
        do {
            let record: (BookingEditReceipt) -> Void = { scheduleHistory.record($0, title: "Remove Visit") }
            switch target {
            case .booking(let appointment, let revisions):
                try practice.store.cancelUnrecordedBooking(appointment, expectedRevisionIDs: revisions,
                                                           reason: "Removed from calendar", recording: record)
            case .proposal(let proposal):
                let date = try AppointmentTime(civilDate: proposal.civilDate, minuteOfDay: 720, zone: time.zone, duration: 1)
                try practice.store.cancelStandingVisit(slotID: proposal.slot.id, on: date.start, reason: "Skipped this repeat",
                                                      expectedProposal: proposal, recording: record)
            }
            keepScrollWhenRemoving(visit.id)
            onLocalEdit()
        } catch {
            scheduleError = "The visit couldn’t be removed. Review the current schedule and try again."
            reload += 1
        }
    }

    private func keepScrollWhenRemoving(_ id: String) {
        let row = "visit.\(id)"
        if page.period == .week, let day = display?.days.first(where: { page.scrollMark == PhoneCalendarWeekView.rowMark(row, on: $0.date) }) {
            page.scrollMark = PhoneCalendarWeekView.dayMark(day.date)
        } else if page.period == .month, page.scrollMark == PhoneCalendarMonthView.rowMark(row) {
            page.scrollMark = PhoneCalendarMonthView.selectionMark
        }
    }

    private func reverse(_ direction: PhoneScheduleHistory.Direction) {
        guard canEditSchedule, let scheduleHistory else { return }
        do {
            if try scheduleHistory.perform(direction, in: practice.store) { onLocalEdit() }
        } catch {
            scheduleError = "The calendar has changed. Review the schedule and try again."
            reload += 1
        }
    }

    private func showToday() {
        selectDateAndReveal(practice.now)
    }

    private func shift(by direction: Int) {
        if let date = calendar.date(byAdding: page.period.unit, value: direction, to: page.date) {
            selectDateAndReveal(date)
        }
    }

    private func selectDateAndReveal(_ date: Date) {
        setDate(date)
        updateScrollMark()
    }

    private func updateScrollMark() {
        page.scrollMark = scrollMark(for: page.period)
    }

    private func scrollMark(for period: PhoneCalendarPeriod) -> String? {
        switch period {
        case .day: nil
        case .week: PhoneCalendarWeekView.dayMark(page.date)
        case .month: "month.grid"
        case .year: PhoneCalendarYearView.monthMark(page.date, calendar: calendar)
        }
    }

    private func setDate(_ date: Date) {
        let day = calendar.startOfDay(for: date)
        if page.date != day {
            page.date = day
            page.showsAllVisits = false
            page.visitID = nil
        }
    }

    private func switchPeriod(_ period: PhoneCalendarPeriod) {
        guard period != page.period else { return }
        jump(to: .init(period: period, date: page.date, scrollMark: scrollMark(for: period)))
    }

    private func openDay(_ date: Date, visitID: UUID?) {
        let destination = calendar.startOfDay(for: date)
        guard page.period != .day || page.date != destination || page.visitID != visitID else { return }
        jump(to: .init(period: .day, date: destination, visitID: visitID))
    }

    private func openMonth(_ month: Date) {
        guard let days = calendar.range(of: .day, in: .month, for: month) else { return }
        let goalDay = min(calendar.component(.day, from: page.date), days.count)
        let date = calendar.date(byAdding: .day, value: goalDay - 1, to: month) ?? month
        jump(to: .init(period: .month, date: date, scrollMark: "month.grid"))
    }

    private func jump(to destination: PhoneCalendarPosition.Page) {
        var next = position
        next.page = destination
        history.openCalendar(next)
    }
}

struct PhoneClientFilterChooser: View {
    let practice: PhonePractice
    @Binding var filter: ClientViewFilter
    var dataRevision: Int
    var includesHorizontalPadding = true
    @State private var clients: [Client] = []
    @State private var loaded = false
    @State private var failed = false
    @State private var retry = 0
    @FocusState private var searchFocused: Bool

    private struct LoadKey: Equatable {
        let open: Bool
        let revision: Int
        let retry: Int
    }

    var body: some View {
        Group {
            if failed {
                HStack {
                    Text("Couldn’t load clients.")
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Try Again") {
                        failed = false
                        retry += 1
                    }
                }
                .padding(.bottom)
                .modifier(PhoneClientFilterPadding(includesHorizontalPadding: includesHorizontalPadding))
            } else if !loaded {
                ProgressView("Loading clients")
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.bottom)
                    .modifier(PhoneClientFilterPadding(includesHorizontalPadding: includesHorizontalPadding))
            } else {
                ClientFilterChooser(filter: $filter, clients: clients, searchFocused: $searchFocused, fillsWidth: true)
                    .padding(.bottom)
                    .modifier(PhoneClientFilterPadding(includesHorizontalPadding: includesHorizontalPadding))
            }
        }
        .task(id: LoadKey(open: filter.chooserOpen, revision: dataRevision, retry: retry)) {
            guard filter.chooserOpen else { return }
            let today = AppointmentTime.dayKey(practice.now, in: practice.calendar)
            do {
                let found = try await practice.reader.read { try $0.clients() }
                guard !Task.isCancelled else { return }
                clients = found.filter { !$0.isArchived(on: today) }
                loaded = true
                failed = false
            } catch is CancellationError {
                return
            } catch {
                if !Task.isCancelled { failed = true }
            }
        }
    }
}

private struct PhoneClientFilterPadding: ViewModifier {
    let includesHorizontalPadding: Bool

    @ViewBuilder func body(content: Content) -> some View {
        if includesHorizontalPadding {
            content.padding(.horizontal)
        } else {
            content
        }
    }
}

struct PhoneDatePager<Previous: View, DateControl: View, Next: View>: View {
    private let minimumSpacing: CGFloat?
    private let previous: Previous
    private let date: DateControl
    private let next: Next

    init(minimumSpacing: CGFloat? = nil, @ViewBuilder previous: () -> Previous,
         @ViewBuilder date: () -> DateControl, @ViewBuilder next: () -> Next) {
        self.minimumSpacing = minimumSpacing
        self.previous = previous()
        self.date = date()
        self.next = next()
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack {
                previous
                Spacer(minLength: minimumSpacing)
                date
                Spacer(minLength: minimumSpacing)
                next
            }
            VStack(spacing: 4) {
                date
                HStack {
                    previous
                    Spacer(minLength: minimumSpacing)
                    next
                }
            }
        }
        .frame(maxWidth: .infinity)
    }
}
