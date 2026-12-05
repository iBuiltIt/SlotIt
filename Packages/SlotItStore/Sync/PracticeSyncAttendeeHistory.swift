import Foundation
import GRDB
import SlotItDomain

enum PracticeSyncAttendeeHistory {
    private enum Participant: Hashable {
        case solo(UUID)
        case group(UUID)
    }

    private struct Scope: Hashable {
        let seriesID: UUID
        let participant: Participant
    }

    private struct Schedule {
        let start: String
        let clientID: UUID?
    }

    private enum HistorySubject: Hashable {
        case plan
        case stop
        case revision(UUID)

        init(_ value: DatabaseValue) throws {
            switch String.fromDatabaseValue(value) {
            case "plan": self = .plan
            case "stop": self = .stop
            default:
                guard let id = UUID.fromDatabaseValue(value) else { throw PracticeSyncImportError.unsupportedPayload }
                self = .revision(id)
            }
        }
    }

    private struct HistoryKey: Hashable {
        let scheduleID: UUID
        let subject: HistorySubject
    }

    static func validate(in db: Database, zone: TimeZone) throws {
        let schedules = try readSchedules(in: db, zone: zone)
        try PracticeRecurringStopChoices.validate(in: db, zone: zone)
        let stops = try readStops(in: db, schedules: schedules, zone: zone)
        let revisions = try validateRevisions(in: db, schedules: schedules, zone: zone)
        try validateHistory(in: db, schedules: schedules, stops: stops, revisions: revisions, zone: zone)
        for row in try Row.fetchAll(db, sql: "SELECT schedule_id, occurrence_id FROM scheduled_drop_in_skip") {
            let scheduleID: UUID = try row.decode(forColumn: "schedule_id")
            _ = try row.decode(UUID.self, forColumn: "occurrence_id")
            guard schedules[scheduleID] != nil else { throw PracticeSyncImportError.unsupportedPayload }
        }
        try validatePlans(in: db, schedules: schedules)
    }

    private static func readSchedules(in db: Database, zone: TimeZone) throws -> [UUID: Schedule] {
        let rows = try Row.fetchAll(db, sql: "SELECT * FROM scheduled_drop_in")
        guard !rows.isEmpty else { return [:] }
        let clients = try Set(UUID.fetchAll(db, sql: "SELECT client_id FROM client_revision"))
        let scopes = try standingScopes(in: db)
        var schedules: [UUID: Schedule] = [:]
        for row in rows {
            let id: UUID = try row.decode(forColumn: "id")
            let seriesID: UUID = try row.decode(forColumn: "series_id")
            let group: UUID? = try row.decode(forColumn: "group_id")
            let host: UUID? = try row.decode(forColumn: "solo_host_id")
            let owner: Participant
            switch (group, host) {
            case (let group?, nil): owner = .group(group)
            case (nil, let host?): owner = .solo(host)
            default: throw PracticeSyncImportError.unsupportedPayload
            }
            guard scopes.contains(Scope(seriesID: seriesID, participant: owner))
            else { throw PracticeSyncImportError.unsupportedPayload }
            let client: UUID? = try row.decode(forColumn: "client_id")
            let ownSessions: Int = try row.decode(forColumn: "own_sessions")
            guard ownSessions == 0 || ownSessions == 1,
                  client.map(clients.contains) ?? (ownSessions == 0), client == nil || client != host
            else { throw PracticeSyncImportError.unsupportedPayload }
            let start: String = try row.decode(forColumn: "start_date")
            try validateEnding(row, startsOn: start, zone: zone)
            schedules[id] = Schedule(start: start, clientID: client)
        }
        return schedules
    }

    static func hasReplayScope(for plan: PracticeRecurringAttendeeWire.Plan, in db: Database) throws -> Bool {
        let participant: Participant
        if let group = plan.groupID { participant = .group(group) }
        else if let host = plan.soloHostID { participant = .solo(host) }
        else { return false }
        return try standingScopes(in: db, excludingQuarantined: true)
            .contains(Scope(seriesID: plan.seriesID, participant: participant))
    }

