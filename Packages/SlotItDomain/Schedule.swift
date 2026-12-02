import CryptoKit
import Foundation

public struct Client: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let name: String
    public let nickname: String?
    public let activeFrom: String?
    public let inactiveFrom: String?
    public let archivePeriods: [ClientArchivePeriod]
    public let hasProfileConflict: Bool

    public init(id: UUID, name: String, activeFrom: String? = nil, inactiveFrom: String? = nil,
                archivePeriods: [ClientArchivePeriod] = [], nickname: String? = nil, hasProfileConflict: Bool = false) {
        self.id = id
        self.name = name
        self.nickname = nickname
        self.activeFrom = activeFrom
        self.inactiveFrom = inactiveFrom
        self.hasProfileConflict = hasProfileConflict
        self.archivePeriods = archivePeriods
    }

    public func isActive(on civilDate: String) -> Bool {
        !hasProfileConflict && (activeFrom.map { $0 <= civilDate } ?? true) && !isArchived(on: civilDate)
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

    public static func parseClockMinute(_ input: String) -> Int? {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let match = text.wholeMatch(of: /([0-9]{1,2})(?::([0-9]{2}))?(?:[ \t]*([ap])m?)?/),
              let hour = Int(match.1), hour < 24
        else { return nil }
        let minute = match.2.flatMap { Int($0) } ?? 0
        guard minute < 60 else { return nil }

        if let period = match.3 {
            guard (1...12).contains(hour) else { return nil }
            return (hour % 12 + (period == "p" ? 12 : 0)) * 60 + minute
        }

        // A zero-padded time with minutes preserves an explicit early-morning time.
        let isPaddedClock = match.1.first == "0" && match.2 != nil
        let resolvedHour = (1...7).contains(hour) && !isPaddedClock ? hour + 12 : hour
        return resolvedHour * 60 + minute
    }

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
    package struct Details: Codable, Equatable, Sendable {
        package var title: String?
        package var lastDate: String?
        package var recurrence: StandingRecurrence?
        package var endsBefore: String?
        package var skippedDates: [String] = []
        package var recordedAt: Date?
        package var seriesID: UUID?

        package init() {}

        fileprivate init(title: String?, lastDate: String?, recurrence: StandingRecurrence?) {
            self.title = title
            self.lastDate = lastDate
            self.recurrence = recurrence
        }
    }

    public struct Occurrence: Identifiable, Equatable, Sendable {
        public let block: TrainerBlock
        public let civilDate: String
        public let interval: Range<Date>
        public var id: UUID { block.id }
    }

    public let id: UUID
    public let civilDate: String
    public let localMinutes: Range<Int>
    public let interval: Range<Date>
    public let zone: TimeZone
    package var details: Details
    public var title: String? { details.title }
    public var lastDate: String? { details.lastDate }
    public var recurrence: StandingRecurrence? { details.recurrence }
    public var isAllDay: Bool { localMinutes == 0..<1440 }
    public var displayName: String { title.map { "Blocked · \($0)" } ?? "Blocked" }
    package var seriesID: UUID { details.seriesID ?? id }

    public var effectiveLastDate: String? {
        let calendar = calendar
        guard let key = details.endsBefore,
              let day = try? AppointmentTime(civilDate: key, minuteOfDay: 720, zone: zone, duration: 1),
              let prior = calendar.date(byAdding: .day, value: -1, to: day.start) else { return lastDate }
        let end = AppointmentTime.dayKey(prior, in: calendar)
        return lastDate.map { min($0, end) } ?? end
    }

    /// A date or repeating rule in the practice zone. An optional last date is inclusive.
    public init(id: UUID = UUID(), civilDate: String, localMinutes: Range<Int>, zone: TimeZone,
                title: String? = nil, lastDate: String? = nil, recurrence: StandingRecurrence? = nil) throws {
        let title = title?.trimmingCharacters(in: .whitespacesAndNewlines)
        try self.init(id: id, civilDate: civilDate, localMinutes: localMinutes, zone: zone,
                      details: Details(title: title?.isEmpty == false ? title : nil, lastDate: lastDate,
                                       recurrence: recurrence))
    }

    package init(id: UUID, civilDate: String, localMinutes: Range<Int>, zone: TimeZone, details: Details) throws {
        self.id = id
        self.civilDate = civilDate
        self.localMinutes = localMinutes
        self.zone = zone
        self.details = details
        if localMinutes == 0..<1440 {
            let noon = try AppointmentTime(civilDate: civilDate, minuteOfDay: 720, zone: zone, duration: 1)
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = zone
            guard let day = calendar.dateInterval(of: .day, for: noon.start) else { throw ScheduleError.invalidTime }
            interval = day.start..<day.end
        } else {
            interval = try AppointmentTime.sameDayInterval(civilDate: civilDate, localMinutes: localMinutes, zone: zone)
        }
        if let last = details.lastDate {
            guard last >= civilDate, details.recurrence != nil || isAllDay || last == civilDate else {
                throw ScheduleError.invalidTime
            }
            _ = try AppointmentTime(civilDate: last, minuteOfDay: 720, zone: zone, duration: 1)
        }
    }

    public func overlaps(_ time: AppointmentTime) -> Bool {
        if details.recurrence == nil, details.lastDate == nil, details.endsBefore == nil, details.skippedDates.isEmpty {
            return interval.overlaps(time.start..<time.end)
        }
        let calendar = calendar
        var day = calendar.startOfDay(for: time.start)
        while day < time.end {
            if occurrence(on: day)?.interval.overlaps(time.start..<time.end) == true { return true }
            guard let next = calendar.date(byAdding: .day, value: 1, to: day), next > day else { break }
            day = next
        }
        return false
    }

    public func affectsBooking(at time: AppointmentTime) -> Bool {
        (details.recordedAt.map { time.end > $0 } ?? true) && overlaps(time)
    }

    public func occurrence(on day: Date) -> Occurrence? {
        let calendar = calendar
        let date = AppointmentTime.dayKey(day, in: calendar)
        guard date >= civilDate, details.lastDate.map({ date <= $0 }) ?? true,
              details.endsBefore.map({ date < $0 }) ?? true, !details.skippedDates.contains(date)
        else { return nil }
        if date == civilDate { return Occurrence(block: self, civilDate: date, interval: interval) }
        let first = interval.lowerBound
        if let recurrence {
            let offset = recurrence.offset(from: first, to: day, calendar: calendar)
            guard let candidate = recurrence.date(at: offset, from: first, calendar: calendar),
                  calendar.isDate(day, inSameDayAs: candidate) else { return nil }
        } else if details.lastDate == nil {
            return nil
        }
        guard let bounds = calendar.dateInterval(of: .day, for: day) else { return nil }
        if isAllDay { return Occurrence(block: self, civilDate: date, interval: bounds.start..<bounds.end) }
        // A civil boundary in a spring-forward gap becomes the first real instant after the gap.
        func boundary(_ minute: Int) -> Date? {
            if minute == 1440 { return bounds.end }
            return calendar.date(bySettingHour: minute / 60, minute: minute % 60, second: 0,
                                 of: bounds.start, matchingPolicy: .nextTime, repeatedTimePolicy: .first)
        }
        guard let start = boundary(localMinutes.lowerBound), let end = boundary(localMinutes.upperBound),
              start < end, end <= bounds.end else { return nil }
        return Occurrence(block: self, civilDate: date, interval: start..<end)
    }

    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        return calendar
    }
}

