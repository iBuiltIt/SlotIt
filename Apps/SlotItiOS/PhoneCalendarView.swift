import SwiftUI

struct PhoneCalendarJump: Equatable {
    enum Source: Equatable {
        case history(UUID)
        case overview

        var workspacePage: PhoneWorkspacePage {
            switch self {
            case .history: .clients
            case .overview: .overview
            }
        }
    }

    let id = UUID()
    let visitID: UUID
    let date: Date
    var source: Source? = nil
}

struct PhoneCalendarForward: View {
    let source: PhoneCalendarJump.Source
    @Environment(\.phoneWorkspaceNavigation) private var navigation

    var body: some View {
        if let history = navigation?.calendarHistory, history.forwardSource == source {
            Button { history.forwardRequest = UUID() } label: {
                Label("Forward", systemImage: "chevron.forward")
            }
            .keyboardShortcut("]", modifiers: .command)
            .accessibilityIdentifier("calendar.forward")
        }
    }
}

struct PhoneCalendarDaySelection {
    let date: Binding<Date>
    let visitID: UUID?
}

struct PhoneCalendarView<DayContent: View>: View {
    let practice: PhonePractice
    let pendingJump: PhoneCalendarJump?
    let dataRevision: Int
    private let dayContent: (PhoneCalendarDaySelection) -> DayContent

