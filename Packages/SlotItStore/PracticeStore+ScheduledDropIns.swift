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
    fileprivate var revisions: [ScheduledDropInRevision] = []
    fileprivate var edit: ScheduledDropInRevision?

    public func ending(from date: String) -> ScheduledDropIn.Ending {
        switch edit?.ending ?? revisions.last(where: { $0.fromDate <= date })?.ending ?? schedule.ending {
        case .through(let end): return .through(end)
        case .visits: return .visits(max(1, visits.count { $0.occurrenceDate >= date }))
        }
    }

    var draftStartDate: String { edit?.fromDate ?? schedule.startDate }

    public func usesOwnSessions(on date: String) -> Bool {
        if let edit, edit.fromDate <= date, let own = edit.usesOwnSessions { return own }
        return revisions.last(where: { $0.fromDate <= date && $0.usesOwnSessions != nil })?.usesOwnSessions
            ?? schedule.usesOwnSessions
    }

    func attendee(on visit: ScheduledDropInVisit) -> PlannedDropIn {
        PlannedDropIn(id: id, person: schedule.person, usesOwnSessions: usesOwnSessions(on: visit.occurrenceDate))
    }
}

struct ScheduledDropInRevision: Equatable, Sendable {
    let id: UUID
    let previousID: UUID?
    let fromDate: String
    let ending: ScheduledDropIn.Ending
    let usesOwnSessions: Bool?
}

public struct StandingBookingStart: Equatable, Sendable {
    public let slot: StandingSlot
    public let date: Date
}

enum ScheduledDropIns {
    static let migration = "scheduled-drop-ins"
    static let skipMigration = "scheduled-drop-in-skips"
    static let editMigration = "scheduled-drop-in-edits"
    static let billingMigration = "scheduled-drop-in-own-sessions"
    static let soloMigration = "solo-scheduled-drop-ins"
    static let historyMigration = "scheduled-drop-in-history"

