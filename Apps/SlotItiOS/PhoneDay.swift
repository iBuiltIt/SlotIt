import Foundation
import SlotItDomain
import SlotItStore

struct PhoneDay: Sendable {
    let date: Date
    let clients: [Client]
    let groups: [ClientGroup]
    let groupOwners: [UUID: UUID]
    let attendanceUnavailable: Bool
    let plansUnavailable: Bool
    let clientWebLinks: [UUID: [ClientReference]]
    let entries: [Entry]
    let pausedBookingIDs: Set<UUID>
    let repeatingBookingIDs: Set<UUID>
    let trainerBlocks: [TrainerBlock]
    let skippedBlackouts: [TrainerBlock.Occurrence]
    let notes: CalendarSessionNotes
    let attendeePlans: DayAttendeePlans?
    let attendance: PracticeAttendanceSnapshot?
    let birthdayCandidates: [ClientBirthday.Candidate]

    var firstOpening: AppointmentTime? {
        for entry in entries {
            if case .available(let time) = entry.kind { return time }
        }
        return nil
    }

    struct Entry: Identifiable, Sendable {
        enum Kind: Sendable {
            case available(AppointmentTime)
            case booked(Appointment, BookingState?)
            case standing(StandingVisit, needsNewTime: Bool)
            case blackout(TrainerBlock)
            case hold(BookingState, name: String)
        }

        let id: String
        let interval: Range<Date>
        let kind: Kind
    }

    static func read(_ date: Date, calendar: Calendar, from store: PracticeStore, includesVisitDetails: Bool = true) throws -> Self {
        guard let day = calendar.dateInterval(of: .day, for: date) else { throw ScheduleError.invalidTime }
        let span = day.start..<day.end
        let profiles = includesVisitDetails ? try store.clientProfiles() : []
        let clients = includesVisitDetails ? profiles.map(\.client) : try store.clients()
        let projectionDates = StandingVisit.candidateStartDays(for: day.start, calendar: calendar)
        let standing = try store.standingCalendar(on: projectionDates)
        let states = standing.bookingStates
        let statesByID = Dictionary(uniqueKeysWithValues: states.map { ($0.id, $0) })
        let names = Dictionary(uniqueKeysWithValues: clients.map { ($0.id, $0.name) })
        let bookings = try store.appointments()
        let trainerBlocks = standing.trainerBlocks
        let blocks = trainerBlocks.compactMap { $0.occurrence(on: day.start) }
        let skippedBlackouts = trainerBlocks.compactMap { $0.skippedOccurrence(on: day.start) }

        var entries: [Entry] = bookings.compactMap { booking in
            let interval = booking.time.start..<booking.time.end
            guard let visible = clipped(interval, to: span) else { return nil }
            return Entry(id: "day.visit.\(booking.id)", interval: visible, kind: .booked(booking, statesByID[booking.id]))
        }
        for state in states where state.phase == .conflict {
            let name = state.group?.name ?? names[state.clientID] ?? "Visit"
            for time in state.heldTimes {
                guard let visible = clipped(time.start..<time.end, to: span) else { continue }
                entries.append(Entry(id: "day.hold.\(state.id).\(time.start.timeIntervalSinceReferenceDate).\(time.duration)",
                                     interval: visible, kind: .hold(state, name: name)))
            }
        }
        for (visits, needsNewTime) in [(standing.unblocked, false), (standing.blocked, true)] {
            for visit in visits {
                guard visit.appears(on: day.start, calendar: calendar) else { continue }
                // An unplaced repeat sorts at the top without occupying any time.
                let interval = visit.time.flatMap { clipped($0.start..<$0.end, to: span) } ?? day.start..<day.start
                entries.append(Entry(id: "day.standing.\(visit.id)", interval: interval,
                                     kind: .standing(visit, needsNewTime: needsNewTime || visit.time == nil)))
            }
        }
        for block in blocks {
            entries.append(Entry(id: "day.blackout.\(block.id)", interval: block.interval, kind: .blackout(block.block)))
        }

        let civilDate = AppointmentTime.dayKey(day.start, in: calendar)
        if clients.contains(where: { $0.isActive(on: civilDate) }) {
            let hours = try store.practiceHours()
            let occupied = states.flatMap(\.occupiedTimes) + standing.unblocked.compactMap(\.time)
            let unavailable = occupied.map { $0.start..<$0.end } + blocks.map(\.interval)
            entries += openings(in: day, calendar: calendar, hours: hours, outside: unavailable)
        }
        entries.sort { ($0.interval.lowerBound, $0.id) < ($1.interval.lowerBound, $1.id) }
        let visibleBookings = bookings.filter { $0.time.start < day.end && day.start < $0.time.end }
        let visibleProposals = (standing.unblocked + standing.blocked).filter { visit in
            guard let time = visit.time else { return false }
            return time.start < day.end && day.start < time.end
        }
        let details = includesVisitDetails ? try? store.dayAttendanceSnapshot() : nil
        let attendanceUnavailable = includesVisitDetails && details?.attendance == nil
        // Both blackout review and previous-note selection need the attendance ledger.
        let pausedBookingIDs = attendanceUnavailable ? [] : Set(try store.appointmentsNeedingTrainerBlockReview().map(\.id))
        let notes = try store.calendarSessionNotes(for: visibleBookings, proposals: visibleProposals,
                                                   includingPrevious: !attendanceUnavailable)
        let groups = includesVisitDetails ? try store.clientGroups() : []
        let historicalGroupIDs = Set(visibleBookings.compactMap { $0.group?.id }).subtracting(groups.map(\.id))
        let historicalGroups = includesVisitDetails && !historicalGroupIDs.isEmpty
            ? try store.disbandedClientGroups().filter { historicalGroupIDs.contains($0.id) } : []
        let groupOwners = (groups + historicalGroups).reduce(into: [UUID: UUID]()) { owners, group in
            owners[group.id] = group.ownerID
        }
        let clientWebLinks: [UUID: [ClientReference]] = Dictionary(uniqueKeysWithValues: profiles.compactMap { profile in
            let links = profile.details.references.filter { $0.target != .desktopFile }
            return links.isEmpty ? nil : (profile.client.id, links)
        })
        return Self(date: day.start, clients: clients, groups: groups, groupOwners: groupOwners,
                    attendanceUnavailable: attendanceUnavailable, plansUnavailable: includesVisitDetails && details?.plans == nil,
                    clientWebLinks: clientWebLinks, entries: entries,
                    pausedBookingIDs: pausedBookingIDs, repeatingBookingIDs: standing.repeatingBookingIDs,
                    trainerBlocks: trainerBlocks, skippedBlackouts: skippedBlackouts, notes: notes,
                    attendeePlans: details?.plans, attendance: details?.attendance,
                    birthdayCandidates: profiles.map { ClientBirthday.Candidate(client: $0.client, birthday: $0.details.birthday) })
    }

