import Foundation

public struct ClientAbsence: Equatable, Sendable {
    public let clientID: UUID
    public let interval: Range<Date>

    public init(clientID: UUID, interval: Range<Date>) {
        self.clientID = clientID
        self.interval = interval
    }

    public func includes(_ visit: StandingVisit) -> Bool {
        guard let time = visit.time else { return false }
        return visit.slot.participantIDs.contains { overlaps(clientID: $0, time: time) }
    }

    public func overlaps(clientID: UUID, time: AppointmentTime) -> Bool {
        !interval.isEmpty && self.clientID == clientID && interval.overlaps(time.start..<time.end)
    }
}

public struct WeeklyAvailability: Equatable, Sendable {
    /// Gregorian weekday, with Sunday equal to 1.
    public let weekday: Int
    public let window: Range<Int>
    public let preference: Range<Int>?

    public init(weekday: Int, window: Range<Int>, preference: Range<Int>? = nil) throws {
        guard (1...7).contains(weekday), Self.isValid(window),
              preference.map(Self.isValid) ?? true
        else { throw ScheduleError.invalidTime }
        self.weekday = weekday
        self.window = window
        self.preference = preference
    }

    private static func isValid(_ window: Range<Int>) -> Bool {
        !window.isEmpty && window.lowerBound >= 0 && window.upperBound <= 1440
    }
}

public struct ClientAbsenceRecord: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let firstDate: String
    public let lastDate: String
    public let localMinutes: Range<Int>?
    public let absence: ClientAbsence

    public init(id: UUID, clientID: UUID, firstDate: String, lastDate: String, zone: TimeZone) throws {
        guard firstDate <= lastDate else { throw ScheduleError.invalidTime }
        let first = try AppointmentTime(civilDate: firstDate, minuteOfDay: 720, zone: zone, duration: 1)
        let last = try AppointmentTime(civilDate: lastDate, minuteOfDay: 720, zone: zone, duration: 1)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        guard let end = calendar.dateInterval(of: .day, for: last.start)?.end else {
            throw ScheduleError.invalidTime
        }
        self.id = id
        self.firstDate = firstDate
        self.lastDate = lastDate
        localMinutes = nil
        absence = ClientAbsence(clientID: clientID, interval: calendar.startOfDay(for: first.start)..<end)
    }

    /// One practice-local date. The exclusive end may be 1440 for the end of that date.
    public init(id: UUID, clientID: UUID, civilDate: String, localMinutes: Range<Int>, zone: TimeZone) throws {
        self.id = id
        firstDate = civilDate
        lastDate = civilDate
        self.localMinutes = localMinutes
        let interval = try AppointmentTime.sameDayInterval(civilDate: civilDate, localMinutes: localMinutes, zone: zone)
        absence = ClientAbsence(clientID: clientID, interval: interval)
    }
}

public struct VacancyRequest: Equatable, Sendable {
    public let absence: ClientAbsence
    public let movingSlotID: UUID
    // Same-day windows in practice-local minutes, with an exclusive upper bound.
    public let availability: Range<Int>
    public let preference: Range<Int>

    public init(absence: ClientAbsence, movingSlotID: UUID, availability: Range<Int>, preference: Range<Int>) {
        self.absence = absence
        self.movingSlotID = movingSlotID
        self.availability = availability
        self.preference = preference
    }
}

public struct VacancySuggestion: Equatable, Sendable {
    public let original: StandingVisit
    public let destination: AppointmentTime
    public let vacantVisit: StandingVisit
}

public enum VacancyError: Error, Equatable {
    case suggestionUnavailable
}

public struct StandingSchedule: Sendable {
    private let slots: [StandingSlot]
    private let bookedIDs: Set<UUID>
    private let bookingStates: [UUID: BookingState]
    private let occupiedTimes: [(id: UUID, time: AppointmentTime)]
    package let trainerBlocks: [TrainerBlock]
    public init(slots: [StandingSlot], bookings: [Appointment], trainerBlocks: [TrainerBlock] = [],
                bookingStates: [BookingState] = []) {
        self.slots = slots
        self.bookingStates = Dictionary(uniqueKeysWithValues: bookingStates.map { ($0.id, $0) })
        occupiedTimes = bookings.map { ($0.id, $0.time) } +
            bookingStates.flatMap { state in state.occupiedTimes.map { (state.id, $0) } }
        self.trainerBlocks = trainerBlocks
        bookedIDs = Set(bookings.map(\.id) + bookingStates.map(\.id))
    }

