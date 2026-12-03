import Foundation
import GRDB
import SlotItDomain

public struct RecurringAttendeeStopSelection: Equatable, Sendable {
    public let id: UUID
    public let planID: UUID
    public let selectedHeadID: UUID
    public let date: String
}

extension PracticeStore {
    public func resolveRecurringAttendeeStop(for planID: UUID, keeping headID: UUID, expectedHeads: Set<UUID>,
                                             binding: PracticeSyncBinding, id: UUID = UUID()) throws -> RecurringAttendeeStopSelection {
        try db.write { db in
            try PracticeBookingSync.requireActiveBinding(binding, in: db)
            if let chosen = try PracticeRecurringStopChoices.choice(id, in: db) {
                guard chosen.planID == planID, chosen.selectedHeadID == headID, Set(chosen.parentIDs) == expectedHeads,
                      try !PracticeBookingSync.isQuarantined(id, in: db)
                else { throw PracticeSyncError.operationIdentityCollision }
                let canonical = PracticeRecurringStopChoices.Choice(planID: planID, selectedHeadID: headID,
                    parentIDs: expectedHeads.sorted { $0.uuidString < $1.uuidString }, effectiveDate: chosen.effectiveDate)
                guard try PracticeRecurringStopChoices.hasPendingIntent(id, binding: binding, in: db) ||
                    PracticeRecurringStopChoiceDelivery.hasDeliveredChoice(canonical, id: id, for: binding, in: db)
                else { throw PracticeSyncError.operationIdentityCollision }
                return RecurringAttendeeStopSelection(id: id, planID: planID, selectedHeadID: headID, date: chosen.effectiveDate)
            }
            guard id != binding.practiceID, !expectedHeads.contains(id), expectedHeads.contains(headID),
                  try PracticeBookingSync.variants(for: id, in: db).isEmpty,
                  try !PracticeStore.containsBaselineOperationID(id, in: db)
            else { throw PracticeSyncError.operationIdentityCollision }

            let known = try PracticeRecurringAttendeeReplay.receivedStops(for: binding, zone: timeZone, in: db)
            let review = try PracticeRecurringAttendeeReplay.review(planID: planID, stops: known[planID, default: []], in: db)
            let graph = try PracticeRecurringStopChoices.graph(for: planID, in: db)
            guard review.status == .competingDates, Set(review.candidates.map(\.id)) == expectedHeads,
                  graph.heads == expectedHeads, let date = graph.dates[headID]
            else { throw ScheduledDropInError.scheduleChanged }

            let choice = PracticeRecurringStopChoices.Choice(planID: planID, selectedHeadID: headID,
                parentIDs: expectedHeads.sorted { $0.uuidString < $1.uuidString }, effectiveDate: date)
            try PracticeRecurringStopChoices.author(choice, id: id, binding: binding, in: db)
            return RecurringAttendeeStopSelection(id: id, planID: planID, selectedHeadID: headID, date: date)
        }
    }
}

enum PracticeRecurringStopChoices {
    static let migration = "recurring-attendee-stop-choices"
    static let recordType = "scheduled-drop-in-stop-choice-v1"

    struct Choice: Codable, Equatable {
        let planID: UUID
        let selectedHeadID: UUID
        let parentIDs: [UUID]
        let effectiveDate: String
    }

    struct Graph {
        let dates: [UUID: String]
        let parents: [UUID: Set<UUID>]
        let heads: Set<UUID>
        let visibleID: UUID?
    }

