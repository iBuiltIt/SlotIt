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
