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
    var filter = ""
    var showingFilter = false

    init(date: Date) {
        page = Page(period: .day, date: date)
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

    @State private var standaloneNavigation = PhoneWorkspaceNavigation()
    @State private var display: PhoneCalendarProjection?
    @State private var displayedKey: LoadKey?
    @State private var failure: LoadKey?
    @State private var reload = 0
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.locale) private var locale
    @Environment(\.phoneWorkspaceNavigation) private var navigation

    private var history: PhoneWorkspaceNavigation { navigation ?? standaloneNavigation }

    private var position: PhoneCalendarPosition {
        get { history.calendar ?? PhoneCalendarPosition(date: initialDate) }
        nonmutating set { history.calendar = newValue }
    }

    private var initialDate: Date { practice.calendar.startOfDay(for: practice.now) }

    private var page: PhoneCalendarPosition.Page {
        get { position.page }
        nonmutating set { position.page = newValue }
    }

    private var filter: String {
        get { position.filter }
        nonmutating set { position.filter = newValue }
    }

    private var showingFilter: Bool {
        get { position.showingFilter }
        nonmutating set { position.showingFilter = newValue }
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
                        CalendarPracticeTimeNote(practiceTimeZone: calendar.timeZone)
                        if failure == key && displayedKey == key { retryRow }
                    }
                }
                .toolbar {
                    PhoneWorkspaceMenuItem()
                    ToolbarItem(placement: .topBarLeading) {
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
                .onAppear {
                    if history.calendar == nil { history.calendar = PhoneCalendarPosition(date: initialDate) }
                }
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
                    TextField("Filter by client", text: Binding(get: { filter }, set: { filter = $0 }))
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
                                           scrollMark: scrollBinding, showsAll: Binding(get: { page.showsAllVisits }, set: { page.showsAllVisits = $0 }),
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
