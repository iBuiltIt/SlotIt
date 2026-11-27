import Foundation

public struct ClientReference: Identifiable, Equatable, Sendable, Codable {
    public enum Target: Equatable, Sendable, Codable {
        case web(URL)
        case desktopFile
    }

    public let id: UUID
    public let label: String
    public let target: Target

    public init(id: UUID = UUID(), label: String, target: Target) {
        self.id = id
        self.label = label
        self.target = target
    }
}

public struct ClientAddress: Equatable, Sendable, Codable {
    public var line1: String
    public var line2: String
    public var city: String
    public var postalCode: String

    public init(line1: String = "", line2: String = "", city: String = "", postalCode: String = "") {
        self.line1 = line1
        self.line2 = line2
        self.city = city
        self.postalCode = postalCode
    }
}

public struct ClientArchivePeriod: Equatable, Sendable, Codable {
    public let archivedFrom: String
    public let restoredFrom: String?

    public init(archivedFrom: String, restoredFrom: String? = nil) {
        self.archivedFrom = archivedFrom
        self.restoredFrom = restoredFrom
    }

    func contains(_ civilDate: String) -> Bool {
        archivedFrom <= civilDate && (restoredFrom.map { civilDate < $0 } ?? true)
    }
}

public struct ClientDetails: Equatable, Sendable, Codable {
    public var firstName: String?
    public var lastName: String?
    public var nickname: String?
    public var address: String?
    public var postalAddress: ClientAddress?
    public var email: String?
    public var phone: String?
    public var birthday: String?
    public var soloPricingPlanID: UUID?
    public var noCharge: Bool?
    public var soloSessionLength: Int?
    public var notes: String?
    public var activeFrom: String?
    public var inactiveFrom: String?
    public var archivePeriods: [ClientArchivePeriod]?
    public var references: [ClientReference]

    public init(nickname: String? = nil, address: String? = nil, email: String? = nil, phone: String? = nil, notes: String? = nil,
                activeFrom: String? = nil, inactiveFrom: String? = nil, references: [ClientReference] = [],
                firstName: String? = nil, lastName: String? = nil, postalAddress: ClientAddress? = nil,
                birthday: String? = nil, soloPricingPlanID: UUID? = nil, soloSessionLength: Int? = nil,
                noCharge: Bool? = nil) {
        self.firstName = firstName
        self.lastName = lastName
        self.nickname = nickname
        self.address = address
        self.postalAddress = postalAddress
        self.email = email
        self.phone = phone
        self.birthday = birthday
        self.soloPricingPlanID = soloPricingPlanID
        self.noCharge = noCharge
        self.soloSessionLength = soloSessionLength
        self.notes = notes
        self.activeFrom = activeFrom
        self.inactiveFrom = inactiveFrom
        self.references = references
    }

    public var greetingName: String? { nickname ?? firstName }

    public mutating func archive(from date: String) {
        archivePeriods = (archivePeriods ?? []) + [ClientArchivePeriod(archivedFrom: date)]
    }

    public mutating func restore(from date: String) {
        let periods = archivePeriods ?? []
        var start = periods.last.flatMap { $0.restoredFrom == nil ? $0.archivedFrom : nil }
        if let inactiveFrom, inactiveFrom <= date {
            start = min(start ?? inactiveFrom, inactiveFrom)
            self.inactiveFrom = nil
        }
        guard let start else { return }

        // Fold any overlapping legacy inactivity into the closed archive period.
        var closed = Array(periods.prefix { ($0.restoredFrom ?? date) <= start && $0.restoredFrom != nil })
        let firstAffectedDate = min(start, periods.dropFirst(closed.count).first?.archivedFrom ?? start)
        if firstAffectedDate < date {
            closed.append(ClientArchivePeriod(archivedFrom: firstAffectedDate, restoredFrom: date))
        }
        archivePeriods = closed.isEmpty ? nil : closed
    }