    static func migrateHistory(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE scheduled_drop_in_history (
                id TEXT PRIMARY KEY NOT NULL,
                schedule_id TEXT NOT NULL REFERENCES scheduled_drop_in(id),
                subject TEXT NOT NULL,
                previous_id TEXT REFERENCES scheduled_drop_in_history(id),
                visible INTEGER CHECK (visible IN (0, 1)),
                effective_date TEXT,
                CHECK ((subject = 'stop' AND visible IS NULL) OR
                       (subject != 'stop' AND visible IS NOT NULL AND effective_date IS NULL))
            );
            CREATE INDEX scheduled_drop_in_history_subject ON scheduled_drop_in_history(schedule_id, subject);
            CREATE TABLE scheduled_drop_in_history_outbox (
                op_id TEXT PRIMARY KEY NOT NULL REFERENCES scheduled_drop_in_history(id)
            );
            CREATE TABLE planned_attendees_restoration (
                id TEXT PRIMARY KEY NOT NULL REFERENCES planned_attendees_revision(id),
                restored_id TEXT REFERENCES planned_attendees_revision(id)
            );
            """)
    }

    static func appendHistory(scheduleID: UUID, subject: DatabaseValue, visible: Bool? = nil,
                              effectiveDate: String? = nil, observingStop: UUID? = nil, zone: TimeZone, in db: Database) throws {
        let previous = try UUID.fetchOne(db, sql: """
            SELECT id FROM scheduled_drop_in_history WHERE schedule_id = ? AND subject = ? ORDER BY rowid DESC LIMIT 1
            """, arguments: [scheduleID, subject])
        let id = UUID()
        try db.execute(sql: """
            INSERT INTO scheduled_drop_in_history (id, schedule_id, subject, previous_id, visible, effective_date, observed_stop_id)
            VALUES (?, ?, ?, ?, ?, ?, ?)
            """, arguments: [id, scheduleID, subject, previous, visible, effectiveDate, observingStop])
        try db.execute(sql: "INSERT INTO scheduled_drop_in_history_outbox VALUES (?)", arguments: [id])
        try PracticeRecurringAttendeeChanges.enroll(id, kind: .history, zone: zone, in: db)
    }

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

    // Peers upgrading the same legacy stop and copies restored from an older
    // portable backup must assign that fact the same identity.
    static func initialStopID(scheduleID: UUID, date: String) -> UUID {
        ScheduleIdentity.version5(namespace: scheduleID, name: "scheduled-drop-in-stop:" + date)
    }

    static func migrateStopIDs(_ db: Database) throws {
        let previous = try Row.fetchAll(db, sql: """
            SELECT stop.id, stop.effective_date, pending.op_id IS NOT NULL AS pending
            FROM scheduled_drop_in_stop stop
            LEFT JOIN scheduled_drop_in_stop_outbox pending ON pending.op_id = stop.id
            """)
        try db.execute(sql: """
            DROP TABLE scheduled_drop_in_stop_outbox;
            DROP TABLE scheduled_drop_in_stop;
            CREATE TABLE scheduled_drop_in_stop (
                id TEXT PRIMARY KEY NOT NULL,
                schedule_id TEXT NOT NULL UNIQUE REFERENCES scheduled_drop_in(id),
                effective_date TEXT NOT NULL,
                CHECK (id != schedule_id)
            );
            CREATE TABLE scheduled_drop_in_stop_outbox (
                op_id TEXT PRIMARY KEY NOT NULL REFERENCES scheduled_drop_in_stop(id)
            );
            """)
        for row in previous {
            try insertInitialStop(scheduleID: row["id"], date: row["effective_date"], pending: row["pending"], in: db)
        }
    }

    static func insertInitialStop(scheduleID: UUID, date: String, pending: Bool, in db: Database) throws {
        let stopID = initialStopID(scheduleID: scheduleID, date: date)
        try db.execute(sql: "INSERT INTO scheduled_drop_in_stop (id, schedule_id, effective_date) VALUES (?, ?, ?)",
                       arguments: [stopID, scheduleID, date])
        if pending {
            try db.execute(sql: "INSERT INTO scheduled_drop_in_stop_outbox VALUES (?)", arguments: [stopID])
        }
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

    static func migrateEdits(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE scheduled_drop_in_revision (
                id TEXT PRIMARY KEY NOT NULL,
                schedule_id TEXT NOT NULL REFERENCES scheduled_drop_in(id),
                previous_id TEXT REFERENCES scheduled_drop_in_revision(id),
                from_date TEXT NOT NULL,
                visit_count INTEGER CHECK (visit_count > 0),
                end_date TEXT,
                CHECK ((visit_count IS NULL) != (end_date IS NULL))
            );
            CREATE INDEX scheduled_drop_in_revision_plan ON scheduled_drop_in_revision(schedule_id);
            CREATE TABLE scheduled_drop_in_revision_outbox (
                op_id TEXT PRIMARY KEY NOT NULL REFERENCES scheduled_drop_in_revision(id)
            );
            """)
    }

    static func migrateBilling(_ db: Database) throws {
        try db.execute(sql: """
            ALTER TABLE scheduled_drop_in ADD COLUMN own_sessions INTEGER NOT NULL DEFAULT 0;
            ALTER TABLE scheduled_drop_in_revision ADD COLUMN own_sessions INTEGER;
            """)
    }

    static func migrateSolo(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE new_scheduled_drop_in (
                id TEXT PRIMARY KEY NOT NULL,
                series_id TEXT NOT NULL REFERENCES standing_slot(id),
                group_id TEXT REFERENCES client_group(id),
                client_id TEXT REFERENCES client_revision(client_id),
                start_date TEXT NOT NULL,
                visit_count INTEGER CHECK (visit_count > 0),
                end_date TEXT,
                own_sessions INTEGER NOT NULL DEFAULT 0,
                solo_host_id TEXT REFERENCES client_revision(client_id),
                CHECK ((visit_count IS NULL) != (end_date IS NULL)),
                CHECK ((group_id IS NULL) != (solo_host_id IS NULL))
            );
            INSERT INTO new_scheduled_drop_in (id, series_id, group_id, client_id, start_date, visit_count, end_date, own_sessions)
            SELECT id, series_id, group_id, client_id, start_date, visit_count, end_date, own_sessions FROM scheduled_drop_in;
            DROP TABLE scheduled_drop_in;
            ALTER TABLE new_scheduled_drop_in RENAME TO scheduled_drop_in;
            CREATE INDEX scheduled_drop_in_series ON scheduled_drop_in(series_id);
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

    static func schedules(in db: Database, seriesID: UUID?, includingHidden: Bool = false) throws -> [ScheduledDropIn] {
        try Row.fetchAll(db, sql: """
            SELECT plan.*, CASE WHEN stop_override.id IS NULL THEN COALESCE(stop.effective_date, choice.effective_date)
                ELSE stop_override.effective_date END AS effective_date FROM scheduled_drop_in plan
            LEFT JOIN scheduled_drop_in_stop_visible visible ON visible.schedule_id = plan.id
            LEFT JOIN scheduled_drop_in_stop stop ON stop.id = CASE WHEN visible.schedule_id IS NULL THEN (
                SELECT CASE WHEN COUNT(*) = 1 THEN MIN(id) END FROM scheduled_drop_in_stop WHERE schedule_id = plan.id
            ) ELSE visible.head_id END
            LEFT JOIN scheduled_drop_in_stop_choice choice ON choice.id = visible.head_id
            LEFT JOIN scheduled_drop_in_history stop_override ON stop_override.id = (
                SELECT id FROM scheduled_drop_in_history WHERE schedule_id = plan.id AND subject = 'stop'
                ORDER BY rowid DESC LIMIT 1
            )
            WHERE (? IS NULL OR plan.series_id = ?) AND (? OR COALESCE((
                SELECT visible FROM scheduled_drop_in_history WHERE schedule_id = plan.id AND subject = 'plan'
                ORDER BY rowid DESC LIMIT 1
            ), 1))
            ORDER BY plan.start_date, plan.id
            """, arguments: [seriesID, seriesID, includingHidden]).map { row in
                let client: UUID? = row["client_id"]
                let count: Int? = row["visit_count"]
                let ending = count.map(ScheduledDropIn.Ending.visits) ?? .through(row["end_date"])
                let soloHost: UUID? = row["solo_host_id"]
                return ScheduledDropIn(id: row["id"], seriesID: row["series_id"], groupID: soloHost ?? row["group_id"],
                                       person: client.map(DropInPerson.client) ?? .guest, startDate: row["start_date"],
                                       ending: ending, stoppedBefore: row["effective_date"], usesOwnSessions: row["own_sessions"],
                                       soloHostID: soloHost)
            }
    }

    static func revisions(in db: Database, seriesID: UUID?,
                          includingHidden: Bool = false) throws -> [UUID: [ScheduledDropInRevision]] {
        try Row.fetchAll(db, sql: """
            SELECT revision.*, COALESCE((SELECT MIN(twin.rowid) FROM scheduled_drop_in_revision twin
                WHERE twin.schedule_id = revision.schedule_id AND twin.previous_id = revision.previous_id AND (
                    (twin.merged_with_id = revision.merged_with_id AND twin.selected_id = revision.selected_id)
                    OR (twin.observed_undo_id = revision.observed_undo_id AND twin.honors_undo = revision.honors_undo)
                )), revision.rowid) AS recorded_position
            FROM scheduled_drop_in_revision revision
            JOIN scheduled_drop_in plan ON plan.id = revision.schedule_id
            WHERE (? IS NULL OR plan.series_id = ?) AND (? OR COALESCE((
                SELECT visible FROM scheduled_drop_in_history WHERE schedule_id = plan.id AND subject = revision.id
                ORDER BY rowid DESC LIMIT 1
            ), 1)) AND (? OR NOT EXISTS (
                SELECT 1 FROM scheduled_drop_in_revision merged WHERE merged.merged_with_id IS NOT NULL
                    AND merged.schedule_id = plan.id AND revision.id IN (merged.previous_id, merged.merged_with_id)
            )) AND (? OR NOT EXISTS (
                SELECT 1 FROM scheduled_drop_in_revision twin
                WHERE twin.schedule_id = revision.schedule_id AND twin.previous_id = revision.previous_id AND twin.id < revision.id AND (
                    (twin.merged_with_id = revision.merged_with_id AND twin.selected_id = revision.selected_id)
                    OR (twin.observed_undo_id = revision.observed_undo_id AND twin.honors_undo = revision.honors_undo)
                )
            )) ORDER BY CASE WHEN ? THEN revision.rowid ELSE recorded_position END
            """, arguments: [seriesID, seriesID, includingHidden, includingHidden, includingHidden, includingHidden])
            .reduce(into: [:]) { result, row in
                let count: Int? = row["visit_count"]
                let ending = count.map(ScheduledDropIn.Ending.visits) ?? .through(row["end_date"])
                result[row["schedule_id"], default: []].append(.init(id: row["id"], previousID: row["previous_id"],
                                                                    fromDate: row["from_date"], ending: ending,
                                                                    usesOwnSessions: row["own_sessions"]))
            }
    }
}

