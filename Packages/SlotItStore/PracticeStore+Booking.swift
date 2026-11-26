import Foundation
import GRDB
import SlotItDomain

public struct StandingBookingPreview: Sendable {
    public let visit: StandingVisit
    public let issue: ScheduleError?
}

public struct BookingMovePreview: Equatable, Sendable {
    public struct Change: Equatable, Sendable {
        public let appointment: Appointment
        public let originalTime: AppointmentTime
        fileprivate let expectedHeads: Set<UUID>
    }

    public let changes: [Change]
}

extension PracticeStore {
    public func bookingStates() throws -> [BookingState] {
        try db.read { try bookingStates(in: $0) }
    }

    public func bookingHistory(appointmentID: UUID) throws -> [BookingOperation] {
        try db.read { try BookingRecords.operations(in: $0, appointmentID: appointmentID) }
    }

    public func previewStandingBookings(firstDate: Date, lastDate: Date) throws -> [StandingBookingPreview] {
        let days = try bookingDays(first: firstDate, last: lastDate)
        return try db.read { db in
            let validation = try bookingValidation(in: db)
            return try days.flatMap { day in
                try validation.slots.compactMap { slot in
                    guard let visit = slot.visit(on: day), validation.states[visit.id] == nil else { return nil }
                    do {
                        _ = try standingAppointment(visit, using: validation, in: db)
                        return StandingBookingPreview(visit: visit, issue: nil)
                    } catch let error as ScheduleError {
                        return StandingBookingPreview(visit: visit, issue: error)
                    }
                }
            }
        }
    }

