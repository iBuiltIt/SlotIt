import Foundation
import GRDB
import SlotItDomain
import SlotItStore
import Testing

@Test func newerPracticeRefusesStartupBeforeAnyWrites() throws {
    let fixture = VacancyPractice()
    do {
        let store = try fixture.open()
        try configureDefaultPlan(in: store)
        _ = try store.addClient(name: "Morgan Example")
    }
    let queue = try DatabaseQueue(path: fixture.database.path)
    try queue.inDatabase { db in
        try db.execute(sql: """
            PRAGMA journal_mode = DELETE;
            DELETE FROM grdb_migrations WHERE identifier = 'practice-backup-identity';
            DROP TABLE backup_state;
            INSERT INTO grdb_migrations VALUES ('future-practice');
            UPDATE client_profile_op SET details = CAST(json_remove(CAST(details AS TEXT), '$.soloPricingPlanID') AS BLOB);
            CREATE TABLE future_records (value TEXT);
            INSERT INTO future_records VALUES ('keep me');
            """)
    }
    try queue.close()
    let staging = fixture.directory.appending(path: ".Practice.sqlite.migration-backup.tmp")
    try Data("keep this backup".utf8).write(to: staging)
    let original = try Data(contentsOf: fixture.database)
    let names = try FileManager.default.contentsOfDirectory(atPath: fixture.directory.path).sorted()
    for _ in 0..<3 {
        #expect(throws: PracticeOpenError.newerPractice) { try fixture.open() }
        #expect(try Data(contentsOf: fixture.database) == original)
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.directory.path).sorted() == names)
        #expect(try Data(contentsOf: staging) == Data("keep this backup".utf8))
    }
}