extension PracticeStore {
    public func previewScheduledDropIn(slotID: UUID, person: DropInPerson, startDate: String,
                                       ending: ScheduledDropIn.Ending, id: UUID, usesOwnSessions: Bool = false) throws -> ScheduledDropInPlan {
        try db.read { db in
            let slots = try standingSlots(in: db)
            guard let slot = slots.first(where: { $0.id == slotID }), slot.deletedOn == nil
            else { throw ScheduledDropInError.groupChanged }
            let solo = slot.group == nil || slot.groupStartsOn.map { startDate < $0 } == true
            let schedule = ScheduledDropIn(id: id, seriesID: slot.seriesID, groupID: solo ? slot.client.id : (slot.group?.id ?? slot.client.id),
                                           person: person, startDate: startDate, ending: ending, usesOwnSessions: usesOwnSessions,
                                           soloHostID: solo ? slot.client.id : nil)
            return try previewScheduledDropIn(schedule, slots: slots, in: db)
        }
    }

    public func saveScheduledDropIn(_ preview: ScheduledDropInPlan) throws {
        try db.write { try saveScheduledDropIn(preview, in: $0) }
    }

    /// Save the reviewed, new unnamed Guest without a dated attendee override.
    public func saveScopedRecurringGuest(_ reviewed: ScheduledDropInPlan, for binding: PracticeSyncBinding) throws {
        try db.write { db in
            guard reviewed.edit == nil, reviewed.revisions.isEmpty, reviewed.schedule.stoppedBefore == nil,
                  reviewed.schedule.person == .guest, !reviewed.schedule.usesOwnSessions,
                  reviewed.schedule.groupID == reviewed.schedule.soloHostID else {
                throw ScheduledDropInError.scheduleChanged
            }
            try PracticeRecurringScopedPlanRootDelivery.requireAuthority(binding, in: db)
            try saveScheduledDropIn(reviewed, in: db, scopedRootBinding: binding)
        }
    }

