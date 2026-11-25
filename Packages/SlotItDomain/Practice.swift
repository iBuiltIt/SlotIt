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

public struct ClientDetails: Equatable, Sendable, Codable {
    public var nickname: String?
    public var address: String?
    public var email: String?
    public var phone: String?
    public var notes: String?
    public var activeFrom: String?
    public var inactiveFrom: String?
    public var references: [ClientReference]

    public init(nickname: String? = nil, address: String? = nil, email: String? = nil, phone: String? = nil, notes: String? = nil,
                activeFrom: String? = nil, inactiveFrom: String? = nil, references: [ClientReference] = []) {
        self.nickname = nickname
        self.address = address
        self.email = email
        self.phone = phone
        self.notes = notes
        self.activeFrom = activeFrom
        self.inactiveFrom = inactiveFrom
        self.references = references
    }

    public func validate(in zone: TimeZone) throws {
        for date in [activeFrom, inactiveFrom].compactMap({ $0 }) {
            _ = try AppointmentTime(civilDate: date, minuteOfDay: 720, zone: zone, duration: 1)
        }
        if let activeFrom, let inactiveFrom, activeFrom >= inactiveFrom {
            throw ScheduleError.invalidTime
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
