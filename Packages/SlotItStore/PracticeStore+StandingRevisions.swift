import Foundation
import GRDB
import SlotItDomain

public struct StandingRevisionPreview: Equatable, Sendable {
    public struct SavedVisit: Equatable, Identifiable, Sendable {
        public let id: UUID
        public let name: String
        public let times: [AppointmentTime]
    }

    public let selected: StandingVisit
    public let previousTime: AppointmentTime?
    public let firstTime: AppointmentTime
    public let name: String
    public let savedVisits: [SavedVisit]
    public let firstWeekAlreadyHandled: Bool

    fileprivate let affectedSlots: [StandingSlot]
    fileprivate let endsBefore: String?
    fileprivate let owner: StandingSlot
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
    public func previewStandingRevision(from selected: StandingVisit, startingAt time: AppointmentTime)
        throws -> StandingRevisionPreview {
        try db.read { try standingRevision(from: selected, startingAt: time, slots: standingSlots(in: $0), in: $0) }
    }

    public func saveStandingRevision(_ preview: StandingRevisionPreview, id: UUID) throws -> [StandingSlot] {
        try db.write { db in
            let slots = try standingSlots(in: db)
            if let saved = slots.first(where: { $0.id == id }) {
                guard saved.firstTime == preview.firstTime,
                      try Bool.fetchOne(db, sql: """
                          SELECT EXISTS (SELECT 1 FROM standing_slot_revision
                          WHERE replacement_id = ? AND source_id = ? AND effective_date = ?)
                          """, arguments: [id, preview.selected.slot.id, preview.selected.civilDate]) == true
                else { throw BookingError.appointmentChanged }
                return slots
            }
            guard try standingRevision(from: preview.selected, startingAt: preview.firstTime, slots: slots, in: db) == preview,
                  let source = preview.affectedSlots.first(where: { $0.id == preview.selected.slot.id }) else {
                throw BookingError.appointmentChanged
            }
            // A transferred solo schedule keeps its dated ownership handover.
            let owner = preview.owner
            let groupID = owner.groupStartsOn == nil ? owner.group?.id : nil
            let time = preview.firstTime
            try db.execute(sql: """
                INSERT INTO standing_slot (id, client_id, first_date, minute_of_day, duration, group_id)
                VALUES (?, ?, ?, ?, ?, ?)
                """, arguments: [id, source.client.id, time.civilDate, time.minuteOfDay, time.duration, groupID])
            try db.execute(sql: """
                INSERT INTO client_group_schedule_handover
                SELECT ?, revision_id, effective_date FROM client_group_schedule_handover WHERE standing_id = ?
                """, arguments: [id, owner.id])
            try db.execute(sql: "INSERT INTO standing_slot_revision VALUES (?, ?, ?, ?)",
                           arguments: [id, source.id, source.seriesID, preview.selected.civilDate])
            let selectedDay = try standingDay(preview.selected.civilDate)
            for slot in preview.affectedSlots {
                try appendStandingEnd(slot.id, before: cutoff(for: slot, inWeekOf: selectedDay), revisionID: id, in: db)
            }
            if let endsBefore = preview.endsBefore {
                try appendStandingEnd(id, before: endsBefore, revisionID: id, in: db)
            }
            try db.execute(sql: "INSERT INTO standing_slot_revision_outbox VALUES (?)", arguments: [id])
            return try standingSlots(in: db)
        }
    }

    public func endStandingSlot(from selected: StandingVisit) throws -> StandingSlot {
        let slots = try endStandingSchedule(from: selected)
        guard let ended = slots.first(where: { $0.id == selected.slot.id }) else { throw BookingError.appointmentChanged }
        return ended
    }

    public func endStandingSchedule(from selected: StandingVisit) throws -> [StandingSlot] {
        let day = try standingDay(selected.civilDate)
        return try db.write { db in
            let slots = try standingSlots(in: db)
            // A standalone end is retryable. A cutoff created by an edit is a stale action.
            if try Bool.fetchOne(db, sql: """
                SELECT EXISTS (SELECT 1 FROM standing_slot_end
                WHERE standing_id = ? AND effective_date = ? AND revision_id IS NULL)
                """, arguments: [selected.slot.id, selected.civilDate]) == true {
                return slots
            }
            let slot = try revalidateStandingSelection(selected, on: day, in: slots)
            for current in affectedStandingSlots(for: slot, from: day, in: slots) {
                try appendStandingEnd(current.id, before: cutoff(for: current, inWeekOf: day), in: db)
            }
            return try standingSlots(in: db)
        }
    }

