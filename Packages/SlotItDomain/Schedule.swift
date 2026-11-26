import CryptoKit
import Foundation

public struct Client: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let name: String
    public let nickname: String?
    public let activeFrom: String?
    public let inactiveFrom: String?
    public let archivePeriods: [ClientArchivePeriod]

    public init(id: UUID, name: String, activeFrom: String? = nil, inactiveFrom: String? = nil,
                archivePeriods: [ClientArchivePeriod] = [], nickname: String? = nil) {
        self.id = id
        self.name = name
        self.nickname = nickname
        self.activeFrom = activeFrom
        self.inactiveFrom = inactiveFrom
        self.archivePeriods = archivePeriods
    }

    public func isActive(on civilDate: String) -> Bool {
        (activeFrom.map { $0 <= civilDate } ?? true) && !isArchived(on: civilDate)
    }

    public func isArchived(on civilDate: String) -> Bool {
        (inactiveFrom.map { $0 <= civilDate } ?? false) || archivePeriods.contains { $0.contains(civilDate) }
    }

    public func matchesName(_ query: String) -> Bool {
        name.localizedStandardContains(query) || (nickname?.localizedStandardContains(query) ?? false)
    }
}

public struct Appointment: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let client: Client
    public let time: AppointmentTime

    public let group: GroupRoster?

    public var displayName: String { group?.name ?? client.name }
    public var participantIDs: [UUID] { group?.members.map(\.id) ?? [client.id] }

    public init(id: UUID, client: Client, time: AppointmentTime, group: GroupRoster? = nil) {
        self.id = id
        self.client = client
        self.time = time
        self.group = group
    }
}

public struct AppointmentTime: Equatable, Sendable {
    public let civilDate: String
    public let minuteOfDay: Int
    public let zone: TimeZone
    public let duration: Int
    public let start: Date

    public var end: Date { start.addingTimeInterval(TimeInterval(duration * 60)) }

    public init(day: Date, minuteOfDay: Int, zone: TimeZone, duration: Int) throws {
        // Round-trip the wall time so a spring-forward gap isn't moved silently.
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        var components = calendar.dateComponents([.year, .month, .day], from: day)
        components.hour = minuteOfDay / 60
        components.minute = minuteOfDay % 60
        guard (0..<1440).contains(minuteOfDay),
              let start = calendar.date(from: components),
              calendar.dateComponents([.year, .month, .day, .hour, .minute], from: start) == components
        else { throw ScheduleError.invalidTime }
        try self.init(civilDate: Self.dayKey(day, in: calendar), minuteOfDay: minuteOfDay,
                      zone: zone, duration: duration, start: start)
    }

    public init(civilDate: String, minuteOfDay: Int, zone: TimeZone, duration: Int) throws {
        let parts = civilDate.split(separator: "-").compactMap { Int($0) }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        guard parts.count == 3,
              let day = calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2], hour: 12)),
              Self.dayKey(day, in: calendar) == civilDate
        else { throw ScheduleError.invalidTime }
        try self.init(day: day, minuteOfDay: minuteOfDay, zone: zone, duration: duration)
    }

    private init(civilDate: String, minuteOfDay: Int, zone: TimeZone, duration: Int, start: Date) throws {
        guard (1...1440).contains(duration) else { throw ScheduleError.invalidDuration }
        self.civilDate = civilDate
        self.minuteOfDay = minuteOfDay
        self.zone = zone
        self.duration = duration
        self.start = start
    }

    public func overlaps(_ other: AppointmentTime) -> Bool {
        start < other.end && other.start < end
    }

    static func sameDayInterval(civilDate: String, localMinutes: Range<Int>, zone: TimeZone) throws -> Range<Date> {
        guard !localMinutes.isEmpty, localMinutes.lowerBound >= 0, localMinutes.upperBound <= 1440 else {
            throw ScheduleError.invalidTime
        }
        let start = try AppointmentTime(civilDate: civilDate, minuteOfDay: localMinutes.lowerBound,
                                        zone: zone, duration: 1).start
        let end: Date
        if localMinutes.upperBound == 1440 {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = zone
            guard let day = calendar.dateInterval(of: .day, for: start) else { throw ScheduleError.invalidTime }
            end = day.end
        } else {
            end = try AppointmentTime(civilDate: civilDate, minuteOfDay: localMinutes.upperBound,
                                      zone: zone, duration: 1).start
        }
        guard start < end else { throw ScheduleError.invalidTime }
        return start..<end
    }

    public static func dayKey(_ date: Date, in calendar: Calendar) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year!, parts.month!, parts.day!)
    }
}

public enum ScheduleError: Error, Equatable {
    case missingClientName
    case invalidTime
    case invalidDuration
    case overlap(client: String)
    case standingOverlap(client: String)
    case clientUnavailable
    case appointmentUnavailable
    case standingVisitUnavailable
    case trainerBlocked
    case outsidePracticeHours
    case outsideClientAvailability
    case clientInactive
    case clientProfileChanged
    case invalidReference
}

public struct TrainerBlock: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let civilDate: String
    public let localMinutes: Range<Int>
    public let interval: Range<Date>

    /// One practice-local date. The exclusive end may be 1440 for the end of that date.
    public init(id: UUID, civilDate: String, localMinutes: Range<Int>, zone: TimeZone) throws {
        self.id = id
        self.civilDate = civilDate
        self.localMinutes = localMinutes
        interval = try AppointmentTime.sameDayInterval(civilDate: civilDate, localMinutes: localMinutes, zone: zone)
    }

    public func overlaps(_ time: AppointmentTime) -> Bool {
        interval.overlaps(time.start..<time.end)
    }
}

