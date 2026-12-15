import Foundation
import SlotItDomain
import SlotItStore

enum PhoneCalendarPeriod: String, CaseIterable, Identifiable {
    case day = "Day"
    case week = "Week"
    case month = "Month"
    case year = "Year"

    var id: Self { self }

    var unit: Calendar.Component {
        switch self {
        case .day: .day
        case .week: .weekOfYear
        case .month: .month
        case .year: .year
        }
    }

    func start(containing date: Date, calendar: Calendar) -> Date {
        calendar.dateInterval(of: unit, for: date)?.start ?? calendar.startOfDay(for: date)
    }

    func days(containing date: Date, calendar: Calendar) -> [Date] {
        guard let interval = calendar.dateInterval(of: unit, for: date) else { return [] }
        return Self.dates(in: interval, every: .day, calendar: calendar)
    }

    static func months(inYearOf date: Date, calendar: Calendar) -> [Date] {
        guard let interval = calendar.dateInterval(of: .year, for: date) else { return [] }
        return dates(in: interval, every: .month, calendar: calendar)
    }

    private static func dates(in interval: DateInterval, every component: Calendar.Component, calendar: Calendar) -> [Date] {
        var result: [Date] = []
        var cursor = interval.start
        while cursor < interval.end {
            result.append(cursor)
            guard let next = calendar.date(byAdding: component, value: 1, to: cursor), cursor < next else { break }
            cursor = calendar.startOfDay(for: next)
        }
        return result
    }
}

struct PhoneCalendarProjection: Sendable {
    struct Visit: Identifiable, Sendable {
        enum Removal: Sendable {
            case booking(Appointment, revisions: Set<UUID>)
            case proposal(StandingVisit)
        }

        enum Status: Sendable {
            case scheduled
            case needsNewTime
            case paused
            case needsReview
            case hold

            var isPaused: Bool {
                if case .paused = self { return true }
                return false
            }

            var label: String? {
                switch self {
                case .scheduled: nil
                case .needsNewTime: "Needs a new time"
                case .paused: "Paused by blackout"
                case .needsReview: "Booking conflict"
                case .hold: "Time held for review"
                }
            }

            var icon: String? {
                switch self {
                case .scheduled: nil
                case .needsNewTime, .needsReview, .hold: "exclamationmark.circle"
                case .paused: "pause.circle"
                }
            }
        }

        let id: String
        let visitID: UUID?
        let name: String
        let clientNames: [String]
        let participantIDs: Set<UUID>
        let sessionIDs: Set<UUID>
        let time: AppointmentTime
        let status: Status
        let isRepeating: Bool
        let isLocked: Bool
        var removal: Removal? = nil
    }

    struct Day: Identifiable, Sendable {
        let date: Date
        let visits: [Visit]
        let blackouts: [TrainerBlock.Occurrence]

        var id: Date { date }

        func matching(_ clientIDs: Set<UUID>) -> Day {
            Day(date: date, visits: visits.filter { ClientViewFilter.includes($0.participantIDs, selected: clientIDs) },
                blackouts: blackouts)
        }
    }

    let days: [Day]
    let birthdayCandidates: [ClientBirthday.Candidate]

