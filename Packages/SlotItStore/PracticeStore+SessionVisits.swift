import Foundation
import SlotItDomain
import GRDB

public struct SessionVisitList: Equatable, Sendable {
    public let visits: [SessionVisit]
    public let laterRepeats: [SessionVisit]
}

public struct SessionVisit: Identifiable, Equatable, Sendable {
    public enum Source: Equatable, Sendable {
        case booking(BookingState)
        case proposal(StandingVisit)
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
    public let attendedDropIns: Int
    public let isRepeating: Bool
    public let isParticipant: Bool
    public let attended: Bool
    public let outcome: AttendanceKind?
    public let attendeeNames: [String]
    public let guestCount: Int
    public let issues: [SessionAttention.Kind]
    public let blackouts: [TrainerBlock]
    public let charges: [Charge]
    public let expectedCharges: [Charge]
    public let note: SessionNote?
    fileprivate let attention: [SessionAttention]

    public var skippedMissingTime: Bool {
        if case .booking(let booking) = source { return booking.skippedMissingTime }
        return false
    }

    public var wasRemoved: Bool {
        guard case .booking(let booking) = source else { return false }
        return booking.phase == .cancelled || outcome == .noShow || outcome?.isCancellation == true
    }

    public func attentionIssues(at date: Date) -> [SessionAttention] {
        if case .proposal = source, time.end <= date { return [] }
        return attention.filter { issue in
            switch issue.kind {
            case .needsAttendance: time.end <= date
            case .needsNewTime: time.end > date
            default: true
            }
        }
    }
}

extension PracticeStore {
    public static let sessionProjectionDays = 90

    public func sessionProjectionDates(asOf date: Date, daysAhead: Int = PracticeStore.sessionProjectionDays) -> [Date] {
        let calendar = sessionCalendar
        let today = calendar.startOfDay(for: date)
        // An in-progress visit can have started on an earlier civil day and last up to 24 hours.
        let earliest = calendar.startOfDay(for: date.addingTimeInterval(-24 * 60 * 60))
        let firstOffset = calendar.dateComponents([.day], from: today, to: earliest).day ?? 0
        return (firstOffset..<daysAhead).compactMap { calendar.date(byAdding: .day, value: $0, to: today) }
    }

    /// Bookings are available across all dates. Project only standing visits that
    /// have yet to finish, using the same schedule and attendee plans as Calendar.
    public func sessionVisits(for clientID: UUID, projecting days: [Date], includingBilling: Bool = false) throws -> [SessionVisit] {
        let cutoff = now()
        return try db.read {
            try sessionVisits(for: clientID, projecting: days, asOf: cutoff,
                includingBilling: includingBilling, in: $0)[clientID] ?? []
        }
    }

    /// `visits` holds bookings for every date and standing visits inside `daysAhead`.
    /// `laterRepeats` holds unbooked standing visits in the following projection
    /// window. A searched day beyond `daysAhead` stays in `visits`.
    public func sessionVisitList(for clientID: UUID, daysAhead: Int, searchDay: Date? = nil,
                                  includingBilling: Bool = false, asOf date: Date) throws -> SessionVisitList {
        let calendar = sessionCalendar
        var displayed: [Date] = []
        var projected: [Date] = []
        if daysAhead > 0 {
            displayed = sessionProjectionDates(asOf: date, daysAhead: daysAhead)
            projected = sessionProjectionDates(asOf: date, daysAhead: daysAhead + Self.sessionProjectionDays)
            if let searchDay, let first = displayed.first, searchDay >= first {
                let day = calendar.startOfDay(for: searchDay)
                if !displayed.contains(where: { calendar.isDate($0, inSameDayAs: day) }) {
                    displayed.append(day)
                }
                if !projected.contains(where: { calendar.isDate($0, inSameDayAs: day) }) {
                    projected.append(day)
                }
            }
        }
        let rows = try sessionVisits(for: clientID, projecting: projected, includingBilling: includingBilling)
        let displayedKeys = Set(displayed.map { AppointmentTime.dayKey($0, in: calendar) })
        var visits: [SessionVisit] = []
        var laterRepeats: [SessionVisit] = []
        for row in rows {
            if case .proposal = row.source, !displayedKeys.contains(row.time.civilDate) {
                laterRepeats.append(row)
            } else {
                visits.append(row)
            }
        }
        return SessionVisitList(visits: visits, laterRepeats: laterRepeats)
    }

