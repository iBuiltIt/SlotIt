import Foundation
import GRDB
import SlotItDomain

public struct StandingRevisionPreview: Equatable, Sendable {
    public struct SavedVisit: Equatable, Identifiable, Sendable {
        public let id: UUID
        public let name: String
        public let times: [AppointmentTime]
    }

    public struct BookedChange: Equatable, Identifiable, Sendable {
        public var id: UUID { appointment.id }
        public let appointment: Appointment
        public let originalTime: AppointmentTime
        public let wasLocked: Bool

        fileprivate let predecessors: Set<UUID>
        fileprivate let confirmationIDs: Set<UUID>
        fileprivate let parent: BookingOperation
    }

    public let selected: StandingVisit
    public let previousTime: AppointmentTime?
    public let firstTime: AppointmentTime
    public var recurrence: StandingRecurrence { replacement.recurrence }
    public let name: String
    public let savedVisits: [SavedVisit]
    public let firstWeekAlreadyHandled: Bool
    public let movesBookedVisits: Bool
    public let bookedChanges: [BookedChange]

    fileprivate struct Cutoff: Equatable, Sendable {
        let slot: StandingSlot
        let civilDate: String
    }

    fileprivate let cutoffs: [Cutoff]
    fileprivate let endsBefore: String?
    fileprivate let owner: StandingSlot
    fileprivate let replacement: StandingSlot
}

enum StandingRevisions {
    static let migration = "standing-slot-revisions"

