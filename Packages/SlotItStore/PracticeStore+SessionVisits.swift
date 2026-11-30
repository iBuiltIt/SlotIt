import Foundation
import SlotItDomain
import GRDB

public struct SessionVisit: Identifiable, Equatable, Sendable {
    public enum Source: Equatable, Sendable {
        case booking(BookingState)
        case proposal(StandingVisit)
    }

    public enum Issue: Equatable, Sendable {
        case bookingConflict, needsNewTime, attendanceReview, needsPayment, overage
    }

    public struct Charge: Equatable, Sendable {
        public let quarterUnits: Int
        public let package: GroupPackage?

        fileprivate init(quarterUnits: Int = 4, package: GroupPackage? = nil) {
            self.quarterUnits = quarterUnits
            self.package = package
        }
    }

    public let id: UUID
    public let source: Source
    public let time: AppointmentTime
    public let groupName: String?
    public let isRepeating: Bool
    public let isParticipant: Bool
    public let attended: Bool
    public let outcome: AttendanceKind?
    public let attendeeNames: [String]
    public let guestCount: Int
    public let issues: [Issue]
    public let charges: [Charge]
    public let expectedCharges: [Charge]

    public var wasRemoved: Bool {
        guard case .booking(let booking) = source else { return false }
        return booking.phase == .cancelled || outcome == .noShow || outcome?.isCancellation == true
    }
}