    static func migrate(_ db: Database) throws {
        // Restore and setup protection is installed as persistent triggers on
        // this legacy outbox. Recreate it exactly after removing plan uniqueness.
        let triggers = try String.fetchAll(db, sql: """
            SELECT sql FROM sqlite_master WHERE type = 'trigger' AND tbl_name = 'scheduled_drop_in_stop_outbox'
            """)
        try db.execute(sql: """
            CREATE TEMP TABLE old_recurring_stop_pending AS SELECT op_id FROM scheduled_drop_in_stop_outbox;
            DROP TABLE scheduled_drop_in_stop_outbox;
            CREATE TABLE expanded_recurring_stop (
                id TEXT PRIMARY KEY NOT NULL,
                schedule_id TEXT NOT NULL REFERENCES scheduled_drop_in(id),
                effective_date TEXT NOT NULL,
                CHECK (id != schedule_id)
            );
            INSERT INTO expanded_recurring_stop SELECT * FROM scheduled_drop_in_stop;
            DROP TABLE scheduled_drop_in_stop;
            ALTER TABLE expanded_recurring_stop RENAME TO scheduled_drop_in_stop;
            CREATE INDEX scheduled_drop_in_stop_plan ON scheduled_drop_in_stop(schedule_id);
            CREATE TABLE scheduled_drop_in_stop_outbox (
                op_id TEXT PRIMARY KEY NOT NULL REFERENCES scheduled_drop_in_stop(id)
            );
            INSERT INTO scheduled_drop_in_stop_outbox SELECT op_id FROM old_recurring_stop_pending;
            DROP TABLE old_recurring_stop_pending;

            CREATE TABLE scheduled_drop_in_stop_choice (
                id TEXT PRIMARY KEY NOT NULL,
                schedule_id TEXT NOT NULL REFERENCES scheduled_drop_in(id),
                selected_head_id TEXT NOT NULL,
                effective_date TEXT NOT NULL,
                payload_json TEXT NOT NULL
            );
            CREATE INDEX scheduled_drop_in_stop_choice_plan ON scheduled_drop_in_stop_choice(schedule_id);
            CREATE TABLE scheduled_drop_in_stop_choice_parent (
                choice_id TEXT NOT NULL REFERENCES scheduled_drop_in_stop_choice(id),
                parent_id TEXT NOT NULL,
                CHECK (choice_id != parent_id),
                PRIMARY KEY (choice_id, parent_id)
            );
            CREATE TABLE scheduled_drop_in_stop_visible (
                schedule_id TEXT PRIMARY KEY NOT NULL REFERENCES scheduled_drop_in(id),
                head_id TEXT
            );
            CREATE TABLE scheduled_drop_in_stop_evidence (
                stop_id TEXT PRIMARY KEY NOT NULL REFERENCES scheduled_drop_in_stop(id),
                payload_json TEXT NOT NULL
            );
            CREATE TABLE scheduled_drop_in_stop_choice_outbox (
                op_id TEXT PRIMARY KEY NOT NULL REFERENCES scheduled_drop_in_stop_choice(id)
            );
            CREATE TABLE practice_sync_recurring_stop_choice_outbox (
                op_id TEXT PRIMARY KEY NOT NULL REFERENCES scheduled_drop_in_stop_choice_outbox(op_id) ON DELETE CASCADE,
                envelope BLOB NOT NULL
            );
            """)
        for trigger in triggers { try db.execute(sql: trigger) }
    }

    static func choice(_ id: UUID, in db: Database) throws -> Choice? {
        guard let bytes = try choiceEvidence(for: id, in: db) else { return nil }
        return try JSONDecoder().decode(Choice.self, from: Data(bytes.utf8))
    }

    static func choiceEvidence(for id: UUID, in db: Database) throws -> String? {
        try String.fetchOne(db, sql: "SELECT payload_json FROM scheduled_drop_in_stop_choice WHERE id = ?", arguments: [id])
    }

    static func hasPendingIntent(_ id: UUID, binding: PracticeSyncBinding, in db: Database) throws -> Bool {
        guard let row = try Row.fetchOne(db, sql: """
            SELECT choice.payload_json, pending.envelope FROM scheduled_drop_in_stop_choice choice
            JOIN practice_sync_recurring_stop_choice_outbox pending ON pending.op_id = choice.id WHERE choice.id = ?
            """, arguments: [id]) else { return false }
        let pending = try JSONDecoder().decode(PracticeSyncStoredOperation.self, from: row["envelope"])
        try PracticeBookingSync.requireAddress(pending, for: binding)
        let expected = PracticeSyncOperation(id: id, recordType: recordType, payloadJSON: row["payload_json"])
        return pending.operation == expected
    }