    private static func standingScopes(in db: Database, excludingQuarantined: Bool = false) throws -> Set<Scope> {
        let rows = try Row.fetchAll(db, sql: """
            SELECT COALESCE(recurrence.series_id, slot.id) AS series_id, slot.client_id,
                   slot.group_id, founding.group_id AS transferred_group_id
            FROM standing_slot slot
            LEFT JOIN standing_slot_revision recurrence ON recurrence.replacement_id = slot.id
            LEFT JOIN client_group_schedule_handover handover ON handover.standing_id = slot.id
            LEFT JOIN client_group_revision founding ON founding.id = handover.revision_id
            WHERE NOT ? OR NOT EXISTS (
                SELECT 1 FROM practice_sync_received receipt
                WHERE receipt.quarantined AND receipt.op_id IN (slot.id, recurrence.series_id, founding.id)
            )
            """, arguments: [excludingQuarantined])
        var scopes: Set<Scope> = []
        for row in rows {
            let series: UUID = try row.decode(forColumn: "series_id")
            if let group: UUID = try row.decode(forColumn: "group_id") {
                scopes.insert(Scope(seriesID: series, participant: .group(group)))
            } else {
                let host: UUID = try row.decode(forColumn: "client_id")
                scopes.insert(Scope(seriesID: series, participant: .solo(host)))
                if let group: UUID = try row.decode(forColumn: "transferred_group_id") {
                    scopes.insert(Scope(seriesID: series, participant: .group(group)))
                }
            }
        }
        return scopes
    }

    private static func readStops(in db: Database, schedules: [UUID: Schedule], zone: TimeZone) throws -> Set<UUID> {
        var stops: Set<UUID> = []
        for row in try Row.fetchAll(db, sql: "SELECT * FROM scheduled_drop_in_stop") {
            let id: UUID = try row.decode(forColumn: "id")
            let schedule: UUID = try row.decode(forColumn: "schedule_id")
            let effectiveDate: String = try row.decode(forColumn: "effective_date")
            guard schedules[schedule] != nil, id == ScheduledDropIns.initialStopID(scheduleID: schedule, date: effectiveDate)
            else { throw PracticeSyncImportError.unsupportedPayload }
            stops.insert(schedule)
            try validateDate(effectiveDate, zone: zone)
        }
        return stops
    }

    private static func validateRevisions(in db: Database, schedules: [UUID: Schedule], zone: TimeZone) throws -> [UUID: UUID] {
        var owners: [UUID: UUID] = [:]
        for row in try Row.fetchAll(db, sql: "SELECT * FROM scheduled_drop_in_revision ORDER BY rowid") {
            let id: UUID = try row.decode(forColumn: "id")
            let schedule: UUID = try row.decode(forColumn: "schedule_id")
            let previous: UUID? = try row.decode(forColumn: "previous_id")
            let from: String = try row.decode(forColumn: "from_date")
            let ownSessions: Int? = try row.decode(forColumn: "own_sessions")
            let mergedWith: UUID? = try row.decode(forColumn: "merged_with_id")
            let observedUndo: UUID? = try row.decode(forColumn: "observed_undo_id")
            // Undo can hide an edit and allow a later edit to name an older
            // predecessor. The original insertion order still governs replay.
            guard let source = schedules[schedule], from >= source.start,
                  previous.map({ owners[$0] == schedule }) != false,
                  mergedWith.map({ owners[$0] == schedule }) != false,
                  ownSessions == nil || ownSessions == 0 || (ownSessions == 1 && source.clientID != nil)
            else { throw PracticeSyncImportError.unsupportedPayload }
            try validateEnding(row, startsOn: from, zone: zone)
            if let mergedWith { try PracticeRecurringAttendeeChanges.validateMerge(id, first: previous, second: mergedWith, in: db) }
            if let observedUndo { try PracticeRecurringAttendeeChanges.validateUndoDecision(id, observing: observedUndo, in: db) }
            owners[id] = schedule
        }
        return owners
    }