public enum StandingRecurrence: String, CaseIterable, Codable, Sendable {
    case weekly
    case everyOtherWeek
    case monthlyDate
    case monthlyWeekday

    public func label(for firstDate: Date, calendar: Calendar) -> String {
        let weekday = firstDate.formatted(Date.FormatStyle(calendar: calendar, timeZone: calendar.timeZone).weekday(.wide))
        let day = calendar.component(.day, from: firstDate)
        switch self {
        case .weekly: return "Every \(weekday)"
        case .everyOtherWeek: return "Every 2 weeks on \(weekday)"
        case .monthlyDate:
            let suffix: String
            switch day {
            case 1, 21, 31: suffix = "st"
            case 2, 22: suffix = "nd"
            case 3, 23: suffix = "rd"
            default: suffix = "th"
            }
            return "Monthly on the \(day)\(suffix)"
        case .monthlyWeekday:
            let ordinal = ["first", "second", "third", "fourth", "fifth"][(day - 1) / 7]
            return "Monthly on the \(ordinal) \(weekday)"
        }
    }

    fileprivate func offset(from first: Date, to day: Date, calendar: Calendar) -> Int {
        switch self {
        case .weekly, .everyOtherWeek:
            let anchor = calendar.startOfDay(for: StandingSlot.date(for: 2, inWeekOf: first, calendar: calendar))
            let current = calendar.startOfDay(for: StandingSlot.date(for: 2, inWeekOf: day, calendar: calendar))
            let days = calendar.dateComponents([.day], from: anchor, to: current).day ?? 0
            let period = self == .weekly ? 7 : 14
            return days >= 0 ? days / period : (days - period + 1) / period
        case .monthlyDate, .monthlyWeekday:
            let anchor = calendar.dateComponents([.year, .month], from: first)
            let current = calendar.dateComponents([.year, .month], from: day)
            return ((current.year ?? 0) - (anchor.year ?? 0)) * 12 +
                (current.month ?? 0) - (anchor.month ?? 0)
        }
    }

