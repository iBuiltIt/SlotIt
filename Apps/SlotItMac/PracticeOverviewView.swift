import SwiftUI
import SlotItDomain

struct PracticeOverviewView: View {
    let practice: CalendarPractice
    @Binding var day: Date
    let mode: CalendarDisplayMode
    @Binding var clientFilter: ClientViewFilter
    @Binding var expandedSubjects: Set<PracticeOverview.Subject>
    @Binding var visitToReveal: UUID?
    let showInCalendar: (PracticeOverview.Visit) -> Void

    @Environment(\.scenePhase) private var scenePhase
    @State private var result: ReportResult?
    @State private var retry = 0
    @FocusState private var focusedVisitID: UUID?
    @FocusState private var filterSearchFocused: Bool

    private struct ReportResult {
        let period: DateInterval
        let report: PracticeOverview?
    }

    private struct Request: Equatable {
        let period: DateInterval?
        let scenePhase: ScenePhase
        let prices: Int
        let ledger: Int
        let visits: Int
        let retry: Int
    }

    private var calendar: Calendar {
        var calendar = practice.calendar
        calendar.firstWeekday = 1
        return calendar
    }

    private var period: DateInterval? { calendar.dateInterval(of: mode.pageUnit, for: day) }

    var body: some View {
        let request = Request(period: period, scenePhase: scenePhase, prices: practice.pricingSettingsRevision,
                              ledger: practice.ledgerRevision, visits: practice.visitPlanningRevision, retry: retry)
        VStack(alignment: .leading, spacing: 0) {
            dateControls.padding(.horizontal, 28).padding(.vertical, 16)
            Divider()
            if let result, result.period == request.period {
                if let report = result.report {
                    reportScroll(report.limited(to: clientFilter.applied, asOf: .now)).id(result.period)
                } else {
                    ContentUnavailableView {
                        Label("Couldn’t load Overview", systemImage: "exclamationmark.circle")
                    } actions: {
                        Button("Try Again") { retry += 1 }
                    }
                }
            } else {
                ProgressView("Loading Overview").frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .focusedSceneValue(\.periodNavigation, PeriodNavigation(mode: mode,
            page: filterSearchFocused ? nil : { page(by: $0) }))
        .onChange(of: clientFilter.chooserOpen) { _, open in
            if !open { filterSearchFocused = false }
        }
        .task(id: request) { await load(request.period) }
    }

    private func reportScroll(_ report: PracticeOverview) -> some View {
        ScrollViewReader { scroll in
            ScrollView {
                reportContent(report)
                    .padding(.horizontal, 28)
                    .padding(.vertical, 20)
            }
            .task(id: visitToReveal) {
                guard let id = visitToReveal else { return }
                visitToReveal = nil
                guard let visit = report.visits.first(where: { $0.id == id }),
                      mode == .day || expandedSubjects.contains(visit.subject) else { return }
                scroll.scrollTo(id, anchor: .center)
                focusedVisitID = id
            }
        }
    }

    private var dateControls: some View {
        let unit = mode.rawValue.lowercased()
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 14) {
                HStack(spacing: 6) {
                    Button { page(by: -1) } label: { Image(systemName: "chevron.left") }
                        .accessibilityLabel("Previous \(unit)")
                        .help("Previous \(unit) (⌥←)")
                    DatePicker("Overview date", selection: $day, displayedComponents: .date)
                        .datePickerStyle(.compact)
                        .labelsHidden()
                        .fixedSize()
                        .environment(\.calendar, calendar)
                    Button { page(by: 1) } label: { Image(systemName: "chevron.right") }
                        .accessibilityLabel("Next \(unit)")
                        .help("Next \(unit) (⌥→)")
                }
                Text(periodTitle)
                    .font(.title2.weight(.semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                    .layoutPriority(1)
                    .accessibilityAddTraits(.isHeader)
                Button("Today") { day = .now }
                ClientFilterButtons(filter: $clientFilter)
            }
            if clientFilter.chooserOpen {
                ClientFilterChooser(filter: $clientFilter, clients: practice.activeClients,
                                    searchFocused: $filterSearchFocused)
            }
        }
    }

    private var periodTitle: String {
        let format = Date.FormatStyle(calendar: calendar, timeZone: calendar.timeZone)
        switch mode {
        case .day: return day.formatted(format.weekday(.wide).month(.abbreviated).day().year())
        case .week: return CalendarWeek(containing: day, calendar: calendar)?.title ?? ""
        case .month: return day.formatted(format.month(.wide).year())
        case .year: return day.formatted(format.year())
        }
    }

    private func page(by offset: Int) {
        if let next = calendar.date(byAdding: mode.pageUnit, value: offset, to: day) { day = next }
    }

    private func load(_ period: DateInterval?) async {
        guard let period else { return }
        while !Task.isCancelled {
            let report = try? await practice.reader.read { try $0.practiceOverview(in: period) }
            guard !Task.isCancelled else { return }
            result = ReportResult(period: period, report: report)
            guard let refreshAt = report?.refreshAt else { return }
            do { try await Task.sleep(for: .seconds(max(0.05, refreshAt.timeIntervalSinceNow))) }
            catch { return }
        }
    }

    private func reportContent(_ report: PracticeOverview) -> some View {
        let currencies = Set(report.totals.earned.keys).union(report.totals.expected.keys).sorted { $0.code < $1.code }
        let displayCurrencies = currencies.isEmpty ? [report.currency] : currencies
        return VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .top, spacing: 16) {
                    metric("Hours worked") { Text(duration(report.totals.worked)) }
                    metric("Hours to work") { Text(duration(report.totals.remaining)) }
                    metric("Total hours") { Text(duration(report.totals.hoursTotal)) }
                }
                if report.totals.elapsedInProgress > 0 {
                    Text("\(duration(report.totals.elapsedInProgress)) elapsed in a session in progress")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
            if practice.tracksPayments {
                Divider()
                HStack(alignment: .top, spacing: 16) {
                    metric("Earned") { MoneyValues(amounts: report.totals.earned, currencies: displayCurrencies) }
                    metric("Expected total") { MoneyValues(amounts: report.totals.expected, currencies: displayCurrencies) }
                    Color.clear
                        .frame(minWidth: 0, maxWidth: .infinity)
                        .frame(height: 0)
                        .accessibilityHidden(true)
                }
                Text("Excluding sales tax. Expected total adds upcoming sessions at current rates.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            issueSummary(report)
            Divider()
            if report.visits.isEmpty {
                Text(clientFilter.isActive ? "No sessions for the selected clients." : "No sessions in this period.")
                    .foregroundStyle(.secondary)
            } else {
                breakdown(report, currencies: displayCurrencies)
            }
        }
        .frame(maxWidth: 1000, alignment: .leading)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func metric<Content: View>(_ label: String, @ViewBuilder value: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label).font(.callout).foregroundStyle(.secondary)
            value().font(.title2.weight(.semibold)).monospacedDigit()
        }
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private func issueSummary(_ report: PracticeOverview) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(PracticeOverview.Issue.allCases, id: \.self) { issue in
                if let count = report.issueCounts[issue] {
                    Text(issue.message(count: count))
                }
            }
        }
        .font(.callout)
        .foregroundStyle(.secondary)
    }

    private func breakdown(_ report: PracticeOverview, currencies: [BillingCurrency]) -> some View {
        Grid(alignment: .leading, horizontalSpacing: 20, verticalSpacing: 8) {
            GridRow {
                Text(mode == .day ? "Session" : "Client or group")
                    .frame(maxWidth: .infinity, alignment: .leading)
                if practice.tracksPayments {
                    Text("Earned").gridColumnAlignment(.trailing)
                    Text("Expected total").gridColumnAlignment(.trailing)
                }
            }
            .font(.callout.weight(.semibold))
            .accessibilityAddTraits(.isHeader)
            Divider()
            if mode == .day {
                ForEach(report.visits) { visit in
                    sessionRow(visit, currencies: currencies, showsDate: false)
                }
            } else {
                ForEach(report.breakdown) { subject in
                    subjectRow(subject, currencies: currencies)
                    if expandedSubjects.contains(subject.id) {
                        ForEach(subject.visits) { visit in
                            sessionRow(visit, currencies: currencies, showsDate: true)
                        }
                    }
                }
            }
        }
        .monospacedDigit()
    }

    private func subjectRow(_ subject: PracticeOverview.Breakdown, currencies: [BillingCurrency]) -> some View {
        let isExpanded = expandedSubjects.contains(subject.id)
        let earned = MoneyValues(amounts: subject.totals.earned, currencies: currencies)
        let expected = MoneyValues(amounts: subject.totals.expected, currencies: currencies)
        let toggle: () -> Void = {
            if isExpanded { expandedSubjects.remove(subject.id) }
            else { expandedSubjects.insert(subject.id) }
        }
        return GridRow {
            Button(action: toggle) {
                HStack(spacing: 8) {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 11)
                        .accessibilityHidden(true)
                    Text(subject.name)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(subject.name)
            .accessibilityValue([isExpanded ? "Expanded" : "Collapsed",
                practice.tracksPayments ? "Earned \(earned.spokenAmounts), Expected total \(expected.spokenAmounts)" : nil]
                .compactMap { $0 }.joined(separator: ", "))
            .accessibilityHint(isExpanded ? "Hide sessions" : "Show sessions")
            if practice.tracksPayments {
                earned.contentShape(Rectangle()).onTapGesture(perform: toggle).accessibilityHidden(true)
                expected.contentShape(Rectangle()).onTapGesture(perform: toggle).accessibilityHidden(true)
            }
        }
        .fontWeight(.medium)
    }

    private func sessionRow(_ visit: PracticeOverview.Visit, currencies: [BillingCurrency], showsDate: Bool) -> some View {
        let earned = MoneyValues(amounts: visit.totals.earned, currencies: currencies)
        let expected = MoneyValues(amounts: visit.totals.expected, currencies: currencies)
        let detail = sessionDetail(visit)
        let date = visit.time.start.formatted(Date.FormatStyle(calendar: calendar, timeZone: calendar.timeZone)
            .weekday(.abbreviated).month(.abbreviated).day().year())
        let open = { showInCalendar(visit) }
        return GridRow {
            Button(action: open) {
                VStack(alignment: .leading, spacing: 2) {
                    Label(showsDate ? date : visit.name, systemImage: "calendar").foregroundStyle(.tint)
                    Text(detail).font(.callout).foregroundStyle(.secondary)
                }
                .padding(.leading, showsDate ? 19 : 0)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focused($focusedVisitID, equals: visit.id)
            .accessibilityLabel("\(visit.name), \(date), \(detail)")
            .accessibilityValue(practice.tracksPayments
                ? "Earned \(earned.spokenAmounts), Expected total \(expected.spokenAmounts)" : "")
            .help("Show in Calendar")
            .id(visit.id)
            if practice.tracksPayments {
                earned.contentShape(Rectangle()).onTapGesture(perform: open).accessibilityHidden(true)
                expected.contentShape(Rectangle()).onTapGesture(perform: open).accessibilityHidden(true)
            }
        }
    }

    private func sessionDetail(_ visit: PracticeOverview.Visit) -> String {
        let format = Date.FormatStyle(calendar: calendar, timeZone: calendar.timeZone).hour().minute()
        let start = visit.time.start.formatted(format)
        let end = visit.time.end.formatted(format)
        var details = ["\(start)–\(end)", visit.status.label]
        if visit.issues.contains(.payment) { details.append("Awaiting payment") }
        if visit.issues.contains(.price) { details.append("Price missing") }
        return details.joined(separator: " · ")
    }

    private func duration(_ minutes: Int) -> String {
        "\(minutes / 60)h \(String(format: "%02d", minutes % 60))m"
    }
}

private struct MoneyValues: View {
    let amounts: [BillingCurrency: Int]
    let currencies: [BillingCurrency]

    var body: some View {
        VStack(alignment: .trailing, spacing: 2) {
            ForEach(currencies, id: \.self) { currency in
                Text(formattedAmount(currency))
            }
        }
    }

    var spokenAmounts: String { currencies.map(formattedAmount).joined(separator: ", ") }

    private func formattedAmount(_ currency: BillingCurrency) -> String {
        let amount = currency.amount(amounts[currency, default: 0])
        let format = Decimal.FormatStyle.Currency(code: currency.code)
            .precision(.fractionLength(currency.fractionDigits))
        return amount.formatted(currencies.count == 1 ? format : format.presentation(.isoCode))
    }
}

private extension PracticeOverview.Status {
    var label: String {
        switch self {
        case .attended: "Attended"
        case .scheduled: "Upcoming"
        case .inProgress: "In progress"
        case .awaitingAttendance: "Awaiting attendance"
        case .missed: "No show"
        case .cancelled: "Cancelled"
        case .needsReview: "Needs review"
        case .paused: "Paused by blackout"
        }
    }
}

private extension PracticeOverview.Issue {
    func message(count: Int) -> String {
        let visits = count == 1 ? "visit" : "visits"
        switch self {
        case .attendance: return "\(count) \(visits) awaiting attendance"
        case .payment: return "\(count) \(visits) awaiting payment"
        case .price: return "\(count) \(visits) without a price"
        case .review: return "\(count) \(visits) need\(count == 1 ? "s" : "") review"
        }
    }
}