    private static func validateHistory(in db: Database, schedules: [UUID: Schedule], stops: Set<UUID>,
                                        revisions: [UUID: UUID], zone: TimeZone) throws {
        var previousByKey: [HistoryKey: UUID] = [:]
        for row in try Row.fetchAll(db, sql: "SELECT * FROM scheduled_drop_in_history ORDER BY rowid") {
            let id: UUID = try row.decode(forColumn: "id")
            let schedule: UUID = try row.decode(forColumn: "schedule_id")
            let previous: UUID? = try row.decode(forColumn: "previous_id")
            let subject = try HistorySubject(row["subject"])
            let key = HistoryKey(scheduleID: schedule, subject: subject)
            guard schedules[schedule] != nil, previous == previousByKey[key]
            else { throw PracticeSyncImportError.unsupportedPayload }
            switch subject {
            case .plan: break
            case .revision(let revision):
                guard revisions[revision] == schedule else { throw PracticeSyncImportError.unsupportedPayload }
                if try PracticeRecurringAttendeeChanges.isMergeParticipant(revision, in: db) {
                    guard try Bool.fetchOne(db, sql: """
                        SELECT EXISTS(SELECT 1 FROM scheduled_drop_in_revision WHERE schedule_id = ? AND observed_undo_id = ?)
                        """, arguments: [schedule, id]) == true else { throw PracticeSyncImportError.unsupportedPayload }
                }
            case .stop:
                guard stops.contains(schedule) else { throw PracticeSyncImportError.unsupportedPayload }
                if let date: String = try row.decode(forColumn: "effective_date") {
                    try validateDate(date, zone: zone)
                }
                if let observed: UUID = try row.decode(forColumn: "observed_stop_id"),
                   try PracticeRecurringStopChoices.graph(for: schedule, in: db).dates[observed] == nil {
                    throw PracticeSyncImportError.unsupportedPayload
                }
            }
            previousByKey[key] = id
        }
    }

    private static func validatePlans(in db: Database, schedules: [UUID: Schedule]) throws {
        let rows = try Row.fetchAll(db, sql: "SELECT * FROM planned_attendees_revision")
        guard !rows.isEmpty else { return }
        try RevisionStream.attendees.validateHistory(in: db)
        let clients = try Set(UUID.fetchAll(db, sql: "SELECT client_id FROM client_revision"))
        var plans: [UUID: (visitID: UUID, revision: PlannedAttendeeRevision)] = [:]
        var guestIDs: [UUID: Set<UUID>] = [:]
        for row in rows {
            // A proposed repeating visit may have a plan before it is booked.
            let visit: UUID = try row.decode(forColumn: "visit_id")
            let revision = try PlannedAttendeeRevision(row)
            guard revision.removedRecurring.allSatisfy({ schedules[$0] != nil }),
                  Set(revision.dropIns.map(\.id)).count == revision.dropIns.count,
                  Set(revision.dropIns.map(\.attendeeID)).count == revision.dropIns.count
            else { throw PracticeSyncImportError.unsupportedPayload }
            for dropIn in revision.dropIns {
                switch dropIn.person {
                case .client(let id):
                    guard clients.contains(id) else { throw PracticeSyncImportError.unsupportedPayload }
                case .guest:
                    guard !dropIn.usesOwnSessions else { throw PracticeSyncImportError.unsupportedPayload }
                    guestIDs[visit, default: []].insert(dropIn.id)
                }
            }
            plans[revision.id] = (visit, revision)
        }
        for plan in plans.values {
            for attendee in plan.revision.away {
                switch attendee {
                case .client(let id):
                    guard clients.contains(id) else { throw PracticeSyncImportError.unsupportedPayload }
                case .guest(let id):
                    guard guestIDs[plan.visitID, default: []].contains(id) ||
                          schedules[id].map({ $0.clientID == nil }) == true
                    else { throw PracticeSyncImportError.unsupportedPayload }
                }
            }
        }
        let restorations = try Row.fetchAll(db, sql: "SELECT * FROM planned_attendees_restoration")
        let restorationIDs = try Set(restorations.map { try $0.decode(UUID.self, forColumn: "id") })
        for row in restorations {
            let id: UUID = try row.decode(forColumn: "id")
            let restored: UUID? = try row.decode(forColumn: "restored_id")
            guard let plan = plans[id] else { throw PracticeSyncImportError.unsupportedPayload }
            if let restored {
                guard !restorationIDs.contains(restored), let original = plans[restored], original.visitID == plan.visitID,
                      plan.revision.hasSamePlan(as: original.revision)
                else { throw PracticeSyncImportError.unsupportedPayload }
            } else {
                guard plan.revision.away.isEmpty, plan.revision.dropIns.isEmpty, plan.revision.removedRecurring.isEmpty
                else { throw PracticeSyncImportError.unsupportedPayload }
            }
        }
    }

    private static func validateEnding(_ row: Row, startsOn start: String, zone: TimeZone) throws {
        try validateDate(start, zone: zone)
        if let end: String = try row.decode(forColumn: "end_date") {
            try validateDate(end, zone: zone)
            guard end >= start else { throw PracticeSyncImportError.unsupportedPayload }
        }
    }

    private static func validateDate(_ date: String, zone: TimeZone) throws {
        _ = try AppointmentTime(civilDate: date, minuteOfDay: 720, zone: zone, duration: 1)
    }
}
