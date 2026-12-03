import GRDB

enum PracticeReplacementWriters {
    static let migration = "practice-replacement-writer-epoch"
    static let table = "practice_replacement_writer"

    static func migrate(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE \(table) (id INTEGER PRIMARY KEY CHECK (id = 1), epoch INTEGER NOT NULL);
            INSERT INTO \(table) VALUES (1, 0);
            """)
    }

    /// An editor that opened the previous projection keeps its connection's
    /// epoch. Reopening after replacement admits writes to the new projection.
    static func protect(_ db: Database) throws {
        guard let epoch = try Int.fetchOne(db, sql: "SELECT epoch FROM \(table) WHERE id = 1")
        else { throw PracticeSyncError.headChanged }
        let outboxes = try String.fetchAll(db, sql: """
            SELECT name FROM sqlite_master WHERE type = 'table' AND name GLOB '*_outbox'
            """)
        for table in outboxes + ["client_file_location", "local_practice_draft"] {
            for event in ["INSERT", "UPDATE", "DELETE"] {
                let trigger = PracticeObsoleteRawPendingRows.quoted("replacement_writer_\(table)_\(event)")
                let target = PracticeObsoleteRawPendingRows.quoted(table)
                try db.execute(sql: """
                    CREATE TEMP TRIGGER \(trigger) BEFORE \(event) ON main.\(target)
                    WHEN (SELECT epoch FROM main.\(Self.table) WHERE id = 1) IS NOT \(epoch)
                    BEGIN
                        SELECT RAISE(ABORT, 'Reopen the restored SlotIt practice before editing.');
                    END
                    """)
            }
        }
    }

    static func advance(in db: Database) throws {
        try db.execute(sql: "UPDATE \(table) SET epoch = epoch + 1 WHERE id = 1 AND epoch < ?",
                       arguments: [Int.max])
        guard db.changesCount == 1 else { throw PracticeSyncError.headChanged }
    }
}
