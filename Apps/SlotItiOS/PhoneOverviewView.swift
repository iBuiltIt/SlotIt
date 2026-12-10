import SlotItDomain
import SwiftUI

struct PhoneOverviewView: View {
    let practice: PhonePractice
    var isVisible = true
    var dataRevision = 0
    @Environment(\.phoneWorkspaceNavigation) private var navigation

    @Environment(\.scenePhase) private var scenePhase
    @AccessibilityFocusState private var focusedVisitID: UUID?
    @State private var selected: Date?
    @State private var mode = PhoneCalendarPeriod.week
    @State private var expanded = Set<PracticeOverview.Subject>()
    @State private var lastOpenedVisitID: UUID?
    @State private var loaded: Loaded?
    @State private var failed: DateInterval?
    @State private var retry = 0
    @State private var standaloneFilter = ClientViewFilter()

    private var clientFilter: Binding<ClientViewFilter> {
        Binding(get: { navigation?.clientFilter ?? standaloneFilter }, set: { value in
            if let navigation { navigation.clientFilter = value }
            else { standaloneFilter = value }
        })
    }

    private struct Loaded {
        let period: DateInterval
        let report: PracticeOverview
    }

    private struct Request: Equatable {
        let period: DateInterval?
        let scenePhase: ScenePhase
        let isVisible: Bool
        let dataRevision: Int
        let retry: Int
    }

