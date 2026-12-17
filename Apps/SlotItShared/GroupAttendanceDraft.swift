import Foundation
import SlotItDomain
import SlotItStore

struct GroupAttendanceDraft: Equatable {
    static let maximumGuests = 1_000_000

    struct Selection: Equatable, Sendable {
        let attendees: Set<UUID>?
        let guests: Int
        let smallerPackage: Bool?
        let personalDropIns: Set<UUID>
        let personalMembers: Set<UUID>?
    }

    var attendees: Set<UUID>
    var scheduledGuests: Set<UUID>
    var additionalGuests: Int
    var personalDropIns: Set<UUID> = []
    var personalMembers: Set<UUID>
    var clearing = false
    var smallerPackage: Bool?

    init(session: GroupAttendanceSession) {
        let saved = session.review?.decision
        let expected = session.roster.members.filter { !session.plannedAway.contains(.client($0.id)) }
        attendees = saved?.attendeeIDs ?? Set(expected.map(\.id))
        let planned = session.scheduledDropIns.filter { $0.person == .guest }
        let savedGuestCount = saved?.guestCount ?? 0
        scheduledGuests = Set(planned.prefix(savedGuestCount).map(\.id))
        additionalGuests = savedGuestCount - scheduledGuests.count
        clearing = session.requiresClearingOverlappingBooking
        personalMembers = Set(session.roster.members.compactMap { member -> UUID? in
            guard let payment = saved?.attendeePayments[member.id], payment != .noCharge else { return nil }
            return member.id
        })
    }

    /// Day and Attendees start with the plan only until an outcome exists.
    init(appointment: Appointment, saved: AttendanceRosterOutcome, dropIns: [PlannedDropIn],
         away: Set<PlannedAttendeeID>) {
        let regulars = Set(appointment.participantIDs)
        let guests = dropIns.filter { $0.person == .guest }
        let expectedGuests = guests.filter { !away.contains($0.attendeeID) }
        let own = dropIns.compactMap { person -> UUID? in
            guard case .client(let id) = person.person, person.usesOwnSessions else { return nil }
            return id
        }
        personalMembers = []
        personalDropIns = Set(own)
        scheduledGuests = []
        additionalGuests = 0
        switch saved {
        case .unrecorded:
            attendees = regulars.filter { !away.contains(.client($0)) }
            for person in dropIns where !away.contains(person.attendeeID) {
                if case .client(let id) = person.person { attendees.insert(id) }
            }
            scheduledGuests = Set(expectedGuests.map(\.id))
        case .solo(let decision):
            attendees = decision.kind == .attended ? [appointment.client.id] : []
        case .shared(let decision):
            attendees = decision.attendeeIDs
            // Only the number of guests is recorded. Prefer the ones expected that day.
            let count = decision.guestCount ?? 0
            let ordered = expectedGuests + guests.filter { away.contains($0.attendeeID) }
            scheduledGuests = Set(ordered.prefix(count).map(\.id))
            additionalGuests = count - scheduledGuests.count
            let separate = Set(decision.attendeePayments.filter { $0.value != .noCharge }.keys)
            personalMembers = separate.intersection(regulars)
            personalDropIns.subtract(attendees)
            personalDropIns.formUnion(separate.subtracting(regulars))
        }
    }

    var rosterDraft: AttendanceRosterDraft {
        if clearing { return .clear }
        return .record(attendees, guests: guestCount,
                       separate: personalMembers.union(personalDropIns).intersection(attendees),
                       useSmallerPackage: smallerPackage)
    }

    var guestCount: Int { additionalGuests + scheduledGuests.count }

    func selection(for session: GroupAttendanceSession) -> Selection {
        Selection(attendees: clearing ? nil : attendees,
                  guests: clearing ? 0 : guestCount,
                  smallerPackage: clearing ? nil : smallerPackage,
                  personalDropIns: clearing ? [] : personalDropIns.intersection(attendees),
                  personalMembers: session.appointment.group == nil ? nil : (clearing ? [] : personalMembers.intersection(attendees)))
    }

    func showsSmallerPackage(for session: GroupAttendanceSession) -> Bool {
        if let smallerPackage { return smallerPackage }
        guard let previous = session.review?.decision, previous.attendeeIDs == attendees,
              previous.guestCount ?? 0 == guestCount else { return false }
        if case .open = previous.overage { return true }
        return false
    }

    mutating func setAttending(_ id: UUID, attending: Bool) {
        if attending { attendees.insert(id) }
        else { attendees.remove(id) }
        smallerPackage = nil
    }

    mutating func setScheduledGuest(_ id: UUID, attending: Bool) {
        if attending {
            guard guestCount < Self.maximumGuests else { return }
            scheduledGuests.insert(id)
        }
        else { scheduledGuests.remove(id) }
        smallerPackage = nil
    }

    mutating func setPersonalMember(_ id: UUID, paying: Bool) {
        if paying { personalMembers.insert(id) }
        else { personalMembers.remove(id) }
        smallerPackage = nil
    }

    mutating func setPersonalDropIn(_ id: UUID, paying: Bool) {
        if paying { personalDropIns.insert(id) }
        else { personalDropIns.remove(id) }
        smallerPackage = nil
    }

    mutating func addGuest() {
        guard guestCount < Self.maximumGuests else { return }
        additionalGuests += 1
        smallerPackage = nil
    }

    mutating func removeGuest() {
        guard additionalGuests > 0 else { return }
        additionalGuests -= 1
        smallerPackage = nil
    }

    static func isPlainSolo(_ draft: Self, session: GroupAttendanceSession) -> Bool {
        session.appointment.group == nil && session.review?.blocksBookingEdit != true &&
            session.scheduledDropIns.isEmpty && session.plannedAway.isEmpty &&
            draft.guestCount == 0 && draft.attendees.isSubset(of: [session.appointment.client.id])
    }
}