    func saveScheduledDropIn(_ preview: ScheduledDropInPlan, in db: Database, requireExisting: Bool = false,
                            scopedRootBinding: PracticeSyncBinding? = nil) throws {
        if let edit = preview.edit {
            try saveScheduledDropInEdit(preview, edit: edit, in: db, requireExisting: requireExisting)
        } else {
            let schedule = preview.schedule
            if let saved = try ScheduledDropIns.schedules(in: db, seriesID: schedule.seriesID, includingHidden: true)
                .first(where: { $0.id == schedule.id }) {
                guard saved.id == schedule.id, saved.person == schedule.person, saved.startDate == schedule.startDate,
                      saved.ending == schedule.ending, saved.groupID == schedule.groupID,
                      saved.usesOwnSessions == schedule.usesOwnSessions, saved.soloHostID == schedule.soloHostID
                else { throw ScheduledDropInError.scheduleChanged }
                if let binding = scopedRootBinding {
                    guard try PracticeRecurringScopedPlanRootDelivery.ownsSavedRoot(schedule.id, for: binding,
                                                                                    zone: timeZone, in: db)
                    else { throw ScheduledDropInError.scheduleChanged }
                }
                return
            }
            guard !requireExisting, !preview.visits.isEmpty,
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
            let root = PracticeRecurringAttendeeWire.Plan(seriesID: schedule.seriesID,
                groupID: schedule.soloHostID == nil ? schedule.groupID : nil, soloHostID: schedule.soloHostID,
                clientID: client, startDate: schedule.startDate, visitCount: count, endDate: end,
                usesOwnSessions: schedule.usesOwnSessions)
            let scoped = try scopedRootBinding.map {
                try PracticeRecurringScopedPlanRootDelivery.prepare(root, id: schedule.id, for: $0, in: self, db: db)
            }
            let enrollment = scoped == nil
                ? try PracticeRecurringAttendeeOutbox.prepare(.plan(root), id: schedule.id, zone: timeZone, in: db) : nil
            try root.insert(id: schedule.id, in: db)
            try db.execute(sql: "INSERT INTO scheduled_drop_in_outbox VALUES (?)", arguments: [schedule.id])
            try enrollment?.save(in: db)
            if let scoped { try PracticeRecurringScopedPlanRootDelivery.enroll(scoped, zone: timeZone, in: db) }
        }
    }

    public func previewScheduledDropInEdit(_ plan: ScheduledDropInPlan, from date: String,
                                           ending: ScheduledDropIn.Ending, id: UUID, usesOwnSessions: Bool? = nil) throws -> ScheduledDropInPlan {
        try db.read { db in
            let edit = ScheduledDropInRevision(id: id, previousID: plan.revisions.last?.id, fromDate: date, ending: ending,
                                               usesOwnSessions: usesOwnSessions ?? plan.usesOwnSessions(on: date))
            return try previewScheduledDropInEdit(plan.schedule, edit: edit, in: db)
        }
    }