    static func keepVisible(_ id: UUID?, for planID: UUID, in db: Database) throws {
        try db.execute(sql: """
            INSERT INTO scheduled_drop_in_stop_visible VALUES (?, ?)
            ON CONFLICT(schedule_id) DO UPDATE SET head_id = excluded.head_id
            WHERE head_id IS NOT excluded.head_id
            """, arguments: [planID, id])
    }

    static func graph(for planID: UUID, in db: Database) throws -> Graph {
        let roots = try Row.fetchAll(db, sql: "SELECT id, effective_date FROM scheduled_drop_in_stop WHERE schedule_id = ?", arguments: [planID])
        let choices = try Row.fetchAll(db, sql: "SELECT * FROM scheduled_drop_in_stop_choice WHERE schedule_id = ?", arguments: [planID])
        var dates: [UUID: String] = [:]
        var links: [UUID: Set<UUID>] = [:]
        let edges = try Row.fetchAll(db, sql: """
            SELECT choice_id, parent_id FROM scheduled_drop_in_stop_choice_parent edge
            JOIN scheduled_drop_in_stop_choice choice ON choice.id = edge.choice_id WHERE choice.schedule_id = ?
            """, arguments: [planID])
        for edge in edges {
            let id: UUID = try edge.decode(forColumn: "choice_id")
            links[id, default: []].insert(try edge.decode(forColumn: "parent_id"))
        }
        for row in roots + choices {
            let id: UUID = try row.decode(forColumn: "id")
            guard dates.updateValue(try row.decode(forColumn: "effective_date"), forKey: id) == nil
            else { throw PracticeSyncError.operationIdentityCollision }
        }
        let referenced = Set(links.values.flatMap { $0 })
        let heads = Set(dates.keys).subtracting(referenced)
        let anchor = try Row.fetchOne(db, sql: "SELECT head_id FROM scheduled_drop_in_stop_visible WHERE schedule_id = ?", arguments: [planID])
        let visible: UUID? = anchor == nil && roots.count == 1 && choices.isEmpty ? heads.first : anchor?["head_id"]
        return Graph(dates: dates, parents: links, heads: heads, visibleID: visible)
    }

    static func storeRootEvidence(for id: UUID, exactPayload payload: String, in db: Database) throws {
        try db.execute(sql: "INSERT INTO scheduled_drop_in_stop_evidence VALUES (?, ?) ON CONFLICT DO NOTHING",
                       arguments: [id, payload])
    }

    static func rootEvidence(for id: UUID, in db: Database) throws -> String? {
        try String.fetchOne(db, sql: "SELECT payload_json FROM scheduled_drop_in_stop_evidence WHERE stop_id = ?", arguments: [id])
    }

    static func insert(_ choice: Choice, id: UUID, exactPayload: String, in db: Database) throws {
        try db.execute(sql: "INSERT INTO scheduled_drop_in_stop_choice VALUES (?, ?, ?, ?, ?)",
                       arguments: [id, choice.planID, choice.selectedHeadID, choice.effectiveDate, exactPayload])
        for parent in choice.parentIDs {
            try db.execute(sql: "INSERT INTO scheduled_drop_in_stop_choice_parent VALUES (?, ?)", arguments: [id, parent])
        }
    }

