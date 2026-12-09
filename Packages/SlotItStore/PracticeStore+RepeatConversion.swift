import Foundation
import SlotItDomain

extension PracticeStore {
    public func repeatingBookingIDs(for states: [BookingState]) throws -> Set<UUID> {
        try Self.repeatingBookingIDs(for: states, slots: standingSlots(), at: now())
    }

    static func repeatingBookingIDs(for states: [BookingState], slots: [StandingSlot], at date: Date) -> Set<UUID> {
        let kept = Set(slots.compactMap(\.keptAppointmentID))
        let continuing = Set(slots.filter { $0.hasVisits(onOrAfter: date) }.compactMap(\.continuingAppointmentID))
        return Set(states.filter { state in
            continuing.contains(state.id) ||
                (!kept.contains(state.id) && state.heads.contains { $0.standingSlotID != nil })
        }.map(\.id))
    }

    public func startRepeating(_ appointment: Appointment, recurrence: StandingRecurrence,
                               capture: ((StandingEditReceipt) -> Void)? = nil) throws {
        try writeStandingEdit(capture) { db, capture in
            let slots = try standingSlots(in: db)
            let current = try bookingStates(in: db).first { $0.id == appointment.id }
            guard let current, current.canEdit, current.time == appointment.time,
                  current.clientID == appointment.client.id, current.group == appointment.group
            else { throw BookingError.appointmentChanged }
            guard current.overlappingBookingIDs.isEmpty else { throw BookingError.unresolvedConflict }
            guard appointment.time.start > now() else { throw BookingError.repeatConversionAlreadyStarted }
            try requireUnrecordedOutcome(appointment.id, ledger: ledgerSnapshot(db))

            let calendar = StandingSlot.weekCalendar(in: timeZone)
            let pastContinuations = slots.filter { $0.continuingAppointmentID == appointment.id }
            guard try !pastContinuations.contains(where: { try PracticeBookingSync.isQuarantined($0.seriesID, in: db) })
            else { throw BookingError.unresolvedConflict }
            if let active = pastContinuations.first(where: { $0.hasVisits(onOrAfter: appointment.time.start) }) {
                guard active.series == nil, active.recurrence == recurrence else { throw BookingError.appointmentChanged }
                return
            }
            guard current.heads.allSatisfy({ $0.standingSlotID == nil }) ||
                    slots.contains(where: { $0.keptAppointmentID == appointment.id })
            else { throw BookingError.appointmentChanged }
            let priorSlots = try standingSlots(in: db, includingInactive: true)
            let generations = Set(priorSlots.filter { $0.continuingAppointmentID == appointment.id }
                .map(\.seriesID)).map(\.uuidString).sorted()
            let id = ScheduleIdentity.version5(namespace: appointment.id,
                                              name: "repeat-conversion:\(generations.joined(separator: ","))")
            let time = appointment.time
            guard recurrence.acceptsFirstDate(time.start, calendar: calendar),
                  let tomorrow = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: time.start))
            else { throw ScheduleError.invalidTime }
            let pattern = StandingSlot(id: id, client: appointment.client, firstTime: time, recurrence: recurrence)
            guard let next = pattern.nextOccurrence(onOrAfter: tomorrow) else { throw ScheduleError.invalidTime }
            let firstRepeat = try AppointmentTime(day: next, minuteOfDay: time.minuteOfDay, zone: timeZone,
                                                   duration: time.duration)
            let group: ClientGroup?
            if let roster = current.group {
                let latest = try clientGroup(roster.id, in: db)
                try GroupRecords.requireSettledRoster(latest.id, in: db)
                guard latest.roster == roster else { throw ClientGroupError.groupChanged }
                group = latest
            } else {
                group = nil
            }
            let slot = try StandingSlot(id: id, client: Self.client(withID: current.clientID, in: db),
                                        firstTime: firstRepeat, group: group, recurrence: recurrence,
                                        continuingAppointmentID: appointment.id)
            let candidate = Appointment(id: id, client: slot.client, time: firstRepeat, group: group?.roster)
            try validateDestination(candidate, in: db)
            let before = try standingEditBefore(seriesID: id, capture: capture, in: db)
            try insertStandingSlot(slot, in: db)
            try captureStandingEdit(seriesID: id, effects: [id], before: before, capture: capture, in: db)
        }
    }

    public func firstContinuation(for appointment: Appointment) throws -> StandingVisit? {
        try db.read { db in
            try firstContinuation(for: appointment, slots: standingSlots(in: db))
        }
    }

    func firstContinuation(for appointment: Appointment, slots: [StandingSlot]) -> StandingVisit? {
        slots.filter { $0.continuingAppointmentID == appointment.id }
            .compactMap { slot in
                slot.nextOccurrence(onOrAfter: appointment.time.start).flatMap { slot.visit(on: $0) }
            }
            .min { $0.civilDate < $1.civilDate }
    }
}