    private func previewScheduledDropInEdit(_ schedule: ScheduledDropIn, edit: ScheduledDropInRevision, in db: Database) throws
        -> ScheduledDropInPlan {
        guard let current = try scheduledDropInPlans(in: db, seriesID: schedule.seriesID).first(where: { $0.id == schedule.id }),
              current.schedule == schedule, schedule.stoppedBefore == nil,
              current.revisions.last?.id == edit.previousID,
              current.visits.contains(where: { $0.occurrenceDate == edit.fromDate }) else {
            throw ScheduledDropInError.scheduleChanged
        }
        let replacement = ScheduledDropIn(id: schedule.id, seriesID: schedule.seriesID, groupID: schedule.groupID,
                                          person: schedule.person, startDate: edit.fromDate, ending: edit.ending,
                                          usesOwnSessions: edit.usesOwnSessions ?? schedule.usesOwnSessions,
                                          soloHostID: schedule.soloHostID)
        let slots = try standingSlots(in: db)
        let reviewed = try previewScheduledDropIn(replacement, slots: slots, in: db,
            skipping: ScheduledDropIns.savedSkips(in: db, seriesID: schedule.seriesID)[schedule.id, default: []])
        return ScheduledDropInPlan(schedule: schedule, visits: reviewed.visits, revisions: current.revisions, edit: edit)
    }

    private func saveScheduledDropInEdit(_ preview: ScheduledDropInPlan, edit: ScheduledDropInRevision, in db: Database,
                                         requireExisting: Bool) throws {
        let schedule = preview.schedule
        let revisions = try ScheduledDropIns.revisions(in: db, seriesID: schedule.seriesID, includingHidden: true)
        if let saved = revisions[schedule.id]?.first(where: { $0.id == edit.id }) {
            guard saved == edit else { throw ScheduledDropInError.scheduleChanged }
            return
        }
        try PracticeRecurringAttendeeReplay.requireUndisputedStop(planID: schedule.id, zone: timeZone, in: db)
        guard !requireExisting, !preview.visits.isEmpty, try previewScheduledDropInEdit(schedule, edit: edit, in: db) == preview else {
            throw ScheduledDropInError.scheduleChanged
        }
        let count: Int?
        let end: String?
        switch edit.ending {
        case .visits(let visits): (count, end) = (visits, nil)
        case .through(let date): (count, end) = (nil, date)
        }
        try db.execute(sql: """
            INSERT INTO scheduled_drop_in_revision (id, schedule_id, previous_id, from_date, visit_count, end_date, own_sessions)
            VALUES (?, ?, ?, ?, ?, ?, ?)
            """,
                       arguments: [edit.id, schedule.id, edit.previousID, edit.fromDate, count, end, edit.usesOwnSessions])
        try db.execute(sql: "INSERT INTO scheduled_drop_in_revision_outbox VALUES (?)", arguments: [edit.id])
        try PracticeRecurringAttendeeChanges.enroll(edit.id, kind: .revision, zone: timeZone, in: db)
    }

    public func endScheduledDropIn(_ schedule: ScheduledDropIn) throws {
        try db.write { try endScheduledDropIn(schedule, in: $0) }
    }

    @discardableResult
    public func endScheduledDropIn(_ plan: ScheduledDropInPlan) throws -> ScheduledDropInPlan {
        try db.write { db in
            guard let current = try scheduledDropInPlans(in: db, seriesID: plan.schedule.seriesID)
                .first(where: { $0.id == plan.id }) else { throw ScheduledDropInError.scheduleChanged }
            try PracticeRecurringAttendeeReplay.requireUndisputedStop(planID: plan.id, zone: timeZone, in: db)
            if current.schedule.stoppedBefore != nil { return current }
            guard current == plan else { throw ScheduledDropInError.scheduleChanged }
            try endScheduledDropIn(plan.schedule, in: db)
            guard let saved = try scheduledDropInPlans(in: db, seriesID: plan.schedule.seriesID)
                .first(where: { $0.id == plan.id }) else { throw ScheduledDropInError.scheduleChanged }
            return saved
        }
    }

    public func restoreScheduledDropIn(_ target: ScheduledDropInPlan,
                                       ifCurrent expected: ScheduledDropInPlan) throws -> ScheduledDropInPlan {
        try db.write { db in
            guard target.id == expected.id,
                  let current = try scheduledDropInPlans(in: db, seriesID: expected.schedule.seriesID)
                    .first(where: { $0.id == expected.id }),
                  current == expected else { throw ScheduledDropInError.scheduleChanged }
            try checkRecurringAttendeesHistory([target], from: [current], ledger: ledgerSnapshot(db))
            try restoreRecurringAttendees([target], from: [current], in: db)
            guard let restored = try scheduledDropInPlans(in: db, seriesID: expected.schedule.seriesID)
                .first(where: { $0.id == expected.id }),
                  restored == target else { throw ScheduledDropInError.scheduleChanged }
            return restored
        }
    }

