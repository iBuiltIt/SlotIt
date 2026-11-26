import Foundation
import GRDB
import SlotItDomain

public enum ScheduledDropInError: Error, Equatable {
    case invalidDates, invalidVisitCount, groupChanged, scheduleChanged, alreadyRegular
}

public struct ScheduledDropInPlan: Equatable, Identifiable, Sendable {
    public let schedule: ScheduledDropIn
    public let visits: [ScheduledDropInVisit]
    public var id: UUID { schedule.id }
}

enum ScheduledDropIns {
    static let migration = "scheduled-drop-ins"
    static let skipMigration = "scheduled-drop-in-skips"

    static func migrate(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE scheduled_drop_in (
                id TEXT PRIMARY KEY NOT NULL,
                series_id TEXT NOT NULL REFERENCES standing_slot(id),
                group_id TEXT NOT NULL REFERENCES client_group(id),
                client_id TEXT REFERENCES client_revision(client_id),
                start_date TEXT NOT NULL,
                visit_count INTEGER CHECK (visit_count > 0),
                end_date TEXT,
                CHECK ((visit_count IS NULL) != (end_date IS NULL))
            );
            CREATE INDEX scheduled_drop_in_series ON scheduled_drop_in(series_id);
            CREATE TABLE scheduled_drop_in_stop (
                id TEXT PRIMARY KEY NOT NULL REFERENCES scheduled_drop_in(id),
                effective_date TEXT NOT NULL
            );
            CREATE TABLE scheduled_drop_in_outbox (
                op_id TEXT PRIMARY KEY NOT NULL REFERENCES scheduled_drop_in(id)
            );
            CREATE TABLE scheduled_drop_in_stop_outbox (
                op_id TEXT PRIMARY KEY NOT NULL REFERENCES scheduled_drop_in_stop(id)
            );
            """)
    }

    static func migrateSkips(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE scheduled_drop_in_skip (
                id TEXT PRIMARY KEY NOT NULL,
                schedule_id TEXT NOT NULL REFERENCES scheduled_drop_in(id),
                occurrence_id TEXT NOT NULL,
                UNIQUE (schedule_id, occurrence_id)
            );
            CREATE TABLE scheduled_drop_in_skip_outbox (
                op_id TEXT PRIMARY KEY NOT NULL REFERENCES scheduled_drop_in_skip(id)
            );
            """)
    }

    // Keep previously saved exceptions in the projection so an upgrade preserves the planned dates.
    static func savedSkips(in db: Database, seriesID: UUID?) throws -> [UUID: Set<UUID>] {
        let rows = try Row.fetchAll(db, sql: """
            SELECT skip.schedule_id, skip.occurrence_id
            FROM scheduled_drop_in_skip skip
            JOIN scheduled_drop_in plan ON plan.id = skip.schedule_id
            WHERE ? IS NULL OR plan.series_id = ?
            """, arguments: [seriesID, seriesID])
        return rows.reduce(into: [:]) { skipped, row in
            skipped[row["schedule_id"], default: []].insert(row["occurrence_id"])
        }
    }

    static func schedules(in db: Database, seriesID: UUID?) throws -> [ScheduledDropIn] {
        try Row.fetchAll(db, sql: """
            SELECT plan.*, stop.effective_date FROM scheduled_drop_in plan
            LEFT JOIN scheduled_drop_in_stop stop ON stop.id = plan.id
            WHERE ? IS NULL OR plan.series_id = ?
            ORDER BY plan.start_date, plan.id
            """, arguments: [seriesID, seriesID]).map { row in
                let client: UUID? = row["client_id"]
                let count: Int? = row["visit_count"]
                let ending = count.map(ScheduledDropIn.Ending.visits) ?? .through(row["end_date"])
                return ScheduledDropIn(id: row["id"], seriesID: row["series_id"], groupID: row["group_id"],
                                       person: client.map(DropInPerson.client) ?? .guest, startDate: row["start_date"],
                                       ending: ending, stoppedBefore: row["effective_date"])
            }
    }
}

extension PracticeStore {
    public func previewScheduledDropIn(slotID: UUID, person: DropInPerson, startDate: String,
                                       ending: ScheduledDropIn.Ending, id: UUID) throws -> ScheduledDropInPlan {
        try db.read { db in
            let slots = try standingSlots(in: db)
            guard let slot = slots.first(where: { $0.id == slotID }), let group = slot.group, slot.deletedOn == nil
            else { throw ScheduledDropInError.groupChanged }
            let schedule = ScheduledDropIn(id: id, seriesID: slot.seriesID, groupID: group.id,
                                           person: person, startDate: startDate, ending: ending)
            return try previewScheduledDropIn(schedule, slots: slots, in: db)
        }
    }