    private static func openings(in day: DateInterval, calendar: Calendar, hours: PracticeHours,
                                 outside unavailable: [Range<Date>]) -> [Entry] {
        let spans = hours.windows(on: calendar.component(.weekday, from: day.start)).compactMap { window -> Range<Date>? in
            guard let start = boundary(window.lowerBound, in: day, calendar: calendar),
                  let end = boundary(window.upperBound, in: day, calendar: calendar), start < end else { return nil }
            return start..<end
        }
        let occupied = unavailable.sorted { $0.lowerBound < $1.lowerBound }
        return spans.flatMap { window in
            var free: [Range<Date>] = []
            var cursor = window.lowerBound
            for interval in occupied {
                guard let block = clipped(interval, to: window), block.upperBound > cursor else { continue }
                if cursor < block.lowerBound { free.append(cursor..<block.lowerBound) }
                cursor = block.upperBound
            }
            if cursor < window.upperBound { free.append(cursor..<window.upperBound) }
            return free.compactMap { opening($0, calendar: calendar, hours: hours) }
        }
    }

    private static func opening(_ interval: Range<Date>, calendar: Calendar, hours: PracticeHours) -> Entry? {
        var start = interval.lowerBound
        while start < interval.upperBound {
            let clock = calendar.dateComponents([.hour, .minute], from: start)
            let minute = (clock.hour ?? 0) * 60 + (clock.minute ?? 0)
            let duration = min(60, Int(interval.upperBound.timeIntervalSince(start) / 60))
            guard duration > 0 else { return nil }
            if let time = try? AppointmentTime(day: start, minuteOfDay: minute, zone: calendar.timeZone, duration: duration),
               time.start == start, hours.allows(time) {
                return Entry(id: "day.open.\(minute)", interval: start..<interval.upperBound, kind: .available(time))
            }
            // On a repeated clock hour, offer the next minute that the editor can represent.
            start += 60
        }
        return nil
    }

    private static func boundary(_ minute: Int, in day: DateInterval, calendar: Calendar) -> Date? {
        if minute == 0 { return day.start }
        if minute == 1440 { return day.end }
        return calendar.date(bySettingHour: minute / 60, minute: minute % 60, second: 0, of: day.start)
            .flatMap { $0 < day.end ? $0 : nil }
    }

    private static func clipped(_ interval: Range<Date>, to bounds: Range<Date>) -> Range<Date>? {
        let start = max(interval.lowerBound, bounds.lowerBound)
        let end = min(interval.upperBound, bounds.upperBound)
        return start < end ? start..<end : nil
    }
}
