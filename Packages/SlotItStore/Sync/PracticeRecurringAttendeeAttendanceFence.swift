import Foundation
import GRDB
import SlotItDomain

extension PracticeStore {
    func requireCertainRecurringAttendees(for session: GroupAttendanceSession, in db: Database) throws {
        if let visit = session.standingVisit {
            try requireCertainRecurringAttendees(visitID: session.id, time: session.appointment.time, seriesID: visit.slot.seriesID,
                                                  rosterID: session.roster.id, regularClientIDs: session.roster.members.map(\.id),
                                                  in: db)
        } else {
            let bookings = try bookingStates(in: db)
            guard let booking = bookings.first(where: { $0.id == session.id }) else { return }
            try requireCertainRecurringAttendees(for: booking, roster: session.roster, bookings: bookings, in: db)
        }
    }

    func requireCertainRecurringAttendees(for booking: BookingState, roster: GroupRoster? = nil,
                                          bookings: [BookingState]? = nil, in db: Database) throws {
        guard let time = booking.time, let seriesID = try standingSeriesID(for: booking, in: db) else { return }
        let roster = roster ?? booking.group
        try requireCertainRecurringAttendees(visitID: booking.id, time: time, seriesID: seriesID,
                                              rosterID: roster?.id ?? booking.clientID,
                                              regularClientIDs: roster?.members.map(\.id) ?? [booking.clientID],
                                              bookings: bookings, in: db)
    }

    private func requireCertainRecurringAttendees(visitID: UUID, time: AppointmentTime, seriesID: UUID, rosterID: UUID,
                                                  regularClientIDs: [UUID], bookings: [BookingState]? = nil, in db: Database) throws {
        if try PracticeScopedRecurringPlanRootReplay.hasUnsettledRoot(seriesID: seriesID, on: time.civilDate, in: db) {
            throw AttendanceError.attendeesNeedReview
        }
        let saved = try PlannedAttendeeRecords.current(for: visitID, in: db)
        let fixedAttendees = Set(regularClientIDs.map(PlannedAttendeeID.client) + saved.dropIns.map(\.attendeeID))
        let schedules = try ScheduledDropIns.schedules(in: db, seriesID: seriesID).filter { schedule in
            let attendee = PlannedDropIn(id: schedule.id, person: schedule.person)
            return schedule.groupID == rosterID && !saved.removedRecurring.contains(schedule.id) &&
                !fixedAttendees.contains(attendee.attendeeID)
        }
        if try PracticeRecurringAttendeeChanges.hasUnsettledChanges(for: Set(schedules.map(\.id)), on: time.civilDate,
                                                                   zone: timeZone, in: db) {
            throw AttendanceError.attendeesNeedReview
        }
        let unsettled = try PracticeRecurringAttendeeReplay.unsettledStops(for: schedules.map(\.id), zone: timeZone, in: db)
        guard !unsettled.isEmpty else { return }

        let calendar = StandingSlot.weekCalendar(in: timeZone)
        let earliestStopAfterVisit = time.civilDate == "9999-12-31" ? nil :
            calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: time.start))
                .map { AppointmentTime.dayKey($0, in: calendar) }
        let projectors = try scheduledDropInProjectors(for: schedules, seriesID: seriesID, bookingStates: bookings, in: db)
        var possibleBilling: [PlannedAttendeeID: Set<Bool?>] = [:]
        for projector in projectors {
            let schedule = projector.schedule
            let attendee = PlannedDropIn(id: schedule.id, person: schedule.person)
            var choices = possibleBilling[attendee.attendeeID, default: [nil]]
            // A later plan can supply the attendee only while every earlier plan can omit them.
            guard choices.contains(nil) else { continue }
            choices.remove(nil)
            choices.formUnion(attendanceBillingOptions(for: projector, stop: unsettled[schedule.id],
                                                        visitID: visitID, earliestStopAfterVisit: earliestStopAfterVisit))
            possibleBilling[attendee.attendeeID] = choices
        }
        guard !possibleBilling.values.contains(where: { $0.count > 1 }) else {
            throw AttendanceError.attendeesNeedReview
        }
    }

    private func attendanceBillingOptions(for projector: ScheduledDropInPlanProjector,
                                          stop: PracticeRecurringAttendeeReplay.StopAlternatives?,
                                          visitID: UUID, earliestStopAfterVisit: String?) -> Set<Bool?> {
        func personalBilling(in plan: ScheduledDropInPlan) -> Bool? {
            plan.visits.first(where: { $0.id == visitID }).map { plan.attendee(on: $0).usesOwnSessions }
        }
        switch stop {
        case .dates(let dates):
            return Set(dates.map { personalBilling(in: projector.plan(stoppedBefore: $0)) })
        case .unresolved:
            // At the first cutoff after the actual visit, the projection already includes the visit
            // if it is eligible. A later cutoff can add earlier counted visits but cannot remove them.
            let possible = projector.plan(stoppedBefore: earliestStopAfterVisit)
            return [nil, personalBilling(in: possible)]
        case nil:
            return [personalBilling(in: projector.plan(stoppedBefore: projector.schedule.stoppedBefore))]
        }
    }
}
