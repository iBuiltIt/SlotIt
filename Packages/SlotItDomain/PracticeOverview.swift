import Foundation

public struct PracticeOverview: Sendable {
    public enum Subject: Hashable, Sendable {
        case client(UUID)
        case group(UUID)
    }

    public enum Status: Sendable {
        case attended, scheduled, inProgress, awaitingAttendance, missed, cancelled, needsReview, paused
    }

    public enum Issue: CaseIterable, Hashable, Sendable {
        case attendance, payment, price, review
    }

    public struct Totals: Equatable, Sendable {
        public fileprivate(set) var worked = 0
        public fileprivate(set) var remaining = 0
        public fileprivate(set) var elapsedInProgress = 0
        public fileprivate(set) var earned: [BillingCurrency: Int] = [:]
        public fileprivate(set) var expected: [BillingCurrency: Int] = [:]
        public var hoursTotal: Int { worked + remaining }

        fileprivate mutating func add(_ visit: Totals) {
            worked += visit.worked
            remaining += visit.remaining
            elapsedInProgress += visit.elapsedInProgress
            earned.merge(visit.earned, uniquingKeysWith: +)
            expected.merge(visit.expected, uniquingKeysWith: +)
        }
    }

    public struct Visit: Identifiable, Sendable {
        public let id: UUID
        public let subject: Subject
        public let name: String
        public let participantIDs: Set<UUID>
        public let time: AppointmentTime
        public let calendarDate: Date
        public let status: Status
        public let issues: Set<Issue>
        public let totals: Totals

        package init(id: UUID, subject: Subject, name: String, participantIDs: Set<UUID>, time: AppointmentTime,
                     calendarDate: Date, status: Status, issues: Set<Issue> = [], earned: [BillingCurrency: Int] = [:],
                     forecast: [BillingCurrency: Int] = [:], in period: DateInterval, asOf now: Date) {
            self.id = id
            self.subject = subject
            self.name = name
            self.participantIDs = participantIDs
            self.time = time
            self.calendarDate = calendarDate
            self.status = status
            self.issues = issues

            let start = max(time.start, period.start)
            let end = min(time.end, period.end)
            let minute = Date(timeIntervalSinceReferenceDate: (now.timeIntervalSinceReferenceDate / 60).rounded(.down) * 60)
            func minutes(from start: Date, to end: Date) -> Int {
                max(0, Int(end.timeIntervalSince(start) / 60))
            }

            var totals = Totals()
            switch status {
            case .attended:
                totals.worked = minutes(from: start, to: end)
            case .scheduled, .inProgress:
                totals.remaining = minutes(from: max(start, minute), to: end)
                totals.elapsedInProgress = minutes(from: start, to: min(end, minute))
            case .awaitingAttendance, .missed, .cancelled, .needsReview, .paused:
                break
            }
            // Attribute the whole session value to its start date. Time can span periods.
            if time.start >= period.start && time.start < period.end {
                totals.earned = earned
                totals.expected = earned.merging(forecast, uniquingKeysWith: +)
            }
            self.totals = totals
        }
    }

    public struct Breakdown: Identifiable, Sendable {
        public let id: Subject
        public fileprivate(set) var name: String
        public fileprivate(set) var totals = Totals()
        public fileprivate(set) var visits: [Visit] = []

        fileprivate mutating func add(_ visit: Visit) {
            name = visit.name
            totals.add(visit.totals)
            visits.append(visit)
        }
    }

    public let visits: [Visit]
    public let totals: Totals
    public let breakdown: [Breakdown]
    public let issueCounts: [Issue: Int]
    public let currency: BillingCurrency
    public let refreshAt: Date?

    package init(visits: [Visit], currency: BillingCurrency, asOf now: Date) {
        self.visits = visits.sorted { ($0.time.start, $0.id.uuidString) < ($1.time.start, $1.id.uuidString) }
        self.currency = currency
        var totals = Totals()
        var bySubject: [Subject: Breakdown] = [:]
        var issueCounts: [Issue: Int] = [:]
        var refreshAt: Date?
        for visit in self.visits {
            totals.add(visit.totals)
            bySubject[visit.subject, default: Breakdown(id: visit.subject, name: visit.name)].add(visit)
            for issue in visit.issues { issueCounts[issue, default: 0] += 1 }
            let change: Date
            switch visit.status {
            case .scheduled: change = visit.time.start
            case .inProgress:
                let nextMinute = Date(timeIntervalSinceReferenceDate: ((now.timeIntervalSinceReferenceDate / 60).rounded(.down) + 1) * 60)
                change = min(nextMinute, visit.time.end)
            default: continue
            }
            refreshAt = min(refreshAt ?? change, change)
        }
        self.totals = totals
        self.breakdown = bySubject.values.sorted {
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? ($0.id.sortID < $1.id.sortID) : order == .orderedAscending
        }
        self.issueCounts = issueCounts
        self.refreshAt = refreshAt
    }

    /// Keeps visits that include any selected client and rebuilds the totals from those visits.
    /// A group visit is one visit, so it counts once when any member is selected.
    /// An empty selection returns this report unchanged.
    public func limited(to clientIDs: Set<UUID>, asOf now: Date) -> PracticeOverview {
        guard !clientIDs.isEmpty else { return self }
        let kept = visits.filter { ClientViewFilter.includes($0.participantIDs, selected: clientIDs) }
        return PracticeOverview(visits: kept, currency: currency, asOf: now)
    }
}

private extension PracticeOverview.Subject {
    var sortID: String {
        switch self {
        case .client(let id): "c" + id.uuidString
        case .group(let id): "g" + id.uuidString
        }
    }
}
