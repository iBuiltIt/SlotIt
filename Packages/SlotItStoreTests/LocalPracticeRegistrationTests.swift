import Foundation
import GRDB
import SlotItStore
import Testing

@Test func explicitLocalPracticeStartPersistsWithoutAnyClientsOrBookings() throws {
    let workspace = VacancyPractice()
    let store = try workspace.open()
    #expect(try !store.hasStartedLocalPractice())

    try store.startLocalPractice()
    try store.startLocalPractice()

    let reopened = try workspace.open()
    #expect(try reopened.hasStartedLocalPractice())
    #expect(try reopened.clients().isEmpty)
    #expect(try reopened.appointments().isEmpty)
}

@Test func verifiedEmptyRestoreRegistersTheLocalPracticeInItsInstallTransaction() throws {
    let source = VacancyPractice()
    let sourceStore = try source.open()
    let file = source.directory.appending(path: "Empty.json")
    let exported = try sourceStore.exportBackup(to: file)
    #expect(exported.clients == 0 && exported.bookings == 0)

    let target = VacancyPractice()
    let targetZone = try #require(TimeZone(identifier: "America/Vancouver"))
    let store = try PracticeStore(url: target.database, initialTimeZone: targetZone)
    let preview = try store.previewRestore(from: file)
    #expect(try !store.hasStartedLocalPractice())

    let inspection = try DatabaseQueue(path: target.database.path)
    try inspection.write { db in
        try db.execute(sql: """
            CREATE TRIGGER fail_local_start BEFORE UPDATE OF started_locally ON backup_state
            BEGIN SELECT RAISE(ABORT, 'interrupted local restore'); END
            """)
    }
    #expect(throws: DatabaseError.self) { try store.restoreBackup(preview) }
    let afterFailure = try target.open()
    #expect(afterFailure.timeZone == targetZone)
    #expect(try !afterFailure.hasStartedLocalPractice())

    try inspection.write { try $0.execute(sql: "DROP TRIGGER fail_local_start") }
    try store.restoreBackup(preview)
    let restored = try target.open()
    #expect(restored.timeZone == sourceStore.timeZone)
    #expect(try restored.hasStartedLocalPractice())
    #expect(try restored.clients().isEmpty)
}

@Test func phoneDevelopmentCreationRetriesAndItsBackupDoesNotGrantPublication() throws {
    let workspace = VacancyPractice()
    let store = try workspace.open()
    let inspection = try DatabaseQueue(path: workspace.database.path)
    try inspection.write { db in
        try db.execute(sql: """
            CREATE TRIGGER fail_test_creation BEFORE UPDATE OF created_for_phone_development ON backup_state
            BEGIN SELECT RAISE(ABORT, 'interrupted phone creation'); END
            """)
    }
    #expect(throws: DatabaseError.self) { try store.startPhoneDevelopmentSetupPractice() }
    #expect(try !workspace.open().hasStartedLocalPractice())
    #expect(try !workspace.open().wasCreatedForPhoneDevelopmentSetup())

    try inspection.write { try $0.execute(sql: "DROP TRIGGER fail_test_creation") }
    try store.startPhoneDevelopmentSetupPractice()
    try store.startPhoneDevelopmentSetupPractice()
    #expect(try workspace.open().hasStartedLocalPractice())
    #expect(try workspace.open().wasCreatedForPhoneDevelopmentSetup())
    let backup = workspace.directory.appending(path: "Fake phone practice.json")
    _ = try store.exportBackup(to: backup)

    let receivingWorkspace = VacancyPractice()
    let receiver = try receivingWorkspace.open()
    try receiver.restoreBackup(receiver.previewRestore(from: backup))
    let restored = try receivingWorkspace.open()
    #expect(try restored.localPracticeID() == store.localPracticeID())
    #expect(try restored.hasStartedLocalPractice())
    #expect(try !restored.wasCreatedForPhoneDevelopmentSetup())
    #expect(throws: PracticeBackupError.occupied) { try restored.startPhoneDevelopmentSetupPractice() }
}