    public func visits(on day: Date, during absence: ClientAbsence? = nil) -> [StandingVisit] {
        visits(on: day, during: absence.map { [$0] } ?? [])
    }

    public func visits(on day: Date, during absences: [ClientAbsence]) -> [StandingVisit] {
        visitsBeforeTrainerBlocks(on: day, during: absences).filter { !isBlocked($0) }
    }

    public func visitsNeedingNewTime(on day: Date, during absences: [ClientAbsence]) -> [StandingVisit] {
        visitsBeforeTrainerBlocks(on: day, during: absences).filter(isBlocked)
    }

    package func calendarVisits(on days: [Date], during absences: [ClientAbsence])
        -> (unblocked: [StandingVisit], blocked: [StandingVisit]) {
        var unblocked: [StandingVisit] = []
        var blocked: [StandingVisit] = []
        for day in days {
            for visit in visitsBeforeTrainerBlocks(on: day, during: absences) {
                if isBlocked(visit) {
                    blocked.append(visit)
                } else {
                    unblocked.append(visit)
                }
            }
        }
        return (unblocked, blocked)
    }

    package func includesSessionNoteTarget(_ visit: StandingVisit, during absences: [ClientAbsence]) -> Bool {
        guard let time = visit.time else { return false }
        return isUncommitted(visit) && !isBlocked(visit) && !absences.contains { $0.includes(visit) } &&
            !occupiedTimes.contains { $0.time.overlaps(time) }
    }

    package func hasInterveningRepeat(after earlier: SessionNoteVisit, before later: SessionNoteVisit,
                                      during absences: [ClientAbsence]) -> Bool {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = later.time.zone
        let lastDay = calendar.startOfDay(for: later.time.start)
        return slots.contains { slot in
            switch earlier.subject {
            case .client(let id):
                guard slot.client.id == id, slot.group == nil || slot.groupStartsOn != nil else { return false }
            case .group(let id):
                guard slot.group?.id == id else { return false }
            }
            var day = slot.nextOccurrence(onOrAfter: earlier.time.start)
            while let occurrence = day, occurrence <= lastDay {
                if let visit = slot.visit(on: occurrence), let candidate = SessionNoteVisit(visit),
                   candidate.subject == earlier.subject,
                   earlier.time.start < candidate.time.start, candidate.time.start < later.time.start,
                   includesSessionNoteTarget(visit, during: absences) {
                    return true
                }
                day = calendar.date(byAdding: .day, value: 1, to: occurrence)
                    .flatMap { slot.nextOccurrence(onOrAfter: $0) }
            }
            return false
        }
    }

    private func visitsBeforeTrainerBlocks(on day: Date, during absences: [ClientAbsence]) -> [StandingVisit] {
        uncommittedVisits(on: day).filter { visit in !absences.contains { $0.includes(visit) } }
    }

    private func isBlocked(_ visit: StandingVisit) -> Bool {
        guard let time = visit.time else { return false }
        return trainerBlocks.contains { $0.overlaps(time) }
    }

    public func vacancySuggestion(on day: Date, for request: VacancyRequest, asOf now: Date) -> VacancySuggestion? {
        vacancySuggestion(on: day, movingSlotID: request.movingSlotID, absences: [request.absence],
                          availability: request.availability, preference: request.preference, asOf: now)
    }

    public func vacancySuggestion(
        on day: Date, movingSlotID: UUID, absences: [ClientAbsence],
        availability: Range<Int>, preference: Range<Int>?, asOf now: Date
    ) -> VacancySuggestion? {
        let visits = uncommittedVisits(on: day)
        guard let original = slots.first(where: { $0.id == movingSlotID })?.visit(on: day),
              original.slot.group == nil, original.slot.isActive(on: original.civilDate),
              let usualTime = original.time, usualTime.start >= now,
              isEligibleForVacancyMove(original, usualTime: usualTime),
              !absences.contains(where: { $0.includes(original) }),
              preference.map({ !Self.fits(usualTime, within: $0) }) ?? true,
              isOpen(usualTime, moving: original, during: absences)
        else { return nil }

        return visits.compactMap { vacancy -> VacancySuggestion? in
            guard absences.contains(where: { $0.includes(vacancy) }) else { return nil }
            guard let vacantTime = vacancy.time,
                  let target = try? AppointmentTime(
                      day: day, minuteOfDay: vacantTime.minuteOfDay, zone: usualTime.zone, duration: usualTime.duration
                  ),
                  target.start >= vacantTime.start, target.start >= now,
                  target.end <= vacantTime.end,
                  Self.fits(target, within: availability),
                  preference.map({ Self.fits(target, within: $0) }) ?? (target.end < usualTime.end),
                  !absences.contains(where: { $0.overlaps(clientID: original.slot.client.id, time: target) }),
                  isOpen(target, moving: original, during: absences)
            else { return nil }
            return VacancySuggestion(original: original, destination: target, vacantVisit: vacancy)
        }.min {
            if $0.destination.start != $1.destination.start { return $0.destination.start < $1.destination.start }
            return $0.vacantVisit.id.uuidString < $1.vacantVisit.id.uuidString
        }
    }