    public func saveScheduledDropIn(_ preview: ScheduledDropInPlan) throws {
        try db.write { db in
            let schedule = preview.schedule
            if let saved = try ScheduledDropIns.schedules(in: db, seriesID: schedule.seriesID)
                .first(where: { $0.id == schedule.id }) {
                guard saved.id == schedule.id, saved.person == schedule.person, saved.startDate == schedule.startDate,
                      saved.ending == schedule.ending, saved.groupID == schedule.groupID
                else { throw ScheduledDropInError.scheduleChanged }
                return
            }
            guard !preview.visits.isEmpty,
                  try previewScheduledDropIn(schedule, slots: standingSlots(in: db), in: db) == preview
            else { throw ScheduledDropInError.scheduleChanged }
            let count: Int?
            let end: String?
            switch schedule.ending {
            case .visits(let visits): (count, end) = (visits, nil)
            case .through(let date): (count, end) = (nil, date)
            }
            let client: UUID?
            if case .client(let id) = schedule.person { client = id } else { client = nil }
            try db.execute(sql: "INSERT INTO scheduled_drop_in VALUES (?, ?, ?, ?, ?, ?, ?)",
                           arguments: [schedule.id, schedule.seriesID, schedule.groupID, client, schedule.startDate, count, end])
            try db.execute(sql: "INSERT INTO scheduled_drop_in_outbox VALUES (?)", arguments: [schedule.id])
        }
    }

    public func endScheduledDropIn(_ schedule: ScheduledDropIn) throws {
        try db.write { db in
            guard let saved = try ScheduledDropIns.schedules(in: db, seriesID: schedule.seriesID)
                .first(where: { $0.id == schedule.id }) else { throw ScheduledDropInError.scheduleChanged }
            if saved.stoppedBefore != nil { return }
            guard saved == schedule else { throw ScheduledDropInError.scheduleChanged }
            let today = AppointmentTime.dayKey(now(), in: StandingSlot.weekCalendar(in: timeZone))
            try db.execute(sql: "INSERT INTO scheduled_drop_in_stop VALUES (?, ?)", arguments: [saved.id, today])
            try db.execute(sql: "INSERT INTO scheduled_drop_in_stop_outbox VALUES (?)", arguments: [saved.id])
        }
    }

    public func scheduledDropInPlans(for seriesID: UUID) throws -> [ScheduledDropInPlan] {
        try db.read { try scheduledDropInPlans(in: $0, seriesID: seriesID) }
    }

    public func plannedDropIns() throws -> [UUID: [PlannedDropIn]] {
        try db.read { try plannedDropIns(in: $0) }
    }

    func plannedDropIns(in db: Database, bookingStates: [BookingState]? = nil,
                        seriesID: UUID? = nil) throws -> [UUID: [PlannedDropIn]] {
        let plans = try scheduledDropInPlans(in: db, seriesID: seriesID, bookingStates: bookingStates)
        var result: [UUID: [PlannedDropIn]] = [:]
        for plan in plans {
            for visit in plan.visits {
                if case .client(let id) = plan.schedule.person {
                    guard !visit.participantIDs.contains(id),
                          result[visit.id]?.contains(where: { $0.person == .client(id) }) != true else { continue }
                }
                result[visit.id, default: []].append(PlannedDropIn(plan.schedule))
            }
        }
        return result
    }

    private func previewScheduledDropIn(_ schedule: ScheduledDropIn, slots: [StandingSlot], in db: Database) throws
        -> ScheduledDropInPlan {
        let series = slots.filter { $0.seriesID == schedule.seriesID }
        guard let group = series.first(where: { $0.group?.id == schedule.groupID && $0.deletedOn == nil })?.group
        else { throw ScheduledDropInError.groupChanged }
        if case .client(let id) = schedule.person {
            _ = try Self.client(withID: id, in: db)
            guard !group.members.contains(where: { $0.id == id }) else { throw ScheduledDropInError.alreadyRegular }
        }
        func validate(_ date: String) throws {
            guard (try? AppointmentTime(civilDate: date, minuteOfDay: 720, zone: timeZone, duration: 1)) != nil
            else { throw ScheduledDropInError.invalidDates }
        }
        try validate(schedule.startDate)
        switch schedule.ending {
        case .visits(let count):
            guard count > 0 else { throw ScheduledDropInError.invalidVisitCount }
        case .through(let end):
            try validate(end)
            guard end >= schedule.startDate else { throw ScheduledDropInError.invalidDates }
        }
        let projection = dropInProjection(slots: series, bookings: try bookingStates(in: db))
        return ScheduledDropInPlan(schedule: schedule, visits: projection.visits(for: schedule))
    }

    private func scheduledDropInPlans(in db: Database, seriesID: UUID?, bookingStates: [BookingState]? = nil) throws
        -> [ScheduledDropInPlan] {
        let schedules = try ScheduledDropIns.schedules(in: db, seriesID: seriesID)
        guard !schedules.isEmpty else { return [] }
        let skipped = try ScheduledDropIns.savedSkips(in: db, seriesID: seriesID)
        let slotsBySeries = Dictionary(grouping: try standingSlots(in: db), by: \.seriesID)
        let bookings = try bookingStates ?? self.bookingStates(in: db)
        let projections = Dictionary(uniqueKeysWithValues: Set(schedules.map(\.seriesID)).map { id in
            (id, dropInProjection(slots: slotsBySeries[id, default: []], bookings: bookings))
        })
        return schedules.map { schedule in
            let visits = projections[schedule.seriesID]?.visits(for: schedule, skipping: skipped[schedule.id, default: []]) ?? []
            return ScheduledDropInPlan(schedule: schedule, visits: visits)
        }
    }

    private func dropInProjection(slots: [StandingSlot], bookings: [BookingState]) -> ScheduledDropInProjection {
        let slotIDs = Set(slots.map(\.id))
        return ScheduledDropInProjection(slots: slots, bookings: bookings.filter { booking in
            booking.heads.contains { $0.standingSlotID.map(slotIDs.contains) == true }
        }, timeZone: timeZone)
    }
}
