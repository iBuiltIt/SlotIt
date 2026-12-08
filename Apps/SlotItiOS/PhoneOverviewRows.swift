import SlotItDomain
import SwiftUI

struct PhoneOverviewTotals: View {
    let report: PracticeOverview
    @Environment(\.dynamicTypeSize) private var dynamicType
    @Environment(\.tracksPayments) private var tracksPayments

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if dynamicType.isAccessibilitySize {
                worked
                if tracksPayments { earned }
                remaining
                if tracksPayments { expected }
            } else {
                Grid(alignment: .topLeading, horizontalSpacing: 12, verticalSpacing: 10) {
                    GridRow {
                        worked.frame(maxWidth: .infinity, alignment: .leading)
                        remaining.frame(maxWidth: .infinity, alignment: .leading)
                    }
                    if tracksPayments {
                        GridRow {
                            earned
                            expected
                        }
                    }
                }
            }

            LabeledContent("Total hours", value: PhoneOverviewLabels.duration(report.totals.hoursTotal))
                .fontWeight(.medium)
                .accessibilityIdentifier("overview.totalHours")
            if report.totals.elapsedInProgress > 0 {
                Text("\(PhoneOverviewLabels.duration(report.totals.elapsedInProgress)) elapsed in a session in progress")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            if tracksPayments {
                Text("Excluding sales tax")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            ForEach(PracticeOverview.Issue.allCases, id: \.self) { issue in
                if let count = report.issueCounts[issue] {
                    Text(PhoneOverviewLabels.issue(issue, count: count))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .accessibilityIdentifier("overview.totals")
    }

    private var currencies: [BillingCurrency] {
        PhoneOverviewLabels.currencies(report.totals, defaultCurrency: report.currency)
    }

    private var worked: some View {
        metric("Hours worked") { Text(PhoneOverviewLabels.duration(report.totals.worked)) }
    }

    private var remaining: some View {
        metric("Hours to work") { Text(PhoneOverviewLabels.duration(report.totals.remaining)) }
    }

    private var earned: some View {
        metric("Earned") { PhoneOverviewMoney(amounts: report.totals.earned, currencies: currencies,
                                              showsCurrencyCode: currencies.count > 1) }
    }

    private var expected: some View {
        metric("Expected total") { PhoneOverviewMoney(amounts: report.totals.expected, currencies: currencies,
                                                      showsCurrencyCode: currencies.count > 1) }
    }

    private func metric<Content: View>(_ title: String, @ViewBuilder value: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.subheadline).foregroundStyle(.secondary)
            value().font(.title3.weight(.semibold)).monospacedDigit()
        }
        .accessibilityElement(children: .combine)
    }
}

struct PhoneOverviewVisitRow: View {
    let visit: PracticeOverview.Visit
    let showName: Bool
    let calendar: Calendar
    let defaultCurrency: BillingCurrency
    let showsCurrencyCode: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(showName ? visit.name : PhoneOverviewLabels.date(visit.time.start, calendar: calendar))
                    .font(.headline)
                Spacer()
                Image(systemName: "chevron.forward").font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
            Text(PhoneOverviewLabels.timeRange(visit.time, calendar: calendar)).font(.subheadline)
            Text(PhoneOverviewLabels.status(visit)).font(.subheadline).foregroundStyle(.secondary)
            PhoneOverviewMoneyPair(totals: visit.totals, defaultCurrency: defaultCurrency, showsCurrencyCode: showsCurrencyCode)
        }
        .padding(.vertical, 5)
        .padding(.horizontal, showName ? 0 : 12)
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .contentShape(Rectangle())
    }
}

struct PhoneOverviewMoneyPair: View {
    @Environment(\.tracksPayments) private var tracksPayments
    let totals: PracticeOverview.Totals
    let defaultCurrency: BillingCurrency
    let showsCurrencyCode: Bool
    @Environment(\.dynamicTypeSize) private var dynamicType

    var body: some View {
        let layout = dynamicType.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6))
            : AnyLayout(HStackLayout(alignment: .top, spacing: 12))
        let currencies = PhoneOverviewLabels.currencies(totals, defaultCurrency: defaultCurrency)
        if tracksPayments {
            layout {
                metric("Earned", amounts: totals.earned, currencies: currencies)
                metric("Expected total", amounts: totals.expected, currencies: currencies)
            }
        }
    }

    private func metric(_ title: String, amounts: [BillingCurrency: Int], currencies: [BillingCurrency]) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            PhoneOverviewMoney(amounts: amounts, currencies: currencies,
                               showsCurrencyCode: showsCurrencyCode || currencies.count > 1)
                .font(.subheadline.weight(.medium))
                .monospacedDigit()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct PhoneOverviewMoney: View {
    let amounts: [BillingCurrency: Int]
    let currencies: [BillingCurrency]
    let showsCurrencyCode: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(currencies, id: \.self) { currency in
                Text(PhoneOverviewLabels.money(amounts[currency, default: 0], currency: currency,
                                               showsCurrencyCode: showsCurrencyCode))
            }
        }
    }
}