@Test func supportedProfileEditKeepsUnfamiliarFieldsThroughRelaunchAndRestore() throws {
    let fixture = VacancyPractice()
    let store = try fixture.open()
    let first = ClientReference(label: "First", target: .desktopFile)
    let second = ClientReference(label: "Second", target: .desktopFile)
    let profile = try store.addClientProfile(name: "Morgan Example", details: ClientDetails(
        email: "morgan@example.invalid", phone: "555-0100", references: [first, second],
        postalAddress: ClientAddress(city: "Example City")))
    let writer = try DatabaseQueue(path: fixture.database.path)
    try writer.write { db in
        try db.execute(sql: """
            UPDATE client_profile_op SET details = CAST(json_set(CAST(details AS TEXT),
                '$.future', json('{"values":[true,null,1234567890123456789012345678901234567890123456789]}'),
                '$.postalAddress.region', 'west',
                '$.references[0].code', 'A', '$.references[1].code', 'B') AS BLOB)
            """)
    }
    func raw(_ id: UUID, in db: Database) throws -> Data? {
        try Data.fetchOne(db, sql: "SELECT details FROM client_profile_op WHERE id = ?", arguments: [id])
    }
    let original = try writer.read { try raw(profile.revisionID, in: $0) }
    var details = profile.details
    details.email = nil
    details.phone = "555-0199"
    details.postalAddress?.city = "Changed City"
    details.references = [second, ClientReference(label: "New", target: .desktopFile), first]
    let edit = try store.editClientProfile(clientID: profile.client.id, expectedRevisionID: profile.revisionID,
                                           name: profile.client.name, details: details, fileLocations: [:])
    let editedID = edit.after.profile.revisionID
    let reopened = try fixture.open()
    #expect(try reopened.clientProfile(id: profile.client.id) == edit.after.profile)
    func check(_ db: Database) throws {
        #expect(try raw(profile.revisionID, in: db) == original)
        let row = try #require(try Row.fetchOne(db, sql: """
            SELECT CAST(details AS TEXT) -> '$.future' AS future,
                json_extract(details,'$.postalAddress.region') AS region,
                json_type(details,'$.email') AS email,
                json_extract(details,'$.references[0].code') AS second,
                json_extract(details,'$.references[1].code') AS added,
                json_extract(details,'$.references[2].code') AS first
            FROM current_client WHERE revision_id = ?
            """, arguments: [editedID]))
        #expect(row["future"] as String == #"{"values":[true,null,1234567890123456789012345678901234567890123456789]}"#)
        #expect(row["region"] as String == "west")
        #expect(row["email"] as String? == nil)
        #expect(row["first"] as String == "A" && row["second"] as String == "B" && row["added"] as String? == nil)
        #expect(try Set(UUID.fetchAll(db, sql: "SELECT client_op_id FROM practice_data_outbox")) == [profile.revisionID, editedID])
    }
    try writer.read(check)
    let backup = fixture.directory.appending(path: "Practice.json")
    _ = try reopened.exportBackup(to: backup)
    let target = VacancyPractice()
    let fresh = try target.open()
    try fresh.restoreBackup(fresh.previewRestore(from: backup))
    #expect(try target.open().clientProfile(id: profile.client.id) == edit.after.profile)
    try DatabaseQueue(path: target.database.path).read(check)

    // Undo can restore a deleted object that only the historical revision contains.
    details.references = []
    let removal = try store.editClientProfile(clientID: profile.client.id, expectedRevisionID: editedID,
                                              name: profile.client.name, details: details, fileLocations: [:])
    let undone = try store.restoreClientProfileEdit(removal.before, ifCurrent: removal.after)
    let undoBytes = try writer.read { try raw(undone.profile.revisionID, in: $0) }
    #expect(try undoBytes == writer.read { try raw(editedID, in: $0) })
}

@Test func knownMigrationAndStartupAssignmentPreserveProfileExtensions() throws {
    let fixture = VacancyPractice()
    let store = try fixture.open()
    try configureDefaultPlan(in: store)
    let client = try store.addClient(name: "Sam Example")
    let queue = try DatabaseQueue(path: fixture.database.path)
    try queue.write { db in
        try db.execute(sql: """
            DROP TABLE backup_state;
            DELETE FROM grdb_migrations WHERE identifier = 'practice-backup-identity';
            UPDATE client_profile_op SET details = CAST(json_set(json_remove(CAST(details AS TEXT),
                '$.soloPricingPlanID'), '$.future', 'retained') AS BLOB)
            """)
    }
    let upgraded = try fixture.open()
    let assigned = try upgraded.clientProfile(id: client.id)
    #expect(assigned.details.soloPricingPlanID != nil)
    let edited = try upgraded.updateClientProfile(clientID: client.id, expectedRevisionID: assigned.revisionID,
                                                 name: "Sam Changed", details: assigned.details)
    #expect(try fixture.open().clientProfile(id: client.id) == edited)
    let values = try queue.read { try String.fetchAll($0, sql: "SELECT json_extract(details, '$.future') FROM client_profile_op") }
    #expect(values == ["retained", "retained", "retained"])
}

private func configureDefaultPlan(in store: PracticeStore) throws {
    let plan = SessionPricing.Plan(name: "Example", prices: [.init(duration: 60, people: 1, cents: 1000)])
    try store.saveSessionPricing(SessionPricing(durations: [60], plans: [plan]), expectedRevisionID: nil)
}

@Test func newerMigrationCommittedOnlyInWALBlocksStartup() throws {
    let fixture = VacancyPractice()
    let store = try fixture.open()
    let writer = try DatabaseQueue(path: fixture.database.path)
    try writer.inDatabase { try $0.execute(sql: "PRAGMA wal_checkpoint(TRUNCATE)") }
    let mainBefore = try Data(contentsOf: fixture.database)
    try writer.write { try $0.execute(sql: "INSERT INTO grdb_migrations VALUES ('future-wal')") }
    let wal = URL(fileURLWithPath: fixture.database.path + "-wal")
    let committedWAL = try Data(contentsOf: wal)
    #expect(!committedWAL.isEmpty)
    #expect(throws: PracticeOpenError.newerPractice) { try fixture.open() }
    #expect(try Data(contentsOf: fixture.database) == mainBefore)
    #expect(try Data(contentsOf: wal) == committedWAL)
    withExtendedLifetime(store) {}
}