    static func author(_ choice: Choice, id: UUID, binding: PracticeSyncBinding, in db: Database) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let operation = try PracticeRecurringAttendeeWire.choice(choice).operation(id: id)
        try insert(choice, id: id, exactPayload: operation.payloadJSON, in: db)
        let entry = PracticeSyncStoredOperation(operation: operation, address: binding.address(for: id), isBaseline: false)
        try db.execute(sql: "INSERT INTO scheduled_drop_in_stop_choice_outbox VALUES (?)", arguments: [id])
        try db.execute(sql: "INSERT INTO practice_sync_recurring_stop_choice_outbox VALUES (?, ?)",
                       arguments: [id, try encoder.encode(entry)])
        try PracticeBookingSync.remember(entry, asQuarantined: false, in: db)
        try keepVisible(id, for: choice.planID, in: db)
    }

    static func validateReviewedParents(_ parents: Set<UUID>, in links: [UUID: Set<UUID>]) throws {
        for head in parents {
            var seen: Set<UUID> = []
            var pending = Array(links[head, default: []])
            while let ancestor = pending.popLast() {
                guard !parents.contains(ancestor) else { throw PracticeSyncImportError.unsupportedPayload }
                if seen.insert(ancestor).inserted { pending += links[ancestor, default: []] }
            }
        }
    }

    static func validate(in db: Database, zone: TimeZone) throws {
        let plans = try UUID.fetchAll(db, sql: """
            SELECT schedule_id FROM scheduled_drop_in_stop UNION SELECT schedule_id FROM scheduled_drop_in_stop_choice
            UNION SELECT schedule_id FROM scheduled_drop_in_stop_visible
            """)
        for plan in plans {
            let stored = try graph(for: plan, in: db)
            let roots = try Row.fetchAll(db, sql: "SELECT id, effective_date FROM scheduled_drop_in_stop WHERE schedule_id = ?",
                                        arguments: [plan])
            for row in roots {
                let date: String = try row.decode(forColumn: "effective_date")
                guard ScheduledDropIns.initialStopID(scheduleID: plan, date: date) == (try row.decode(forColumn: "id") as UUID)
                else { throw PracticeSyncImportError.unsupportedPayload }
                _ = try AppointmentTime(civilDate: date, minuteOfDay: 720, zone: zone, duration: 1)
            }
            if stored.dates.count > 1, try Bool.fetchOne(db, sql: """
                SELECT EXISTS(SELECT 1 FROM scheduled_drop_in_history WHERE schedule_id = ? AND subject = 'stop')
                """, arguments: [plan]) == true { throw PracticeSyncImportError.unsupportedPayload }
            let allParents = stored.dates.mapValues { _ in Set<UUID>() }.merging(stored.parents) { _, linked in linked }
            let order = try PracticeSessionNoteResolutionRecords.order(allParents)
            guard order.count == stored.dates.count, stored.parents.values.allSatisfy({ $0.isSubset(of: stored.dates.keys) }),
                  stored.visibleID.map({ stored.dates[$0] != nil }) != false,
                  stored.heads.count != 1 || stored.visibleID == stored.heads.first
            else { throw PracticeSyncImportError.unsupportedPayload }
            if stored.heads.count > 1,
               try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM scheduled_drop_in_stop_visible WHERE schedule_id = ?)",
                                 arguments: [plan]) != true {
                throw PracticeSyncImportError.unsupportedPayload
            }
            let choices = try Row.fetchAll(db, sql: "SELECT * FROM scheduled_drop_in_stop_choice WHERE schedule_id = ?", arguments: [plan])
            for row in choices {
                let id: UUID = try row.decode(forColumn: "id")
                let selected: UUID = try row.decode(forColumn: "selected_head_id")
                let date: String = try row.decode(forColumn: "effective_date")
                guard let payload = try choice(id, in: db), let parents = stored.parents[id], parents.count > 1,
                      parents.contains(selected), payload.planID == plan, payload.selectedHeadID == selected,
                      payload.effectiveDate == date, stored.dates[selected] == date,
                      payload.parentIDs.count == parents.count, Set(payload.parentIDs) == parents
                else { throw PracticeSyncImportError.unsupportedPayload }
                try validateReviewedParents(parents, in: stored.parents)
            }
        }
        for row in try Row.fetchAll(db, sql: "SELECT stop_id, payload_json FROM scheduled_drop_in_stop_evidence") {
            let id: UUID = try row.decode(forColumn: "stop_id")
            let payload: String = try row.decode(forColumn: "payload_json")
            let wire = try JSONDecoder().decode(PracticeRecurringAttendeeWire.Stop.self, from: Data(payload.utf8))
            guard wire.id == id, try PracticeRecurringAttendeeWire.Stop.installed(withID: id, in: db) == wire
            else { throw PracticeSyncImportError.unsupportedPayload }
            _ = try AppointmentTime(civilDate: wire.effectiveDate, minuteOfDay: 720, zone: zone, duration: 1)
        }
    }
}
