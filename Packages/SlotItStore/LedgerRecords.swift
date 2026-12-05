import Foundation
import GRDB
import SlotItDomain

enum LedgerRecords {
    static let migration = "attendance-and-prepaid-ledger"

    static func migrate(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE ledger_op (
                id TEXT PRIMARY KEY NOT NULL,
                client_id TEXT REFERENCES client_revision(client_id),
                created_at REAL NOT NULL,
                payload BLOB NOT NULL
            );
            CREATE INDEX ledger_client_history ON ledger_op(client_id, created_at);
            CREATE TABLE ledger_outbox (op_id TEXT PRIMARY KEY NOT NULL REFERENCES ledger_op(id));
            """)
    }

    static func entries(in db: Database) throws -> [LedgerEntry] {
        let decoder = JSONDecoder()
        return try Data.fetchAll(db, sql: "SELECT payload FROM ledger_op ORDER BY created_at, id").map {
            try decoder.decode(LedgerEntry.self, from: $0)
        }
    }

    // A compound payment also appends a purchase row, but it must travel with its attendance decision.
    static func append(_ entry: LedgerEntry, pendingUpload: Bool = true, standalonePurchase: Bool = false,
                       standaloneFirstAttendance: Bool = false, in db: Database) throws {
        let payload = try JSONEncoder().encode(entry)
        try db.execute(sql: "INSERT INTO ledger_op VALUES (?, ?, ?, ?)", arguments: [
            entry.id, entry.clientID, entry.recordedAt.timeIntervalSince1970, payload
        ])
        if pendingUpload {
            try db.execute(sql: "INSERT INTO ledger_outbox VALUES (?)", arguments: [entry.id])
            let typed = try standaloneFirstAttendance && PracticeSoloAttendanceTypedOutbox.enroll(entry, payload: payload, in: db)
            if !typed {
                try PracticeLedgerSyncOutbox.enroll(entry, payload: payload, standalonePurchase: standalonePurchase, in: db)
            }
            if case .groupAttendance(let attendance) = entry.fact,
               try GroupDisbandCredit.releasedGroup(for: attendance,
                   lookup: { try PracticeLedgerSyncWire.stored($0, in: db)?.entry }) != nil {
                try GroupDisbandProjection.reconcileRosters(in: db)
            }
        }
    }
}