    private func isEligibleForVacancyMove(_ original: StandingVisit, usualTime: AppointmentTime) -> Bool {
        guard bookedIDs.contains(original.id) else { return true }
        guard let state = bookingStates[original.id] else { return false }
        return state.phase == .scheduled && state.time == usualTime && state.overlappingBookingIDs.isEmpty
    }

    private func uncommittedVisits(on day: Date) -> [StandingVisit] {
        slots.compactMap { $0.visit(on: day) }.filter(isUncommitted)
    }

    private func isUncommitted(_ visit: StandingVisit) -> Bool {
        visit.slot.isActive(on: visit.civilDate) && !bookedIDs.contains(visit.id)
    }

    private func isOpen(_ time: AppointmentTime, moving original: StandingVisit, during absences: [ClientAbsence]) -> Bool {
        guard !trainerBlocks.contains(where: { $0.overlaps(time) }),
              !occupiedTimes.contains(where: { $0.id != original.id && $0.time.overlaps(time) })
        else { return false }
        return overlappingVisit(at: time, excluding: original.id, during: absences) == nil
    }

    public func overlappingVisit(at time: AppointmentTime, excluding id: UUID,
                                 during absences: [ClientAbsence]) -> StandingVisit? {
        Self.overlappingVisit(at: time, excluding: id) { visits(on: $0, during: absences) }
    }

    /// Reuse each day's occurrences while validating several destinations against one schedule snapshot.
    package func overlapLookup(during absences: [ClientAbsence]) -> (AppointmentTime, UUID) -> StandingVisit? {
        var visitsByDay: [Date: [StandingVisit]] = [:]
        return { time, id in
            Self.overlappingVisit(at: time, excluding: id) { day in
                if let cached = visitsByDay[day] { return cached }
                let candidates = visits(on: day, during: absences)
                visitsByDay[day] = candidates
                return candidates
            }
        }
    }

    private static func overlappingVisit(at time: AppointmentTime, excluding id: UUID,
                                         visitsOn: (Date) -> [StandingVisit]) -> StandingVisit? {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = time.zone
        // Include earlier starts that can still occupy part of this interval.
        var day = calendar.startOfDay(for: time.start.addingTimeInterval(-24 * 60 * 60))
        while let bounds = calendar.dateInterval(of: .day, for: day), bounds.start < time.end {
            if let visit = visitsOn(day).first(where: {
                $0.time?.overlaps(time) == true && $0.id != id
            }) {
                return visit
            }
            day = bounds.end
        }
        return nil
    }

    package static func fits(_ time: AppointmentTime, availabilityByWeekday: [Int: WeeklyAvailability]) -> Bool {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = time.zone
        var start = time.start
        while start < time.end {
            guard let day = calendar.dateInterval(of: .day, for: start) else { return false }
            let end = min(time.end, day.end)
            let weekday = calendar.component(.weekday, from: start)
            if let availability = availabilityByWeekday[weekday],
               !fits(start..<end, within: availability.window, on: day, zone: time.zone) { return false }
            start = end
        }
        return true
    }

    public static func fits(_ time: AppointmentTime, within window: Range<Int>) -> Bool {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = time.zone
        guard let day = calendar.dateInterval(of: .day, for: time.start) else { return false }
        return fits(time.start..<time.end, within: window, on: day, zone: time.zone)
    }

    private static func fits(_ interval: Range<Date>, within window: Range<Int>, on day: DateInterval,
                             zone: TimeZone) -> Bool {
        guard !window.isEmpty, window.lowerBound >= 0, window.upperBound <= 1440 else { return false }
        func boundary(_ minute: Int) -> Date? {
            if minute == 0 { return day.start }
            if minute == 1440 { return day.end }
            return try? AppointmentTime(day: day.start, minuteOfDay: minute, zone: zone, duration: 1).start
        }
        guard let start = boundary(window.lowerBound), let end = boundary(window.upperBound) else { return false }
        return start <= interval.lowerBound && interval.upperBound <= end
    }
}