    func endScheduledDropIn(_ schedule: ScheduledDropIn, in db: Database, requireExisting: Bool = false) throws {
        if requireExisting {
            guard try Bool.fetchOne(db, sql: """
                SELECT EXISTS (SELECT 1 FROM scheduled_drop_in_stop WHERE schedule_id = ?)
                    OR EXISTS (SELECT 1 FROM scheduled_drop_in_history
                               WHERE schedule_id = ? AND subject = 'stop' AND effective_date IS NOT NULL)
                """, arguments: [schedule.id, schedule.id]) == true else { throw ScheduledDropInError.scheduleChanged }
            return
        }
        try PracticeRecurringAttendeeReplay.requireUndisputedStop(planID: schedule.id, zone: timeZone, in: db)
        guard let saved = try ScheduledDropIns.schedules(in: db, seriesID: schedule.seriesID)
            .first(where: { $0.id == schedule.id }) else { throw ScheduledDropInError.scheduleChanged }
        if saved.stoppedBefore != nil { return }
        guard saved == schedule else { throw ScheduledDropInError.scheduleChanged }
        let today = AppointmentTime.dayKey(now(), in: StandingSlot.weekCalendar(in: timeZone))
        if try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM scheduled_drop_in_stop WHERE schedule_id = ?)",
                             arguments: [saved.id]) == true {
            let graph = try PracticeRecurringStopChoices.graph(for: saved.id, in: db)
            guard graph.heads.count == 1, let stop = graph.heads.first else { throw ScheduledDropInError.scheduleChanged }
            try ScheduledDropIns.appendHistory(scheduleID: saved.id, subject: "stop".databaseValue,
                                               effectiveDate: today, observingStop: stop, zone: timeZone, in: db)
        } else {
            let stop = PracticeRecurringAttendeeWire.Stop(planID: saved.id, effectiveDate: today)
            let enrollment = try PracticeRecurringAttendeeOutbox.prepare(.stop(stop), id: stop.id, zone: timeZone, in: db)
            try ScheduledDropIns.insertInitialStop(scheduleID: saved.id, date: today, pending: true, in: db)
            try enrollment?.save(in: db)
        }
    }

    func restoreRecurringAttendees(_ target: [ScheduledDropInPlan], from current: [ScheduledDropInPlan],
                                   in db: Database) throws {
        let desired = Dictionary(uniqueKeysWithValues: target.map { ($0.id, $0) })
        let existing = Dictionary(uniqueKeysWithValues: current.map { ($0.id, $0) })
        for id in Set(desired.keys).union(existing.keys) {
            if desired[id] != existing[id] {
                try PracticeRecurringAttendeeReplay.requireUndisputedStop(planID: id, zone: timeZone, in: db)
            }
            switch (desired[id], existing[id]) {
            case (let next?, let previous?):
                let oldRevisions = Set(previous.revisions.map(\.id))
                let newRevisions = Set(next.revisions.map(\.id))
                for revision in oldRevisions.symmetricDifference(newRevisions) {
                    try ScheduledDropIns.appendHistory(scheduleID: id, subject: revision.databaseValue,
                                                       visible: newRevisions.contains(revision), zone: timeZone, in: db)
                }
                if next.schedule.stoppedBefore != previous.schedule.stoppedBefore {
                    let stops = try PracticeRecurringStopChoices.graph(for: id, in: db)
                    guard stops.heads.count == 1, let stop = stops.heads.first else { throw ScheduledDropInError.scheduleChanged }
                    try ScheduledDropIns.appendHistory(scheduleID: id, subject: "stop".databaseValue,
                                                       effectiveDate: next.schedule.stoppedBefore, observingStop: stop, zone: timeZone, in: db)
                }
            case (.none, .some):
                try ScheduledDropIns.appendHistory(scheduleID: id, subject: "plan".databaseValue, visible: false, zone: timeZone, in: db)
            case (.some, .none):
                try ScheduledDropIns.appendHistory(scheduleID: id, subject: "plan".databaseValue, visible: true, zone: timeZone, in: db)
            case (.none, .none):
                break
            }
        }
    }

    func checkRecurringAttendeesHistory(_ target: [ScheduledDropInPlan], from current: [ScheduledDropInPlan],
                                        ledger: LedgerSnapshot) throws {
        func attendeesByVisit(_ plans: [ScheduledDropInPlan]) -> [UUID: [PlannedDropIn]] {
            var result: [UUID: [PlannedDropIn]] = [:]
            for plan in plans.sorted(by: { $0.id.uuidString < $1.id.uuidString }) {
                for visit in plan.visits {
                    result[visit.id, default: []].append(plan.attendee(on: visit))
                }
            }
            return result
        }
        let oldVisits = attendeesByVisit(current)
        let newVisits = attendeesByVisit(target)
        for visitID in Set(oldVisits.keys).union(newVisits.keys) where oldVisits[visitID] != newVisits[visitID] {
            try requireUnrecordedOutcome(visitID, ledger: ledger)
        }
    }

    public func scheduledDropInPlans(for seriesID: UUID) throws -> [ScheduledDropInPlan] {
        try db.read { try scheduledDropInPlans(in: $0, seriesID: seriesID) }
    }

    public func plannedDropIns() throws -> [UUID: [PlannedDropIn]] {
        try dayAttendeePlans().dropIns
    }

    public func dayAttendeePlans() throws -> DayAttendeePlans {
        try db.read { try dayAttendeePlans(in: $0) }
    }

    func dayAttendeePlans(in db: Database) throws -> DayAttendeePlans {
        var result = try recurringDropIns(in: db)
        let plans = try PlannedAttendeeRecords.plans(in: db)
        for visitID in plans.conflicts { result.removeValue(forKey: visitID) }
        for (visitID, plan) in plans.settled {
            let oneTime = plan.dropIns
            let removals = plan.removedRecurring
            guard !oneTime.isEmpty || !removals.isEmpty else { continue }
            let recurring = result[visitID, default: []].filter { !removals.contains($0.id) }
            let planned = oneTime + recurring
            result[visitID] = planned.isEmpty ? nil : planned
        }
        let dropIns = result.mapValues { dropIns in
            var seen = Set<PlannedAttendeeID>()
            return dropIns.filter { seen.insert($0.attendeeID).inserted }
        }
        return DayAttendeePlans(away: plans.settled.compactMapValues { $0.away.isEmpty ? nil : $0.away },
                                dropIns: dropIns, conflicts: plans.conflicts)
    }

    public func standingBookingStarts(for bookingIDs: Set<UUID>) throws -> [UUID: StandingBookingStart] {
        guard !bookingIDs.isEmpty else { return [:] }
        return try db.read { db in
            let slots = Dictionary(uniqueKeysWithValues: try standingSlots(in: db).map { ($0.id, $0) })
            let kept = Set(slots.values.compactMap(\.keptAppointmentID))
            return try bookingStates(in: db).reduce(into: [:]) { result, booking in
                guard bookingIDs.contains(booking.id), !kept.contains(booking.id), booking.canEdit,
                      let head = booking.heads.first, let slotID = head.standingSlotID,
                      let slot = slots[slotID],
                      let occurrence = head.occurrenceDate else { return }
                let start = try AppointmentTime(civilDate: occurrence, minuteOfDay: 720, zone: timeZone, duration: 1)
                result[booking.id] = StandingBookingStart(slot: slot, date: start.start)
            }
        }
    }

    func recurringDropIns(in db: Database, bookingStates: [BookingState]? = nil,
                           seriesID: UUID? = nil) throws -> [UUID: [PlannedDropIn]] {
        let plans = try scheduledDropInPlans(in: db, seriesID: seriesID, bookingStates: bookingStates)
        var result: [UUID: [PlannedDropIn]] = [:]
        for plan in plans {
            for visit in plan.visits {
                if case .client(let id) = plan.schedule.person {
                    guard !visit.participantIDs.contains(id) else { continue }
                }
                result[visit.id, default: []].append(plan.attendee(on: visit))
            }
        }
        return result
    }

    private func previewScheduledDropIn(_ schedule: ScheduledDropIn, slots: [StandingSlot], in db: Database,
                                        skipping skipped: Set<UUID> = []) throws
        -> ScheduledDropInPlan {
        let series = slots.filter { $0.seriesID == schedule.seriesID }
        guard let slot = series.first(where: { slot in
            guard slot.deletedOn == nil else { return false }
            if let host = schedule.soloHostID { return slot.client.id == host && (slot.group == nil || slot.groupStartsOn != nil) }
            return slot.group?.id == schedule.groupID
        }) else { throw ScheduledDropInError.groupChanged }
        if case .client(let id) = schedule.person {
            _ = try Self.client(withID: id, in: db)
            let regulars = schedule.soloHostID.map { [$0] } ?? slot.participantIDs
            guard !regulars.contains(id) else { throw ScheduledDropInError.alreadyRegular }
        } else if schedule.usesOwnSessions { throw AttendanceError.invalidEntry }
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
        return ScheduledDropInPlan(schedule: schedule, visits: projection.visits(for: schedule, skipping: skipped))
    }

    func scopedRecurringGuestVisits(_ root: PracticeRecurringAttendeeWire.Plan, id: UUID, in db: Database) throws
        -> [ScheduledDropInVisit] {
        guard let host = root.soloHostID, root.groupID == nil, root.clientID == nil, !root.usesOwnSessions else {
            throw PracticeSyncImportError.unsupportedPayload
        }
        let ending: ScheduledDropIn.Ending
        if let count = root.visitCount { ending = .visits(count) }
        else if let end = root.endDate { ending = .through(end) }
        else { throw PracticeSyncImportError.unsupportedPayload }
        let schedule = ScheduledDropIn(id: id, seriesID: root.seriesID, groupID: host, person: .guest,
                                       startDate: root.startDate, ending: ending, soloHostID: host)
        return try previewScheduledDropIn(schedule, slots: standingSlots(in: db), in: db).visits
    }

    func scheduledDropInPlans(in db: Database, seriesID: UUID?, bookingStates: [BookingState]? = nil) throws
        -> [ScheduledDropInPlan] {
        let schedules = try ScheduledDropIns.schedules(in: db, seriesID: seriesID)
        return try scheduledDropInProjectors(for: schedules, seriesID: seriesID, bookingStates: bookingStates, in: db)
            .map { $0.plan(stoppedBefore: $0.schedule.stoppedBefore) }
    }

    func scheduledDropInProjectors(for schedules: [ScheduledDropIn], seriesID: UUID?, bookingStates: [BookingState]? = nil,
                                   in db: Database) throws -> [ScheduledDropInPlanProjector] {
        guard !schedules.isEmpty else { return [] }
        let skipped = try ScheduledDropIns.savedSkips(in: db, seriesID: seriesID)
        let revisions = try ScheduledDropIns.revisions(in: db, seriesID: seriesID)
        let slotsBySeries = Dictionary(grouping: try standingSlots(in: db), by: \.seriesID)
        let bookings = try bookingStates ?? self.bookingStates(in: db)
        let projections = Dictionary(uniqueKeysWithValues: Set(schedules.map(\.seriesID)).map { id in
            (id, dropInProjection(slots: slotsBySeries[id, default: []], bookings: bookings))
        })
        return schedules.compactMap { schedule in
            projections[schedule.seriesID].map { projection in
                ScheduledDropInPlanProjector(schedule: schedule, projection: projection,
                                            skips: skipped[schedule.id, default: []],
                                            revisions: revisions[schedule.id, default: []])
            }
        }
    }

    private func dropInProjection(slots: [StandingSlot], bookings: [BookingState]) -> ScheduledDropInProjection {
        let slotIDs = Set(slots.map(\.id))
        return ScheduledDropInProjection(slots: slots, bookings: bookings.filter { booking in
            booking.heads.contains { $0.standingSlotID.map(slotIDs.contains) == true }
        }, timeZone: timeZone)
    }
}

struct ScheduledDropInPlanProjector {
    let schedule: ScheduledDropIn
    fileprivate let projection: ScheduledDropInProjection
    fileprivate let skips: Set<UUID>
    fileprivate let revisions: [ScheduledDropInRevision]

    func plan(stoppedBefore: String?) -> ScheduledDropInPlan {
        func visits(from startDate: String, ending: ScheduledDropIn.Ending) -> [ScheduledDropInVisit] {
            let projected = ScheduledDropIn(id: schedule.id, seriesID: schedule.seriesID, groupID: schedule.groupID,
                                            person: schedule.person, startDate: startDate, ending: ending,
                                            stoppedBefore: stoppedBefore, usesOwnSessions: schedule.usesOwnSessions,
                                            soloHostID: schedule.soloHostID)
            return projection.visits(for: projected, skipping: skips)
        }

        var result = visits(from: schedule.startDate, ending: schedule.ending)
        for change in revisions {
            result.removeAll { $0.occurrenceDate >= change.fromDate }
            result.append(contentsOf: visits(from: change.fromDate, ending: change.ending))
        }
        return ScheduledDropInPlan(schedule: schedule, visits: result, revisions: revisions)
    }
}
