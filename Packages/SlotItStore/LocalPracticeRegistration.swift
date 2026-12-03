import GRDB

enum LocalPracticeRegistration {
    static let migration = "local-practice-registration"

    static func migrate(_ db: Database) throws {
        try db.execute(sql: """
            ALTER TABLE backup_state ADD COLUMN started_locally INTEGER NOT NULL DEFAULT 0
                CHECK (started_locally IN (0, 1))
            """)
    }

    static func start(in db: Database) throws {
        try db.execute(sql: "UPDATE backup_state SET started_locally = 1 WHERE id = 1")
    }
}

extension PracticeStore {
    public func hasStartedLocalPractice() throws -> Bool {
        try db.read { try Bool.fetchOne($0, sql: "SELECT started_locally FROM backup_state WHERE id = 1") == true }
    }

    /// A deliberate local start is durable even when the practice has no business records yet.
    public func startLocalPractice() throws {
        try db.write { db in
            guard try !PracticeSyncLocalStore.preventsLocalRestore(in: db) else { throw PracticeBackupError.occupied }
            try LocalPracticeRegistration.start(in: db)
        }
    }
}