    public func validate(in zone: TimeZone) throws {
        if let soloSessionLength, !(1...1440).contains(soloSessionLength) {
            throw SessionPricingError.invalidDuration
        }
        if let birthday {
            _ = try AppointmentTime(civilDate: birthday, minuteOfDay: 720, zone: .gmt, duration: 1)
        }
        for date in [activeFrom, inactiveFrom].compactMap({ $0 }) {
            _ = try AppointmentTime(civilDate: date, minuteOfDay: 720, zone: zone, duration: 1)
        }
        if let activeFrom, let inactiveFrom, activeFrom >= inactiveFrom {
            throw ScheduleError.invalidTime
        }
        var previousRestore: String?
        for (index, period) in (archivePeriods ?? []).enumerated() {
            _ = try AppointmentTime(civilDate: period.archivedFrom, minuteOfDay: 720, zone: zone, duration: 1)
            if index > 0 {
                guard let previousRestore, previousRestore <= period.archivedFrom else { throw ScheduleError.invalidTime }
            }
            if let restored = period.restoredFrom {
                _ = try AppointmentTime(civilDate: restored, minuteOfDay: 720, zone: zone, duration: 1)
                guard period.archivedFrom < restored else { throw ScheduleError.invalidTime }
            }
            previousRestore = period.restoredFrom
        }
        guard Set(references.map(\.id)).count == references.count else { throw ScheduleError.invalidReference }
        for reference in references {
            guard !reference.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw ScheduleError.invalidReference
            }
            if case .web(let url) = reference.target {
                guard let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
                      let host = url.host, !host.isEmpty else { throw ScheduleError.invalidReference }
            }
        }
    }
}

public struct ClientProfile: Equatable, Sendable {
    public let client: Client
    public let details: ClientDetails
    public let revisionID: UUID

    public init(client: Client, details: ClientDetails, revisionID: UUID) {
        self.client = client
        self.details = details
        self.revisionID = revisionID
    }
}

public struct PracticeHours: Equatable, Sendable {
    private let overrides: [Int: [Range<Int>]]

    public init() {
        overrides = [:]
    }

    /// Gregorian weekdays (Sunday is 1), with half-open practice-local minute ranges.
    public init(overrides: [Int: [Range<Int>]]) throws {
        guard overrides.keys.allSatisfy({ (1...7).contains($0) }) else { throw ScheduleError.invalidTime }
        self.overrides = try overrides.mapValues { windows in
            var normalized: [Range<Int>] = []
            for window in windows.sorted(by: { $0.lowerBound < $1.lowerBound }) {
                guard !window.isEmpty, window.lowerBound >= 0, window.upperBound <= 1440 else {
                    throw ScheduleError.invalidTime
                }
                if let last = normalized.last {
                    guard last.upperBound <= window.lowerBound else { throw ScheduleError.invalidTime }
                    if last.upperBound == window.lowerBound {
                        normalized[normalized.count - 1] = last.lowerBound..<window.upperBound
                        continue
                    }
                }
                normalized.append(window)
            }
            return normalized
        }
    }

    public func windows(on weekday: Int) -> [Range<Int>] {
        overrides[weekday] ?? [480..<1320]
    }

    public func allows(_ time: AppointmentTime) -> Bool {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = time.zone
        var cursor = time.start
        while cursor < time.end {
            guard let day = calendar.dateInterval(of: .day, for: cursor) else { return false }
            let requiredEnd = min(day.end, time.end)
            let windows = windows(on: calendar.component(.weekday, from: cursor))
            func boundary(_ minute: Int) -> Date? {
                if minute == 0 { return day.start }
                if minute == 1440 { return day.end }
                if let exact = try? AppointmentTime(day: cursor, minuteOfDay: minute, zone: time.zone, duration: 1) {
                    return exact.start
                }
                // A recurring hours boundary in a spring gap uses the first valid time after the gap.
                guard let next = calendar.date(bySettingHour: minute / 60, minute: minute % 60, second: 0,
                                               of: day.start, matchingPolicy: .nextTime),
                      next >= day.start, next < day.end else { return nil }
                return next
            }
            var coveredUntil = cursor
            for window in windows {
                guard let start = boundary(window.lowerBound), let end = boundary(window.upperBound),
                      start <= coveredUntil, coveredUntil < end else { continue }
                coveredUntil = end
                if coveredUntil >= requiredEnd { break }
            }
            guard coveredUntil >= requiredEnd else { return false }
            cursor = requiredEnd
        }
        return true
    }
}
