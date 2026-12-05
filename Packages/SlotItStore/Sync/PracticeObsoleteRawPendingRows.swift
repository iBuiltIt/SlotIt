import Foundation
import GRDB

/// Stores recovery evidence for local intents from their original database rows.
/// The SQLite storage classes and bytes are independent of the portable backup codec.
enum PracticeObsoleteRawPendingRows {
    enum Cell: Codable, Equatable {
        case null
        case integer(Int64)
        case realBits(UInt64)
        case text(Data)
        case blob(Data)
    }

    struct StoredRow: Codable, Equatable {
        let table: String
        let columns: [String: Cell]
        let arrivalOrder: Int64?
    }

    struct Pending: Codable, Equatable {
        let intent: StoredRow
        let operation: StoredRow
        let relations: [StoredRow]
    }

    static func outboxTables(in db: Database) throws -> [String] {
        try String.fetchAll(db, sql: """
            SELECT name FROM sqlite_master
            WHERE type = 'table' AND name GLOB '*_outbox' AND name NOT GLOB 'practice_sync_*'
            ORDER BY name
            """)
    }

    static func capture(in db: Database) throws -> [(id: UUID, pending: Pending)] {
        // Ledger intents and binding-scoped envelopes have dedicated codecs.
        let tables = try outboxTables(in: db).filter { $0 != "ledger_outbox" }
        var result: [(UUID, Pending)] = []
        for table in tables {
            let keys = try db.foreignKeys(on: table)
            guard !keys.isEmpty, keys.allSatisfy({ $0.mapping.count == 1 }) else {
                throw PracticeSyncImportError.unsupportedStream(table)
            }
            for intent in try rows(in: table, db: db) {
                let targets = try keys.compactMap { key -> (table: String, key: String, value: DatabaseValue, id: UUID)? in
                    let mapping = key.mapping[0]
                    let value: DatabaseValue = intent.row[mapping.origin]
                    guard !value.isNull else { return nil }
                    guard let id = UUID.fromDatabaseValue(value) else { throw PracticeSyncImportError.unsupportedPayload }
                    return (key.destinationTable, mapping.destination, value, id)
                }
                guard targets.count == 1, let target = targets.first else { throw PracticeSyncImportError.unsupportedPayload }
                if try isEnrolled(target.value, in: target.table, db: db) { continue }

                let operations = try rows(in: target.table, matching: target.key, value: target.value, db: db)
                guard operations.count == 1, let operation = operations.first else { throw PracticeSyncImportError.unsupportedPayload }
                let related = try relations(for: operation.row, table: target.table, id: target.value, db: db)
                result.append((target.id, Pending(intent: intent.stored, operation: operation.stored, relations: related)))
            }
        }
        return result
    }

    private static func isEnrolled(_ id: DatabaseValue, in table: String, db: Database) throws -> Bool {
        switch table {
        case "appointment_op":
            return try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM practice_sync_booking_outbox WHERE op_id = ?)", arguments: [id]) == true
        case "client_profile_op":
            return try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM practice_sync_profile_outbox WHERE op_id = ?)", arguments: [id]) == true
        default: return false
        }
    }

    private static func relations(for operation: Row, table: String, id: DatabaseValue, db: Database) throws -> [StoredRow] {
        let keys: [(String, String)]
        switch table {
        case "appointment_op": keys = [("appointment_parent", "child_id")]
        case "client_profile_op":
            keys = [("client_profile_parent", "revision_id"), ("client_revision", "id"),
                    (ClientProfileConflictRecords.choiceTable, "revision_id")]
        case "client_group_revision":
            keys = [("client_group_member", "added_revision_id"), ("client_group_revision_member", "revision_id"),
                    ("client_group_parent", "revision_id"),
                    ("client_group_schedule_handover", "revision_id")]
        case "planned_attendees_revision": keys = [("planned_attendees_parent", "revision_id"), ("planned_attendees_restoration", "id")]
        case "session_attention_op": keys = [("session_attention_parent", "revision_id")]
        case "session_note_op": keys = [(PracticeSessionNoteResolutionRecords.parentsTable, "revision_id"),
                                         (PracticeSessionNoteResolutionRecords.evidenceTable, "revision_id")]
        case "standing_slot": keys = [("standing_slot_revision", "replacement_id"), ("client_group_schedule_handover", "standing_id")]
        case "standing_slot_revision": keys = [("standing_slot", "id")]
        default: keys = []
        }
        var result = try keys.flatMap { table, key in
            try rows(in: table, matching: key, value: id, db: db).map(\.stored)
        }
        if table == "client_group_revision", (operation["predecessor_id"] as DatabaseValue).isNull {
            result += try rows(in: "client_group", matching: "id", value: operation["group_id"], db: db).map(\.stored)
        }
        return result
    }

    private static func rows(in table: String, matching key: String? = nil, value: DatabaseValue = .null, db: Database)
        throws -> [(row: Row, stored: StoredRow)] {
        let columns = try db.columns(in: table).map(\.name)
        let predicates = key.map { " WHERE \(quoted($0)) = ?" } ?? ""
        let originalBytes = columns.map { "CAST(\(quoted($0)) AS BLOB)" }.joined(separator: ", ")
        let keepsArrivalOrder = ["scheduled_drop_in_revision", "scheduled_drop_in_history"].contains(table)
        let order = keepsArrivalOrder ? "rowid" : columns.map(quoted).joined(separator: ", ")
        let records = try Row.fetchAll(db, sql: """
            SELECT *, \(originalBytes), rowid FROM \(quoted(table))\(predicates) ORDER BY \(order)
            """, arguments: key == nil ? [] : [value])
        return records.map { row in
            let values = columns.enumerated().map { index, column in
                (column, cell(row[index], textBytes: row[columns.count + index]))
            }
            let arrivalOrder: Int64? = keepsArrivalOrder ? row[columns.count * 2] : nil
            return (row, StoredRow(table: table, columns: Dictionary(uniqueKeysWithValues: values), arrivalOrder: arrivalOrder))
        }
    }

    private static func cell(_ value: DatabaseValue, textBytes: @autoclosure () -> Data) -> Cell {
        switch value.storage {
        case .null: .null
        case .int64(let number): .integer(number)
        case .double(let number): .realBits(number.bitPattern)
        case .string: .text(textBytes())
        case .blob(let bytes): .blob(bytes)
        }
    }

    static func quoted(_ identifier: String) -> String {
        "\"" + identifier.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }
}

extension PracticeStore {
    /// Count saved business intents once each, including edits waiting for dependencies.
    package func localPracticeSyncPendingCount(for binding: PracticeSyncBinding) throws -> Int {
        try db.read { db in
            try PracticeBookingSync.requireBinding(binding, in: db)
            return try PracticeObsoleteRawPendingRows.outboxTables(in: db).reduce(0) { total, table in
                let sql = "SELECT COUNT(*) FROM \(PracticeObsoleteRawPendingRows.quoted(table))"
                return total + (try Int.fetchOne(db, sql: sql) ?? 0)
            }
        }
    }
}