@MainActor
enum PhoneOverviewLabels {
    private static let durationFormatter: DateComponentsFormatter = {
        let formatter = DateComponentsFormatter()
        formatter.allowedUnits = [.hour, .minute]
        formatter.unitsStyle = .abbreviated
        formatter.zeroFormattingBehavior = [.dropLeading, .dropTrailing]
        return formatter
    }()

    static func duration(_ minutes: Int) -> String {
        durationFormatter.string(from: TimeInterval(minutes * 60)) ?? "0m"
    }

    static func currencies(_ totals: PracticeOverview.Totals, defaultCurrency: BillingCurrency) -> [BillingCurrency] {
        let currencies = Set(totals.earned.keys).union(totals.expected.keys).sorted { $0.code < $1.code }
        return currencies.isEmpty ? [defaultCurrency] : currencies
    }

    static func isMultiCurrency(_ totals: PracticeOverview.Totals) -> Bool {
        Set(totals.earned.keys).union(totals.expected.keys).count > 1
    }

    static func money(_ minor: Int, currency: BillingCurrency, showsCurrencyCode: Bool) -> String {
        let format = Decimal.FormatStyle.Currency(code: currency.code).precision(.fractionLength(currency.fractionDigits))
        return currency.amount(minor).formatted(showsCurrencyCode ? format.presentation(.isoCode) : format)
    }

    static func status(_ visit: PracticeOverview.Visit) -> String {
        let main: String = switch visit.status {
        case .attended: "Attended"
        case .scheduled: "Upcoming"
        case .inProgress: "In progress"
        case .awaitingAttendance: "Awaiting attendance"
        case .missed: "No show"
        case .cancelled: "Cancelled"
        case .needsReview: "Needs review"
        case .paused: "Paused by blackout"
        }
        var status = [main]
        if visit.issues.contains(.payment) { status.append("Awaiting payment") }
        if visit.issues.contains(.price) { status.append("Price missing") }
        if visit.issues.contains(.review), visit.status != .needsReview { status.append("Needs review") }
        return status.joined(separator: " · ")
    }

    static func issue(_ issue: PracticeOverview.Issue, count: Int) -> String {
        let noun = count == 1 ? "visit" : "visits"
        switch issue {
        case .attendance: return "\(count) \(noun) awaiting attendance"
        case .payment: return "\(count) \(noun) awaiting payment"
        case .price: return "\(count) \(noun) without a price"
        case .review: return "\(count) \(noun) \(count == 1 ? "needs" : "need") review"
        }
    }

    static func subjectID(_ subject: PracticeOverview.Subject) -> String {
        switch subject {
        case .client(let id): "client.\(id)"
        case .group(let id): "group.\(id)"
        }
    }

    static func date(_ date: Date, calendar: Calendar) -> String {
        date.formatted(Date.FormatStyle(calendar: calendar, timeZone: calendar.timeZone)
            .weekday(.abbreviated).month(.abbreviated).day().year())
    }

    static func period(_ interval: DateInterval, mode: PhoneCalendarPeriod, calendar: Calendar) -> String {
        let format = Date.FormatStyle(calendar: calendar, timeZone: calendar.timeZone)
        switch mode {
        case .day: return date(interval.start, calendar: calendar)
        case .month: return interval.start.formatted(format.month(.wide).year())
        case .year: return interval.start.formatted(format.year())
        case .week:
            let end = calendar.date(byAdding: .day, value: -1, to: interval.end) ?? interval.end
            let hasSameYear = calendar.isDate(interval.start, equalTo: end, toGranularity: .year)
            let short = format.month(.abbreviated).day()
            let start = interval.start.formatted(hasSameYear ? short : short.year())
            return "\(start) – \(end.formatted(short.year()))"
        }
    }

    static func timeRange(_ time: AppointmentTime, calendar: Calendar) -> String {
        let format = Date.FormatStyle(calendar: calendar, timeZone: time.zone).hour().minute()
        let start = time.start.formatted(format)
        let end = time.end.formatted(format)
        return calendar.isDate(time.start, inSameDayAs: time.end) ? "\(start) – \(end)" : "\(start) to \(end) next day"
    }
}