    private func standingRevision(from selected: StandingVisit, startingAt time: AppointmentTime,
                                  slots: [StandingSlot], in db: Database) throws -> StandingRevisionPreview {
        let selectedDay = try standingDay(selected.civilDate)
        let source = try revalidateStandingSelection(selected, on: selectedDay, in: slots)
        let calendar = StandingSlot.weekCalendar(in: timeZone)
        let weekStart = StandingSlot.date(for: 2, inWeekOf: selectedDay, calendar: calendar)
        guard let targetWeek = calendar.dateInterval(of: .weekOfYear, for: time.start),
              time.zone == timeZone, time.duration == source.firstTime.duration else {
            throw ScheduleError.invalidTime
        }
        guard time != selected.time else { throw BookingError.standingRevisionUnchanged }
        guard time.civilDate >= AppointmentTime.dayKey(weekStart, in: calendar) else {
            throw BookingError.standingRevisionDate
        }
        let affected = affectedStandingSlots(for: source, from: selectedDay, in: slots)
        let targetWeekday = calendar.component(.weekday, from: time.start)
        let owner = affected.max { $0.firstTime.start < $1.firstTime.start } ?? source
        let endsBefore = try owner.endsBefore.map { end in
            let day = try standingDay(end)
            return AppointmentTime.dayKey(StandingSlot.date(for: targetWeekday, inWeekOf: day, calendar: calendar),
                                          in: calendar)
        }
        guard endsBefore.map({ time.civilDate < $0 }) != false else { throw BookingError.standingRevisionDate }
        let series = source.series ?? StandingSlot.Series(id: source.id,
            weekday: calendar.component(.weekday, from: source.firstTime.start))
        let replacement = StandingSlot(id: source.id, client: source.client, firstTime: time, group: owner.group,
                                       groupStartsOn: owner.groupStartsOn, endsBefore: endsBefore, series: series)
        guard let firstVisit = replacement.visit(on: time.start), firstVisit.slot.isActive(on: firstVisit.civilDate)
        else { throw ScheduleError.clientInactive }

        let participants = Set(firstVisit.slot.participantIDs + selected.slot.participantIDs)
        let bookings = try bookingStates(in: db)
        let savedVisits: [StandingRevisionPreview.SavedVisit] = try bookings.compactMap { state in
            let people = state.group?.members.map(\.id) ?? [state.clientID]
            let times = state.occupiedTimes
            guard !times.isEmpty, state.id == firstVisit.id ||
                (!participants.isDisjoint(with: people) && times.contains { targetWeek.contains($0.start) })
            else { return nil }
            let name = try state.group?.name ?? Self.client(withID: state.clientID, in: db).name
            return .init(id: state.id, name: name, times: times)
        }
        let previousTime = calendar.date(byAdding: .day, value: -7, to: weekStart).flatMap { previousWeek in
            slots.lazy.filter { $0.seriesID == source.seriesID }.compactMap { slot in
                let weekday = calendar.component(.weekday, from: slot.firstTime.start)
                return slot.visit(on: StandingSlot.date(for: weekday, inWeekOf: previousWeek, calendar: calendar))?.time
            }.first
        }
        return StandingRevisionPreview(selected: selected, previousTime: previousTime, firstTime: time,
                                       name: firstVisit.slot.displayName,
                                       savedVisits: savedVisits.sorted {
                                           ($0.times[0].start, $0.id.uuidString) < ($1.times[0].start, $1.id.uuidString)
                                       },
                                       firstWeekAlreadyHandled: bookings.contains { $0.id == firstVisit.id },
                                       affectedSlots: affected, endsBefore: endsBefore, owner: owner)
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

    private func affectedStandingSlots(for source: StandingSlot, from day: Date, in slots: [StandingSlot]) -> [StandingSlot] {
        let calendar = StandingSlot.weekCalendar(in: timeZone)
        let monday = StandingSlot.date(for: 2, inWeekOf: day, calendar: calendar)
        return slots.filter { $0.seriesID == source.seriesID && $0.hasVisits(onOrAfter: monday) }
    }

    private func cutoff(for slot: StandingSlot, inWeekOf day: Date) -> String {
        let calendar = StandingSlot.weekCalendar(in: timeZone)
        let weekday = calendar.component(.weekday, from: slot.firstTime.start)
        let occurrence = StandingSlot.date(for: weekday, inWeekOf: day, calendar: calendar)
        return max(slot.firstTime.civilDate, AppointmentTime.dayKey(occurrence, in: calendar))
    }

    private func appendStandingEnd(_ slotID: UUID, before date: String, revisionID: UUID? = nil, in db: Database) throws {
        let id = UUID()
        try db.execute(sql: "INSERT INTO standing_slot_end (id, standing_id, effective_date, revision_id) VALUES (?, ?, ?, ?)",
                       arguments: [id, slotID, date, revisionID])
        if revisionID == nil {
            try db.execute(sql: "INSERT INTO standing_slot_end_outbox VALUES (?)", arguments: [id])
        }
    }
}