extension PracticeStore {
    /// Booked visits are available across all dates. Expand standing occurrences only
    /// on the requested dates, using the same schedule and attendee plans as Calendar.
    public func sessionVisits(for clientID: UUID, projecting days: [Date]) throws -> [SessionVisit] {
        let cutoff = now()
        return try db.read { db in
            let bookings = try bookingStates(in: db)
            let ledger = try ledgerSnapshot(db)
            let clients = try Row.fetchAll(db, sql: "SELECT * FROM current_client").map(PracticeDataRecords.client)
            let people = Dictionary(uniqueKeysWithValues: clients.map { ($0.id, $0) })
            guard people[clientID] != nil else { throw ScheduleError.clientUnavailable }
            let owners = Dictionary(uniqueKeysWithValues: try GroupRecords.groups(in: db).compactMap { group in
                group.ownerID.map { (group.id, $0) }
            })
            let recurring = try recurringDropIns(in: db, bookingStates: bookings)
            let slots = try standingSlots(in: db)
            let hours = try PracticeDataRecords.hours(in: db)
            let blocks = try TrainerBlockRecords.active(in: db, zone: timeZone)
            let absences = try ClientScheduleRecords(in: db, zone: timeZone).absences.values.map(\.absence)
            let schedule = StandingSchedule(slots: slots, bookings: [], trainerBlocks: blocks, practiceHours: hours,
                                            bookingStates: bookings)

            func row(id: UUID, source: SessionVisit.Source, roster: GroupRoster, groupName: String?, time: AppointmentTime,
                     repeating: Bool, soloHostID: UUID?, booking: BookingState? = nil, blocked: Bool = false)
                throws -> SessionVisit? {
                let saved = try PlannedAttendeeRecords.current(for: id, in: db)
                let dropIns = PlannedDropIn.attendees(oneTime: saved.dropIns,
                    recurring: recurring[id, default: []].filter { !saved.removedRecurring.contains($0.id) }, roster: roster)
                let regularIDs = Set(roster.members.map(\.id))
                let plannedClients = dropIns.compactMap { dropIn -> UUID? in
                    if case .client(let id) = dropIn.person { return id }
                    return nil
                }
                let attached = regularIDs.union(plannedClients)
                let isParticipant = attached.contains(clientID)

                let solo = booking.map { attendanceReview(for: $0, snapshot: ledger) }
                let shared = ledger.groupAttendance.reviews[id]
                let decision = shared?.decision
                let recordedPayer = decision?.payerID ?? shared?.settled?.soloHostID ??
                    decision?.purchaseID.flatMap { ledger.byID[$0]?.clientID }
                let actualIDs = decision?.attendeeIDs ?? (solo?.decision?.kind == .attended ? regularIDs : [])
                guard isParticipant || actualIDs.contains(clientID) || recordedPayer == clientID else { return nil }

                var issues: [SessionVisit.Issue] = []
                if let booking, booking.phase == .conflict || !booking.overlappingBookingIDs.isEmpty {
                    issues.append(.bookingConflict)
                } else if blocked || (booking?.canEdit == true && time.end > cutoff &&
                          (!hours.allows(time) || blocks.contains { $0.overlaps(time) } ||
                           regularIDs.contains { people[$0]?.isActive(on: time.civilDate) == false } ||
                           absences.contains { absence in regularIDs.contains { absence.overlaps(clientID: $0, time: time) } })) {
                    issues.append(.needsNewTime)
                }
                if solo?.hasLedgerConflict == true || solo?.hasPendingOutcome == true ||
                    solo?.hasActiveCancellation == true || shared?.needsReview == true {
                    issues.append(.attendanceReview)
                }
                if let decision, recordedPayer == clientID, case .open = decision.overage { issues.append(.overage) }
                if (isParticipant && solo?.decision?.packagePayment == .needsPayment) ||
                    (recordedPayer == clientID && decision?.needsPayment == true) ||
                    decision?.attendeePayments[clientID] == .needsPayment {
                    issues.append(.needsPayment)
                }

                var charges: [SessionVisit.Charge] = []
                if ledger.outcomeClients[id] == clientID, let outcome = solo?.decision, outcome.quarterUnits > 0 {
                    let package = outcome.packagePayment?.purchaseID.flatMap { ledger.credits.records[$0]?.purchase.package }
                    charges.append(.init(quarterUnits: outcome.quarterUnits, package: package))
                }
                let purchaseIDs = [recordedPayer == clientID ? decision?.purchaseID : nil,
                                   decision?.attendeePayments[clientID]?.purchaseID]
                for purchaseID in purchaseIDs.compactMap({ $0 }) {
                    if let package = ledger.credits.records[purchaseID]?.purchase.package {
                        charges.append(.init(package: package))
                    }
                }

                let plannedIDs = attached.filter { !saved.away.contains(.client($0)) }
                let plannedGuests = dropIns.count { $0.person == .guest && !saved.away.contains($0.attendeeID) }
                let hasOutcome = decision != nil || solo?.decision != nil
                let outcome: AttendanceKind? = decision.map { $0.headcount == 0 ? .noShow : .attended } ?? solo?.decision?.kind
                let soloGuestAttended = solo?.decision?.kind == .attended && (try? ledger.visitGuest(id).attending) == true
                let actualGuests = decision?.guestCount ?? (soloGuestAttended ? 1 : 0)
                let allowExpectedCharge = !hasOutcome && booking?.phase != .cancelled && time.end > cutoff
                let expected = allowExpectedCharge ? expectedSessionCharges(for: clientID, payer: soloHostID ?? owners[roster.id],
                    duration: time.duration, planned: plannedIDs, guests: plannedGuests,
                    dropIns: dropIns, noCharge: ledger.noChargeClientIDs) : []

                let attendees = hasOutcome && outcome == .attended ? actualIDs : plannedIDs
                let rosterNames = Dictionary(uniqueKeysWithValues: (shared?.settled?.roster ?? roster).members.map { ($0.id, $0.name) })
                let names = attendees.compactMap { rosterNames[$0] ?? people[$0]?.name }.sorted()
                let sharedOutcome = decision == nil ? nil : shared?.settled
                return SessionVisit(id: id, source: source, time: solo?.decision?.actual ?? sharedOutcome?.scheduled ??
                    solo?.decision?.scheduled ?? time,
                    groupName: sharedOutcome.flatMap { $0.soloHostID == nil ? $0.roster.name : nil } ?? groupName,
                    isRepeating: repeating, isParticipant: isParticipant,
                    attended: actualIDs.contains(clientID), outcome: outcome,
                    attendeeNames: names, guestCount: hasOutcome ? actualGuests : plannedGuests,
                    issues: issues, charges: charges, expectedCharges: expected)
            }

            let saved = try bookings.compactMap { booking -> SessionVisit? in
                guard let head = booking.heads.first, let host = people[booking.clientID] else { return nil }
                return try row(id: booking.id, source: .booking(booking), roster: head.group ?? .solo(host),
                               groupName: head.group?.name, time: booking.time ?? booking.heldTimes.first ?? head.time,
                               repeating: head.standingSlotID != nil,
                               soloHostID: head.group == nil ? host.id : nil, booking: booking)
            }
            let projected = try Set(days).flatMap { day in
                let available = schedule.visits(on: day, during: absences).map { ($0, false) }
                let blocked = schedule.visitsNeedingNewTime(on: day, during: absences).map { ($0, true) }
                return try (available + blocked).compactMap { visit, blocked -> SessionVisit? in
                    guard let time = visit.time, !blocked || time.end > cutoff else { return nil }
                    let group = visit.slot.group
                    return try row(id: visit.id, source: .proposal(visit), roster: group?.roster ?? .solo(visit.slot.client),
                                   groupName: group?.roster.name, time: time, repeating: true,
                                   soloHostID: group == nil ? visit.slot.client.id : nil, blocked: blocked)
                }
            }
            var seen = Set<UUID>()
            return (saved + projected).filter { seen.insert($0.id).inserted }
        }
    }

    private func expectedSessionCharges(for clientID: UUID, payer: UUID?, duration: Int, planned: Set<UUID>,
                                        guests: Int, dropIns: [PlannedDropIn], noCharge: Set<UUID>) -> [SessionVisit.Charge] {
        let paying = planned.subtracting(noCharge)
        let selfPaying = Set(dropIns.compactMap { dropIn -> UUID? in
            if dropIn.usesOwnSessions, case .client(let id) = dropIn.person, paying.contains(id) { return id }
            return nil
        })
        let headcount = paying.subtracting(selfPaying).count + guests
        var charges: [SessionVisit.Charge] = []
        if payer == clientID && headcount > 0 {
            charges.append(.init(package: GroupPackage(duration: duration, people: headcount)))
        }
        if selfPaying.contains(clientID) {
            charges.append(.init(package: GroupPackage(duration: duration, people: 1)))
        }
        return charges
    }
}
