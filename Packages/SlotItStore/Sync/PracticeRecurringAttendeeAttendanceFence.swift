import Foundation
import GRDB
import SlotItDomain

extension PracticeStore {
    func requireCertainRecurringAttendees(for session: GroupAttendanceSession, in db: Database) throws {
        let bookings = try bookingStates(in: db)
        let seriesID: UUID
        if let visit = session.standingVisit {
            seriesID = visit.slot.seriesID
        } else {
            guard let booking = bookings.first(where: { $0.id == session.id }),
                  let series = try standingSeriesID(for: booking, in: db) else { return }
            seriesID = series
        }

        let saved = try PlannedAttendeeRecords.current(for: session.id, in: db)
        let fixedAttendees = Set(session.roster.members.map { PlannedAttendeeID.client($0.id) } +
            saved.dropIns.map(\.attendeeID))
        let schedules = try ScheduledDropIns.schedules(in: db, seriesID: seriesID).filter { schedule in
            let attendee = PlannedDropIn(id: schedule.id, person: schedule.person)
            return schedule.groupID == session.roster.id && !saved.removedRecurring.contains(schedule.id) &&
                !fixedAttendees.contains(attendee.attendeeID)
        }
        let unsettled = try PracticeRecurringAttendeeReplay.unsettledStops(for: schedules.map(\.id), zone: timeZone, in: db)
        guard !unsettled.isEmpty else { return }

        let time = session.appointment.time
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
                                                        visitID: session.id, earliestStopAfterVisit: earliestStopAfterVisit))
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
