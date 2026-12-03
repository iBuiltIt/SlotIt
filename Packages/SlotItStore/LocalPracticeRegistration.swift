import Foundation
import GRDB

enum LocalPracticeRegistration {
    static let migration = "local-practice-registration"
    static let phoneDevelopmentMigration = "phone-development-setup-creation"

    static func migrate(_ db: Database) throws {
        try db.execute(sql: """
            ALTER TABLE backup_state ADD COLUMN started_locally INTEGER NOT NULL DEFAULT 0
                CHECK (started_locally IN (0, 1))
            """)
    }

    static func migratePhoneDevelopmentSetup(_ db: Database) throws {
        try db.execute(sql: """
            ALTER TABLE backup_state ADD COLUMN created_for_phone_development INTEGER NOT NULL DEFAULT 0
                CHECK (created_for_phone_development IN (0, 1))
            """)
    }

    static func start(in db: Database) throws {
        try db.execute(sql: "UPDATE backup_state SET started_locally = 1, created_for_phone_development = 0 WHERE id = 1")
    }
}

extension PracticeStore {
    public func localPracticeID() throws -> UUID {
        try db.read { db in
            guard let id = try UUID.fetchOne(db, sql: "SELECT practice_id FROM backup_state WHERE id = 1")
            else { throw PracticeSyncError.wrongPractice }
            return id
        }
    }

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

    /// The explicit fixture setup action records creation in the same transaction as starting the practice.
    public func startPhoneDevelopmentSetupPractice() throws {
        try db.write { db in
            guard try !PracticeSyncLocalStore.preventsLocalRestore(in: db) else { throw PracticeBackupError.occupied }
            try db.execute(sql: """
                UPDATE backup_state SET started_locally = 1, created_for_phone_development = 1
                WHERE id = 1 AND (started_locally = 0 OR created_for_phone_development = 1)
                """)
            guard db.changesCount == 1 else { throw PracticeBackupError.occupied }
        }
    }

    public func wasCreatedForPhoneDevelopmentSetup() throws -> Bool {
        try db.read { try Bool.fetchOne($0, sql: """
            SELECT started_locally = 1 AND created_for_phone_development = 1 FROM backup_state WHERE id = 1
            """) == true }
    }
}
