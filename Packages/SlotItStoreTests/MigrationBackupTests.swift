import Foundation
import GRDB
import SlotItDomain
import SlotItStore
import Testing

private struct MigrationFixture {
    let practice: VacancyPractice
    let store: PracticeStore
    let writer: DatabaseQueue
    let client: Client
    let booking: Appointment

    init() throws {
        let practice = VacancyPractice()
        self.practice = practice
        store = try practice.open()
        client = try store.addClient(name: "Recovery A")
        booking = try store.book(clientID: client.id, at: practice.time("2026-11-23", at: 720))
        try store.recordPurchase(SessionPurchase(date: "2026-11-20", sessions: 5, amount: 40_000), clientID: client.id)
        try store.recordAttendance(AttendanceInput(.attended), appointmentID: booking.id)
        writer = try DatabaseQueue(path: practice.database.path)
        try writer.write { db in
            try db.execute(sql: """
                DROP TABLE backup_state;
                DELETE FROM grdb_migrations WHERE identifier = 'practice-backup-identity';
                CREATE TRIGGER fail_migration BEFORE INSERT ON grdb_migrations
                WHEN NEW.identifier = 'practice-backup-identity'
                BEGIN SELECT RAISE(ABORT,'simulated migration failure'); END;
                """)
        }
    }

    func failToOpen() throws {
        let error = #expect(throws: DatabaseError.self) { try practice.open() }
        #expect(error?.message == "simulated migration failure")
    }

    func renameClient(_ name: String) throws {
        let profile = try store.clientProfile(id: client.id)
        _ = try store.updateClientProfile(clientID: client.id, expectedRevisionID: profile.revisionID,
                                          name: name, details: profile.details)
    }

    func copies() throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: practice.directory, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("Practice.sqlite.before-") && $0.pathExtension == "sqlite" }
    }

    func inspect(_ copy: URL) throws -> (name: String, pending: [String]) {
        var config = Configuration()
        config.readonly = true
        let db = try DatabaseQueue(path: copy.path, configuration: config)
        return try db.read { db in
            #expect(try String.fetchAll(db, sql: "PRAGMA integrity_check") == ["ok"])
            #expect(try String.fetchOne(db, sql: "PRAGMA journal_mode") == "delete")
            #expect(try !db.tableExists("backup_state"))
            #expect(try UUID.fetchAll(db, sql: "SELECT appointment_id FROM appointment_op") == [booking.id])
            let name = try #require(try String.fetchOne(db, sql: "SELECT name FROM current_client"))
            return (name, try Self.pending(in: db))
        }
    }

    static func pending(in db: Database) throws -> [String] {
        try String.fetchAll(db, sql: """
            SELECT 'profile-' || hex(client_op_id) AS op FROM practice_data_outbox
            UNION ALL SELECT 'booking-' || hex(op_id) FROM appointment_outbox
            UNION ALL SELECT 'ledger-' || hex(op_id) FROM ledger_outbox ORDER BY op
            """)
    }

    func repair() throws -> PracticeStore {
        try writer.write { try $0.execute(sql: "DROP TRIGGER fail_migration") }
        return try practice.open()
    }
}

@Test func migrationBackupReusesThreeFailedRetriesAndIncludesCommittedWALOnUpgrade() throws {
    let fixture = try MigrationFixture()
    try fixture.failToOpen()
    let original = try #require(try fixture.copies().first)
    let fileNumber = try FileManager.default.attributesOfItem(atPath: original.path)[.systemFileNumber] as? NSNumber
    for _ in 0..<3 {
        try fixture.failToOpen()
        #expect(try fixture.copies() == [original])
        #expect(try FileManager.default.attributesOfItem(atPath: original.path)[.systemFileNumber] as? NSNumber == fileNumber)
        let names = try FileManager.default.contentsOfDirectory(atPath: fixture.practice.directory.path)
        #expect(names.filter { $0.contains(".before-") || $0.contains(".migration-backup.tmp") } == [original.lastPathComponent])
    }

    let mainBefore = try Data(contentsOf: fixture.practice.database)
    try fixture.renameClient("Recovery B")
    #expect(try Data(contentsOf: fixture.practice.database) == mainBefore)
    try fixture.failToOpen()
    let copies = try fixture.copies()
    #expect(copies.count == 2)
    let latest = try #require(copies.first { $0 != original })
    #expect(try fixture.inspect(original).name == "Recovery A")
    let pending = try fixture.writer.read(MigrationFixture.pending)
    let saved = try fixture.inspect(latest)
    #expect(saved.name == "Recovery B" && saved.pending == pending)
    let bookings = try fixture.store.bookingStates()
    let ledger = try fixture.store.ledgerHistory()
    let balance = try fixture.store.sessionBalance(for: fixture.client.id)
    let upgraded = try fixture.repair()
    #expect(try upgraded.clientProfile(id: fixture.client.id).client.name == "Recovery B")
    #expect(try upgraded.bookingStates() == bookings)
    #expect(try upgraded.ledgerHistory() == ledger)
    #expect(try upgraded.sessionBalance(for: fixture.client.id) == balance && balance.remainingQuarterUnits == 16)
    #expect(try fixture.writer.read(MigrationFixture.pending) == pending)
    #expect(try fixture.copies().count == 3)
}