    @State private var page: Page
    @State private var backPages: [HistoryEntry] = []
    @State private var forwardPages: [HistoryEntry] = []
    @State private var filter = ""
    @State private var showingFilter = false
    @State private var display: PhoneCalendarProjection?
    @State private var displayedKey: LoadKey?
    @State private var failure: LoadKey?
    @State private var reload = 0
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.locale) private var locale
    @Environment(\.phoneWorkspaceNavigation) private var navigation

    private struct Page {
        let id = UUID()
        var period: PhoneCalendarPeriod
        var date: Date
        var visitID: UUID? = nil
        var scrollMark: String? = nil
        var showsAllVisits = false
    }

    private struct HistoryEntry {
        let page: Page
        let filter: String
        let showingFilter: Bool
        var source: PhoneCalendarJump.Source? = nil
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
         @ViewBuilder dayContent: @escaping (PhoneCalendarDaySelection) -> DayContent) {
        self.practice = practice
        self.pendingJump = pendingJump
        self.dataRevision = dataRevision
        self.dayContent = dayContent
        _page = State(initialValue: Page(period: .day, date: practice.calendar.startOfDay(for: practice.now)))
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
                    ToolbarItemGroup(placement: .bottomBar) {
                        if !backPages.isEmpty || !forwardPages.isEmpty {
                            Button(action: back) { Label("Back", systemImage: "chevron.backward") }
                                .disabled(backPages.isEmpty)
                                .keyboardShortcut("[", modifiers: .command)
                                .accessibilityIdentifier("calendar.back")
                            Spacer()
                            Button(action: forward) { Label("Forward", systemImage: "chevron.forward") }
                                .disabled(forwardPages.isEmpty)
                                .keyboardShortcut("]", modifiers: .command)
                                .accessibilityIdentifier("calendar.forward")
                        }
                    }
                    ToolbarItemGroup(placement: .topBarLeading) {
                        PhoneWorkspaceMenu()
                        Button("Today", action: showToday)
                            .accessibilityIdentifier(pagingID("today"))
                    }
                    if page.period == .week || page.period == .month {
                        ToolbarItem(placement: .topBarTrailing) {
                            Button {
                                showingFilter.toggle()
                            } label: {
                                Label("Filter by client", systemImage: filter.isEmpty
                                      ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill")
                            }
                            .accessibilityIdentifier("calendar.filter")
                        }
                    }
                }
                .task(id: LoadRequest(key: key, reload: reload, dataRevision: dataRevision)) { await load(key) }
                .onChange(of: scenePhase) { _, phase in if phase == .active { reload += 1 } }
                .onChange(of: pendingJump, initial: true) {
                    if let pendingJump { openDay(pendingJump.date, visitID: pendingJump.visitID) }
                }
                .onChange(of: navigation?.calendarHistory.jump, initial: true) {
                    guard let navigation, let request = navigation.calendarHistory.jump else { return }
                    navigation.calendarHistory.jump = nil
                    openDay(request.date, visitID: request.visitID, source: request.source)
                }
                .onChange(of: navigation?.calendarHistory.forwardRequest) {
                    if navigation?.calendarHistory.forwardSource == forwardPages.last?.source { forward() }
                }
        }
        .environment(\.calendar, calendar)
        .environment(\.timeZone, calendar.timeZone)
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
            if showingFilter && (page.period == .week || page.period == .month) {
                HStack {
                    TextField("Filter by client", text: $filter)
                        .textFieldStyle(.roundedBorder)
                        .accessibilityIdentifier("calendar.filter.query")
                    if !filter.isEmpty { Button("Clear") { filter = "" } }
                }
                .padding([.horizontal, .bottom])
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
            dayContent(PhoneCalendarDaySelection(date: Binding(get: { page.date }, set: setDate), visitID: page.visitID))
        case .week, .month:
            if let display, displayedKey == key {
                let query = filter.trimmingCharacters(in: .whitespacesAndNewlines)
                let days = display.days.map { $0.matching(query) }
                if page.period == .week {
                    PhoneCalendarWeekView(days: days, selected: page.date, calendar: calendar,
                                          scrollMark: scrollBinding, clock: { practice.now }, openDay: { openDay($0, visitID: $1) })
                        .refreshable { await load(key) }
                } else {
                    PhoneCalendarMonthView(days: days, selected: page.date, calendar: calendar,
                                           scrollMark: scrollBinding, showsAll: $page.showsAllVisits,
                                           clock: { practice.now }, selectDay: setDate, openDay: { openDay($0, visitID: $1) })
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
        failure = nil
        do {
            let snapshot = try await practice.reader.read { try PhoneCalendarProjection.read(days, from: $0) }
            guard !Task.isCancelled, requested == key else { return }
            display = snapshot
            displayedKey = requested
        } catch {
            if !Task.isCancelled, requested == key { failure = requested }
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
        switch page.period {
        case .day: break
        case .week: page.scrollMark = PhoneCalendarWeekView.dayMark(page.date)
        case .month: page.scrollMark = "month.grid"
        case .year: page.scrollMark = PhoneCalendarYearView.monthMark(page.date, calendar: calendar)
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
        page = Page(period: period, date: page.date)
        updateScrollMark()
    }

    private func openDay(_ date: Date, visitID: UUID?, source: PhoneCalendarJump.Source? = nil) {
        let destination = calendar.startOfDay(for: date)
        guard source != nil || page.period != .day || page.date != destination || page.visitID != visitID else { return }
        jump(to: Page(period: .day, date: destination, visitID: visitID), source: source)
    }

    private func openMonth(_ month: Date) {
        guard let days = calendar.range(of: .day, in: .month, for: month) else { return }
        let goalDay = min(calendar.component(.day, from: page.date), days.count)
        let date = calendar.date(byAdding: .day, value: goalDay - 1, to: month) ?? month
        jump(to: Page(period: .month, date: date, scrollMark: "month.grid"))
    }

    private func jump(to destination: Page, source: PhoneCalendarJump.Source? = nil) {
        backPages.append(historyEntry(source: source))
        if backPages.count > 40 { backPages.removeFirst() }
        forwardPages.removeAll()
        navigation?.calendarHistory.forwardSource = nil
        page = destination
    }

    private func back() {
        guard let previous = backPages.popLast() else { return }
        forwardPages.append(historyEntry(source: previous.source))
        restore(previous)
        navigation?.calendarHistory.forwardSource = previous.source
        if let source = previous.source { navigation?.page.wrappedValue = source.workspacePage }
    }

    private func forward() {
        guard let next = forwardPages.popLast() else { return }
        backPages.append(historyEntry(source: next.source))
        restore(next)
        navigation?.calendarHistory.forwardSource = nil
        if next.source != nil { navigation?.page.wrappedValue = .calendar }
    }

    private func historyEntry(source: PhoneCalendarJump.Source?) -> HistoryEntry {
        HistoryEntry(page: page, filter: filter, showingFilter: showingFilter, source: source)
    }

    private func restore(_ entry: HistoryEntry) {
        page = entry.page
        filter = entry.filter
        showingFilter = entry.showingFilter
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