    public func sessionAttentionSummary() throws -> (clientIDs: Set<UUID>, refreshAt: Date) {
        let cutoff = now()
        let calendar = sessionCalendar
        let nextDay = calendar.dateInterval(of: .day, for: cutoff)?.end ?? cutoff.addingTimeInterval(60)
        let days = sessionProjectionDates(asOf: cutoff)
        return try db.read { db in
            let rows = try sessionVisits(projecting: days, asOf: cutoff, in: db)
            var clientIDs = Set<UUID>()
            var refreshAt = nextDay
            for (clientID, visits) in rows {
                for visit in visits {
                    if visit.time.end > cutoff && !visit.attention.isEmpty {
                        refreshAt = min(refreshAt, visit.time.end)
                    }
                    for issue in visit.attentionIssues(at: cutoff) {
                        if let wake = issue.sleepUntil, issue.isSleeping(at: cutoff) {
                            refreshAt = min(refreshAt, wake)
                        } else {
                            clientIDs.insert(clientID)
                        }
                    }
                }
            }
            return (clientIDs, refreshAt)
        }
    }

    public func setSessionAttention(_ expected: SessionAttention, for clientID: UUID, on visit: SessionVisit,
                                    sleepUntil date: Date?) throws {
        let calendar = sessionCalendar
        try db.write { db in
            let cutoff = now()
            let wakeDay: String?
            if let date {
                guard calendar.startOfDay(for: date) > cutoff else { throw SessionAttentionError.chooseFutureDate }
                wakeDay = AppointmentTime.dayKey(date, in: calendar)
            } else {
                wakeDay = nil
            }
            let days: [Date]
            switch visit.source {
            case .booking: days = []
            case .proposal: days = [visit.time.start]
            }
            let rows = try sessionVisits(for: clientID, projecting: days, asOf: cutoff, matching: visit.id,
                                         includingBilling: true, in: db)
            guard expected.kind.canSleep,
                  let current = rows[clientID]?.first?.attentionIssues(at: cutoff).first(where: { $0.key == expected.key }),
                  current == expected, current.isSleeping(at: cutoff) == (date == nil) else {
                throw SessionAttentionError.issueChanged
            }
            try SessionAttentionRecords.append(current, wakeDay: wakeDay, zone: calendar.timeZone, in: db)
        }
    }

    var sessionCalendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return calendar
    }

