import Foundation
import GRDB
import SlotItDomain

public struct StandingBookingPreview: Sendable {
    public let visit: StandingVisit
    public let issue: ScheduleError?
    public let booking: BookingState?
}

public enum StandingCancellationPreview: Sendable {
    case noBooking
    case cancelled
    case conflict
    case hasAttendance(Appointment)
    case ready(Appointment, revisionIDs: Set<UUID>)

    public var appointment: Appointment? {
        switch self {
        case .ready(let appointment, _), .hasAttendance(let appointment): appointment
        case .noBooking, .cancelled, .conflict: nil
        }
    }
}

public enum StandingReinstatementPreview: Sendable {
    case noCancellation
    case skipped
    case conflict
    case hasAttendance(Appointment)
    case blocked(Appointment, ScheduleError)
    case ready(Appointment, revisionIDs: Set<UUID>)

    public var appointment: Appointment? {
        switch self {
        case .hasAttendance(let appointment), .blocked(let appointment, _), .ready(let appointment, _): appointment
        case .noCancellation, .skipped, .conflict: nil
        }
    }
}

public struct StandingMoveSelection: Sendable {
    public let appointment: Appointment
    fileprivate let expectedHeads: Set<UUID>
}

public enum StandingMoveReview: Sendable {
    case noBooking
    case conflict
    case blocked(Appointment, BookingError)
    case ready(StandingMoveSelection)

    public var appointment: Appointment? {
        switch self {
        case .ready(let selection): selection.appointment
        case .blocked(let appointment, _): appointment
        case .noBooking, .conflict: nil
        }
    }
}

public enum StandingBookedVisitReview: Sendable {
    case noBooking
    case cancelled
    case conflict
    case booked(Appointment, confirmed: Bool, revisionIDs: Set<UUID>)

    public var appointment: Appointment? {
        if case .booked(let appointment, _, _) = self { return appointment }
        return nil
    }
}

public struct StandingWeekReview: Sendable {
    public struct BookedVisit: Sendable {
        public let appointment: Appointment
        public let confirmed: Bool
        public let revisionIDs: Set<UUID>
        public let move: StandingMoveSelection?
        public let canCancel: Bool
        public let hasAttendeePlan: Bool
    }

    public enum Visit: Sendable {
        case none
        case proposal(unavailable: ScheduleError?, hasAttendeePlan: Bool)
        case booked(BookedVisit)
        case skipped(AppointmentTime?, revisionIDs: Set<UUID>)
        case cancelled(StandingReinstatementPreview)
        case conflict
    }

    public let occurrenceDay: Date
    public let standingVisit: StandingVisit?
    public let visit: Visit
}

public struct BookingMovePreview: Equatable, Sendable {
    public struct Change: Equatable, Sendable {
        public let appointment: Appointment
        public let originalTime: AppointmentTime?
        fileprivate let expectedHeads: Set<UUID>
    }

    public struct OtherVisit: Identifiable, Equatable, Sendable {
        public let id: UUID
        public let time: AppointmentTime
        public let name: String
        public let sharedMembers: [GroupRoster.Member]
        public let isBooked: Bool
    }

    public let changes: [Change]
    public let otherVisits: [OtherVisit]
    public var needsReview: Bool { changes.count > 1 || !otherVisits.isEmpty }
    fileprivate var standingVisit: StandingVisit?
    fileprivate var blackoutConfirmationIDs: Set<UUID>?
    public var repeatingVisitID: UUID? { standingVisit?.id }
    public var resolvesBlackout: Bool { blackoutConfirmationIDs != nil }
}

extension PracticeStore {
    public func bookRepeatingAppointment(clientID: UUID, startingAt time: AppointmentTime,
                                         recurrence: StandingRecurrence = .weekly, id: UUID = UUID(),
                                         capture: ((StandingEditReceipt) -> Void)? = nil)
        throws -> (slot: StandingSlot, firstVisit: Appointment) {
        try bookRepeatingAppointment(startingAt: time, capture: capture) { db in
            let client = try Self.client(withID: clientID, in: db)
            return StandingSlot(id: id, client: client, firstTime: time, recurrence: recurrence)
        }
    }

    public func bookRepeatingAppointment(groupID: UUID, expectedRevisionID: UUID, startingAt time: AppointmentTime,
                                         recurrence: StandingRecurrence = .weekly, id: UUID = UUID(),
                                         capture: ((StandingEditReceipt) -> Void)? = nil)
        throws -> (slot: StandingSlot, firstVisit: Appointment) {
        try bookRepeatingAppointment(startingAt: time, capture: capture) { db in
            try newGroupStandingSlot(groupID: groupID, expectedRevisionID: expectedRevisionID, startingAt: time,
                                     recurrence: recurrence, id: id, in: db)
        }
    }

