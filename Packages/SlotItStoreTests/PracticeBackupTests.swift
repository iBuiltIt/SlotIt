import Foundation
import GRDB
import SlotItDomain
import SlotItStore
import Testing

@Test func practiceBackupRecoversScheduleNotesMoneyAndPendingWork() throws {
    let source = VacancyPractice()
    let store = try source.open()
    let plan = SessionPricing.Plan(name: "Example", prices: [.init(duration: 60, people: 1, cents: 8_025)])
    try store.saveSessionPricing(SessionPricing(durations: [60], plans: [plan]), expectedRevisionID: nil)
    let link = ClientReference(label: "Training plan", target: .desktopFile)
    let location = ClientFileLocation(url: URL(fileURLWithPath: "/Example/Plan.txt"), bookmark: Data("local grant".utf8))
    let owner = try store.addClientProfile(name: "Robin Example", details: ClientDetails(references: [link]),
                                           fileLocations: [link.id: location]).client
    let guest = try store.addClient(name: "Jamie Example")
    let package = GroupPackage(duration: 60, people: 1)
    let quote = try #require(try store.packagePurchaseOffer(for: .personal(owner.id))
        .quote(package, sessions: 3, date: "2026-11-16"))
    try store.recordPackagePurchase(quote, for: .personal(owner.id))
    try store.movePackageCredit(from: .personal(owner.id), to: guest.id, package: package, sessions: 1, expectedBalance: 3)
    let slot = try store.addStandingSlot(clientID: guest.id, startingAt: source.time("2026-11-17", at: 720, duration: 60))
    let booked = try store.bookStandingVisit(slotID: slot.id, on: slot.firstTime.start)
    let moved = try store.move(appointmentID: booked.id, to: source.time("2026-11-18", at: 780, duration: 60))
    try store.saveSessionNote("Reviewed the training plan", for: moved.id, expectedRevisionID: nil)
    try store.recordAttendance(AttendanceInput(.attended), appointmentID: moved.id)

    let queue = try DatabaseQueue(path: source.database.path)
    try queue.write { db in
        // One acknowledged edit, and one field written by a compatible newer producer.
        try db.execute(sql: "DELETE FROM session_note_outbox")
        try db.execute(sql: """
            UPDATE client_profile_op SET details=CAST(json_set(CAST(details AS TEXT),'$.futureField',42) AS BLOB)
            """)
    }
    let backup = source.directory.appending(path: "Practice.json")
    #expect(try store.lastVerifiedBackup() == nil)
    let exported = try store.exportBackup(to: backup)
    #expect(try store.lastVerifiedBackup() != nil)
    #expect(exported.payments == [.canadianDollar: quote.charge])
    #expect(exported.remainingSessions == 2)
    #expect(exported.clients == 2 && exported.bookings == 1 && exported.pending > 0)
    #expect(exported.linkedFiles == ["Robin Example · Training plan · /Example/Plan.txt"])

    let target = VacancyPractice()
    let fresh = try PracticeStore(url: target.database, initialTimeZone: #require(TimeZone(identifier: "Asia/Tokyo")))
    let preview = try fresh.previewRestore(from: backup)
    #expect(preview.summary.payments == exported.payments && preview.summary.pending == exported.pending)
    #expect(try fresh.clients().isEmpty)
    try fresh.restoreBackup(preview)
    let recovered = try target.open()
    #expect(recovered.timeZone == store.timeZone && fresh.timeZone == store.timeZone)
    #expect(try recovered.bookingStates() == store.bookingStates())
    #expect(try recovered.standingSlots() == store.standingSlots())
    #expect(try recovered.ledgerHistory() == store.ledgerHistory())
    #expect(try recovered.calendarSessionNotes(for: [moved], proposals: []).current[moved.id]?.text == "Reviewed the training plan")
    #expect(try recovered.soloPackageBalances() == store.soloPackageBalances())
    #expect(try recovered.soloPackages(clientID: owner.id).balances[package] == 2)
    #expect(try recovered.soloPackages(clientID: guest.id).balances[package, default: 0] == 0)
    #expect(try recovered.clientProfile(id: owner.id).details.references == [link])
    #expect(try recovered.clientFileLocator(clientID: owner.id, referenceID: link.id) == nil)

    let roundTrip = target.directory.appending(path: "Restored.json")
    let second = try recovered.exportBackup(to: roundTrip)
    #expect(second.payments == exported.payments && second.pending == exported.pending)
    func content(_ url: URL) throws -> NSDictionary {
        let file = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        return try #require(file["content"] as? NSDictionary)
    }
    let before = try content(backup)
    let after = try content(roundTrip)
    #expect(before["tables"] as? NSDictionary == after["tables"] as? NSDictionary)
    #expect(before["practiceID"] as? String == after["practiceID"] as? String)
    #expect(second.remainingSessions == exported.remainingSessions)
    #expect(throws: PracticeBackupError.occupied) { try fresh.restoreBackup(preview) }
    _ = try recovered.addClient(name: "New Example")
    #expect(try target.open().clients().count == 3)
}

