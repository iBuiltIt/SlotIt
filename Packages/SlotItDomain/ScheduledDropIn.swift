import Foundation

public enum DropInPerson: Codable, Hashable, Sendable {
    case client(UUID)
    case guest
}

public enum PlannedAttendeeID: Codable, Hashable, Sendable {
    case client(UUID)
    case guest(UUID)
}

public struct ScheduledDropIn: Equatable, Identifiable, Sendable {
    public enum Ending: Equatable, Sendable {
        case visits(Int)
        case through(String)
    }

    public let id: UUID
    public let seriesID: UUID
    public let groupID: UUID
    public let person: DropInPerson
    public let startDate: String
    public let ending: Ending
    public let stoppedBefore: String?

    package init(id: UUID, seriesID: UUID, groupID: UUID, person: DropInPerson, startDate: String,
                 ending: Ending, stoppedBefore: String? = nil) {
        self.id = id
        self.seriesID = seriesID
        self.groupID = groupID
        self.person = person
        self.startDate = startDate
        self.ending = ending
        self.stoppedBefore = stoppedBefore
    }
}

public struct PlannedDropIn: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let person: DropInPerson

    public var attendeeID: PlannedAttendeeID {
        switch person {
        case .client(let clientID): .client(clientID)
        case .guest: .guest(id)
        }
    }

    public init(id: UUID = UUID(), person: DropInPerson) {
        self.id = id
        self.person = person
    }

    public static func attendees(oneTime: [Self], recurring: [Self], roster: GroupRoster) -> [Self] {
        var seen = Set(roster.members.map { PlannedAttendeeID.client($0.id) })
        return (oneTime + recurring).filter { seen.insert($0.attendeeID).inserted }
    }
}

public struct ScheduledDropInVisit: Equatable, Identifiable, Sendable {
    public let id: UUID
    public let occurrenceDate: String
    public let time: AppointmentTime
    package let participantIDs: [UUID]
}

package struct ScheduledDropInProjection {
    private let slots: [StandingSlot]
    private let bookingsByWeek: [Date: BookingState]
    private let calendar: Calendar

    package init(slots: [StandingSlot], bookings: [BookingState], timeZone: TimeZone) {
        calendar = StandingSlot.weekCalendar(in: timeZone)
        self.slots = slots.reversed()
        let calendar = self.calendar
        var weeks: [Date: BookingState] = [:]
        for booking in bookings {
            guard let date = booking.heads.first?.occurrenceDate,
                  let day = Self.day(date, in: calendar) else { continue }
            weeks[StandingSlot.date(for: 2, inWeekOf: day, calendar: calendar)] = booking
        }
        bookingsByWeek = weeks
    }

    package func visits(for schedule: ScheduledDropIn, skipping skippedIDs: Set<UUID> = []) -> [ScheduledDropInVisit] {
        guard let start = Self.day(schedule.startDate, in: calendar) else { return [] }
        let lastSupported = "9999-12-31"
        let scheduledThrough: String
        let count: Int
        switch schedule.ending {
        case .visits(let visits):
            count = visits
            scheduledThrough = lastSupported
        case .through(let date):
            count = .max
            scheduledThrough = date
        }
        let groupSlots = slots.filter { $0.group?.id == schedule.groupID }
        let lastSlotDate = groupSlots.map { min($0.endsBefore ?? lastSupported, $0.deletedOn ?? lastSupported) }.max()
        let lastBookingDate = bookingsByWeek.values.compactMap { $0.heads.first?.occurrenceDate }.max()
        let stopHorizon = schedule.stoppedBefore.map { stop in
            let movedEarlier = bookingsByWeek.values.compactMap { booking in
                booking.time.map({ $0.civilDate < stop }) == true ? booking.heads.first?.occurrenceDate : nil
            }.max()
            return max(stop, movedEarlier ?? stop)
        }
        guard let last = [lastSlotDate, lastBookingDate].compactMap({ $0 }).max(),
              let end = Self.day(min(last, scheduledThrough, stopHorizon ?? lastSupported), in: calendar)
        else { return [] }

        var week = StandingSlot.date(for: 2, inWeekOf: start, calendar: calendar)
        if let first = groupSlots.map(\.firstTime.start).min() {
            let firstWeek = StandingSlot.date(for: 2, inWeekOf: calendar.startOfDay(for: first), calendar: calendar)
            week = max(week, min(firstWeek, bookingsByWeek.keys.min() ?? firstWeek))
        }
        var visits: [ScheduledDropInVisit] = []
        var matchedCount = 0
        while week <= end && matchedCount < count {
            if let visit = visit(inWeekOf: week, groupID: schedule.groupID),
               visit.occurrenceDate >= schedule.startDate, visit.occurrenceDate <= scheduledThrough,
               !skippedIDs.contains(visit.id) {
                matchedCount += 1
                if schedule.stoppedBefore.map({ visit.time.civilDate < $0 }) != false {
                    visits.append(visit)
                }
            }
            guard let next = calendar.date(byAdding: .day, value: 7, to: week) else { break }
            week = next
        }
        return visits
    }

    private func visit(inWeekOf week: Date, groupID: UUID) -> ScheduledDropInVisit? {
        if let booking = bookingsByWeek[week] {
            guard let group = booking.group, group.id == groupID, let time = booking.time,
                  let date = booking.heads.first?.occurrenceDate else { return nil }
            return ScheduledDropInVisit(id: booking.id, occurrenceDate: date, time: time,
                                        participantIDs: group.members.map(\.id))
        }
        for slot in slots where slot.group?.id == groupID {
            let day = slot.occurrenceDay(inWeekOf: week)
            guard let visit = slot.visit(on: day), visit.slot.group?.id == groupID, let time = visit.time else { continue }
            return ScheduledDropInVisit(id: visit.id, occurrenceDate: visit.civilDate, time: time,
                                        participantIDs: visit.slot.participantIDs)
        }
        return nil
    }

    private static func day(_ date: String, in calendar: Calendar) -> Date? {
        (try? AppointmentTime(civilDate: date, minuteOfDay: 720, zone: calendar.timeZone, duration: 1))
            .map { calendar.startOfDay(for: $0.start) }
    }
}