    func sessionVisits(for clientID: UUID? = nil, projecting days: [Date], asOf cutoff: Date,
                       matching visitID: UUID? = nil, during period: DateInterval? = nil,
                       includingBilling: Bool = false, snapshot: LedgerSnapshot? = nil,
                       in db: Database) throws -> [UUID: [SessionVisit]] {
        let bookings = try bookingStates(in: db)
        let ledger = try snapshot ?? ledgerSnapshot(db)
        let tracksPayments = ledger.tracksPayments
        let showsBilling = tracksPayments || includingBilling
        let clients = try Row.fetchAll(db, sql: "SELECT * FROM current_client").map(PracticeDataRecords.client)
        let people = Dictionary(uniqueKeysWithValues: clients.map { ($0.id, $0) })
        if let clientID, people[clientID] == nil { throw ScheduleError.clientUnavailable }
        let owners = Dictionary(uniqueKeysWithValues: try GroupRecords.groups(in: db).compactMap { group in
            group.ownerID.map { (group.id, $0) }
        })
        let plans = try PlannedAttendeeRecords.plans(in: db)
        let recurring = try recurringDropIns(in: db, bookingStates: bookings)
        var validation = try bookingValidation(bookings: bookings, in: db)
        if let earliest = days.min() {
            let firstDay = sessionCalendar.startOfDay(for: earliest)
            // Only proposed destinations use this lookup. Keep overnight bookings that reach the first day.
            validation.occupied.removeAll { $0.time.end <= firstDay }
        }
        let blocks = validation.blocks
        let absences = validation.absences
        let repeatingBookings = Self.repeatingBookingIDs(for: bookings, slots: validation.slots, at: cutoff)
        let savedAttention = try SessionAttentionRecords.current(in: db, calendar: sessionCalendar)
        let notes = clientID != nil && visitID == nil ? try currentSessionNotes(in: db) : [:]
        var visitsByClient: [UUID: [SessionVisit]] = [:]
        var seen = Set<UUID>()

        func addRows(id: UUID, source: SessionVisit.Source, roster: GroupRoster, groupName: String?, time: AppointmentTime,
                     repeating: Bool, soloHostID: UUID?, booking: BookingState? = nil, blocked: Bool = false) throws {
            guard (visitID == nil || visitID == id), seen.insert(id).inserted else { return }
            let solo = booking.map { attendanceReview(for: $0, snapshot: ledger) }
            let shared = ledger.groupAttendance.reviews[id]
            let decision = shared?.decision
            let sharedOutcome = decision == nil ? nil : shared?.settled
            let reportedTime = solo?.decision?.actual ?? sharedOutcome?.scheduled ?? solo?.decision?.scheduled ?? time
            if let period, reportedTime.start >= period.end || reportedTime.end <= period.start {
                // Conflicted bookings can have more than one held slot.
                guard booking?.occupiedTimes.contains(where: { $0.start < period.end && $0.end > period.start }) == true
                else { return }
            }
            let saved = plans.settled[id]
            let disputed = plans.conflicts.contains(id)
            let dropIns = PlannedDropIn.attendees(oneTime: saved?.dropIns ?? [],
                recurring: disputed ? [] : recurring[id, default: []].filter { saved?.removedRecurring.contains($0.id) != true }, roster: roster)
            let regularIDs = Set(roster.members.map(\.id))
            let plannedClients = dropIns.compactMap { dropIn -> UUID? in
                if case .client(let id) = dropIn.person { return id }
                return nil
            }
            let attached = regularIDs.union(plannedClients)

            let blackouts: [TrainerBlock]
            if let booking {
                blackouts = booking.canEdit && hasUnrecordedOutcome(id, ledger: ledger)
                    ? blocks.filter { $0.affectsBooking(at: time) } : []
            } else {
                blackouts = blocks.filter { $0.overlaps(time) }
            }
            let hasOutcome = decision != nil || solo?.decision != nil
            let disputedProfile = !attached.isDisjoint(with: ledger.conflictedProfileIDs) ||
                (soloHostID ?? owners[roster.id]).map(ledger.conflictedProfileIDs.contains) == true
            let allowExpectedCharge = tracksPayments && !disputed && !disputedProfile && !hasOutcome && !blocked &&
                blackouts.isEmpty && booking?.phase != .cancelled && time.end > cutoff
            let expectedPayer = soloHostID ?? owners[roster.id] ?? (period == nil ? nil : booking?.clientID)
            let recordedPayer = decision?.payerID ?? shared?.settled?.soloHostID ??
                decision?.purchaseID.flatMap { ledger.byID[$0]?.clientID }
            let actualIDs = decision?.attendeeIDs ?? (solo?.decision?.kind == .attended ? regularIDs : [])
            var relevantPeople = attached.union(actualIDs)
            if let recordedPayer { relevantPeople.insert(recordedPayer) }
            // Overview prices the group portion on the owner's row, even if they aren't attending.
            if period != nil, allowExpectedCharge, let expectedPayer { relevantPeople.insert(expectedPayer) }
            if let clientID { relevantPeople.formIntersection([clientID]) }
            guard !relevantPeople.isEmpty else { return }

            var sharedIssues: [SessionAttention.Kind] = []
            if let booking, booking.phase == .conflict || !booking.overlappingBookingIDs.isEmpty {
                sharedIssues.append(.bookingConflict)
            } else if (blocked && blackouts.isEmpty) || (booking?.canEdit == true && time.end > cutoff &&
                      (regularIDs.contains { people[$0]?.isActive(on: time.civilDate) == false } ||
                       absences.contains { absence in regularIDs.contains { absence.overlaps(clientID: $0, time: time) } })) {
                sharedIssues.append(.needsNewTime)
            }
            if (!hasOutcome && disputed) || (showsBilling && disputedProfile) ||
                solo?.hasLedgerConflict == true || solo?.hasPendingOutcome == true || solo?.hasActiveCancellation == true ||
                shared?.hasPendingOperations == true || shared?.hasAttendanceConflict == true ||
                (showsBilling && shared?.hasPackageConflict == true) {
                sharedIssues.append(.attendanceReview)
            }
            let plannedIDs = attached.filter { !disputed && saved?.away.contains(.client($0)) != true }
            let plannedGuests = dropIns.count { $0.person == .guest && saved?.away.contains($0.attendeeID) != true }
            let outcome: AttendanceKind? = decision.map { $0.headcount == 0 ? .noShow : .attended } ?? solo?.decision?.kind
            let soloGuestAttended: Bool
            if solo?.decision?.packagePayment != nil, let outcome = ledger.outcomes[id] {
                soloGuestAttended = ledger.requiredSoloPeople(for: outcome) == 2
            } else {
                soloGuestAttended = solo?.decision?.kind == .attended && (try? ledger.visitGuest(id).attending) == true
            }
            let actualGuests = decision?.guestCount ?? (soloGuestAttended ? 1 : 0)

            let attendees = hasOutcome && outcome == .attended ? actualIDs : plannedIDs
            let rosterNames = Dictionary(uniqueKeysWithValues: (shared?.settled?.roster ?? roster).members.map { ($0.id, $0.name) })
            let names = attendees.compactMap { rosterNames[$0] ?? people[$0]?.name }.sorted()
            let bookingContext = booking.map { Self.attentionContext($0.headIDs) } ??
                "\(time.civilDate):\(time.minuteOfDay):\(time.duration)"
            let outcomeContext = Self.attentionContext((solo?.headIDs ?? []).union(shared?.headIDs ?? []))
            let overlapContext = Self.attentionContext(booking?.overlappingBookingIDs ?? [])
            let wasRemoved = booking?.phase == .cancelled || outcome == .noShow || outcome?.isCancellation == true

            for person in relevantPeople {
                let isParticipant = attached.contains(person)
                var issues = sharedIssues
                if showsBilling {
                    if let decision, recordedPayer == person, case .open = decision.overage { issues.append(.overage) }
                    if (isParticipant && solo?.decision?.packagePayment == .needsPayment) ||
                        (recordedPayer == person && decision?.needsPayment == true) ||
                        decision?.attendeePayments[person] == .needsPayment {
                        issues.append(.needsPayment)
                    }
                }
                var kinds = issues
                if booking != nil && isParticipant && outcome == nil && !wasRemoved && blackouts.isEmpty {
                    kinds.append(.needsAttendance)
                }
                let attention = kinds.map { kind in
                    let context: String
                    switch kind {
                    case .bookingConflict: context = "\(bookingContext)|\(overlapContext)"
                    case .needsNewTime, .blackout: context = bookingContext
                    case .attendanceReview, .needsPayment, .overage, .needsAttendance:
                        context = "\(bookingContext)|\(outcomeContext)"
                    }
                    let key = SessionAttention.Key(visitID: id, kind: kind,
                        subject: kind.isPersonSpecific ? person.uuidString : "", context: context)
                    return savedAttention[key] ?? SessionAttention(key: key, revisionID: nil, sleepUntil: nil)
                }
                var charges: [SessionVisit.Charge] = []
                if ledger.outcomeClients[id] == person, let outcome = solo?.decision, outcome.quarterUnits > 0 {
                    let package = outcome.packagePayment?.purchaseID.flatMap { ledger.credits.records[$0]?.purchase.package }
                    charges.append(.init(quarterUnits: outcome.quarterUnits, package: package))
                }
                let purchaseIDs = [recordedPayer == person ? decision?.purchaseID : nil,
                                   decision?.attendeePayments[person]?.purchaseID]
                for purchaseID in purchaseIDs.compactMap({ $0 }) {
                    if let package = ledger.credits.records[purchaseID]?.purchase.package {
                        charges.append(.init(package: package))
                    }
                }
                let expected = allowExpectedCharge ? expectedSessionCharges(for: person, payer: expectedPayer,
                    duration: time.duration, planned: plannedIDs, guests: plannedGuests,
                    dropIns: dropIns, noCharge: ledger.noChargeClientIDs) : []
                let row = SessionVisit(id: id, source: source, time: reportedTime,
                    groupName: sharedOutcome.flatMap { $0.soloHostID == nil ? $0.roster.name : nil } ?? groupName,
                    attendedDropIns: sharedOutcome.map { decision?.attendedDropInCount(in: $0.roster) ?? 0 } ?? 0,
                    isRepeating: repeating, isParticipant: isParticipant,
                    attended: actualIDs.contains(person), outcome: outcome,
                    attendeeNames: names, guestCount: hasOutcome ? actualGuests : plannedGuests,
                    issues: issues, blackouts: blackouts, charges: charges, expectedCharges: expected,
                    note: notes[id], attention: attention)
                visitsByClient[person, default: []].append(row)
            }
        }

        for booking in bookings where visitID == nil || booking.id == visitID {
            guard let head = booking.heads.first, let host = people[booking.clientID] else { continue }
            try addRows(id: booking.id, source: .booking(booking), roster: head.group ?? .solo(host),
                           groupName: head.group?.name, time: booking.time ?? booking.heldTimes.first ?? head.time,
                           repeating: repeatingBookings.contains(booking.id),
                           soloHostID: head.group == nil ? host.id : nil, booking: booking)
        }
        if visitID.map(seen.contains) != true {
            for day in Set(days) {
                for slot in validation.slots {
                    guard let visit = slot.visit(on: day), let time = visit.time, time.end > cutoff,
                          visit.slot.isActive(on: visit.civilDate), validation.states[visit.id] == nil,
                          !absences.contains(where: { $0.includes(visit) }) else { continue }
                    let preview = try standingBookingPreview(visit, using: validation, in: db)
                    let group = visit.slot.group
                    try addRows(id: visit.id, source: .proposal(visit), roster: group?.roster ?? .solo(visit.slot.client),
                                groupName: group?.roster.name, time: time, repeating: true,
                                soloHostID: group == nil ? visit.slot.client.id : nil, blocked: preview.issue != nil)
                }
            }
        }
        return visitsByClient
    }

    private static func attentionContext(_ ids: Set<UUID>) -> String {
        ids.map(\.uuidString).sorted().joined(separator: ",")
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