    fileprivate func date(at offset: Int, from first: Date, calendar: Calendar) -> Date? {
        let anchor = calendar.startOfDay(for: first)
        switch self {
        case .weekly, .everyOtherWeek:
            let days = self == .weekly ? 7 : 14
            return calendar.date(byAdding: .day, value: offset * days, to: anchor)
        case .monthlyDate, .monthlyWeekday:
            guard let anchorMonth = calendar.dateInterval(of: .month, for: anchor)?.start,
                  let month = calendar.date(byAdding: .month, value: offset, to: anchorMonth),
                  let monthDays = calendar.range(of: .day, in: .month, for: month) else { return nil }
            let anchorDay = calendar.component(.day, from: anchor)
            let day: Int
            if self == .monthlyDate {
                day = anchorDay
            } else {
                let weekday = calendar.component(.weekday, from: anchor)
                let firstWeekday = calendar.component(.weekday, from: month)
                day = 1 + (weekday - firstWeekday + 7) % 7 + (anchorDay - 1) / 7 * 7
            }
            guard monthDays.contains(day) else { return nil }
            return calendar.date(byAdding: .day, value: day - 1, to: month)
        }
    }
}

public struct StandingSlot: Identifiable, Equatable, Sendable {
    public struct Series: Equatable, Sendable {
        public let id: UUID
        public let firstDate: String
        public let recurrence: StandingRecurrence
        public let firstCycleIndex: Int?

        public init(id: UUID, firstDate: String, recurrence: StandingRecurrence,
                    firstCycleIndex: Int? = nil) {
            self.id = id
            self.firstDate = firstDate
            self.recurrence = recurrence
            self.firstCycleIndex = firstCycleIndex
        }
    }