@Test func practiceBackupRejectsDamageAndUnsupportedFilesAndRetriesInterruptedRestore() throws {
    let source = VacancyPractice()
    let store = try source.open()
    let client = try store.addClient(name: "Taylor Example")
    let visit = try store.book(clientID: client.id, at: source.time("2026-11-20", at: 600))
    try store.saveSessionNote("Original note", for: visit.id, expectedRevisionID: nil)
    let file = source.directory.appending(path: "Backup.json")
    _ = try store.exportBackup(to: file)
    let target = VacancyPractice()
    let fresh = try target.open()
    let original = try String(contentsOf: file, encoding: .utf8)
    try original.replacingOccurrences(of: "Original note", with: "Changed note").write(to: file, atomically: true, encoding: .utf8)
    #expect(throws: PracticeBackupError.damaged) { try fresh.previewRestore(from: file) }
    var json = try #require(JSONSerialization.jsonObject(with: Data(original.utf8)) as? [String: Any])
    json["formatVersion"] = 2
    try JSONSerialization.data(withJSONObject: json).write(to: file)
    #expect(throws: PracticeBackupError.unsupported) { try fresh.previewRestore(from: file) }
    try Data(original.utf8).write(to: file)
    let preview = try fresh.previewRestore(from: file)
    let db = try DatabaseQueue(path: target.database.path)
    try db.write { try $0.execute(sql: """
        CREATE TRIGGER interrupt BEFORE UPDATE ON backup_state BEGIN SELECT RAISE(ABORT,'interrupted'); END
        """) }
    #expect(throws: DatabaseError.self) { try fresh.restoreBackup(preview) }
    #expect(try target.open().clients().isEmpty)
    try db.write { try $0.execute(sql: "DROP TRIGGER interrupt") }
    try fresh.restoreBackup(preview)
    #expect(try fresh.bookingHistory(appointmentID: visit.id).count == 1)
    #expect(throws: PracticeBackupError.occupied) { try fresh.previewRestore(from: file) }
}

@Test func preparingBackupWaitsForTheMatchingVerifiedFilesCopy() throws {
    let fixture = VacancyPractice()
    let store = try fixture.open()
    let empty = try store.prepareBackupExport()
    _ = try store.addClient(name: "Taylor Example")
    let draft = try store.prepareBackupExport()
    let file = fixture.directory.appending(path: "Files copy.json")
    #expect(draft.summary.clients == 1)
    #expect(try store.lastVerifiedBackup() == nil)

    try empty.data.write(to: file)
    #expect(throws: PracticeBackupError.damaged) { try store.acknowledgeBackupExport(draft, from: file) }
    #expect(try store.lastVerifiedBackup() == nil)
    try Data("interrupted copy".utf8).write(to: file)
    #expect(throws: PracticeBackupError.damaged) { try store.acknowledgeBackupExport(draft, from: file) }
    #expect(try store.lastVerifiedBackup() == nil)

    try draft.data.write(to: file)
    try store.acknowledgeBackupExport(draft, from: file)
    #expect(try store.lastVerifiedBackup() == draft.summary.date)
}

@Test func backupReaderChecksTheSavedSnapshotBeforeAcknowledgingTheOriginalPractice() async throws {
    let source = VacancyPractice()
    let target = VacancyPractice()
    let store = try source.open()
    let fresh = try target.open()
    let reader = try PracticeReader(url: source.database)
    let destination = try PracticeReader(url: target.database)
    let file = source.directory.appending(path: "Saved.json")
    let client = try store.addClient(name: "Robin Example")
    let draft = try await reader.read { try $0.prepareBackupExport() }
    _ = try store.addClient(name: "Later Example")
    try Data("incomplete".utf8).write(to: file)
    await #expect(throws: PracticeBackupError.damaged) {
        try await reader.read { _ in try draft.verifySavedCopy(at: file) }
    }
    try draft.data.write(to: file, options: .atomic)
    let verified = try await reader.read { _ in try draft.verifySavedCopy(at: file) }
    #expect(try store.lastVerifiedBackup() == nil)
    #expect(throws: PracticeSyncError.headChanged) { try fresh.acknowledgeBackupExport(verified) }
    #expect(try fresh.lastVerifiedBackup() == nil)
    try store.acknowledgeBackupExport(verified)
    #expect(try store.lastVerifiedBackup() == draft.summary.date)

    let preview = try await destination.read { try $0.previewRestore(from: file) }
    #expect(try fresh.clients().isEmpty)
    try fresh.restoreBackup(preview)
    #expect(try fresh.clients() == [client])
    #expect(try store.clients().count == 2)
}