public struct StandingSlot: Identifiable, Equatable, Sendable {
    public struct Series: Equatable, Sendable {
        public let id: UUID
        public let weekday: Int

        public init(id: UUID, weekday: Int) {
            self.id = id
            self.weekday = weekday
        }
    }

    public let id: UUID
    public let client: Client
    public let firstTime: AppointmentTime

    public let group: ClientGroup?
    public let groupStartsOn: String?
    public let endsBefore: String?
    public let series: Series?
    public let deletedOn: String?

    public var seriesID: UUID { series?.id ?? id }
    public var displayName: String { group?.roster.name ?? client.name }
    public var participantIDs: [UUID] { group?.members.map(\.id) ?? [client.id] }

    public func isActive(on date: String) -> Bool {
        (group?.members ?? [client]).allSatisfy { $0.isActive(on: date) }
    }

    public init(id: UUID, client: Client, firstTime: AppointmentTime, group: ClientGroup? = nil,
                groupStartsOn: String? = nil, endsBefore: String? = nil, series: Series? = nil, deletedOn: String? = nil) {
        self.id = id
        self.client = client
        self.firstTime = firstTime
        self.group = group
        self.groupStartsOn = groupStartsOn
        self.endsBefore = endsBefore
        self.series = series
        self.deletedOn = deletedOn
    }

    public func visit(on day: Date) -> StandingVisit? {
        visit(on: day, includingEnded: false)
    }

    public func occurrenceDay(inWeekOf day: Date) -> Date {
        let calendar = Self.weekCalendar(in: firstTime.zone)
        let weekday = calendar.component(.weekday, from: firstTime.start)
        return Self.date(for: weekday, inWeekOf: calendar.startOfDay(for: day), calendar: calendar)
    }

    package func visit(on day: Date, includingEnded: Bool) -> StandingVisit? {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = firstTime.zone
        let civilDate = AppointmentTime.dayKey(day, in: calendar)
        guard civilDate >= firstTime.civilDate,
              includingEnded || endsBefore.map({ civilDate < $0 }) != false,
              includingEnded || deletedOn.map({ civilDate < $0 }) != false,
              calendar.component(.weekday, from: day) == calendar.component(.weekday, from: firstTime.start)
        else { return nil }
        let time = try? AppointmentTime(day: day, minuteOfDay: firstTime.minuteOfDay,
                                        zone: firstTime.zone, duration: firstTime.duration)
        let slot = groupStartsOn.map { civilDate < $0 } == true
            ? StandingSlot(id: id, client: client, firstTime: firstTime, endsBefore: endsBefore, series: series, deletedOn: deletedOn)
            : self
        return StandingVisit(slot: slot, civilDate: civilDate, time: time)
    }

    package static func weekCalendar(in zone: TimeZone) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        calendar.firstWeekday = 2
        return calendar
    }

    package static func date(for weekday: Int, inWeekOf day: Date, calendar: Calendar) -> Date {
        let offset = (weekday + 5) % 7 - (calendar.component(.weekday, from: day) + 5) % 7
        return calendar.date(byAdding: .day, value: offset, to: day) ?? day
    }

    public func hasVisits(onOrAfter day: Date) -> Bool {
        if deletedOn == nil, endsBefore == nil { return true }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = firstTime.zone
        let firstDay = max(calendar.startOfDay(for: day), calendar.startOfDay(for: firstTime.start))
        let occurrence = occurrenceDay(inWeekOf: firstDay)
        guard let next = occurrence < firstDay ? calendar.date(byAdding: .day, value: 7, to: occurrence) : occurrence
        else { return false }
        let date = AppointmentTime.dayKey(next, in: calendar)
        return endsBefore.map { date < $0 } != false && deletedOn.map { date < $0 } != false
    }
}

public struct StandingVisit: Identifiable, Equatable, Sendable {
    public let slot: StandingSlot
    public let civilDate: String
    // A recurring wall time may fall in a daylight-saving gap on this date.
    public let time: AppointmentTime?

    public var id: UUID {
        // A revised weekday still represents the same weekly occurrence for bookings and skips.
        var identityDate = civilDate
        if let series = slot.series,
           let day = try? AppointmentTime(civilDate: civilDate, minuteOfDay: 720,
                                          zone: slot.firstTime.zone, duration: 1) {
            let calendar = StandingSlot.weekCalendar(in: slot.firstTime.zone)
            let rootDay = StandingSlot.date(for: series.weekday, inWeekOf: day.start, calendar: calendar)
            identityDate = AppointmentTime.dayKey(rootDay, in: calendar)
        }
        let key = "pattern:\(slot.seriesID.uuidString):date:\(identityDate)"
        let namespace = UUID(uuidString: "6F1C2A40-9C3E-5B17-8D44-0E5A7C91B2D6")!
        return ScheduleIdentity.version5(namespace: namespace, name: key)
    }
}

public enum ScheduleIdentity {
    public static func version5(namespace: UUID, name: String) -> UUID {
        var namespaceBytes = namespace.uuid
        let input = withUnsafeBytes(of: &namespaceBytes) { Array($0) } + Array(name.utf8)
        var bytes = Array(Insecure.SHA1.hash(data: Data(input)).prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x50
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]
        ))
    }
}