    public func bookStandingVisits(_ selection: [StandingVisit]) throws -> [Appointment] {
        guard let first = selection.map(\.civilDate).min(), let last = selection.map(\.civilDate).max() else {
            return []
        }
        let firstDay = try AppointmentTime(civilDate: first, minuteOfDay: 720, zone: timeZone, duration: 1).start
        let lastDay = try AppointmentTime(civilDate: last, minuteOfDay: 720, zone: timeZone, duration: 1).start
        _ = try bookingDays(first: firstDay, last: lastDay)
        guard Set(selection.map(\.id)).count == selection.count else { throw BookingError.invalidOperation }
        return try db.write { db in
            let validation = try bookingValidation(in: db)
            let slots = Dictionary(uniqueKeysWithValues: validation.slots.map { ($0.id, $0) })
            var added: [Appointment] = []
            return try selection.map { selected in
                let day = try AppointmentTime(civilDate: selected.civilDate, minuteOfDay: 720,
                                              zone: timeZone, duration: 1).start
                guard let visit = slots[selected.slot.id]?.visit(on: day) else {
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
                if current.group != nil { try requireUnrecordedOutcome(current.id, ledger: ledgerSnapshot(db)) }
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

    public func previewBookingMove(appointmentID: UUID, to time: AppointmentTime) throws -> BookingMovePreview {
        try db.read { try bookingMovePreview(appointmentID: appointmentID, to: time, in: $0) }
    }

    public func saveBookingMove(_ preview: BookingMovePreview) throws -> [Appointment] {
        guard let selected = preview.changes.first else { throw BookingError.invalidOperation }
        return try db.write { db in
            let current = try bookingMovePreview(appointmentID: selected.appointment.id,
                                                 to: selected.appointment.time, in: db)
            guard current == preview else { throw BookingError.appointmentChanged }
            let states = Dictionary(uniqueKeysWithValues: try bookingStates(in: db).map { ($0.id, $0) })
            for change in current.changes.reversed() where change.originalTime != change.appointment.time {
                try appendBooking(change.appointment, kind: .move, after: change.expectedHeads,
                                  inheriting: states[change.appointment.id]?.heads.first, in: db)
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

    public func setBookingConfirmation(_ confirmed: Bool, for appointment: Appointment) throws {
        try db.write { db in
            let current = try state(appointment.id, in: db)
            guard current.time == appointment.time, current.clientID == appointment.client.id, current.group == appointment.group else {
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

    public func cancel(appointmentID: UUID, reason: String, expectedHeads: Set<UUID>? = nil) throws {
        let reason = try cancellationReason(reason)
        try db.write { db in
            let current = try state(appointmentID, expectedHeads: expectedHeads, in: db)
            try cancel(current, reason: reason, in: db)
        }
    }

    public func cancelUnrecordedBooking(_ appointment: Appointment, expectedRevisionIDs: Set<UUID>,
                                        reason: String) throws {
        let reason = try cancellationReason(reason)
        try db.write { db in
            let current = try state(appointment.id, in: db)
            guard current.canEdit, current.time == appointment.time, current.clientID == appointment.client.id,
                  current.group == appointment.group, current.headIDs.union(current.confirmationIDs) == expectedRevisionIDs else {
                throw BookingError.appointmentChanged
            }
            try requireUnrecordedOutcome(appointment.id, ledger: ledgerSnapshot(db))
            try cancel(current, reason: reason, in: db)
        }
    }

    public func cancelStandingVisit(slotID: UUID, on day: Date, reason: String,
                                    expectedProposal: StandingVisit? = nil) throws {
        let reason = try cancellationReason(reason)
        try db.write { db in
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
                guard let time = visit.time else { throw ScheduleError.invalidTime }
                // Cancelling a proposed visit claims no time, even if its usual slot is unavailable.
                let appointment = Appointment(id: visit.id, client: visit.slot.client, time: time, group: visit.slot.group?.roster)
                try appendBooking(appointment, kind: .cancel, occurrence: visit, reason: reason, in: db)
            }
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
            let cancelled = selected.isCancelled
            if !cancelled { try validateDestination(appointment, in: db) }
            try appendBooking(appointment, kind: cancelled ? .resolveCancellation : .resolve, after: expectedHeads,
                              inheriting: selected, reason: selected.reason, chosenOperationID: selected.id, in: db)
        }
    }

    /// Replays accepted operation fixtures through the product store without adding local outbox work.
    public func replayBookingOperations(_ operations: [BookingOperation]) throws {
        try db.write { db in
            let existing = try BookingRecords.operations(in: db)
            var byID = Dictionary(uniqueKeysWithValues: existing.map { ($0.id, $0) })
            var identities = Dictionary(grouping: existing, by: \.appointmentID).compactMapValues(\.first)
            var incoming: [BookingOperation] = []
            for operation in operations {
                if let saved = byID[operation.id] {
                    guard saved == operation else { throw BookingError.invalidOperation }
                    continue
                }
                try validateIdentity(operation, matching: identities[operation.appointmentID], in: db)
                byID[operation.id] = operation
                identities[operation.appointmentID] = operation
                incoming.append(operation)
            }
            let children = Dictionary(grouping: byID.values.flatMap { operation in
                operation.predecessors.map { (id: $0, child: operation) }
            }, by: \.id)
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
                try validateEffect(operation, parents: parents)
                for child in children[operation.id, default: []] {
                    try validateEffect(child.child, parents: child.child.predecessors.compactMap { byID[$0] })
                }
                try BookingRecords.append(operation, pendingUpload: false, in: db)
            }
        }
    }

    private func acceptsParent(_ parent: BookingOperation, for child: BookingOperation) -> Bool {
        guard parent.appointmentID == child.appointmentID else { return false }
        if child.kind == .unconfirm {
            return parent.kind == .confirm && parent.time == child.time && parent.group == child.group
        }
        return !parent.kind.isConfirmationChange
    }

    private func validateEffect(_ operation: BookingOperation, parents: [BookingOperation]) throws {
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
        case .resolve, .resolveCancellation:
            valid = parents.count > 1 && parents.contains {
                $0.id == operation.chosenOperationID && $0.time == operation.time &&
                $0.isCancelled == operation.isCancelled && $0.reason == operation.reason && $0.group == operation.group
            }
        case .create:
            valid = false
        }
        guard valid else { throw BookingError.invalidOperation }
    }

    private func validateIdentity(_ operation: BookingOperation, matching existing: BookingOperation?,
                                  in db: Database) throws {
        guard operation.time.zone == timeZone, operation.recordedAt.timeIntervalSince1970.isFinite,
              (operation.standingSlotID == nil) == (operation.occurrenceDate == nil),
              operation.kind == .create ? operation.predecessors.isEmpty :
                (!operation.predecessors.isEmpty || (operation.kind == .cancel && operation.standingSlotID != nil))
        else { throw BookingError.invalidOperation }
        let isResolution = operation.kind == .resolve || operation.kind == .resolveCancellation
        guard isResolution == (operation.chosenOperationID != nil),
              operation.chosenOperationID.map(operation.predecessors.contains) ?? true
        else { throw BookingError.invalidOperation }
        if operation.isCancelled { _ = try cancellationReason(operation.reason ?? "") }
        if let existing {
            guard operation.clientID == existing.clientID,
                  operation.standingSlotID == existing.standingSlotID, operation.occurrenceDate == existing.occurrenceDate
            else { throw BookingError.invalidOperation }
        }
        if operation.group != nil, operation.standingSlotID == nil { throw BookingError.invalidOperation }
        if let slotID = operation.standingSlotID, let date = operation.occurrenceDate {
            let day = try AppointmentTime(civilDate: date, minuteOfDay: 720, zone: timeZone, duration: 1).start
            let visit = try standingVisit(slotID: slotID, on: day, in: db)
            // A transferred occurrence can still have solo booking history.
            let isHandedOver = visit.slot.groupStartsOn != nil
            let matchesExistingGroup = existing.map { $0.group?.id == operation.group?.id } ?? true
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
        try BookingSchedule.project(BookingRecords.operations(in: db))
    }

    func standingSchedule(slots: [StandingSlot], states: [BookingState]? = nil, in db: Database) throws -> StandingSchedule {
        try StandingSchedule(slots: slots, bookings: [],
                             trainerBlocks: TrainerBlockRecords.active(in: db, zone: timeZone),
                             practiceHours: PracticeDataRecords.hours(in: db),
                             bookingStates: states ?? bookingStates(in: db))
    }

    func appendBooking(_ appointment: Appointment, kind: BookingOperation.Kind, after predecessors: Set<UUID> = [],
                       occurrence: StandingVisit? = nil, inheriting parent: BookingOperation? = nil,
                       reason: String? = nil, chosenOperationID: UUID? = nil, in db: Database) throws {
        let operation = BookingOperation(
            appointmentID: appointment.id, clientID: appointment.client.id, kind: kind, time: appointment.time,
            predecessors: predecessors, standingSlotID: occurrence?.slot.id ?? parent?.standingSlotID,
            occurrenceDate: occurrence?.civilDate ?? parent?.occurrenceDate, reason: reason,
            chosenOperationID: chosenOperationID, recordedAt: now(),
            group: parent?.group ?? appointment.group
        )
        try BookingRecords.append(operation, pendingUpload: true, in: db)
    }

    private struct BookingValidation {
        let slots: [StandingSlot]
        let states: [UUID: BookingState]
        let occupied: [(clientID: UUID, group: GroupRoster?, appointmentID: UUID, time: AppointmentTime)]
        let blocks: [TrainerBlock]
        let hours: PracticeHours
        let availability: [UUID: [Int: WeeklyAvailability]]
        let absences: [ClientAbsence]
        let schedule: StandingSchedule
    }

    private func bookingValidation(in db: Database) throws -> BookingValidation {
        let slots = try standingSlots(in: db)
        let states = try bookingStates(in: db)
        let blocks = try TrainerBlockRecords.active(in: db, zone: timeZone)
        let hours = try PracticeDataRecords.hours(in: db)
        let records = try ClientScheduleRecords(in: db, zone: timeZone)
        return BookingValidation(
            slots: slots, states: Dictionary(uniqueKeysWithValues: states.map { ($0.id, $0) }),
            occupied: states.flatMap { state in state.occupiedTimes.map { (state.clientID, state.group, state.id, $0) } },
            blocks: blocks, hours: hours, availability: records.availability, absences: records.absences.values.map(\.absence),
            schedule: StandingSchedule(slots: slots, bookings: [], trainerBlocks: blocks, practiceHours: hours,
                                       bookingStates: states)
        )
    }

    private func bookingMovePreview(appointmentID: UUID, to time: AppointmentTime, in db: Database) throws
        -> BookingMovePreview {
        let validation = try bookingValidation(in: db)
        guard let selected = validation.states[appointmentID] else { throw ScheduleError.appointmentUnavailable }
        if selected.phase == .confirmed { throw BookingError.confirmedVisitLocked }
        guard selected.phase != .conflict, selected.overlappingBookingIDs.isEmpty else { throw BookingError.unresolvedConflict }
        guard let original = selected.time, selected.phase == .scheduled else { throw ScheduleError.appointmentUnavailable }
        let client = try Self.client(withID: selected.clientID, in: db)
        let target = Appointment(id: selected.id, client: client, time: time, group: selected.group)
        let first = BookingMovePreview.Change(appointment: target, originalTime: original, expectedHeads: selected.headIDs)
        guard time != original else { return BookingMovePreview(changes: [first]) }

        var changes = [first]
        if original.civilDate == time.civilDate, original.duration == time.duration {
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
        try checkCrossDateMove(selected, to: time, accepted: false, in: db)
        return BookingMovePreview(changes: changes)
    }

    func validateDestination(_ appointment: Appointment, overridingAvailability: Bool = false, in db: Database) throws {
        try validateDestination(appointment, overridingAvailability: overridingAvailability,
                                using: bookingValidation(in: db), in: db)
    }

    private func validateDestination(_ appointment: Appointment, overridingAvailability: Bool = false,
                                     using validation: BookingValidation, added: [Appointment] = [],
                                     replacing: Set<UUID> = [], in db: Database) throws {
        let time = appointment.time
        guard time.zone == timeZone else { throw ScheduleError.invalidTime }
        for id in appointment.participantIDs {
            let client = id == appointment.client.id ? appointment.client : try Self.client(withID: id, in: db)
            guard client.isActive(on: time.civilDate) else { throw ScheduleError.clientInactive }
        }
        guard !validation.blocks.contains(where: { $0.overlaps(time) }) else { throw ScheduleError.trainerBlocked }
        guard validation.hours.allows(time) else { throw ScheduleError.outsidePracticeHours }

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
        let weekday = practiceCalendar.component(.weekday, from: time.start)
        if !overridingAvailability {
            for id in appointment.participantIDs {
                if let availability = validation.availability[id]?[weekday],
                   !StandingSchedule.fits(time, within: availability.window) {
                    throw ScheduleError.outsideClientAvailability
                }
            }
        }
        if let visit = validation.schedule.overlappingVisit(at: time, excluding: appointment.id, during: validation.absences) {
            throw ScheduleError.standingOverlap(client: visit.slot.displayName)
        }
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

    func standingVisit(slotID: UUID, on day: Date, in db: Database) throws -> StandingVisit {
        guard let visit = try standingSlots(in: db).first(where: { $0.id == slotID })?.visit(on: day) else {
            throw ScheduleError.standingVisitUnavailable
        }
        return visit
    }

    private func standingAppointment(_ visit: StandingVisit, using validation: BookingValidation,
                                     added: [Appointment] = [], in db: Database) throws -> Appointment {
        guard let time = visit.time else { throw ScheduleError.invalidTime }
        guard !validation.absences.contains(where: { $0.includes(visit) })
        else { throw ScheduleError.standingVisitUnavailable }
        let appointment = Appointment(id: visit.id, client: visit.slot.client, time: time, group: visit.slot.group?.roster)
        try validateDestination(appointment, using: validation, added: added, in: db)
        return appointment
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

    private func requireUnrecordedOutcome(_ appointmentID: UUID, ledger: LedgerSnapshot) throws {
        let outcome = ledger.outcomes[appointmentID]
        guard outcome?.decision == nil, outcome?.needsResolution != true, !ledger.hasPendingOutcome(appointmentID),
              ledger.groupAttendance.reviews[appointmentID]?.blocksBookingEdit != true
        else { throw BookingError.visitHasRecordedOutcome }
    }

    func cancel(_ current: BookingState, reason: String, in db: Database) throws {
        if current.phase == .cancelled { return }
        if current.group != nil { try requireUnrecordedOutcome(current.id, ledger: ledgerSnapshot(db)) }
        guard let time = current.time else { throw BookingError.unresolvedConflict }
        let client = try Self.client(withID: current.clientID, in: db)
        try appendBooking(Appointment(id: current.id, client: client, time: time, group: current.group), kind: .cancel,
                          after: current.headIDs, inheriting: current.heads.first, reason: reason, in: db)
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
        let schedule = try standingSchedule(slots: standingSlots(in: db), in: db)
        let absences = try ClientScheduleRecords(in: db, zone: timeZone).absences.values.map(\.absence)
        let participants = Set(appointment.participantIDs)
        if schedule.visits(on: appointment.time.start, during: absences).contains(where: {
            $0.id != appointment.id && !participants.isDisjoint(with: $0.slot.participantIDs)
        }) {
            throw BookingError.sameDayVisitNeedsReview
        }
    }
}