@Test func backupCancellationAfterReadBackLeavesVerificationPending() async throws {
    let source = VacancyPractice()
    let store = try source.open()
    let file = source.directory.appending(path: "Saved.json")
    let draft = try store.prepareBackupExport()
    try draft.data.write(to: file)
    let verified = try draft.verifySavedCopy(at: file)
    let url = source.database
    let cancelled = Task {
        let writer = try PracticeStore(url: url)
        withUnsafeCurrentTask { $0?.cancel() }
        try writer.acknowledgeBackupExport(verified)
    }
    await #expect(throws: CancellationError.self) { try await cancelled.value }
    #expect(try store.lastVerifiedBackup() == nil)
    try store.acknowledgeBackupExport(verified)
    #expect(try store.lastVerifiedBackup() == draft.summary.date)
}

@Test func practiceBackupChecksForConcurrentWorkAndAcceptsAnExplicitEmptySnapshot() async throws {
    let source = VacancyPractice()
    let store = try source.open()
    let file = source.directory.appending(path: "Empty.json")
    _ = try store.exportBackup(to: file)
    let target = VacancyPractice()
    let fresh = try target.open()
    let reader = try PracticeReader(url: target.database)
    let preview = try await reader.read { try $0.previewRestore(from: file) }
    #expect(preview.summary.clients == 0 && preview.summary.pending == 0)
    try fresh.restoreBackup(preview)
    let peer = try target.open()
    _ = try peer.saveSessionPricing(SessionPricing(), expectedRevisionID: nil)
    #expect(throws: PracticeBackupError.occupied) { try fresh.restoreBackup(preview) }
    #expect(try fresh.sessionPricing().revisionID != nil)
}

@Test func practiceBackupHashesBusinessFactsIndependentlyOfLocalDeliveryOrder() throws {
    let fixture = VacancyPractice()
    let store = try fixture.open()
    _ = try store.addClient(name: "Robin Example")
    _ = try store.addClient(name: "Taylor Example")
    let file = fixture.directory.appending(path: "Practice.json")
    func hashes() throws -> (operations: String, file: String) {
        _ = try store.exportBackup(to: file)
        let json = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        return try (#require(json["operationHash"] as? String), #require(json["contentHash"] as? String))
    }
    let first = try hashes()
    let db = try DatabaseQueue(path: fixture.database.path)
    try db.write { try $0.execute(sql: """
        UPDATE client_profile_op SET sequence = 10 - sequence;
        DELETE FROM practice_data_outbox
        """) }
    let reordered = try hashes()
    #expect(first.operations == reordered.operations && first.file != reordered.file)
    try db.write { try $0.execute(sql: """
        UPDATE client_profile_op SET details = CAST(json_set(CAST(details AS TEXT),'$.futureField',42) AS BLOB)
        """) }
    #expect(try hashes().operations != first.operations)
}

@Test func practiceBackupPreservesTheLastGoodFileWhenHistoryCannotBeRestored() throws {
    let fixture = VacancyPractice()
    let store = try fixture.open()
    let client = try store.addClient(name: "Backup Example")
    let visit = try store.book(clientID: client.id, at: fixture.time("2026-11-20", at: 720))
    let file = fixture.directory.appending(path: "Practice.json")
    _ = try store.exportBackup(to: file)
    let before = try Data(contentsOf: file)
    let db = try DatabaseQueue(path: fixture.database.path)
    let operation = try #require(try store.bookingHistory(appointmentID: visit.id).first)
    try db.write { try $0.execute(sql: "INSERT INTO appointment_parent VALUES (?, ?)", arguments: [operation.id, UUID()]) }
    #expect(throws: PracticeBackupError.damaged) { try store.exportBackup(to: file) }
    #expect(try Data(contentsOf: file) == before)
}
