import Foundation
import GRDB
import SlotItDomain

public enum SessionAttentionError: Error, Equatable {
    case chooseFutureDate, issueChanged
}

enum SessionAttentionRecords {
    static let migration = "session-attention"

    static func migrate(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE session_attention_op (
                id TEXT PRIMARY KEY NOT NULL,
                visit_id TEXT NOT NULL,
                issue TEXT NOT NULL,
                subject TEXT NOT NULL,
                context TEXT NOT NULL,
                predecessor_id TEXT REFERENCES session_attention_op(id),
                wake_date TEXT
            );
            CREATE INDEX session_attention_predecessor ON session_attention_op(predecessor_id);
            CREATE TABLE session_attention_outbox (
                op_id TEXT PRIMARY KEY NOT NULL REFERENCES session_attention_op(id)
            );
            """)
    }

    static func current(in db: Database, calendar: Calendar) throws -> [SessionAttention.Key: SessionAttention] {
        let rows = try Row.fetchAll(db, sql: """
            SELECT * FROM session_attention_op AS op
            WHERE NOT EXISTS (
                SELECT 1 FROM session_attention_op AS next WHERE next.predecessor_id = op.id
            )
            """)
        var current: [SessionAttention.Key: SessionAttention] = [:]
        for row in rows {
            guard let kind = SessionAttention.Kind(rawValue: row["issue"]) else {
                throw SessionAttentionError.issueChanged
            }
            let key = SessionAttention.Key(visitID: row["visit_id"], kind: kind,
                                           subject: row["subject"], context: row["context"])
            let wakeDay: String? = row["wake_date"]
            let sleepUntil = try wakeDay.map {
                let noon = try AppointmentTime(civilDate: $0, minuteOfDay: 720, zone: calendar.timeZone, duration: 1)
                return calendar.startOfDay(for: noon.start)
            }
            guard current[key] == nil else { throw SessionAttentionError.issueChanged }
            current[key] = SessionAttention(key: key, revisionID: row["id"], sleepUntil: sleepUntil)
        }
        return current
    }

    static func append(_ issue: SessionAttention, wakeDay: String?, zone: TimeZone, in db: Database) throws {
        let binding = try PracticeSessionAttentionSyncOutbox.prepareLocalEdit(key: issue.key, zone: zone, in: db)
        let id = UUID()
        try db.execute(sql: "INSERT INTO session_attention_op VALUES (?, ?, ?, ?, ?, ?, ?)",
                       arguments: [id, issue.key.visitID, issue.kind.rawValue, issue.key.subject, issue.key.context,
                                   issue.revisionID, wakeDay])
        try db.execute(sql: "INSERT INTO session_attention_outbox VALUES (?)", arguments: [id])
        if let binding {
            let wire = PracticeSessionAttentionSyncWire(issue.key, predecessorID: issue.revisionID, wakeDate: wakeDay)
            try PracticeSessionAttentionSyncOutbox.enroll(wire, id: id, binding: binding, in: db)
        }
    }
}