    static func read(_ days: [Date], from store: PracticeStore, includesRemoval: Bool) throws -> Self {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = store.timeZone
        let dayKeys = Set(days.map { AppointmentTime.dayKey($0, in: calendar) })
        let clients = try Dictionary(uniqueKeysWithValues: store.clients().map { ($0.id, $0) })
        let birthdayCandidates = try store.clientProfiles().map {
            ClientBirthday.Candidate(client: $0.client, birthday: $0.details.birthday)
        }
        let dropIns = (try? store.dayAttendeePlans())?.dropIns ?? [:]
        let attendance = (try? store.groupAttendanceReviews()) ?? [:]
        let bookingStates = try store.bookingStates()
        let states = Dictionary(uniqueKeysWithValues: bookingStates.map { ($0.id, $0) })
        let repeatingIDs = try store.repeatingBookingIDs(for: bookingStates)
        let blocks = try store.trainerBlocks()
        let previousDay = days.first.flatMap { calendar.date(byAdding: .day, value: -1, to: $0) }
        let projectionDates = [previousDay].compactMap { $0 } + days
        let proposals = try store.projectedStandingVisits(on: projectionDates)
        let bookings = try store.appointments()
        let firstDay = days.first ?? .distantFuture
        let lastDay = days.last.flatMap { calendar.dateInterval(of: .day, for: $0)?.end } ?? .distantPast
        let unrecorded = includesRemoval ? try store.unrecordedBookingIDs(Set(bookings.lazy
            .filter { $0.time.start < lastDay && $0.time.end > firstDay }.map(\.id))) : []
        var visits = [String: [Visit]]()

        func participantIDs(for roster: GroupRoster?, solo: Client?) -> Set<UUID> {
            if let roster { return Set(roster.members.map(\.id)) }
            if let solo { return [solo.id] }
            return []
        }

        func filterClients(_ primary: Set<UUID>, for id: UUID) -> Set<UUID> {
            ClientViewFilter.visitClients(primary, dropIns: dropIns[id] ?? [],
                                          attended: attendance[id]?.decision?.attendeeIDs ?? [])
        }

        func sessionIDs(_ primary: Set<UUID>, visitID: UUID) -> Set<UUID> {
            guard let planned = dropIns[visitID] else { return primary }
            return Set(ClientBirthday.sessionIDs(primary, dropIns: planned))
        }

        func names(for roster: GroupRoster?, solo: Client?) -> [String] {
            // Match names from the saved roster as well as the current client profiles.
            if let roster {
                return roster.members.flatMap { member in
                    let client = clients[member.id]
                    return [member.name, client?.name, client?.nickname].compactMap { $0 }
                }
            }
            return [solo?.name, solo?.nickname].compactMap { $0 }
        }

        func add(_ visit: Visit) {
            var covered = calendar.startOfDay(for: visit.time.start)
            while covered < visit.time.end {
                let key = AppointmentTime.dayKey(covered, in: calendar)
                if dayKeys.contains(key) { visits[key, default: []].append(visit) }
                guard let next = calendar.dateInterval(of: .day, for: covered)?.end, covered < next else { break }
                covered = next
            }
        }

        let pausedBookingIDs = Set(try store.appointmentsNeedingTrainerBlockReview().map(\.id))
        for booking in bookings {
            let state = states[booking.id]
            let repeating = repeatingIDs.contains(booking.id)
            let locked = state?.phase == .confirmed
            let status: Visit.Status = if state?.overlappingBookingIDs.isEmpty == false { .needsReview }
                else if pausedBookingIDs.contains(booking.id) { .paused }
                else { .scheduled }
            let removal: Visit.Removal? = if let state, state.canEdit, state.overlappingBookingIDs.isEmpty, unrecorded.contains(booking.id) {
                .booking(booking, revisions: state.headIDs.union(state.confirmationIDs))
            } else { nil }
            let people = participantIDs(for: booking.group, solo: booking.client)
            add(Visit(id: booking.id.uuidString, visitID: booking.id, name: booking.displayName,
                      clientNames: names(for: booking.group, solo: booking.client),
                      participantIDs: filterClients(people, for: booking.id),
                      sessionIDs: sessionIDs(people, visitID: booking.id),
                      time: booking.time, status: status, isRepeating: repeating, isLocked: locked, removal: removal))
        }

        for state in states.values where state.phase == .conflict {
            let client = clients[state.clientID]
            for held in state.heldTimes {
                let name = state.group?.name ?? client?.name ?? "Visit"
                let people = participantIDs(for: state.group, solo: client)
                add(Visit(id: "\(state.id)-\(held.start.timeIntervalSince1970)-\(held.duration)", visitID: nil,
                          name: name, clientNames: names(for: state.group, solo: client),
                          participantIDs: filterClients(people, for: state.id), sessionIDs: people,
                          time: held, status: .hold, isRepeating: false, isLocked: false))
            }
        }

        for (day, proposed) in zip(projectionDates, proposals) {
            try Task.checkCancellation()
            for (projections, status) in [(proposed, Visit.Status.scheduled),
                                          (try store.standingVisitsNeedingNewTime(on: day), .needsNewTime)] {
                for visit in projections {
                    guard let time = visit.time else { continue }
                    let people = participantIDs(for: visit.slot.group?.roster, solo: visit.slot.client)
                    add(Visit(id: visit.id.uuidString, visitID: visit.id, name: visit.slot.displayName,
                              clientNames: names(for: visit.slot.group?.roster, solo: visit.slot.client),
                              participantIDs: filterClients(people, for: visit.id),
                              sessionIDs: sessionIDs(people, visitID: visit.id),
                              time: time, status: blocks.contains { $0.overlaps(time) } ? .paused : status,
                              isRepeating: true, isLocked: false, removal: includesRemoval ? .proposal(visit) : nil))
                }
            }
        }
        let rows = days.map { day in
            let dayKey = AppointmentTime.dayKey(day, in: calendar)
            let ordered = (visits.removeValue(forKey: dayKey) ?? []).sorted {
                ($0.time.start, $0.id) < ($1.time.start, $1.id)
            }
            return Day(date: day, visits: ordered, blackouts: blocks.compactMap { $0.occurrence(on: day) })
        }
        return Self(days: rows, birthdayCandidates: birthdayCandidates)
    }
}