    private func bookRepeatingAppointment(startingAt time: AppointmentTime, capture: ((StandingEditReceipt) -> Void)?,
                                          makeSlot: (Database) throws -> StandingSlot)
        throws -> (slot: StandingSlot, firstVisit: Appointment) {
        guard time.zone == timeZone else { throw ScheduleError.invalidTime }
        return try writeStandingEdit(capture) { db, capture in
            let slot = try makeSlot(db)
            guard let first = slot.visit(on: time.start), first.time == time else { throw ScheduleError.invalidTime }
            if try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM standing_slot WHERE id = ?)", arguments: [slot.id]) == true {
                guard let saved = try standingSlots(in: db).first(where: { $0.id == slot.id }),
                      saved.client.id == slot.client.id, saved.group?.roster == slot.group?.roster,
                      saved.firstTime == time, saved.recurrence == slot.recurrence,
                      let booking = try bookingStates(in: db).first(where: { $0.id == first.id }),
                      booking.canEdit, booking.time == time, booking.group == slot.group?.roster,
                      booking.overlappingBookingIDs.isEmpty else { throw BookingError.appointmentChanged }
                return (saved, Appointment(id: booking.id, client: saved.client, time: time, group: booking.group))
            }
            let before = try standingEditBefore(seriesID: slot.id, bookings: [first.id], capture: capture, in: db)
            try insertStandingSlot(slot, in: db)
            let booked = try commit(first, requireSelectedTime: true, in: db)
            try captureStandingEdit(seriesID: slot.id, effects: [slot.id], before: before, capture: capture, in: db)
            return (slot, booked)
        }
    }

    public func bookingStates() throws -> [BookingState] {
        try db.read { try bookingStates(in: $0) }
    }

    public func bookingHistory(appointmentID: UUID) throws -> [BookingOperation] {
        try db.read { try BookingRecords.operations(in: $0, appointmentID: appointmentID) }
    }

    public func reviewStandingWeek(slotID: UUID, inWeekOf day: Date) throws -> StandingWeekReview {
        try db.read { db in
            let validation = try bookingValidation(in: db)
            guard let slot = validation.slots.first(where: { $0.id == slotID }) else {
                throw BookingError.appointmentChanged
            }
            let occurrenceDay = slot.occurrenceDay(inWeekOf: day)
            let standingVisit = slot.visit(on: occurrenceDay).flatMap { $0.slot.group?.id == slot.group?.id ? $0 : nil }
            guard let occurrence = slot.visit(on: occurrenceDay, includingEnded: true),
                  occurrence.slot.group?.id == slot.group?.id else {
                return StandingWeekReview(occurrenceDay: occurrenceDay, standingVisit: nil, visit: .none)
            }

            let visit: StandingWeekReview.Visit
            if let booking = validation.states[occurrence.id], booking.group?.id == slot.group?.id {
                visit = try reviewStandingWeekBooking(booking, in: db)
            } else if let standingVisit {
                let preview = try standingBookingPreview(standingVisit, using: validation, in: db)
                var hasAttendeePlan = false
                if preview.booking == nil, preview.issue == nil, slot.group == nil,
                   standingVisit.time.map({ $0.end <= now() }) == true {
                    let plan = try plannedAttendeesReview(for: .proposal(standingVisit), in: db)
                    hasAttendeePlan = !plan.dropIns.isEmpty || !plan.away.isEmpty
                }
                visit = preview.booking == nil ? .proposal(unavailable: preview.issue, hasAttendeePlan: hasAttendeePlan) : .none
            } else {
                visit = .none
            }
            return StandingWeekReview(occurrenceDay: occurrenceDay, standingVisit: standingVisit, visit: visit)
        }
    }

    private func reviewStandingWeekBooking(_ booking: BookingState, in db: Database) throws -> StandingWeekReview.Visit {
        switch booking.phase {
        case .conflict:
            return .conflict
        case .cancelled:
            if booking.canRestoreStandingProposal {
                return .skipped(booking.heads.first?.time, revisionIDs: booking.headIDs)
            }
            let history = try BookingRecords.operations(in: db, appointmentID: booking.id)
            return .cancelled(try standingReinstatementPreview(booking, history: history, in: db))
        case .scheduled, .confirmed:
            guard let time = booking.time else { throw BookingError.appointmentChanged }
            let client = try Self.client(withID: booking.clientID, in: db)
            let appointment = Appointment(id: booking.id, client: client, time: time, group: booking.group)
            let confirmed = booking.phase == .confirmed
            let canCancel: Bool
            do {
                try requireUnrecordedOutcome(booking.id, ledger: ledgerSnapshot(db))
                canCancel = true
            } catch BookingError.visitHasRecordedOutcome {
                canCancel = false
            }
            let move = canCancel && !confirmed && booking.overlappingBookingIDs.isEmpty
                ? StandingMoveSelection(appointment: appointment, expectedHeads: booking.headIDs) : nil
            var hasAttendeePlan = false
            if canCancel, booking.group == nil, time.end <= now() {
                let plan = try plannedAttendance(for: booking, roster: .solo(client), in: db)
                hasAttendeePlan = !plan.dropIns.isEmpty || !plan.away.isEmpty
            }
            return .booked(.init(appointment: appointment, confirmed: confirmed,
                                 revisionIDs: booking.headIDs.union(booking.confirmationIDs), move: move,
                                 canCancel: canCancel, hasAttendeePlan: hasAttendeePlan))
        }
    }

    public func previewStandingBookings(intersectingDay day: Date) throws -> [StandingBookingPreview] {
        let calendar = practiceCalendar
        let first = StandingVisit.candidateStartDays(for: day, calendar: calendar).first ?? day
        return try previewStandingBookings(firstDate: first, lastDate: day).filter {
            $0.visit.slot.isActive(on: $0.visit.civilDate) && $0.visit.appears(on: day, calendar: calendar)
        }
    }

    public func previewStandingBookings(firstDate: Date, lastDate: Date) throws -> [StandingBookingPreview] {
        let days = try bookingDays(first: firstDate, last: lastDate)
        return try db.read { db in
            let validation = try bookingValidation(in: db)
            return try days.flatMap { day in
                try validation.slots.compactMap { slot in
                    guard let visit = slot.visit(on: day), validation.states[visit.id] == nil else { return nil }
                    return try standingBookingPreview(visit, using: validation, in: db)
                }
            }
        }
    }

    public func previewStandingBooking(_ selected: StandingVisit) throws -> StandingBookingPreview {
        let day = try AppointmentTime(civilDate: selected.civilDate, minuteOfDay: 720,
                                      zone: timeZone, duration: 1).start
        return try db.read { db in
            let validation = try bookingValidation(in: db)
            guard let slot = validation.slots.first(where: { $0.id == selected.slot.id }),
                  let visit = slot.visit(on: day), visit.id == selected.id, visit.time == selected.time,
                  visit.slot.group?.roster == selected.slot.group?.roster else {
                throw BookingError.appointmentChanged
            }
            return try standingBookingPreview(visit, using: validation, in: db)
        }
    }

    public func bookStandingVisits(_ selection: [StandingVisit],
                                   recording: ((BookingEditReceipt) -> Void)? = nil) throws -> [Appointment] {
        guard let first = selection.map(\.civilDate).min(), let last = selection.map(\.civilDate).max() else {
            return []
        }
        let firstDay = try AppointmentTime(civilDate: first, minuteOfDay: 720, zone: timeZone, duration: 1).start
        let lastDay = try AppointmentTime(civilDate: last, minuteOfDay: 720, zone: timeZone, duration: 1).start
        _ = try bookingDays(first: firstDay, last: lastDay)
        guard Set(selection.map(\.id)).count == selection.count else { throw BookingError.invalidOperation }
        return try writeBookingEdit(selection.map(\.id), recording: recording) { db in
            let validation = try bookingValidation(in: db)
            let slots = Dictionary(uniqueKeysWithValues: validation.slots.map { ($0.id, $0) })
            var added: [Appointment] = []
            return try selection.map { selected in
                let day = try AppointmentTime(civilDate: selected.civilDate, minuteOfDay: 720,
                                              zone: timeZone, duration: 1).start
                let alreadyBooked = validation.states[selected.id]?.time != nil
                guard let visit = slots[selected.slot.id]?.visit(on: day, includingEnded: alreadyBooked) else {
                    throw ScheduleError.standingVisitUnavailable
                }
                guard visit.id == selected.id, visit.time == selected.time,
                      visit.slot.group?.roster == selected.slot.group?.roster else { throw BookingError.appointmentChanged }
                if let current = validation.states[visit.id], current.group != visit.slot.group?.roster {
                    throw BookingError.appointmentChanged
                }
                let appointment = try commit(visit, requireSelectedTime: true, using: validation, added: added, in: db)
                if validation.states[visit.id] == nil { added.append(appointment) }
                return appointment
            }
        }
    }

    @discardableResult
    public func bookStandingVisit(slotID: UUID, on day: Date) throws -> Appointment {
        try db.write { db in
            try commit(standingVisit(slotID: slotID, on: day, in: db), in: db)
        }
    }

    @discardableResult
    public func move(appointmentID: UUID, to time: AppointmentTime, expectedHeads: Set<UUID>? = nil,
                     reason: String? = nil, acceptSameDayVisit: Bool = false,
                     overridingAvailability: Bool = false) throws -> Appointment {
        try db.write { db in
            let current = try state(appointmentID, expectedHeads: expectedHeads, in: db)
            guard current.canEdit else { throw ScheduleError.appointmentUnavailable }
            let client = try Self.client(withID: current.clientID, in: db)
            let appointment = Appointment(id: current.id, client: client, time: time, group: current.group)
            if current.time != time {
                let ledger = try ledgerSnapshot(db)
                if current.group != nil || ledger.groupAttendance.reviews[current.id]?.blocksBookingEdit == true {
                    try requireUnrecordedOutcome(current.id, ledger: ledger)
                }
                try validateDestination(appointment, overridingAvailability: overridingAvailability, in: db)
                try checkCrossDateMove(current, to: time, accepted: acceptSameDayVisit, in: db)
                try appendBooking(appointment, kind: .move, after: current.headIDs,
                                  inheriting: current.heads.first, reason: reason, in: db)
            }
            return appointment
        }
    }

    public func moveStandingVisit(slotID: UUID, on day: Date, to time: AppointmentTime,
                                  reason: String? = nil, acceptSameDayVisit: Bool = false,
                                  overridingAvailability: Bool = false) throws -> Appointment {
        try db.write { db in
            let visit = try standingVisit(slotID: slotID, on: day, in: db)
            if let current = try bookingStates(in: db).first(where: { $0.id == visit.id }) {
                guard current.canEdit, current.time == time else { throw BookingError.appointmentChanged }
                return Appointment(id: visit.id, client: visit.slot.client, time: time, group: current.group)
            }
            let appointment = Appointment(id: visit.id, client: visit.slot.client, time: time, group: visit.slot.group?.roster)
            try validateDestination(appointment, overridingAvailability: overridingAvailability, in: db)
            try checkCrossDateMove(from: visit.civilDate, appointment: appointment, accepted: acceptSameDayVisit, in: db)
            try appendBooking(appointment, kind: .create, occurrence: visit, reason: reason, in: db)
            return appointment
        }
    }

    public func previewBookingMove(appointmentID: UUID, to time: AppointmentTime,
                                   resolvingBlackout: Bool = false) throws -> BookingMovePreview {
        try db.read { try bookingMovePreview(appointmentID: appointmentID, to: time, resolvingBlackout: resolvingBlackout, in: $0) }
    }

    public func previewStandingVisitMove(_ visit: StandingVisit, to time: AppointmentTime) throws -> BookingMovePreview {
        try db.read { try standingVisitMovePreview(visit, to: time, in: $0) }
    }

    public func saveBookingMove(_ preview: BookingMovePreview, acceptingSameDayVisits: Bool = false,
                                recording: ((BookingEditReceipt) -> Void)? = nil) throws -> [Appointment] {
        guard let selected = preview.changes.first else { throw BookingError.invalidOperation }
        return try writeBookingEdit(preview.changes.map(\.appointment.id), recording: recording) { db in
            let current = try preview.standingVisit.map {
                try standingVisitMovePreview($0, to: selected.appointment.time, in: db)
            } ?? bookingMovePreview(appointmentID: selected.appointment.id, to: selected.appointment.time,
                                    resolvingBlackout: preview.blackoutConfirmationIDs != nil, in: db)
            guard current == preview else { throw BookingError.appointmentChanged }
            guard current.otherVisits.isEmpty || acceptingSameDayVisits else { throw BookingError.sameDayVisitNeedsReview }
            let states = Dictionary(uniqueKeysWithValues: try bookingStates(in: db).map { ($0.id, $0) })
            for change in current.changes.reversed() where change.originalTime != change.appointment.time {
                if let visit = current.standingVisit, change.appointment.id == visit.id {
                    try appendBooking(change.appointment, kind: .create, occurrence: visit, in: db)
                } else {
                    try appendBooking(change.appointment, kind: .move, after: change.expectedHeads,
                                      inheriting: states[change.appointment.id]?.heads.first, in: db)
                }
            }
            return current.changes.map(\.appointment)
        }
    }

    public func confirm(appointmentID: UUID, expectedHeads: Set<UUID>? = nil) throws {
        try db.write { db in
            let current = try state(appointmentID, expectedHeads: expectedHeads, in: db)
            try confirm(current, in: db)
        }
    }

    public func setBookingConfirmation(_ confirmed: Bool, for appointment: Appointment,
                                       expectedRevisionIDs: Set<UUID>? = nil,
                                       recording: ((BookingEditReceipt) -> Void)? = nil) throws {
        try writeBookingEdit([appointment.id], recording: recording) { db in
            let current = try state(appointment.id, in: db)
            guard current.time == appointment.time, current.clientID == appointment.client.id, current.group == appointment.group else {
                throw BookingError.appointmentChanged
            }
            if let expectedRevisionIDs, current.headIDs.union(current.confirmationIDs) != expectedRevisionIDs {
                throw BookingError.appointmentChanged
            }
            try setConfirmation(confirmed, current: current, in: db)
        }
    }

    public func confirmStandingVisit(slotID: UUID, on day: Date) throws {
        try db.write { db in
            let visit = try standingVisit(slotID: slotID, on: day, in: db)
            _ = try commit(visit, requireSelectedTime: true, in: db)
            try confirm(state(visit.id, in: db), in: db)
        }
    }

    public func lockStandingVisit(_ selected: StandingVisit,
                                  recording: ((BookingEditReceipt) -> Void)? = nil) throws -> Appointment {
        try writeBookingEdit([selected.id], recording: recording) { db in
            let visit = try matchingStandingVisit(selected, in: db)
            let appointment = try commit(visit, requireSelectedTime: true, in: db)
            let booking = try state(visit.id, in: db)
            guard booking.group == visit.slot.group?.roster else { throw BookingError.appointmentChanged }
            try confirm(booking, in: db)
            return appointment
        }
    }

    public func cancel(appointmentID: UUID, reason: String, expectedHeads: Set<UUID>? = nil) throws {
        let reason = try cancellationReason(reason)
        try db.write { db in
            let current = try state(appointmentID, expectedHeads: expectedHeads, in: db)
            try cancel(current, reason: reason, in: db)
        }
    }

    public func previewStandingCancellation(slotID: UUID, inWeekOf day: Date) throws -> StandingCancellationPreview {
        try db.read { db in
            guard let (booking, _) = try standingBookingForReview(slotID: slotID, inWeekOf: day, in: db)
            else { return .noBooking }
            switch booking.phase {
            case .cancelled: return booking.canRestoreStandingProposal ? .noBooking : .cancelled
            case .conflict: return .conflict
            case .scheduled, .confirmed: break
            }
            guard let time = booking.time else { throw BookingError.appointmentChanged }
            let client = try Self.client(withID: booking.clientID, in: db)
            let appointment = Appointment(id: booking.id, client: client, time: time, group: booking.group)
            do {
                try requireUnrecordedOutcome(booking.id, ledger: ledgerSnapshot(db))
                return .ready(appointment, revisionIDs: booking.headIDs.union(booking.confirmationIDs))
            } catch BookingError.visitHasRecordedOutcome {
                return .hasAttendance(appointment)
            }
        }
    }

    public func reviewStandingBookedVisit(slotID: UUID, inWeekOf day: Date) throws -> StandingBookedVisitReview {
        try db.read { db in
            guard let (booking, _) = try standingBookingForReview(slotID: slotID, inWeekOf: day, in: db)
            else { return .noBooking }
            if booking.phase == .conflict { return .conflict }
            if booking.phase == .cancelled { return booking.canRestoreStandingProposal ? .noBooking : .cancelled }
            guard let time = booking.time else { throw BookingError.appointmentChanged }
            let client = try Self.client(withID: booking.clientID, in: db)
            let appointment = Appointment(id: booking.id, client: client, time: time, group: booking.group)
            return .booked(appointment, confirmed: booking.phase == .confirmed,
                           revisionIDs: booking.headIDs.union(booking.confirmationIDs))
        }
    }

    public func reviewStandingMove(slotID: UUID, inWeekOf day: Date) throws -> StandingMoveReview {
        try db.read { db in
            guard let (booking, _) = try standingBookingForReview(slotID: slotID, inWeekOf: day, in: db)
            else { return .noBooking }
            if booking.phase == .conflict { return .conflict }
            guard let time = booking.time else { return .noBooking }
            let client = try Self.client(withID: booking.clientID, in: db)
            let appointment = Appointment(id: booking.id, client: client, time: time, group: booking.group)
            if booking.phase == .confirmed { return .blocked(appointment, .confirmedVisitLocked) }
            do {
                try requireUnrecordedOutcome(booking.id, ledger: ledgerSnapshot(db))
                return .ready(StandingMoveSelection(appointment: appointment, expectedHeads: booking.headIDs))
            } catch BookingError.visitHasRecordedOutcome {
                return .blocked(appointment, .visitHasRecordedOutcome)
            }
        }
    }

    @discardableResult
    public func moveBookedStandingVisit(_ selection: StandingMoveSelection, to time: AppointmentTime,
                                        recording: ((BookingEditReceipt) -> Void)? = nil) throws -> Appointment {
        let original = selection.appointment
        guard time.duration == original.time.duration else { throw ScheduleError.invalidDuration }
        return try writeBookingEdit([original.id], recording: recording) { db in
            let validation = try bookingValidation(in: db)
            guard let current = validation.states[original.id], current.clientID == original.client.id,
                  current.group == original.group else { throw BookingError.appointmentChanged }
            if current.phase == .confirmed { throw BookingError.confirmedVisitLocked }
            guard current.phase != .conflict, current.overlappingBookingIDs.isEmpty else {
                throw BookingError.unresolvedConflict
            }
            guard current.phase == .scheduled else { throw BookingError.appointmentChanged }
            let client = try Self.client(withID: current.clientID, in: db)
            let target = Appointment(id: original.id, client: client, time: time, group: current.group)
            if current.time == time, current.heads.allSatisfy({
                $0.kind == .move && $0.predecessors == selection.expectedHeads
            }) { return target }
            guard current.time == original.time, current.headIDs == selection.expectedHeads else {
                throw BookingError.appointmentChanged
            }
            guard time != original.time else { return target }
            try requireUnrecordedOutcome(current.id, ledger: ledgerSnapshot(db))
            try validateDestination(target, using: validation, in: db)
            try checkCrossDateMove(current, to: time, accepted: false, in: db)
            try appendBooking(target, kind: .move, after: current.headIDs, inheriting: current.heads.first, in: db)
            return target
        }
    }

    public func previewStandingReinstatement(slotID: UUID, inWeekOf day: Date) throws -> StandingReinstatementPreview {
        try db.read { db in
            guard let (booking, history) = try standingBookingForReview(slotID: slotID, inWeekOf: day, in: db)
            else { return .noCancellation }
            return try standingReinstatementPreview(booking, history: history, in: db)
        }
    }

    @discardableResult
    public func restoreCancelledStandingBooking(_ reviewed: Appointment, expectedHeads: Set<UUID>,
                                                recording: ((BookingEditReceipt) -> Void)? = nil) throws -> Appointment {
        try writeBookingEdit([reviewed.id], recording: recording) { db in
            let history = try activeBookingOperations(in: db, appointmentID: reviewed.id)
            guard let current = BookingSchedule.project(history).first,
                  current.clientID == reviewed.client.id, current.group == reviewed.group,
                  !expectedHeads.isEmpty else { throw BookingError.appointmentChanged }

            if current.phase == .scheduled, current.time == reviewed.time,
               current.heads.allSatisfy({ $0.kind == .reinstate && $0.standingSlotID != nil && $0.predecessors == expectedHeads }) {
                return reviewed
            }
            guard current.headIDs == expectedHeads else { throw BookingError.appointmentChanged }
            switch try standingReinstatementPreview(current, history: history, in: db) {
            case .ready(let appointment, _) where appointment.time == reviewed.time:
                try appendBooking(appointment, kind: .reinstate, after: expectedHeads,
                                  inheriting: current.heads.first, in: db)
                return appointment
            case .blocked(_, let issue):
                throw issue
            case .hasAttendance:
                throw BookingError.visitHasRecordedOutcome
            default:
                throw BookingError.appointmentChanged
            }
        }
    }

    private func standingBookingForReview(slotID: UUID, inWeekOf day: Date, in db: Database)
        throws -> (BookingState, [BookingOperation])? {
        guard let slot = try standingSlots(in: db).first(where: { $0.id == slotID }) else {
            throw BookingError.appointmentChanged
        }
        // A moved or already-booked occurrence can outlast its original schedule.
        guard let visit = slot.visit(on: slot.occurrenceDay(inWeekOf: day), includingEnded: true),
              visit.slot.group?.id == slot.group?.id else { return nil }
        let history = try activeBookingOperations(in: db, appointmentID: visit.id)
        guard let booking = BookingSchedule.project(history).first, booking.group?.id == slot.group?.id else { return nil }
        return (booking, history)
    }

    private func standingReinstatementPreview(_ booking: BookingState, history: [BookingOperation],
                                               in db: Database) throws -> StandingReinstatementPreview {
        if booking.phase == .conflict { return .conflict }
        guard booking.phase == .cancelled, let first = booking.heads.first, first.standingSlotID != nil else {
            return .noCancellation
        }
        let suppressed = try PracticeStandingCommandProjection(zone: timeZone, in: db).suppressedJSON
        if try Bool.fetchOne(db, sql: """
            SELECT EXISTS (SELECT 1 FROM standing_series_deletion deletion
            LEFT JOIN standing_slot_revision edit ON edit.replacement_id = ?
            WHERE deletion.series_id = COALESCE(edit.series_id, ?) AND deletion.effective_date <= ?
              AND deletion.id NOT IN (SELECT effect_id FROM inactive_standing_effect)
              AND \(PracticeStandingCommandProjection.normalizedID("deletion.id")) NOT IN (SELECT value FROM json_each(?)))
            """, arguments: [first.standingSlotID, first.standingSlotID, first.time.civilDate, suppressed]) == true {
            return .noCancellation
        }
        let byID = Dictionary(uniqueKeysWithValues: history.map { ($0.id, $0) })
        let cancellations = booking.heads.compactMap { BookingSchedule.selectedCancellation($0, in: byID) }
        guard cancellations.count == booking.heads.count else { return .conflict }
        if cancellations.allSatisfy(\.isStandingSkip) { return .skipped }
        if cancellations.contains(where: {
            $0.reason == StandingDeletions.seriesEndReason || $0.reason == GroupRecords.disbandReason
        }) { return .noCancellation }
        guard cancellations.allSatisfy({ $0.kind == .cancel && !$0.isStandingSkip }),
              booking.heads.allSatisfy({ $0.time == first.time && $0.group == first.group }) else {
            return .conflict
        }

        let client = try Self.client(withID: booking.clientID, in: db)
        let appointment = Appointment(id: booking.id, client: client, time: first.time, group: first.group)
        do {
            try requireUnrecordedOutcome(appointment.id, ledger: ledgerSnapshot(db))
            try validateDestination(appointment, in: db)
        } catch BookingError.visitHasRecordedOutcome {
            return .hasAttendance(appointment)
        } catch let issue as ScheduleError {
            return .blocked(appointment, issue)
        }
        return .ready(appointment, revisionIDs: booking.headIDs)
    }

    public func unrecordedBookingIDs(_ appointmentIDs: Set<UUID>) throws -> Set<UUID> {
        guard !appointmentIDs.isEmpty else { return [] }
        return try db.read { db in
            let ledger = try ledgerSnapshot(db)
            return appointmentIDs.filter { hasUnrecordedOutcome($0, ledger: ledger) }
        }
    }

    public func cancelUnrecordedBooking(_ appointment: Appointment, expectedRevisionIDs: Set<UUID>,
                                        reason: String, requiringBlackout: Bool = false,
                                        recording: ((BookingEditReceipt) -> Void)? = nil) throws {
        let reason = try cancellationReason(reason)
        try writeBookingEdit([appointment.id], recording: recording) { db in
            let current = try state(appointment.id, in: db)
            guard current.canEdit, current.time == appointment.time, current.clientID == appointment.client.id,
                  current.group == appointment.group, current.headIDs.union(current.confirmationIDs) == expectedRevisionIDs else {
                throw BookingError.appointmentChanged
            }
            try requireUnrecordedOutcome(appointment.id, ledger: ledgerSnapshot(db))
            if requiringBlackout {
                let blocks = try TrainerBlockRecords.active(in: db, zone: timeZone)
                guard blocks.contains(where: { $0.affectsBooking(at: appointment.time) }) else {
                    throw BlackoutError.changed
                }
            }
            try cancel(current, reason: reason, in: db)
        }
    }

    public func cancelStandingVisit(slotID: UUID, on day: Date, reason: String,
                                    expectedProposal: StandingVisit? = nil,
                                    recording: ((BookingEditReceipt) -> Void)? = nil) throws {
        let reason = try cancellationReason(reason)
        try writeBookingEdit(recording: recording, bookingIDs: { db in
            [try standingVisit(slotID: slotID, on: day, in: db).id]
        }) { db in
            let visit = try standingVisit(slotID: slotID, on: day, in: db)
            let current = try bookingStates(in: db).first { $0.id == visit.id }
            if let expectedProposal {
                guard current == nil, visit.id == expectedProposal.id, visit.time == expectedProposal.time,
                      visit.slot.client.id == expectedProposal.slot.client.id,
                      visit.slot.group?.roster == expectedProposal.slot.group?.roster,
                      visit.slot.isActive(on: visit.civilDate) else {
                    throw BookingError.appointmentChanged
                }
            }
            if let current {
                guard current.phase == .cancelled || current.time == visit.time else { throw BookingError.appointmentChanged }
                try cancel(current, reason: reason, in: db)
            } else {
                // A gap has no start. Carry its civil date in the required time field,
                // using noon solely for storage, never for occupancy or display.
                let time = try visit.time ?? AppointmentTime(civilDate: visit.civilDate, minuteOfDay: 720,
                                                             zone: timeZone, duration: visit.slot.firstTime.duration)
                let appointment = Appointment(id: visit.id, client: visit.slot.client, time: time, group: visit.slot.group?.roster)
                try appendBooking(appointment, kind: visit.time == nil ? .skipMissingTime : .cancel,
                                  occurrence: visit, reason: reason, in: db)
            }
        }
    }

    public func restoreSkippedStandingVisit(_ selected: StandingVisit, expectedHeads: Set<UUID>,
                                            recording: ((BookingEditReceipt) -> Void)? = nil) throws {
        let day = try AppointmentTime(civilDate: selected.civilDate, minuteOfDay: 720,
                                      zone: timeZone, duration: 1).start
        try writeBookingEdit([selected.id], recording: recording) { db in
            let slot = try revalidateStandingSelection(selected, on: day, in: standingSlots(in: db))
            guard !expectedHeads.isEmpty else { throw BookingError.appointmentChanged }
            let history = try activeBookingOperations(in: db, appointmentID: selected.id)
            let state = BookingSchedule.project(history).first
            if state == nil, history.contains(where: { $0.kind == .restoreProposal && $0.predecessors == expectedHeads }) {
                return
            }
            guard let state, state.canRestoreStandingProposal, state.headIDs == expectedHeads,
                  let skip = state.heads.first else { throw BookingError.appointmentChanged }
            try requireUnrecordedOutcome(selected.id, ledger: ledgerSnapshot(db))
            let appointment = Appointment(id: selected.id, client: slot.client, time: skip.time, group: skip.group)
            try appendBooking(appointment, kind: .restoreProposal, after: expectedHeads, inheriting: skip, in: db)
        }
    }

    @discardableResult
    public func reinstate(appointmentID: UUID, at time: AppointmentTime,
                          expectedHeads: Set<UUID>? = nil) throws -> Appointment {
        try db.write { db in
            let current = try state(appointmentID, expectedHeads: expectedHeads, in: db)
            let client = try Self.client(withID: current.clientID, in: db)
            let appointment = Appointment(id: current.id, client: client, time: time, group: current.group)
            if current.phase == .scheduled, current.time == time,
               current.heads.allSatisfy({ $0.kind == .reinstate }) { return appointment }
            guard current.phase == .cancelled else { throw ScheduleError.appointmentUnavailable }
            try validateDestination(appointment, in: db)
            try appendBooking(appointment, kind: .reinstate, after: current.headIDs,
                              inheriting: current.heads.first, in: db)
            return appointment
        }
    }

    public func resolveBookingConflict(appointmentID: UUID, expectedHeads: Set<UUID>,
                                       choosing selectedOperationID: UUID) throws {
        try db.write { db in
            let history = try activeBookingOperations(in: db, appointmentID: appointmentID)
            if BookingSchedule.project(history).isEmpty, history.contains(where: { operation in
                operation.kind == .withdraw && operation.predecessors == expectedHeads &&
                    operation.chosenOperationID == selectedOperationID
            }) { return }
            let current = try state(appointmentID, in: db, allowingConflict: true)
            guard current.headIDs == expectedHeads else {
                if current.heads.count == 1, let resolution = current.heads.first,
                   resolution.predecessors == expectedHeads, resolution.chosenOperationID == selectedOperationID {
                    return
                }
                throw BookingError.appointmentChanged
            }
            guard current.phase == .conflict,
                  let selected = current.heads.first(where: { $0.id == selectedOperationID })
            else { throw BookingError.invalidOperation }
            let client = try Self.client(withID: current.clientID, in: db)
            let appointment = Appointment(id: current.id, client: client, time: selected.time, group: selected.group)
            if selected.kind == .withdraw {
                try appendBooking(appointment, kind: .withdraw, after: expectedHeads,
                                  inheriting: selected, chosenOperationID: selected.id, in: db)
                return
            }
            let cancelled = selected.isCancelled
            if !cancelled { try validateDestination(appointment, in: db) }
            try appendBooking(appointment, kind: cancelled ? .resolveCancellation : .resolve, after: expectedHeads,
                              inheriting: selected, reason: selected.reason, chosenOperationID: selected.id, in: db)
        }
    }

    /// Replays accepted operation fixtures through the product store without adding local outbox work.
    public func replayBookingOperations(_ operations: [BookingOperation]) throws {
        try db.write { try replayBookingOperations(operations, in: $0) }
    }

    func replayBookingOperations(_ operations: [BookingOperation], deferringUnreadyClients: Bool = false,
                                 deferringUnreadySyncDependencies: Bool = false, in db: Database) throws {
        let existing = try BookingRecords.operations(in: db)
        var byID = Dictionary(uniqueKeysWithValues: existing.map { ($0.id, $0) })
        let priorIdentities = Dictionary(grouping: existing, by: \.appointmentID).compactMapValues(\.first)
        var identities = priorIdentities
        var incoming: [BookingOperation] = []
        for operation in operations {
            if let saved = byID[operation.id] {
                guard saved == operation else { throw BookingError.invalidOperation }
                continue
            }
            let identity = identities[operation.appointmentID]
            try validateIdentity(operation, matching: identity)
            if !deferringUnreadySyncDependencies {
                try validateScheduleIdentity(operation, matching: identity, in: db)
            }
            byID[operation.id] = operation
            identities[operation.appointmentID] = operation
            incoming.append(operation)
        }
        let children = Dictionary(grouping: byID.values.flatMap { operation in
            operation.predecessors.map { (id: $0, child: operation) }
        }, by: \.id)
        let readyClients = try deferringUnreadyClients ? Set(UUID.fetchAll(db, sql: """
            SELECT client_id FROM client_revision root
            WHERE NOT EXISTS (
                SELECT 1 FROM practice_sync_received received WHERE received.op_id = root.id AND quarantined
            )
            """)) : nil
        for operation in incoming {
            let parents = operation.predecessors.compactMap { byID[$0] }
            guard parents.allSatisfy({ acceptsParent($0, for: operation) }),
                  children[operation.id, default: []].allSatisfy({
                      acceptsParent(operation, for: $0.child)
                  })
            else { throw BookingError.invalidOperation }
            var seen: Set<UUID> = []
            var remaining = Array(operation.predecessors)
            while let predecessor = remaining.popLast() {
                guard predecessor != operation.id else { throw BookingError.invalidOperation }
                if seen.insert(predecessor).inserted, let parent = byID[predecessor] {
                    remaining.append(contentsOf: parent.predecessors)
                }
            }
            try validateEffect(operation, parents: parents, history: byID)
            for child in children[operation.id, default: []] {
                try validateEffect(child.child, parents: child.child.predecessors.compactMap { byID[$0] }, history: byID)
            }
        }
        let affectedVisits = Set(incoming.map(\.appointmentID))
        for restored in existing where restored.kind == .restoreProposal && affectedVisits.contains(restored.appointmentID) {
            try validateEffect(restored, parents: restored.predecessors.compactMap { byID[$0] }, history: byID)
        }
        let candidates = incoming.filter { readyClients?.contains($0.clientID) != false }
        let ready = try deferringUnreadySyncDependencies
            ? PracticeBookingSync.readyOperations(candidates, after: existing, in: db) : candidates
        var appliedIdentities = priorIdentities
        for operation in ready {
            if deferringUnreadySyncDependencies {
                try validateScheduleIdentity(operation, matching: appliedIdentities[operation.appointmentID], in: db)
                appliedIdentities[operation.appointmentID] = operation
                if operation.kind == .restoreProposal {
                    try validateEffect(operation, parents: operation.predecessors.compactMap { byID[$0] },
                                       history: byID, requiresCompleteCancellation: true)
                }
            }
            try BookingRecords.append(operation, pendingUpload: false, in: db)
        }
    }

    private func acceptsParent(_ parent: BookingOperation, for child: BookingOperation) -> Bool {
        guard parent.appointmentID == child.appointmentID, parent.kind != .restoreProposal else { return false }
        if parent.kind == .withdraw {
            return child.kind == .create || child.kind == .skipProposal || child.kind == .skipMissingTime || child.kind == .withdraw || child.kind == .resolve ||
                child.kind == .resolveCancellation
        }
        if child.kind == .unconfirm {
            return parent.kind == .confirm && parent.time == child.time && parent.group == child.group
        }
        return !parent.kind.isConfirmationChange
    }

    private func validateEffect(_ operation: BookingOperation, parents: [BookingOperation], history: [UUID: BookingOperation],
                                requiresCompleteCancellation: Bool = false) throws {
        guard !parents.isEmpty, parents.count == operation.predecessors.count else { return }
        let valid: Bool
        switch operation.kind {
        case .confirm, .cancel:
            valid = parents.allSatisfy { !$0.isCancelled && $0.time == operation.time && $0.group == operation.group }
        case .unconfirm:
            valid = parents.allSatisfy { acceptsParent($0, for: operation) }
        case .move:
            valid = parents.allSatisfy { !$0.isCancelled && $0.time == parents[0].time && $0.group == operation.group }
        case .reinstate:
            valid = parents.allSatisfy { $0.isCancelled && $0.group == operation.group }
        case .skipProposal, .skipMissingTime:
            valid = parents.allSatisfy { $0.kind == .withdraw }
        case .restoreProposal:
            valid = parents.allSatisfy { parent in
                BookingSchedule.selectedCancellation(parent, in: history)?.isStandingSkip ??
                    (!requiresCompleteCancellation && parent.kind == .resolveCancellation)
            } && parents.contains {
                $0.standingSlotID == operation.standingSlotID && $0.occurrenceDate == operation.occurrenceDate &&
                    $0.time == operation.time && $0.group == operation.group
            }
        case .withdraw:
            if let chosen = operation.chosenOperationID {
                valid = parents.count > 1 && parents.contains {
                    $0.id == chosen && $0.kind == .withdraw && $0.time == operation.time && $0.group == operation.group
                }
            } else {
                valid = parents.allSatisfy {
                    !$0.isCancelled && $0.kind != .withdraw && $0.time == operation.time && $0.group == operation.group
                }
            }
        case .resolve, .resolveCancellation:
            valid = parents.count > 1 && parents.contains {
                $0.id == operation.chosenOperationID && $0.time == operation.time &&
                $0.kind != .withdraw && $0.isCancelled == operation.isCancelled && $0.reason == operation.reason &&
                    $0.group == operation.group
            }
        case .create:
            valid = parents.allSatisfy { $0.kind == .withdraw }
        }
        guard valid else { throw BookingError.invalidOperation }
    }

    private func validateIdentity(_ operation: BookingOperation, matching existing: BookingOperation?) throws {
        guard operation.time.zone == timeZone, operation.recordedAt.timeIntervalSince1970.isFinite,
              (operation.standingSlotID == nil) == (operation.occurrenceDate == nil),
              operation.kind == .create || !operation.predecessors.isEmpty ||
                ((operation.kind == .cancel || operation.kind == .skipMissingTime) && operation.standingSlotID != nil)
        else { throw BookingError.invalidOperation }
        let isResolution = operation.kind == .resolve || operation.kind == .resolveCancellation
        guard isResolution ? operation.chosenOperationID != nil :
                (operation.chosenOperationID == nil || operation.kind == .withdraw),
              operation.chosenOperationID.map(operation.predecessors.contains) ?? true
        else { throw BookingError.invalidOperation }
        if operation.isCancelled { _ = try cancellationReason(operation.reason ?? "") }
        if let existing {
            guard operation.clientID == existing.clientID,
                  (operation.standingSlotID == nil) == (existing.standingSlotID == nil),
                  operation.standingSlotID != nil || operation.group?.id == existing.group?.id
            else { throw BookingError.invalidOperation }
            if operation.standingSlotID == existing.standingSlotID,
               operation.occurrenceDate != existing.occurrenceDate {
                throw BookingError.invalidOperation
            }
        }
        if operation.kind == .restoreProposal || operation.kind == .skipProposal || operation.kind == .skipMissingTime {
            guard operation.standingSlotID != nil else { throw BookingError.invalidOperation }
        }
    }

    func validateScheduleIdentity(_ operation: BookingOperation, matching existing: BookingOperation?,
                                          in db: Database) throws {
        if operation.standingSlotID == nil, let group = operation.group {
            guard group.members.first?.id == operation.clientID,
                  try GroupRecords.hasRecordedRoster(group, in: db) else { throw BookingError.invalidOperation }
        }
        if let slotID = operation.standingSlotID, let date = operation.occurrenceDate {
            let day = try AppointmentTime(civilDate: date, minuteOfDay: 720, zone: timeZone, duration: 1).start
            // Booking operations reference the original schedule even after proposals end.
            let visit = try standingVisit(slotID: slotID, on: day, includingEnded: true, includingInactive: true, in: db)
            if operation.kind == .skipMissingTime {
                guard visit.time == nil, operation.time.civilDate == date, operation.time.minuteOfDay == 720,
                      operation.time.duration == visit.slot.firstTime.duration else { throw BookingError.invalidOperation }
            }
            // A transferred occurrence can still have solo booking history.
            let isHandedOver = visit.slot.groupStartsOn != nil
            let matchesExistingGroup = existing.map {
                $0.standingSlotID != slotID || $0.group?.id == operation.group?.id
            } ?? true
            let matchesScheduledGroup = operation.group?.id == visit.slot.group?.id
            guard operation.appointmentID == visit.id, operation.clientID == visit.slot.client.id,
                  isHandedOver || matchesExistingGroup,
                  matchesScheduledGroup || (isHandedOver && operation.group == nil),
                  try operation.group.map({ try GroupRecords.hasRecordedRoster($0, in: db) }) ?? true else {
                throw BookingError.invalidOperation
            }
        }
    }

    func bookingStates(in db: Database) throws -> [BookingState] {
        try projectionCache?.refresh(in: db)
        if let cached = projectionCache?.bookings { return cached }
        let states = try BookingSchedule.project(activeBookingOperations(in: db))
        projectionCache?.bookings = states
        return states
    }

    func activeBookingOperations(in db: Database, appointmentID: UUID? = nil) throws -> [BookingOperation] {
        let standing = try PracticeStandingCommandProjection(zone: timeZone, in: db)
        return try standing.activeBookingOperations(BookingRecords.operations(in: db, appointmentID: appointmentID))
    }

    func standingSchedule(slots: [StandingSlot], states: [BookingState]? = nil, in db: Database) throws -> StandingSchedule {
        try StandingSchedule(slots: slots, bookings: [],
                             trainerBlocks: TrainerBlockRecords.active(in: db, zone: timeZone),
                             bookingStates: states ?? bookingStates(in: db))
    }

    @discardableResult
    func appendBooking(_ appointment: Appointment, kind: BookingOperation.Kind, after predecessors: Set<UUID> = [],
                       occurrence: StandingVisit? = nil, inheriting parent: BookingOperation? = nil,
                       reason: String? = nil, chosenOperationID: UUID? = nil, observingSharedClear: Bool = false,
                       publishIndependently: Bool = true,
                       in db: Database) throws -> BookingOperation {
        let standing = try PracticeStandingCommandProjection(zone: timeZone, in: db)
        guard try !PracticeBookingSync.heldOperations(in: db).contains(where: { $0.appointmentID == appointment.id }),
              !standing.heldBookings.contains(where: { $0.appointmentID == appointment.id })
        else { throw BookingError.unresolvedConflict }
        if kind == .create, let group = occurrence?.slot.group {
            try GroupRecords.requireSettledRoster(group.id, in: db)
        }
        let followsWithdrawal = (kind == .create || kind == .cancel || kind == .skipMissingTime) && predecessors.isEmpty &&
            (occurrence != nil || parent != nil)
        let parents = followsWithdrawal
            ? try BookingSchedule.withdrawalHeads(in: standing.activeBookingOperations(
                BookingRecords.operations(in: db, appointmentID: appointment.id)))
            : predecessors
        let savedKind = followsWithdrawal && kind == .cancel && !parents.isEmpty ? .skipProposal : kind
        let group = parent?.group ?? appointment.group
        let standingSlotID = occurrence?.slot.id ?? parent?.standingSlotID
        var observedOutcomeHeads: Set<UUID>? = nil
        var observesSharedAttendanceClear = false
        if savedKind == .move || observingSharedClear {
            let snapshot = try ledgerSnapshot(db)
            if let review = snapshot.groupAttendance.reviews[appointment.id], !review.needsReview,
               review.settled != nil, review.decision == nil, !review.headIDs.isEmpty,
               try review.headIDs.allSatisfy({ id in
                   try !PracticeBookingSync.isQuarantined(id, in: db) && AttendanceMoveRecords.matchesSharedClear(
                       snapshot.byID[id], appointmentID: appointment.id, group: group, clientID: appointment.client.id)
               }) {
                observedOutcomeHeads = review.headIDs
                observesSharedAttendanceClear = true
            } else if savedKind == .move, group == nil {
                observedOutcomeHeads = snapshot.outcomes[appointment.id]?.headIDs ?? []
            }
        }
        let operation = BookingOperation(
            appointmentID: appointment.id, clientID: appointment.client.id, kind: savedKind, time: appointment.time,
            predecessors: parents, standingSlotID: standingSlotID,
            occurrenceDate: occurrence?.civilDate ?? parent?.occurrenceDate, reason: reason,
            chosenOperationID: chosenOperationID, recordedAt: now(),
            group: group, observedOutcomeHeads: observedOutcomeHeads, observesSharedAttendanceClear: observesSharedAttendanceClear
        )
        try BookingRecords.append(operation, pendingUpload: publishIndependently, in: db)
        if publishIndependently { try PracticeBookingSync.enqueue(operation, in: db) }
        return operation
    }

    struct BookingValidation {
        let slots: [StandingSlot]
        let states: [UUID: BookingState]
        var occupied: [(clientID: UUID, group: GroupRoster?, appointmentID: UUID, time: AppointmentTime)]
        let syncConflictTimes: [AppointmentTime]
        let heldSeries: [UUID: String]
        let competingStandingSlots: Set<UUID>
        let blocks: [TrainerBlock]
        let disputedProfiles: Set<UUID>
        let availability: [UUID: [Int: WeeklyAvailability]]
        let absences: [ClientAbsence]
        let schedule: StandingSchedule
        let overlappingVisit: (AppointmentTime, UUID) -> StandingVisit?
    }

    func bookingValidation(slots proposedSlots: [StandingSlot]? = nil, bookings: [BookingState]? = nil,
                           in db: Database) throws -> BookingValidation {
        let slots = try proposedSlots ?? standingSlots(in: db)
        let states = try bookings ?? bookingStates(in: db)
        let blocks = try TrainerBlockRecords.active(in: db, zone: timeZone)
        let records = try ClientScheduleRecords(in: db, zone: timeZone)
        let absences = records.absences.values.map(\.absence)
        let schedule = StandingSchedule(slots: slots, bookings: [], trainerBlocks: blocks,
                                        bookingStates: states)
        let standing = try PracticeStandingCommandProjection(zone: timeZone, in: db)
        return BookingValidation(
            slots: slots, states: Dictionary(uniqueKeysWithValues: states.map { ($0.id, $0) }),
            occupied: states.flatMap { state in state.occupiedTimes.map { (state.clientID, state.group, state.id, $0) } },
            syncConflictTimes: try (PracticeBookingSync.heldOperations(in: db) + standing.heldBookings)
                .filter { $0.kind != .skipMissingTime }.map(\.time),
            heldSeries: Dictionary(uniqueKeysWithValues: standing.conflicts.map { ($0.id, $0.firstHeldDate) }),
            competingStandingSlots: standing.suppressedEffects,
            blocks: blocks,
            disputedProfiles: try Set(UUID.fetchAll(db, sql: "SELECT client_id FROM client_profile_dispute")),
            availability: records.availability, absences: absences, schedule: schedule,
            overlappingVisit: schedule.overlapLookup(during: absences)
        )
    }

    private func bookingMovePreview(appointmentID: UUID, to time: AppointmentTime,
                                    resolvingBlackout: Bool = false, in db: Database) throws
        -> BookingMovePreview {
        let validation = try bookingValidation(in: db)
        guard let selected = validation.states[appointmentID] else { throw ScheduleError.appointmentUnavailable }
        if selected.phase == .confirmed && !resolvingBlackout { throw BookingError.confirmedVisitLocked }
        guard selected.phase != .conflict, selected.overlappingBookingIDs.isEmpty else { throw BookingError.unresolvedConflict }
        guard let original = selected.time, selected.canEdit else { throw ScheduleError.appointmentUnavailable }
        if resolvingBlackout {
            guard validation.blocks.contains(where: { $0.affectsBooking(at: original) }) else { throw BlackoutError.changed }
            guard time != original else { throw ScheduleError.trainerBlocked }
        }
        let client = try Self.client(withID: selected.clientID, in: db)
        let target = Appointment(id: selected.id, client: client, time: time, group: selected.group)
        let first = BookingMovePreview.Change(appointment: target, originalTime: original, expectedHeads: selected.headIDs)
        let changes = try bookingMoveChanges(first, using: validation, allowDisplacement: !resolvingBlackout, in: db)
        let others = try otherStandingVisits(from: original.civilDate, to: target, using: validation, in: db)
        return BookingMovePreview(changes: changes, otherVisits: others,
                                  blackoutConfirmationIDs: resolvingBlackout ? selected.confirmationIDs : nil)
    }

    private func standingVisitMovePreview(_ selected: StandingVisit, to time: AppointmentTime, in db: Database) throws
        -> BookingMovePreview {
        let validation = try bookingValidation(in: db)
        let visit = try matchingStandingVisit(selected, slots: validation.slots, in: db)
        guard validation.states[visit.id] == nil else { throw BookingError.appointmentChanged }
        let original = visit.time
        let target = Appointment(id: visit.id, client: visit.slot.client, time: time, group: visit.slot.group?.roster)
        let first = BookingMovePreview.Change(appointment: target, originalTime: original, expectedHeads: [])
        let blocked = original.map { time in validation.blocks.contains { $0.overlaps(time) } } ?? false
        if blocked && original == time { throw ScheduleError.trainerBlocked }
        let changes = try bookingMoveChanges(first, using: validation, allowDisplacement: !blocked, in: db)
        let others = try otherStandingVisits(from: visit.civilDate, to: target, using: validation, in: db)
        return BookingMovePreview(changes: changes, otherVisits: others, standingVisit: visit)
    }

    private func bookingMoveChanges(_ first: BookingMovePreview.Change, using validation: BookingValidation,
                                    allowDisplacement: Bool, in db: Database) throws -> [BookingMovePreview.Change] {
        let target = first.appointment
        let time = target.time
        let original = first.originalTime
        guard time != original else { return [first] }
        var changes = [first]
        if allowDisplacement, let original, original.civilDate == time.civilDate, original.duration == time.duration {
            let displaced = try BookingSchedule.displacedBookings(by: target, among: Array(validation.states.values))
            for (state, destination) in displaced {
                guard let prior = state.time else { throw BookingError.invalidOperation }
                let client = try Self.client(withID: state.clientID, in: db)
                changes.append(.init(appointment: Appointment(id: state.id, client: client, time: destination, group: state.group),
                                     originalTime: prior, expectedHeads: state.headIDs))
            }
        }
        let ledger = try ledgerSnapshot(db)
        let movedIDs = Set(changes.map(\.appointment.id))
        var placed: [Appointment] = []
        for change in changes {
            let appointment = change.appointment
            try requireUnrecordedOutcome(appointment.id, ledger: ledger)
            try validateDestination(appointment, using: validation, added: placed, replacing: movedIDs, in: db)
            placed.append(appointment)
        }
        return changes
    }

    func validateDestination(_ appointment: Appointment, overridingAvailability: Bool = false, in db: Database) throws {
        try validateDestination(appointment, overridingAvailability: overridingAvailability,
                                using: bookingValidation(in: db), in: db)
    }

    func validateSeriesDestinations(_ destinations: [Appointment], replacing ids: Set<UUID>,
                                    slots: [StandingSlot], in db: Database) throws {
        let validation = try bookingValidation(slots: slots, in: db)
        var placed: [Appointment] = []
        for appointment in destinations {
            try validateDestination(appointment, using: validation, added: placed, replacing: ids, in: db)
            placed.append(appointment)
        }
    }

    private func validateDestination(_ appointment: Appointment, overridingAvailability: Bool = false,
                                     using validation: BookingValidation, added: [Appointment] = [],
                                     replacing: Set<UUID> = [], in db: Database) throws {
        let time = appointment.time
        guard time.zone == timeZone else { throw ScheduleError.invalidTime }
        guard !validation.syncConflictTimes.contains(where: { $0.overlaps(time) }),
              !overlapsStandingHold(time, using: validation) else { throw BookingError.unresolvedConflict }
        if let group = appointment.group, time.start >= now(), try GroupRecords.isDisbanded(group.id, in: db) {
            throw ScheduleError.standingVisitUnavailable
        }
        for id in appointment.participantIDs {
            if validation.disputedProfiles.contains(id) { throw PracticeRevisionConflict.client(id) }
            let client = id == appointment.client.id ? appointment.client : try Self.client(withID: id, in: db)
            guard client.isActive(on: time.civilDate) else { throw ScheduleError.clientInactive }
        }
        guard !validation.blocks.contains(where: { $0.overlaps(time) }) else { throw ScheduleError.trainerBlocked }

        let storedConflict = validation.occupied.filter {
            $0.appointmentID != appointment.id && !replacing.contains($0.appointmentID) && $0.time.overlaps(time)
        }.min { $0.time.start < $1.time.start }
        let newConflict = added.filter { $0.time.overlaps(time) }.min { $0.time.start < $1.time.start }
        if let newConflict, storedConflict.map({ newConflict.time.start < $0.time.start }) ?? true {
            throw ScheduleError.overlap(client: newConflict.displayName)
        }
        if let storedConflict {
            throw ScheduleError.overlap(client: try storedConflict.group?.name ?? Self.client(withID: storedConflict.clientID, in: db).name)
        }
        guard !validation.absences.contains(where: { absence in
            appointment.participantIDs.contains { absence.overlaps(clientID: $0, time: time) }
        }) else {
            throw ScheduleError.outsideClientAvailability
        }
        if !overridingAvailability {
            for id in appointment.participantIDs {
                if let availability = validation.availability[id],
                   !StandingSchedule.fits(time, availabilityByWeekday: availability) {
                    throw ScheduleError.outsideClientAvailability
                }
            }
        }
        if let visit = validation.overlappingVisit(time, appointment.id) {
            throw ScheduleError.standingOverlap(client: visit.slot.displayName)
        }
    }

    private func overlapsStandingHold(_ time: AppointmentTime, using validation: BookingValidation) -> Bool {
        guard !validation.heldSeries.isEmpty else { return false }
        let calendar = StandingSlot.weekCalendar(in: time.zone)
        for slot in validation.slots {
            guard let cutoff = validation.heldSeries[slot.seriesID],
                  let latest = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: time.end)),
                  let prior = calendar.date(byAdding: .day, value: -1, to: calendar.startOfDay(for: time.start)) else { continue }
            if !validation.competingStandingSlots.contains(slot.id),
               [slot.endsBefore, slot.deletedOn].compactMap({ $0 }).contains(where: { $0 < cutoff }) { continue }
            var day = prior
            while day < latest {
                if let visit = slot.visit(on: day, includingEnded: true), visit.civilDate >= cutoff,
                   let candidate = visit.time, candidate.overlaps(time) { return true }
                guard let next = calendar.date(byAdding: .day, value: 1, to: day), next > day else { break }
                day = next
            }
        }
        return false
    }

    private var practiceCalendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return calendar
    }

    private func bookingDays(first: Date, last: Date) throws -> [Date] {
        let calendar = practiceCalendar
        let start = calendar.startOfDay(for: first)
        let end = calendar.startOfDay(for: last)
        guard let distance = calendar.dateComponents([.day], from: start, to: end).day,
              (0...6).contains(distance) else { throw BookingError.selectionExceedsSevenDays }
        return (0...distance).compactMap { calendar.date(byAdding: .day, value: $0, to: start) }
    }

    private func state(_ id: UUID, expectedHeads: Set<UUID>? = nil, in db: Database,
                       allowingConflict: Bool = false) throws -> BookingState {
        guard let current = try bookingStates(in: db).first(where: { $0.id == id }) else {
            throw ScheduleError.appointmentUnavailable
        }
        if let expectedHeads, expectedHeads != current.headIDs { throw BookingError.appointmentChanged }
        guard allowingConflict || current.phase != .conflict else { throw BookingError.unresolvedConflict }
        return current
    }

    func standingVisit(slotID: UUID, on day: Date, includingEnded: Bool = false, includingInactive: Bool = false,
                       in db: Database) throws -> StandingVisit {
        guard let slot = try standingSlots(in: db, includingInactive: includingInactive).first(where: { $0.id == slotID }),
              let visit = slot.visit(on: day, includingEnded: true) else {
            throw ScheduleError.standingVisitUnavailable
        }
        if !includingEnded, let cutoff = slot.endsBefore, visit.civilDate >= cutoff {
            // Keep the standing entry points usable for bookings that already exist.
            guard try bookingStates(in: db).contains(where: { $0.id == visit.id }) else {
                throw ScheduleError.standingVisitUnavailable
            }
        }
        return visit
    }

    func matchingStandingVisit(_ selected: StandingVisit, slots: [StandingSlot]? = nil, in db: Database) throws -> StandingVisit {
        let day = try AppointmentTime(civilDate: selected.civilDate, minuteOfDay: 720, zone: timeZone, duration: 1).start
        let slots = try slots ?? standingSlots(in: db)
        guard let slot = slots.first(where: { $0.id == selected.slot.id }),
              let visit = slot.visit(on: day), visit.id == selected.id, visit.time == selected.time,
              visit.slot.client.id == selected.slot.client.id, visit.slot.group?.roster == selected.slot.group?.roster,
              visit.slot.isActive(on: visit.civilDate) else { throw BookingError.appointmentChanged }
        return visit
    }

    private func standingAppointment(_ visit: StandingVisit, using validation: BookingValidation,
                                     added: [Appointment] = [], in db: Database) throws -> Appointment {
        guard let time = visit.time else { throw ScheduleError.invalidTime }
        if let group = visit.slot.group, try !GroupRecords.hasSettledRoster(group.id, in: db) {
            throw ScheduleError.standingVisitUnavailable
        }
        guard !validation.absences.contains(where: { $0.includes(visit) })
        else { throw ScheduleError.standingVisitUnavailable }
        let appointment = Appointment(id: visit.id, client: visit.slot.client, time: time, group: visit.slot.group?.roster)
        try validateDestination(appointment, using: validation, added: added, in: db)
        return appointment
    }

    func standingBookingPreview(_ visit: StandingVisit, using validation: BookingValidation,
                                        in db: Database) throws -> StandingBookingPreview {
        if let booking = validation.states[visit.id] {
            return StandingBookingPreview(visit: visit, issue: nil, booking: booking)
        }
        do {
            _ = try standingAppointment(visit, using: validation, in: db)
            return StandingBookingPreview(visit: visit, issue: nil, booking: nil)
        } catch let issue as ScheduleError {
            return StandingBookingPreview(visit: visit, issue: issue, booking: nil)
        }
    }

    func commit(_ visit: StandingVisit, requireSelectedTime: Bool = false, in db: Database) throws -> Appointment {
        try commit(visit, requireSelectedTime: requireSelectedTime, using: bookingValidation(in: db), in: db)
    }

    private func commit(_ visit: StandingVisit, requireSelectedTime: Bool, using validation: BookingValidation,
                        added: [Appointment] = [], in db: Database) throws -> Appointment {
        if let current = validation.states[visit.id] {
            guard let time = current.time else { throw ScheduleError.standingVisitUnavailable }
            if requireSelectedTime, time != visit.time || !current.overlappingBookingIDs.isEmpty {
                throw BookingError.appointmentChanged
            }
            return Appointment(id: visit.id, client: visit.slot.client, time: time, group: current.group)
        }
        let appointment = try standingAppointment(visit, using: validation, added: added, in: db)
        try appendBooking(appointment, kind: .create, occurrence: visit, in: db)
        return appointment
    }

    private func confirm(_ current: BookingState, in db: Database) throws {
        try setConfirmation(true, current: current, in: db)
    }

    private func setConfirmation(_ confirmed: Bool, current: BookingState, in db: Database) throws {
        guard current.overlappingBookingIDs.isEmpty else { throw BookingError.unresolvedConflict }
        guard let time = current.time else { throw ScheduleError.appointmentUnavailable }
        guard confirmed != (current.phase == .confirmed) else { return }
        let client = try Self.client(withID: current.clientID, in: db)
        try appendBooking(Appointment(id: current.id, client: client, time: time, group: current.group),
                          kind: confirmed ? .confirm : .unconfirm,
                          after: confirmed ? current.headIDs : current.confirmationIDs,
                          inheriting: current.heads.first, in: db)
    }

    func cancellationReason(_ reason: String) throws -> String {
        let trimmed = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw BookingError.cancellationReasonRequired }
        return trimmed
    }

    func requireUnrecordedOutcome(_ appointmentID: UUID, ledger: LedgerSnapshot) throws {
        guard hasUnrecordedOutcome(appointmentID, ledger: ledger) else { throw BookingError.visitHasRecordedOutcome }
    }

    func hasUnrecordedOutcome(_ appointmentID: UUID, ledger: LedgerSnapshot) -> Bool {
        let outcome = ledger.outcomes[appointmentID]
        return outcome?.decision == nil && outcome?.needsResolution != true && !ledger.hasPendingOutcome(appointmentID) &&
              ledger.groupAttendance.reviews[appointmentID]?.blocksBookingEdit != true
    }

    @discardableResult
    func cancel(_ current: BookingState, reason: String, checkedLedger: LedgerSnapshot? = nil, observingSharedClear: Bool = false,
                publishIndependently: Bool = true, in db: Database) throws -> BookingOperation? {
        if current.phase == .cancelled { return nil }
        let ledger = try checkedLedger ?? ledgerSnapshot(db)
        if current.group != nil || ledger.groupAttendance.reviews[current.id]?.blocksBookingEdit == true {
            try requireUnrecordedOutcome(current.id, ledger: ledger)
        }
        guard let time = current.time else { throw BookingError.unresolvedConflict }
        let client = try Self.client(withID: current.clientID, in: db)
        return try appendBooking(Appointment(id: current.id, client: client, time: time, group: current.group), kind: .cancel,
                                 after: current.headIDs, inheriting: current.heads.first, reason: reason,
                                 observingSharedClear: observingSharedClear,
                                 publishIndependently: publishIndependently, in: db)
    }

    private func checkCrossDateMove(_ current: BookingState, to target: AppointmentTime,
                                    accepted: Bool, in db: Database) throws {
        guard let source = current.time else { return }
        let client = try Self.client(withID: current.clientID, in: db)
        try checkCrossDateMove(from: source.civilDate,
                               appointment: Appointment(id: current.id, client: client, time: target, group: current.group),
                               accepted: accepted, in: db)
    }

    private func checkCrossDateMove(from sourceDate: String, appointment: Appointment, accepted: Bool,
                                    in db: Database) throws {
        guard !accepted, sourceDate != appointment.time.civilDate else { return }
        let others = try otherStandingVisits(from: sourceDate, to: appointment, using: bookingValidation(in: db), in: db)
        if !others.isEmpty { throw BookingError.sameDayVisitNeedsReview }
    }

    func otherStandingVisits(from sourceDate: String, to target: Appointment, using validation: BookingValidation,
                             in db: Database) throws -> [BookingMovePreview.OtherVisit] {
        guard sourceDate != target.time.civilDate else { return [] }
        let participants = Set(target.participantIDs)
        var others: [BookingMovePreview.OtherVisit] = []

        func include(_ id: UUID, at time: AppointmentTime, roster: GroupRoster, booked: Bool) {
            let shared = roster.members.filter { participants.contains($0.id) }
            guard !shared.isEmpty else { return }
            others.append(.init(id: id, time: time, name: roster.name, sharedMembers: shared, isBooked: booked))
        }

        for visit in validation.schedule.visits(on: target.time.start, during: validation.absences) where visit.id != target.id {
            guard let time = visit.time else { continue }
            include(visit.id, at: time, roster: visit.slot.group?.roster ?? .solo(visit.slot.client), booked: false)
        }
        // Committing an occurrence removes its proposal. Use its saved time and roster from then on.
        for state in validation.states.values where state.id != target.id && state.canEdit {
            guard let time = state.time, time.civilDate == target.time.civilDate,
                  state.heads.first?.standingSlotID != nil else { continue }
            if let group = state.group {
                include(state.id, at: time, roster: group, booked: true)
            } else if participants.contains(state.clientID) {
                let client = try Self.client(withID: state.clientID, in: db)
                include(state.id, at: time, roster: .solo(client), booked: true)
            }
        }
        return others.sorted {
            if $0.time.start != $1.time.start { return $0.time.start < $1.time.start }
            return $0.id.uuidString < $1.id.uuidString
        }
    }
}
