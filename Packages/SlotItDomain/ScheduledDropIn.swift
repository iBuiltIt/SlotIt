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
    public let usesOwnSessions: Bool
    public let soloHostID: UUID?

    package init(id: UUID, seriesID: UUID, groupID: UUID, person: DropInPerson, startDate: String,
                 ending: Ending, stoppedBefore: String? = nil, usesOwnSessions: Bool = false, soloHostID: UUID? = nil) {
        self.id = id
        self.seriesID = seriesID
        self.groupID = groupID
        self.person = person
        self.startDate = startDate
        self.ending = ending
        self.stoppedBefore = stoppedBefore
        self.usesOwnSessions = usesOwnSessions
        self.soloHostID = soloHostID
    }
}

public struct PlannedDropIn: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let person: DropInPerson
    private let personalBilling: Bool?

    public var usesOwnSessions: Bool { personalBilling == true }

    public var attendeeID: PlannedAttendeeID {
        switch person {
        case .client(let clientID): .client(clientID)
        case .guest: .guest(id)
        }
    }

    public init(id: UUID = UUID(), person: DropInPerson, usesOwnSessions: Bool = false) {
        self.id = id
        self.person = person
        if case .client = person, usesOwnSessions { personalBilling = true }
        else { personalBilling = nil }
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
    private struct PositionedVisit {
        let cycle: Int
        let visit: ScheduledDropInVisit
    }

    private let slots: [StandingSlot]
    private let bookings: [BookingState]
    private let calendar: Calendar

    package init(slots: [StandingSlot], bookings: [BookingState], timeZone: TimeZone) {
        calendar = StandingSlot.weekCalendar(in: timeZone)
        self.slots = slots.reversed()
        self.bookings = bookings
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
        let groupSlots = slots.filter { slot in
            if let host = schedule.soloHostID { return slot.client.id == host && (slot.group == nil || slot.groupStartsOn != nil) }
            return slot.group?.id == schedule.groupID
        }
        let lastSlotDate = groupSlots.map {
            min($0.endsBefore ?? lastSupported, $0.deletedOn ?? lastSupported,
                schedule.soloHostID == nil ? lastSupported : ($0.groupStartsOn ?? lastSupported))
        }.max()
        let lastBookingDate = bookings.compactMap { $0.heads.first?.occurrenceDate }.max()
        let stopHorizon = schedule.stoppedBefore.map { stop in
            let movedEarlier = bookings.compactMap { booking in
                booking.time.map({ $0.civilDate < stop }) == true ? booking.heads.first?.occurrenceDate : nil
            }.max()
            return max(stop, movedEarlier ?? stop)
        }
        guard let last = [lastSlotDate, lastBookingDate].compactMap({ $0 }).max(),
              let end = Self.day(min(last, scheduledThrough, stopHorizon ?? lastSupported), in: calendar)
        else { return [] }

        let materializedIDs = Set(bookings.map(\.id))
        let slotsByID = Dictionary(uniqueKeysWithValues: slots.map { ($0.id, $0) })
        let booked = bookings.compactMap { booking -> PositionedVisit? in
            guard let head = booking.heads.first, let date = head.occurrenceDate,
                  let slot = head.standingSlotID.flatMap({ slotsByID[$0] }),
                  date >= schedule.startDate, date <= scheduledThrough,
                  let day = Self.day(date, in: calendar), day <= end,
                  let time = booking.time, matches(booking.group?.id, clientID: booking.clientID, schedule: schedule)
            else { return nil }
            let visit = ScheduledDropInVisit(id: booking.id, occurrenceDate: date, time: time,
                                             participantIDs: booking.group?.members.map(\.id) ?? [booking.clientID])
            return PositionedVisit(cycle: slot.cycleIndex(on: day), visit: visit)
        }.sorted { ($0.cycle, $0.visit.id.uuidString) < ($1.cycle, $1.visit.id.uuidString) }

        var bookedIndex = 0
        var proposal = nextProposal(onOrAfter: start, through: end, schedule: schedule,
                                    slots: groupSlots, excluding: materializedIDs)
        var visits: [ScheduledDropInVisit] = []
        var matchedCount = 0
        while matchedCount < count {
            let saved = booked.indices.contains(bookedIndex) ? booked[bookedIndex] : nil
            let visit: ScheduledDropInVisit
            if let saved, proposal.map({ saved.cycle <= $0.cycle }) ?? true {
                visit = saved.visit
                bookedIndex += 1
            } else if let current = proposal {
                visit = current.visit
                let nextDay = calendar.date(byAdding: .day, value: 1, to: visit.time.start)
                proposal = nextDay.flatMap {
                    nextProposal(onOrAfter: $0, through: end, schedule: schedule,
                                 slots: groupSlots, excluding: materializedIDs)
                }
            } else {
                break
            }
            if skippedIDs.contains(visit.id) { continue }
            matchedCount += 1
            if schedule.stoppedBefore.map({ visit.time.civilDate < $0 }) != false {
                visits.append(visit)
            }
        }
        return visits
    }

    private func nextProposal(onOrAfter start: Date, through end: Date, schedule: ScheduledDropIn,
                              slots: [StandingSlot], excluding materializedIDs: Set<UUID>) -> PositionedVisit? {
        var earliest: PositionedVisit?
        for slot in slots {
            let transfer = slot.groupStartsOn.flatMap { Self.day($0, in: calendar) }
            var day = schedule.soloHostID == nil ? max(start, transfer ?? start) : start
            while let occurrence = slot.nextOccurrence(onOrAfter: day),
                  occurrence <= end,
                  schedule.soloHostID == nil || transfer.map({ occurrence < $0 }) != false,
                  earliest.map({ occurrence < calendar.startOfDay(for: $0.visit.time.start) }) != false {
                if let visit = slot.visit(on: occurrence), let time = visit.time,
                   !materializedIDs.contains(visit.id),
                   matches(visit.slot.group?.id, clientID: visit.slot.client.id, schedule: schedule) {
                    let candidate = ScheduledDropInVisit(id: visit.id, occurrenceDate: visit.civilDate, time: time,
                                                         participantIDs: visit.slot.participantIDs)
                    earliest = PositionedVisit(cycle: slot.cycleIndex(on: occurrence), visit: candidate)
                    break
                }
                guard let next = calendar.date(byAdding: .day, value: 1, to: occurrence) else { break }
                day = next
            }
        }
        return earliest
    }

    private func matches(_ groupID: UUID?, clientID: UUID, schedule: ScheduledDropIn) -> Bool {
        if let host = schedule.soloHostID { return groupID == nil && clientID == host }
        return groupID == schedule.groupID
    }

    private static func day(_ date: String, in calendar: Calendar) -> Date? {
        (try? AppointmentTime(civilDate: date, minuteOfDay: 720, zone: calendar.timeZone, duration: 1))
            .map { calendar.startOfDay(for: $0.start) }
    }
}