    static func migrate(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE standing_slot_revision (
                replacement_id TEXT PRIMARY KEY NOT NULL REFERENCES standing_slot(id),
                source_id TEXT NOT NULL REFERENCES standing_slot(id),
                series_id TEXT NOT NULL REFERENCES standing_slot(id),
                effective_date TEXT NOT NULL
            );
            CREATE TABLE standing_slot_revision_outbox (
                op_id TEXT PRIMARY KEY NOT NULL REFERENCES standing_slot_revision(replacement_id)
            );
            ALTER TABLE standing_slot_end ADD COLUMN revision_id TEXT REFERENCES standing_slot_revision(replacement_id);
            """)
    }
}

extension PracticeStore {
    public func editableStandingOccurrence(for appointment: Appointment) throws -> StandingVisit? {
        try db.read { db in
            guard let booking = try bookingStates(in: db).first(where: { $0.id == appointment.id }),
                  booking.canEdit, booking.time == appointment.time, let original = booking.heads.first,
                  let slotID = original.standingSlotID, let date = original.occurrenceDate else { return nil }
            let slots = try standingSlots(in: db)
            guard !slots.contains(where: { $0.keptAppointmentID == booking.id }) else { return nil }
            guard let source = slots.first(where: { $0.id == slotID }) else { return nil }
            let cycle = source.cycleIndex(on: try standingDay(date))
            return slots.lazy.filter { $0.seriesID == source.seriesID }.compactMap { slot in
                slot.occurrence(inCycle: cycle).flatMap { slot.visit(on: $0) }
            }.first { $0.id == booking.id && $0.time != nil }
        }
    }

    public func previewStandingRevision(from selected: StandingVisit, startingAt time: AppointmentTime,
                                        recurrence: StandingRecurrence? = nil,
                                        movingBookedVisits: Bool = false)
        throws -> StandingRevisionPreview {
        try db.read {
            try standingRevision(from: selected, startingAt: time, recurrence: recurrence,
                                 movingBookedVisits: movingBookedVisits, slots: standingSlots(in: $0), in: $0)
        }
    }

    public func saveStandingRevision(_ preview: StandingRevisionPreview, id: UUID,
                                     capture: ((StandingEditReceipt) -> Void)? = nil) throws -> [StandingSlot] {
        try writeStandingEdit(capture) { db, capture in
            let slots = try standingSlots(in: db)
            if slots.contains(where: { $0.id == id }) {
                let time = preview.firstTime
                guard time.zone == timeZone, try Bool.fetchOne(db, sql: """
                    SELECT EXISTS (
                        SELECT 1 FROM standing_slot saved JOIN standing_slot_revision edit ON edit.replacement_id = saved.id
                        WHERE saved.id = ? AND edit.source_id = ? AND edit.effective_date = ?
                          AND saved.first_date = ? AND saved.minute_of_day = ? AND saved.duration = ? AND saved.recurrence = ?
                    )
                    """, arguments: [id, preview.selected.slot.id, preview.selected.civilDate, time.civilDate,
                                      time.minuteOfDay, time.duration, preview.recurrence.rawValue]) == true
                else { throw BookingError.appointmentChanged }
                return slots
            }
            guard try standingRevision(from: preview.selected, startingAt: preview.firstTime,
                                       recurrence: preview.recurrence,
                                       movingBookedVisits: preview.movesBookedVisits, slots: slots, in: db) == preview,
                  let source = preview.cutoffs.first(where: { $0.slot.id == preview.selected.slot.id })?.slot else {
                throw BookingError.appointmentChanged
            }
            let moves = preview.bookedChanges.filter { $0.originalTime != $0.appointment.time }
            let before = try standingEditBefore(seriesID: source.seriesID, bookings: Set(moves.map(\.id)),
                                                capture: capture, in: db)
            // A transferred solo schedule keeps its dated ownership handover.
            let owner = preview.owner
            let groupID = owner.groupStartsOn == nil ? owner.group?.id : nil
            let time = preview.firstTime
            try db.execute(sql: """
                INSERT INTO standing_slot (id, client_id, first_date, minute_of_day, duration, group_id, recurrence)
                VALUES (?, ?, ?, ?, ?, ?, ?)
                """, arguments: [id, source.client.id, time.civilDate, time.minuteOfDay, time.duration, groupID,
                                  preview.recurrence.rawValue])
            try db.execute(sql: """
                INSERT INTO client_group_schedule_handover
                SELECT ?, revision_id, effective_date FROM client_group_schedule_handover WHERE standing_id = ?
                """, arguments: [id, owner.id])
            try db.execute(sql: """
                INSERT INTO standing_slot_revision (replacement_id, source_id, series_id, effective_date, first_cycle_index)
                VALUES (?, ?, ?, ?, ?)
                """, arguments: [id, source.id, source.seriesID, preview.selected.civilDate,
                                  preview.replacement.series?.firstCycleIndex])
            for cutoff in preview.cutoffs {
                try appendStandingEnd(cutoff.slot.id, before: cutoff.civilDate, revisionID: id, in: db)
            }
            var bookingChanges: [BookingOperation] = []
            for change in moves {
                try appendBooking(change.appointment, kind: .move, after: change.predecessors,
                                  inheriting: change.parent, reason: "Repeating schedule changed", in: db)
                let history = try BookingRecords.operations(in: db, appointmentID: change.id)
                guard let saved = history.first(where: {
                    $0.kind == .move && $0.predecessors == change.predecessors && $0.time == change.appointment.time
                }) else { throw BookingError.invalidOperation }
                bookingChanges.append(saved)
            }
            if let endsBefore = preview.endsBefore {
                try appendStandingEnd(id, before: endsBefore, revisionID: id, in: db)
            }
            try db.execute(sql: "INSERT INTO standing_slot_revision_outbox VALUES (?)", arguments: [id])
            try PracticeStandingCommandSync.enrollReplacement(id, seriesID: source.seriesID, bookingChanges: bookingChanges,
                                                              zone: timeZone, in: db)
            try captureStandingEdit(seriesID: source.seriesID, effects: [id], before: before, capture: capture, in: db)
            return try standingSlots(in: db)
        }
    }

    public func endStandingSlot(from selected: StandingVisit) throws -> StandingSlot {
        let slots = try endStandingSchedule(from: selected)
        guard let ended = slots.first(where: { $0.id == selected.slot.id }) else { throw BookingError.appointmentChanged }
        return ended
    }

    public func endStandingSchedule(from selected: StandingVisit,
                                    capture: ((StandingEditReceipt) -> Void)? = nil) throws -> [StandingSlot] {
        let day = try standingDay(selected.civilDate)
        return try writeStandingEdit(capture) { db, capture in
            let slots = try standingSlots(in: db)
            // A standalone end is retryable. A cutoff created by an edit is a stale action.
            let suppressed = try PracticeStandingCommandProjection(zone: timeZone, in: db).suppressedJSON
            if try Bool.fetchOne(db, sql: """
                SELECT EXISTS (SELECT 1 FROM standing_slot_end
                WHERE standing_id = ? AND effective_date = ? AND revision_id IS NULL
                  AND id NOT IN (SELECT effect_id FROM inactive_standing_effect)
                  AND \(PracticeStandingCommandProjection.normalizedID("id")) NOT IN (SELECT value FROM json_each(?)))
                """, arguments: [selected.slot.id, selected.civilDate, suppressed]) == true {
                return slots
            }
            let slot = try revalidateStandingSelection(selected, on: day, in: slots)
            let before = try standingEditBefore(seriesID: slot.seriesID, capture: capture, in: db)
            var effects: [UUID] = []
            for cutoff in standingCutoffs(for: slot, from: day, in: slots) {
                let id = UUID()
                try appendStandingEnd(cutoff.slot.id, before: cutoff.civilDate, id: id, in: db)
                effects.append(id)
            }
            try PracticeStandingCommandSync.enrollEnd(seriesID: slot.seriesID, effects: effects, zone: timeZone, in: db)
            try captureStandingEdit(seriesID: slot.seriesID, effects: effects, before: before, capture: capture, in: db)
            return try standingSlots(in: db)
        }
    }

    private func standingRevision(from selected: StandingVisit, startingAt time: AppointmentTime,
                                  recurrence: StandingRecurrence?, movingBookedVisits: Bool,
                                  slots: [StandingSlot], in db: Database) throws -> StandingRevisionPreview {
        let selectedDay = try standingDay(selected.civilDate)
        let source = try revalidateStandingSelection(selected, on: selectedDay, in: slots)
        let calendar = StandingSlot.weekCalendar(in: timeZone)
        let weekStart = StandingSlot.date(for: 2, inWeekOf: selectedDay, calendar: calendar)
        guard let targetWeek = calendar.dateInterval(of: .weekOfYear, for: time.start),
              time.zone == timeZone,
              movingBookedVisits || time.duration == source.firstTime.duration else {
            throw ScheduleError.invalidTime
        }
        let earliest = switch source.recurrence {
        case .daily, .weekdays, .weekends, .customWeekly: selectedDay
        case .weekly, .everyOtherWeek: weekStart
        case .monthlyDate, .monthlyWeekday, .everyThreeMonths, .everySixMonths:
            calendar.dateInterval(of: .month, for: selectedDay)?.start ?? selectedDay
        case .yearly: calendar.dateInterval(of: .year, for: selectedDay)?.start ?? selectedDay
        }
        let previous = slots.lazy.filter { $0.seriesID == source.seriesID }.compactMap { slot in
            slot.previousOccurrence(before: selectedDay).flatMap { slot.visit(on: $0) }
        }.max { $0.civilDate < $1.civilDate }
        guard time.civilDate >= AppointmentTime.dayKey(earliest, in: calendar),
              previous.map({ $0.civilDate < time.civilDate }) != false else {
            throw BookingError.standingRevisionDate
        }
        let cutoffs = standingCutoffs(for: source, from: selectedDay, in: slots)
        let owner = cutoffs.map(\.slot).max { $0.firstTime.start < $1.firstTime.start } ?? source
        if let group = owner.group, try GroupRecords.isDisbanded(group.id, in: db) {
            throw BookingError.appointmentChanged
        }
        let series = source.seriesForRevision(from: selectedDay)
        let recurrence = recurrence ?? source.recurrence
        guard recurrence.acceptsFirstDate(time.start, calendar: calendar) else { throw ScheduleError.invalidTime }
        let unbounded = StandingSlot(id: source.id, client: source.client, firstTime: time, group: owner.group,
                                     groupStartsOn: owner.groupStartsOn, series: series, recurrence: recurrence)
        let endsBefore = try owner.endsBefore.flatMap { end in
            let day = try standingDay(end)
            let previous = owner.previousOccurrence(before: day)
            let lastCycle = previous.map { owner.cycleIndex(on: $0) } ?? (owner.cycleIndex(on: day) - 1)
            return ((lastCycle + 1)...(lastCycle + 9)).lazy.compactMap { unbounded.occurrence(inCycle: $0) }
                .first.map { AppointmentTime.dayKey($0, in: calendar) }
                ?? end
        }
        guard endsBefore.map({ time.civilDate < $0 }) != false else { throw BookingError.standingRevisionDate }
        let replacement = StandingSlot(id: source.id, client: source.client, firstTime: time, group: owner.group,
                                       groupStartsOn: owner.groupStartsOn, endsBefore: endsBefore, series: series,
                                       recurrence: recurrence)
        guard let firstVisit = replacement.visit(on: time.start), firstVisit.slot.isActive(on: firstVisit.civilDate)
        else { throw ScheduleError.clientInactive }

        let participants = Set(firstVisit.slot.participantIDs + selected.slot.participantIDs)
        let bookings = try bookingStates(in: db)
        let savedVisits: [StandingRevisionPreview.SavedVisit] = try movingBookedVisits ? [] : bookings.compactMap { state in
            let people = state.group?.members.map(\.id) ?? [state.clientID]
            let times = state.occupiedTimes
            guard !times.isEmpty, state.id == firstVisit.id ||
                (!participants.isDisjoint(with: people) && times.contains { targetWeek.contains($0.start) })
            else { return nil }
            let name = try state.group?.name ?? Self.client(withID: state.clientID, in: db).name
            return .init(id: state.id, name: name, times: times)
        }
        let bookedChanges = try movingBookedVisits ? bookedRevisionChanges(slots: slots, cutoffs: cutoffs,
            source: source, selectedDay: selectedDay, replacement: replacement,
            bookings: bookings, in: db) : []
        guard recurrence != source.recurrence || time != selected.time ||
                bookedChanges.contains(where: { $0.originalTime != $0.appointment.time }) else {
            throw BookingError.standingRevisionUnchanged
        }
        return StandingRevisionPreview(selected: selected, previousTime: previous?.time, firstTime: time,
                                       name: firstVisit.slot.displayName,
                                       savedVisits: savedVisits.sorted {
                                           ($0.times[0].start, $0.id.uuidString) < ($1.times[0].start, $1.id.uuidString)
                                       },
                                       firstWeekAlreadyHandled: bookings.contains { $0.id == firstVisit.id },
                                       movesBookedVisits: movingBookedVisits, bookedChanges: bookedChanges,
                                       cutoffs: cutoffs, endsBefore: endsBefore, owner: owner, replacement: replacement)
    }

    private func bookedRevisionChanges(slots: [StandingSlot], cutoffs: [StandingRevisionPreview.Cutoff], source: StandingSlot,
                                       selectedDay: Date, replacement: StandingSlot,
                                       bookings: [BookingState], in db: Database) throws -> [StandingRevisionPreview.BookedChange] {
        let seriesSlots = Dictionary(uniqueKeysWithValues: slots.filter { $0.seriesID == source.seriesID }.map { ($0.id, $0) })
        let firstCycle = source.cycleIndex(on: selectedDay)
        let ledger = try ledgerSnapshot(db)
        let currentTime = now()
        let changes: [StandingRevisionPreview.BookedChange] = try bookings.compactMap { booking in
            guard booking.occupiedTimes.contains(where: { $0.end > currentTime }),
                  let parent = booking.heads.first, let slotID = parent.standingSlotID, let segment = seriesSlots[slotID],
                  let date = parent.occurrenceDate else { return nil }
            let cycle = segment.cycleIndex(on: try standingDay(date))
            guard cycle >= firstCycle else { return nil }
            guard booking.overlappingBookingIDs.isEmpty, booking.canEdit, let original = booking.time
            else { throw BookingError.unresolvedConflict }
            guard let destinationDay = replacement.occurrence(inCycle: cycle),
                  let occurrence = replacement.visit(on: destinationDay), occurrence.id == booking.id,
                  let target = occurrence.time else { throw BookingError.standingRevisionMissingDate }
            if original != target {
                guard target.end > currentTime else { throw BookingError.standingRevisionDate }
                try requireUnrecordedOutcome(booking.id, ledger: ledger)
            }
            let client = try Self.client(withID: booking.clientID, in: db)
            return .init(appointment: Appointment(id: booking.id, client: client, time: target, group: booking.group),
                         originalTime: original, wasLocked: booking.phase == .confirmed, predecessors: booking.headIDs,
                         confirmationIDs: booking.confirmationIDs, parent: parent)
        }.sorted { ($0.originalTime.start, $0.id.uuidString) < ($1.originalTime.start, $1.id.uuidString) }
        let endDates = Dictionary(uniqueKeysWithValues: cutoffs.map { ($0.slot.id, $0.civilDate) })
        let revisedSlots = slots.map { slot in
            guard let end = endDates[slot.id] else { return slot }
            return StandingSlot(id: slot.id, client: slot.client, firstTime: slot.firstTime, group: slot.group,
                                groupStartsOn: slot.groupStartsOn, endsBefore: end,
                                series: slot.series, deletedOn: slot.deletedOn, recurrence: slot.recurrence)
        } + [replacement]
        let moves = changes.filter { $0.originalTime != $0.appointment.time }
        var destinations = moves.map(\.appointment)
        if let firstVisit = firstUpcomingRepeat(in: replacement, now: currentTime), let time = firstVisit.time,
           !bookings.contains(where: { $0.id == firstVisit.id }) {
            destinations.append(Appointment(id: firstVisit.id, client: firstVisit.slot.client, time: time,
                                            group: firstVisit.slot.group?.roster))
        }
        try validateSeriesDestinations(destinations, replacing: Set(moves.map(\.id)), slots: revisedSlots, in: db)
        return changes
    }

    private func firstUpcomingRepeat(in slot: StandingSlot, now: Date) -> StandingVisit? {
        let calendar = StandingSlot.weekCalendar(in: timeZone)
        guard let day = slot.nextOccurrence(onOrAfter: now), let visit = slot.visit(on: day) else { return nil }
        guard let time = visit.time, time.end <= now else { return visit }
        guard let nextDay = calendar.date(byAdding: .day, value: 1, to: day),
              let next = slot.nextOccurrence(onOrAfter: nextDay) else { return nil }
        return slot.visit(on: next)
    }

    private func standingDay(_ date: String) throws -> Date {
        try AppointmentTime(civilDate: date, minuteOfDay: 720, zone: timeZone, duration: 1).start
    }

    func revalidateStandingSelection(_ selected: StandingVisit, on day: Date, in slots: [StandingSlot])
        throws -> StandingSlot {
        guard let slot = slots.first(where: { $0.id == selected.slot.id }), slot.deletedOn == nil,
              let visit = slot.visit(on: day), visit.id == selected.id, visit.time == selected.time,
              visit.slot.group?.roster == selected.slot.group?.roster,
              visit.slot.isActive(on: visit.civilDate) else { throw BookingError.appointmentChanged }
        return slot
    }

    private func standingCutoffs(for source: StandingSlot, from day: Date, in slots: [StandingSlot])
        -> [StandingRevisionPreview.Cutoff] {
        let calendar = StandingSlot.weekCalendar(in: timeZone)
        let cycle = source.cycleIndex(on: day)
        return slots.compactMap { slot in
            guard slot.seriesID == source.seriesID, let occurrence = slot.nextOccurrence(atOrAfterCycle: cycle)
            else { return nil }
            return .init(slot: slot, civilDate: AppointmentTime.dayKey(occurrence, in: calendar))
        }
    }

    func appendStandingEnd(_ slotID: UUID, before date: String, id: UUID = UUID(),
                           revisionID: UUID? = nil, publishIndependently: Bool = true,
                           keeping appointmentID: UUID? = nil, in db: Database) throws {
        try db.execute(sql: """
            INSERT INTO standing_slot_end (id, standing_id, effective_date, revision_id, kept_appointment_id)
            VALUES (?, ?, ?, ?, ?)
            """, arguments: [id, slotID, date, revisionID, appointmentID])
        if revisionID == nil && publishIndependently {
            try db.execute(sql: "INSERT INTO standing_slot_end_outbox VALUES (?)", arguments: [id])
        }
    }
}