@Test func migrationBackupKeepsNewestThreeDistinctStatesIncludingLegacyCopies() throws {
    let fixture = try MigrationFixture()
    let files = FileManager.default
    for name in ["Recovery A", "Recovery B", "Recovery C", "Recovery D"] {
        if name != "Recovery A" { try fixture.renameClient(name) }
        try fixture.failToOpen()
    }
    let copies = try fixture.copies()
    #expect(try Set(copies.map { try fixture.inspect($0).name }) == ["Recovery B", "Recovery C", "Recovery D"])
    let current = try #require(try copies.first { try fixture.inspect($0).name == "Recovery D" })
    // Reproduce a directory left by earlier builds, including their orphaned shared-memory files.
    let legacyPrefix = "Practice.sqlite.before-practice-backup-identity."
    for _ in 0..<2 {
        let legacy = fixture.practice.directory.appending(path: legacyPrefix + UUID().uuidString + ".sqlite")
        try files.copyItem(at: current, to: legacy)
        try Data(count: 32_768).write(to: URL(fileURLWithPath: legacy.path + "-shm"))
    }
    let other = fixture.practice.directory.appending(path: "Second.sqlite.before-practice-backup-identity." + UUID().uuidString + ".sqlite")
    let manual = fixture.practice.directory.appending(path: "Practice export.json")
    try Data("other store".utf8).write(to: other)
    try Data("owner export".utf8).write(to: manual)
    try fixture.failToOpen()
    #expect(try Set(fixture.copies().map { try fixture.inspect($0).name }) == ["Recovery B", "Recovery C", "Recovery D"])
    #expect(try fixture.copies().count == 3)
    let upgraded = try fixture.repair()
    #expect(try upgraded.appointments().map(\.id) == [fixture.booking.id])
    // Removing the failure trigger changes the schema, so the successful upgrade has its own recovery point.
    let retained = try fixture.copies()
    #expect(try retained.map { try fixture.inspect($0).name }.sorted() == ["Recovery C", "Recovery D", "Recovery D"])
    for url in retained {
        #expect(try fixture.inspect(url).pending.count >= 4)
    }
    let entries = try files.contentsOfDirectory(atPath: fixture.practice.directory.path)
    #expect(entries.filter { $0.hasPrefix(legacyPrefix) }.count == 3)
    #expect(try Data(contentsOf: other) == Data("other store".utf8))
    #expect(try Data(contentsOf: manual) == Data("owner export".utf8))
}

@Test func migrationBackupRejectsDamagedCopyAndSurvivesInterruptedPublication() throws {
    let fixture = try MigrationFixture()
    try fixture.failToOpen()
    let good = try #require(try fixture.copies().first)
    try fixture.renameClient("Recovery B")
    try fixture.failToOpen()
    let damaged = try #require(try fixture.copies().first { $0 != good })
    // Still valid SQLite, but the contents no longer match the recorded digest.
    let changed = try DatabaseQueue(path: damaged.path)
    try changed.write { try $0.execute(sql: "UPDATE client_profile_op SET name = 'Wrong client'") }
    try changed.close()
    let files = FileManager.default
    // Block publication after staging and verification, before the atomic rename.
    let obstruction = URL(fileURLWithPath: damaged.path + "-shm")
    try files.createDirectory(at: obstruction, withIntermediateDirectories: false)
    #expect(throws: POSIXError.self) { try fixture.practice.open() }
    #expect(try fixture.inspect(good).name == "Recovery A")
    try files.removeItem(at: obstruction)
    let stage = fixture.practice.directory.appending(path: ".Practice.sqlite.migration-backup.tmp")
    try Data("partial write".utf8).write(to: stage)
    try fixture.failToOpen()
    #expect(!files.fileExists(atPath: stage.path))
    #expect(try fixture.inspect(damaged).name == "Recovery B")
    #expect(try fixture.copies().count == 2)
}

@Test func migrationBackupAdoptsAnExistingUUIDFileAcrossConcurrentRetries() async throws {
    let fixture = try MigrationFixture()
    try fixture.failToOpen()
    let first = try #require(try fixture.copies().first)
    let files = FileManager.default
    let legacy = fixture.practice.directory.appending(path: "Practice.sqlite.before-practice-backup-identity." + UUID().uuidString + ".sqlite")
    try files.moveItem(at: first, to: legacy)
    let number = try #require(try files.attributesOfItem(atPath: legacy.path)[.systemFileNumber] as? NSNumber)
    let source = fixture.practice.database
    try await withThrowingTaskGroup(of: Void.self) { group in
        for _ in 0..<3 {
            group.addTask {
                let error = #expect(throws: DatabaseError.self) { try PracticeStore(url: source) }
                #expect(error?.message == "simulated migration failure")
            }
        }
        try await group.waitForAll()
    }
    #expect(try fixture.copies() == [first])
    #expect(try files.attributesOfItem(atPath: first.path)[.systemFileNumber] as? NSNumber == number)
    #expect(try fixture.inspect(first).name == "Recovery A")
}