    private struct Reveal: Equatable {
        let isVisible: Bool
        let period: DateInterval?
        let visitID: UUID?
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                controls
                Divider()
                if let loaded, loaded.period == period {
                    reportScroll(loaded.report.limited(to: clientFilter.wrappedValue.applied, asOf: practice.now))
                } else if let failed, failed == period {
                    ContentUnavailableView {
                        Label("Couldn’t load Overview", systemImage: "exclamationmark.circle")
                    } actions: {
                        Button("Try Again") { retry += 1 }
                    }
                } else {
                    ProgressView("Loading Overview…").frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .navigationTitle("Overview")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                PhoneWorkspaceMenuItem()
                ToolbarItem(placement: .topBarLeading) {
                    Button("Today") { select(practice.now) }
                        .accessibilityIdentifier("overview.today")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    ClientFilterButtons(filter: clientFilter)
                }
            }
            .task(id: Request(period: period, scenePhase: scenePhase, isVisible: isVisible,
                              dataRevision: dataRevision, retry: retry)) {
                if selected == nil { selected = date }
                guard isVisible, scenePhase == .active, let period else { return }
                await load(period)
            }
        }
        .environment(\.calendar, calendar)
        .environment(\.timeZone, calendar.timeZone)
    }

    private var calendar: Calendar {
        var calendar = practice.calendar
        calendar.firstWeekday = 1
        return calendar
    }

    private var date: Date {
        selected ?? calendar.startOfDay(for: practice.now)
    }

    private var period: DateInterval? {
        calendar.dateInterval(of: mode.unit, for: date)
    }

    private var controls: some View {
        VStack(spacing: 8) {
            Picker("Overview period", selection: Binding(get: { mode }, set: { mode = $0; lastOpenedVisitID = nil })) {
                ForEach(PhoneCalendarPeriod.allCases) { period in Text(period.rawValue).tag(period) }
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("overview.period")

            PhoneDatePager(minimumSpacing: 4) {
                pageButton(-1, title: "Previous \(mode.rawValue.lowercased())", icon: "chevron.left", id: "overview.previous")
            } date: {
                DatePicker("Overview date", selection: Binding(get: { date }, set: select), displayedComponents: .date)
                    .labelsHidden()
                    .accessibilityIdentifier("overview.date")
            } next: {
                pageButton(1, title: "Next \(mode.rawValue.lowercased())", icon: "chevron.right", id: "overview.next")
            }

            if let period {
                Text(PhoneOverviewLabels.period(period, mode: mode, calendar: calendar))
                    .font(.headline)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("overview.period.title")
            }
            if clientFilter.wrappedValue.chooserOpen {
                PhoneClientFilterChooser(practice: practice, filter: clientFilter, dataRevision: dataRevision,
                                         includesHorizontalPadding: false)
            }
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
        .background(.regularMaterial)
    }

    private func pageButton(_ increment: Int, title: String, icon: String, id: String) -> some View {
        Button { page(increment) } label: {
            Label(title, systemImage: icon)
                .labelStyle(.iconOnly)
                .frame(minWidth: 44, minHeight: 44)
        }
        .keyboardShortcut(increment < 0 ? .leftArrow : .rightArrow, modifiers: .option)
        .accessibilityIdentifier(id)
    }

    private func select(_ date: Date) {
        selected = calendar.startOfDay(for: date)
        lastOpenedVisitID = nil
    }

    private func page(_ increment: Int) {
        if let moved = calendar.date(byAdding: mode.unit, value: increment, to: date) { select(moved) }
    }

    private func reportScroll(_ report: PracticeOverview) -> some View {
        ScrollViewReader { scroll in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    if let failed, failed == period {
                        HStack {
                            Text("Couldn’t refresh Overview.")
                            Spacer()
                            Button("Try Again") { retry += 1 }
                        }
                        .font(.subheadline)
                    }
                    PhoneOverviewTotals(report: report)
                    Divider()
                    if report.visits.isEmpty {
                        Text(clientFilter.wrappedValue.isActive ? "No sessions for the selected clients." : "No sessions in this period.")
                            .foregroundStyle(.secondary)
                    } else if mode == .day {
                        ForEach(report.visits) { visit in visitRow(visit, report: report) }
                    } else {
                        ForEach(report.breakdown) { subject in
                            subjectRow(subject, report: report)
                            if expanded.contains(subject.id) {
                                ForEach(subject.visits) { visit in visitRow(visit, report: report) }
                            }
                        }
                    }
                }
                .padding()
            }
            .task(id: Reveal(isVisible: isVisible, period: period, visitID: lastOpenedVisitID)) {
                guard isVisible, let id = lastOpenedVisitID,
                      let visit = report.visits.first(where: { $0.id == id }),
                      mode == .day || expanded.contains(visit.subject) else { return }
                await Task.yield()
                guard !Task.isCancelled else { return }
                scroll.scrollTo(id, anchor: .center)
                focusedVisitID = id
            }
            .refreshable { retry += 1 }
        }
    }

    private func subjectRow(_ subject: PracticeOverview.Breakdown, report: PracticeOverview) -> some View {
        let isOpen = expanded.contains(subject.id)
        return Button {
            if isOpen { expanded.remove(subject.id) }
            else { expanded.insert(subject.id) }
        } label: {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .firstTextBaseline) {
                    Text(subject.name).font(.headline)
                    Spacer()
                    Image(systemName: isOpen ? "chevron.down" : "chevron.forward")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
                PhoneOverviewMoneyPair(totals: subject.totals, defaultCurrency: report.currency,
                                       showsCurrencyCode: PhoneOverviewLabels.isMultiCurrency(report.totals))
            }
            .padding(12)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 11))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityHint(isOpen ? "Hides the sessions behind this subtotal" : "Shows the sessions behind this subtotal")
        .accessibilityIdentifier("overview.subject.\(PhoneOverviewLabels.subjectID(subject.id))")
    }

    private func visitRow(_ visit: PracticeOverview.Visit, report: PracticeOverview) -> some View {
        Button {
            lastOpenedVisitID = visit.id
            navigation?.openCalendar(PhoneCalendarJump(visitID: visit.id, date: visit.calendarDate), in: practice.calendar)
        } label: {
            PhoneOverviewVisitRow(visit: visit, showName: mode == .day, calendar: calendar,
                                  defaultCurrency: report.currency, showsCurrencyCode: PhoneOverviewLabels.isMultiCurrency(report.totals))
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityHint("Opens this visit in Calendar")
        .accessibilityFocused($focusedVisitID, equals: visit.id)
        .accessibilityIdentifier("overview.visit.\(visit.id)")
        .id(visit.id)
    }

    private func load(_ requested: DateInterval) async {
        failed = nil
        while !Task.isCancelled {
            let start = PhoneVerificationLoadTiming.begin()
            do {
                let report = try await practice.reader.read { try $0.practiceOverview(in: requested) }
                guard !Task.isCancelled, requested == period, isVisible else { return }
                loaded = Loaded(period: requested, report: report)
                PhoneVerificationLoadTiming.record(mode == .year ? .yearOverview : .overview, since: start)
                guard let refresh = report.refreshAt else { return }
                try await Task.sleep(for: .seconds(max(0.1, refresh.timeIntervalSince(practice.now))))
            } catch is CancellationError {
                return
            } catch {
                if !Task.isCancelled, requested == period { failed = requested }
                return
            }
        }
    }
}
