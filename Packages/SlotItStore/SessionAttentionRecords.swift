import Foundation
import GRDB
import SlotItDomain

public enum SessionAttentionError: Error, Equatable {
    case chooseFutureDate, issueChanged
}

enum SessionAttentionRecords {
    static let reviewMigration = "session-attention-choices"

    static func migrateReviews(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE session_attention_parent (
                revision_id TEXT NOT NULL REFERENCES session_attention_op(id),
                parent_id TEXT NOT NULL REFERENCES session_attention_op(id),
                PRIMARY KEY (revision_id, parent_id),
                CHECK (revision_id != parent_id)
            );
            CREATE INDEX session_attention_parent_by_parent ON session_attention_parent (parent_id);
            """)
    }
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
            AND NOT EXISTS (SELECT 1 FROM session_attention_parent parent WHERE parent.parent_id = op.id)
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
        let wire = PracticeSessionAttentionSyncWire(issue.key, predecessorID: issue.revisionID, wakeDate: wakeDay)
        try insert(wire, id: id, in: db)
        try db.execute(sql: "INSERT INTO session_attention_outbox VALUES (?)", arguments: [id])
        if let binding { try PracticeSessionAttentionSyncOutbox.enroll(wire, id: id, binding: binding, in: db) }
    }

    static func insert(_ wire: PracticeSessionAttentionSyncWire, id: UUID, in db: Database) throws {
        try db.execute(sql: "INSERT INTO session_attention_op VALUES (?, ?, ?, ?, ?, ?, ?)",
                       arguments: [id, wire.visitID, wire.issue, wire.subject, wire.context, wire.predecessorID, wire.wakeDate])
        for parent in wire.otherParents ?? [] {
            try db.execute(sql: "INSERT INTO session_attention_parent VALUES (?, ?)", arguments: [id, parent])
        }
    }
}