    public let id: UUID
    public let client: Client
    public let firstTime: AppointmentTime
    public let recurrence: StandingRecurrence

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
                groupStartsOn: String? = nil, endsBefore: String? = nil, series: Series? = nil,
                deletedOn: String? = nil, recurrence: StandingRecurrence = .weekly) {
        self.id = id
        self.client = client
        self.firstTime = firstTime
        self.group = group
        self.groupStartsOn = groupStartsOn
        self.endsBefore = endsBefore
        self.series = series
        self.deletedOn = deletedOn
        self.recurrence = recurrence
    }

    public func visit(on day: Date) -> StandingVisit? {
        visit(on: day, includingEnded: false)
    }

    public func occurrenceDay(inWeekOf day: Date) -> Date {
        let calendar = Self.weekCalendar(in: firstTime.zone)
        let weekday = calendar.component(.weekday, from: firstTime.start)
        if recurrence == .weekly {
            return Self.date(for: weekday, inWeekOf: calendar.startOfDay(for: day), calendar: calendar)
        }
        let start = calendar.startOfDay(for: Self.date(for: 2, inWeekOf: day, calendar: calendar))
        let first = max(start, calendar.startOfDay(for: firstTime.start))
        guard let end = calendar.date(byAdding: .day, value: 7, to: start),
              let occurrence = nextOccurrence(onOrAfter: first, includingEnded: true),
              occurrence < end else { return day }
        return occurrence
    }

    public func cycleIndex(on day: Date) -> Int {
        let calendar = Self.weekCalendar(in: firstTime.zone)
        return firstCycleIndex(in: calendar) + recurrence.offset(from: firstTime.start, to: day, calendar: calendar)
    }

    public func occurrence(inCycle index: Int) -> Date? {
        let calendar = Self.weekCalendar(in: firstTime.zone)
        let offset = index - firstCycleIndex(in: calendar)
        // Bound date arithmetic to the four-digit civil dates that the store accepts.
        let maximum = recurrence == .weekly || recurrence == .everyOtherWeek ? 522_000 : 120_000
        guard (0...maximum).contains(offset),
              let date = recurrence.date(at: offset, from: firstTime.start, calendar: calendar),
              (1...9999).contains(calendar.component(.year, from: date)) else { return nil }
        return date
    }

    public func seriesForRevision(from day: Date) -> Series {
        Series(id: seriesID, firstDate: series?.firstDate ?? firstTime.civilDate,
               recurrence: series?.recurrence ?? recurrence, firstCycleIndex: cycleIndex(on: day))
    }

    package func nextOccurrence(atOrAfterCycle index: Int) -> Date? {
        let calendar = Self.weekCalendar(in: firstTime.zone)
        let cycle = max(index, firstCycleIndex(in: calendar))
        // Every supported rule repeats within eight calendar periods.
        for candidate in cycle...(cycle + 8) {
            if let occurrence = occurrence(inCycle: candidate) {
                return permits(occurrence, in: calendar) ? occurrence : nil
            }
        }
        return nil
    }

    public func nextOccurrence(onOrAfter day: Date) -> Date? {
        nextOccurrence(onOrAfter: day, includingEnded: false)
    }

    private func nextOccurrence(onOrAfter day: Date, includingEnded: Bool) -> Date? {
        let calendar = Self.weekCalendar(in: firstTime.zone)
        let start = max(calendar.startOfDay(for: day), calendar.startOfDay(for: firstTime.start))
        let cycle = cycleIndex(on: start)
        // Every supported rule repeats within eight calendar periods.
        for candidate in cycle...(cycle + 8) {
            if let occurrence = occurrence(inCycle: candidate), occurrence >= start {
                return includingEnded || permits(occurrence, in: calendar) ? occurrence : nil
            }
        }
        return nil
    }

    public func previousOccurrence(before day: Date) -> Date? {
        let calendar = Self.weekCalendar(in: firstTime.zone)
        let cutoff = [endsBefore, deletedOn].compactMap { $0 }.min().flatMap(civilDay)
        let boundary = calendar.startOfDay(for: day)
        let end = min(boundary, cutoff.map { calendar.startOfDay(for: $0) } ?? boundary)
        let cycle = cycleIndex(on: end)
        for candidate in (0...8).map({ cycle - $0 }) {
            if let occurrence = occurrence(inCycle: candidate), occurrence < end {
                return occurrence
            }
        }
        return nil
    }

    private func firstCycleIndex(in calendar: Calendar) -> Int {
        guard let series else { return 0 }
        if let index = series.firstCycleIndex { return index }
        guard let anchor = civilDay(series.firstDate) else { return 0 }
        return recurrence.offset(from: anchor, to: firstTime.start, calendar: calendar)
    }

    private func civilDay(_ date: String) -> Date? {
        (try? AppointmentTime(civilDate: date, minuteOfDay: 720, zone: firstTime.zone, duration: 1))?.start
    }

    private func permits(_ day: Date, in calendar: Calendar) -> Bool {
        let date = AppointmentTime.dayKey(day, in: calendar)
        return endsBefore.map { date < $0 } != false && deletedOn.map { date < $0 } != false
    }

    fileprivate func identityKey(for civilDate: String) -> String {
        if series == nil, recurrence == .weekly { return "date:\(civilDate)" }
        guard let day = civilDay(civilDate) else { return "date:\(civilDate)" }
        let index = cycleIndex(on: day)
        if (series?.recurrence ?? recurrence) == .weekly {
            let calendar = Self.weekCalendar(in: firstTime.zone)
            let root = series.flatMap { civilDay($0.firstDate) } ?? firstTime.start
            if let original = StandingRecurrence.weekly.date(at: index, from: root, calendar: calendar) {
                return "date:\(AppointmentTime.dayKey(original, in: calendar))"
            }
        }
        return "cycle:\(index)"
    }

    package func visit(on day: Date, includingEnded: Bool) -> StandingVisit? {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = firstTime.zone
        let civilDate = AppointmentTime.dayKey(day, in: calendar)
        guard civilDate >= firstTime.civilDate, includingEnded || permits(day, in: calendar) else { return nil }
        if recurrence == .weekly {
            guard calendar.component(.weekday, from: day) == calendar.component(.weekday, from: firstTime.start)
            else { return nil }
        } else {
            guard let occurrence = occurrence(inCycle: cycleIndex(on: day)), calendar.isDate(occurrence, inSameDayAs: day)
            else { return nil }
        }
        let time = try? AppointmentTime(day: day, minuteOfDay: firstTime.minuteOfDay,
                                        zone: firstTime.zone, duration: firstTime.duration)
        let slot = groupStartsOn.map { civilDate < $0 } == true
            ? StandingSlot(id: id, client: client, firstTime: firstTime, endsBefore: endsBefore,
                           series: series, deletedOn: deletedOn, recurrence: recurrence)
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
        nextOccurrence(onOrAfter: day) != nil
    }
}

public struct StandingVisit: Identifiable, Equatable, Sendable {
    public let slot: StandingSlot
    public let civilDate: String
    // A recurring wall time may fall in a daylight-saving gap on this date.
    public let time: AppointmentTime?

    public var id: UUID {
        let key = "pattern:\(slot.seriesID.uuidString):\(slot.identityKey(for: civilDate))"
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
