import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
import Testing

@Test func initialSyncKeepsDatedVisitIdentityAndItsStandingSchedule() throws {
    let zone = try #require(TimeZone(identifier: "America/New_York"))
    let now = try AppointmentTime(civilDate: "2026-12-03", minuteOfDay: 540, zone: zone, duration: 60)
    let movedTime = try AppointmentTime(civilDate: "2026-12-03", minuteOfDay: 660, zone: zone, duration: 60)
    let later = try AppointmentTime(civilDate: "2026-12-10", minuteOfDay: 540, zone: zone, duration: 60)
    let source = try PracticeStore(inMemoryWith: zone, now: { now.start })
    let avery = try source.addClient(name: "Avery Example")
    let slot = try source.addStandingSlot(clientID: avery.id, startingAt: now)
    let visit = try source.bookStandingVisit(slotID: slot.id, on: now.start)
    let moved = try source.move(appointmentID: visit.id, to: movedTime)
    let snapshot = try source.captureInitialSyncSource()
    let binding = initialSyncBinding(for: snapshot)
    let destination = try PracticeStore(inMemoryWith: .gmt, now: { now.start })

    try destination.importInitialSyncBaseline(contents(for: snapshot, binding: binding), for: binding)

    #expect(destination.timeZone == zone)
    #expect(try destination.appointments() == [moved])
    #expect(try destination.projectedStandingVisits(on: later.start).map(\.time) == [later])
    #expect(try destination.bookingHistory(appointmentID: visit.id) == source.bookingHistory(appointmentID: visit.id))
    #expect(try destination.captureInitialSyncSource().baseline == snapshot.baseline)
    #expect(try destination.syncInitializationStore.initializationState(for: binding.account).acceptedBinding == binding)
    #expect(try destination.db.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM appointment_outbox") } == 0)
    #expect(try destination.db.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM practice_data_outbox") } == 0)
}

@Test func initialSyncRefusesDamagedOrIncompleteDownloadAndKeepsExistingWork() throws {
    let source = try PracticeStore(inMemoryWith: .gmt, now: Date.init)
    _ = try source.addClient(name: "Avery Example")
    let snapshot = try source.captureInitialSyncSource()
    let binding = initialSyncBinding(for: snapshot)
    let complete = contents(for: snapshot, binding: binding)
    let destination = try PracticeStore(inMemoryWith: .gmt, now: Date.init)

    #expect(throws: PracticeSyncError.invalidBaseline) {
        try destination.importInitialSyncBaseline(
            PracticeSyncZoneContents(manifest: complete.manifest, operations: Array(complete.operations.dropLast())),
            for: binding
        )
    }
    let later = PracticeSyncOperation(id: UUID(), recordType: "future-v1", payloadJSON: "{}")
    #expect(throws: PracticeSyncImportError.unsupportedStream("future-v1")) {
        try destination.importInitialSyncBaseline(
            PracticeSyncZoneContents(manifest: complete.manifest, operations: complete.operations + [
                PracticeSyncStoredOperation(operation: later, address: binding.address(for: later.id), isBaseline: false)
            ]),
            for: binding
        )
    }
    #expect(try destination.clients().isEmpty)
    let existing = try destination.addClient(name: "Robin Example")
    #expect(throws: PracticeBackupError.occupied) {
        try destination.importInitialSyncBaseline(complete, for: binding)
    }
    #expect(try destination.clients() == [existing])
}

@Test func initialSyncInstallsALaterMoveWithItsBaselineInOneTransaction() throws {
    let zone = try #require(TimeZone(identifier: "America/New_York"))
    let first = try AppointmentTime(civilDate: "2026-12-03", minuteOfDay: 540, zone: zone, duration: 60)
    let moved = try AppointmentTime(civilDate: "2026-12-03", minuteOfDay: 660, zone: zone, duration: 60)
    let source = try PracticeStore(inMemoryWith: zone, now: { first.start })
    let client = try source.addClient(name: "Avery Example")
    let slot = try source.addStandingSlot(clientID: client.id, startingAt: first)
    let booked = try source.bookStandingVisit(slotID: slot.id, on: first.start)
    let snapshot = try source.captureInitialSyncSource()
    let binding = initialSyncBinding(for: snapshot)
    let beforeMove = contents(for: snapshot, binding: binding)
    _ = try source.move(appointmentID: booked.id, to: moved)
    let operation = try #require(source.bookingHistory(appointmentID: booked.id).first { $0.kind == .move })
    let entry = try PracticeBookingSyncWire.entry(for: operation, binding: binding)
    let download = PracticeSyncZoneContents(manifest: beforeMove.manifest, operations: beforeMove.operations + [entry])
    let destination = try PracticeStore(inMemoryWith: .gmt, now: { first.start })

    try destination.importInitialSyncBaseline(download, for: binding)
    #expect(try destination.appointments().map(\.id) == [booked.id])
    #expect(try destination.appointments().map(\.time) == [moved])
    #expect(try destination.pendingBookingSyncOperations(for: binding).isEmpty)
}

@Test func initialSyncPreservesSessionNotesAndBookedAndProposedAttention() throws {
    func time(_ date: String) throws -> AppointmentTime {
        try AppointmentTime(civilDate: date, minuteOfDay: 600, zone: .gmt, duration: 60)
    }
    let clock = try time("2026-12-15").start
    let source = try PracticeStore(inMemoryWith: .gmt, now: { clock })
    let reference = ClientReference(label: "Reference label", target: .desktopFile)
    let deviceLocation = ClientFileLocation(url: URL(fileURLWithPath: "/Example/PrivateLocation.txt"),
                                            bookmark: Data("fake-local-bookmark".utf8))
    let client = try source.addClientProfile(name: "Taylor Example", details: ClientDetails(references: [reference]),
                                             fileLocations: [reference.id: deviceLocation]).client
    let prior = try source.book(clientID: client.id, at: time("2026-12-13"))
    let kept = try source.book(clientID: client.id, at: time("2026-12-14"))
    let note = "  Cafe\u{301} and stretches\nLater\tline  "
    try source.saveSessionNote("Original note", for: prior.id, expectedRevisionID: nil)
    let original = try #require(source.calendarSessionNotes(for: [prior], proposals: []).current[prior.id])
    try source.saveSessionNote("", for: prior.id, expectedRevisionID: original.revisionID)
    try source.saveSessionNote(note, for: kept.id, expectedRevisionID: nil)

    func attention(in store: PracticeStore, at id: UUID, projecting: [Date]) throws -> (SessionVisit, SessionAttention) {
        let row = try #require(store.sessionVisits(for: client.id, projecting: projecting).first { $0.id == id })
        return (row, try #require(row.attentionIssues(at: clock).first))
    }
    let (past, review) = try attention(in: source, at: prior.id, projecting: [])
    #expect(review.kind == .needsAttendance)
    let wake = try time("2026-12-18").start
    try source.setSessionAttention(review, for: client.id, on: past, sleepUntil: wake)
    let (sleepingRow, sleeping) = try attention(in: source, at: prior.id, projecting: [])
    try source.setSessionAttention(sleeping, for: client.id, on: sleepingRow, sleepUntil: nil)
    let (_, awake) = try attention(in: source, at: prior.id, projecting: [])
    #expect(awake.sleepUntil == nil && awake.revisionID != sleeping.revisionID)

    let future = try time("2026-12-17")
    let pattern = try source.addStandingSlot(clientID: client.id, startingAt: future)
    let proposal = try #require(pattern.visit(on: future.start))
    let weekday = source.sessionCalendar.component(.weekday, from: future.start)
    try source.setWeeklyAvailability(WeeklyAvailability(weekday: weekday, window: 1200..<1320), for: client.id)
    let (standingRow, shouldMove) = try attention(in: source, at: proposal.id, projecting: [future.start])
    #expect(shouldMove.kind == .needsNewTime)
    try source.setSessionAttention(shouldMove, for: client.id, on: standingRow, sleepUntil: wake)
    let (_, proposalAttention) = try attention(in: source, at: proposal.id, projecting: [future.start])
    let draft = LocalPracticeDraft(id: UUID(), kind: .sessionNote, payload: Data("fake unsaved draft".utf8))
    try source.saveLocalDraft(draft)

    let snapshot = try source.captureInitialSyncSource()
    let binding = initialSyncBinding(for: snapshot)
    #expect(snapshot.baseline.operations.filter { $0.recordType == "session-note-v1" }.count == 3)
    #expect(snapshot.baseline.operations.filter { $0.recordType == "session-attention-v1" }.count == 3)
    #expect(!snapshot.baseline.operations.contains { $0.id == draft.id || $0.payloadJSON.contains("PrivateLocation.txt") })

    let target = try PracticeStore(inMemoryWith: .gmt, now: { clock })
    try target.importInitialSyncBaseline(contents(for: snapshot, binding: binding), for: binding)
    #expect(try target.captureInitialSyncSource().baseline == snapshot.baseline)
    #expect(try target.appointments().map(\.id).contains(proposal.id) == false)
    #expect(try attention(in: target, at: proposal.id, projecting: [future.start]).1 == proposalAttention)
    #expect(try attention(in: target, at: prior.id, projecting: []).1 == awake)
    let saved = try target.calendarSessionNotes(for: [prior, kept], proposals: [])
    #expect(saved.current[prior.id]?.revisionID != original.revisionID)
    #expect(saved.current[prior.id]?.text == nil)
    #expect(saved.current[kept.id]?.text?.utf8.elementsEqual(note.utf8) == true)
    #expect(try target.localDraft() == nil)
    #expect(try target.clientProfile(id: client.id).details.references == [reference])
    #expect(try target.clientFileLocation(clientID: client.id, referenceID: reference.id) == nil)
    #expect(try target.db.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM session_attention_outbox") } == 0)
    #expect(try target.db.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM session_note_outbox") } == 0)
}

@Test func initialSyncRejectsSessionHistoryThatCannotBeReconstructed() throws {
    let time = try AppointmentTime(civilDate: "2026-12-03", minuteOfDay: 600, zone: .gmt, duration: 60)
    let source = try PracticeStore(inMemoryWith: .gmt, now: { time.end })
    let client = try source.addClient(name: "Avery Example")
    let visit = try source.book(clientID: client.id, at: time)
    try source.saveSessionNote("Baseline note", for: visit.id, expectedRevisionID: nil)
    let original = try #require(source.calendarSessionNotes(for: [visit], proposals: []).current[visit.id])
    try source.saveSessionNote("New revision", for: visit.id, expectedRevisionID: original.revisionID)
    let edited = try #require(source.calendarSessionNotes(for: [visit], proposals: []).current[visit.id])
    let snapshot = try source.captureInitialSyncSource()

    // The manifest authenticates these exact operations. It cannot supply a missing booking.
    let orphan = UUID()
    let operations = snapshot.baseline.operations.map { op in
        guard op.recordType == "session-note-v1" else { return op }
        let payload = op.payloadJSON.replacingOccurrences(of: visit.id.uuidString, with: orphan.uuidString, options: .caseInsensitive)
        return PracticeSyncOperation(id: op.id, recordType: op.recordType, payloadJSON: payload)
    }
    let forged = try PracticeSyncSource(practiceID: snapshot.practiceID, baseline: PracticeSyncBaseline(operations: operations))
    #expect(forged.baseline.digest != snapshot.baseline.digest)
    let binding = initialSyncBinding(for: forged)
    let target = try PracticeStore(inMemoryWith: .gmt, now: { time.end })
    #expect(throws: PracticeSyncImportError.unsupportedPayload) {
        try target.importInitialSyncBaseline(contents(for: forged, binding: binding), for: binding)
    }
    #expect(try target.appointments().isEmpty)
    #expect(try target.syncInitializationStore.initializationState(for: binding.account).acceptedBinding == nil)

    try source.db.write { db in
        try db.execute(sql: "UPDATE session_note_op SET predecessor_id = ? WHERE id = ?",
                       arguments: [edited.revisionID, original.revisionID])
    }
    #expect(throws: PracticeSyncImportError.unsupportedPayload) { try source.captureInitialSyncSource() }
}

@Test func initialSyncRejectsAttentionWhosePredecessorNamesADifferentIssue() throws {
    let first = try AppointmentTime(civilDate: "2026-12-03", minuteOfDay: 600, zone: .gmt, duration: 60)
    let wake = try AppointmentTime(civilDate: "2026-12-04", minuteOfDay: 600, zone: .gmt, duration: 60)
    let source = try PracticeStore(inMemoryWith: .gmt, now: { first.end })
    let client = try source.addClient(name: "Taylor Example")
    _ = try source.book(clientID: client.id, at: first)
    let row = try #require(source.sessionVisits(for: client.id, projecting: []).first)
    let attention = try #require(row.attentionIssues(at: first.end).first)
    try source.setSessionAttention(attention, for: client.id, on: row, sleepUntil: wake.start)
    let refreshed = try #require(source.sessionVisits(for: client.id, projecting: []).first)
    let sleeping = try #require(refreshed.attentionIssues(at: first.end).first)
    try source.setSessionAttention(sleeping, for: client.id, on: refreshed, sleepUntil: nil)
    try source.db.write { db in
        try db.execute(sql: "UPDATE session_attention_op SET context = 'different issue' WHERE predecessor_id IS NOT NULL")
    }
    #expect(throws: PracticeSyncImportError.unsupportedPayload) { try source.captureInitialSyncSource() }
}

private func initialSyncBinding(for source: PracticeSyncSource) -> PracticeSyncBinding {
    let account = PracticeSyncAccount(containerIdentifier: "iCloud.dev.slotit.Test",
                                      environment: .development, userRecordName: "FakeAppleID")
    let zone = PracticeSyncZoneID(ownerName: "FakeZoneOwner")
    let generation = PracticeSyncGeneration(number: 1, zone: zone, baseline: source.baseline)
    return PracticeSyncBinding(account: account, practiceID: source.practiceID, generation: generation)
}

private func contents(for source: PracticeSyncSource, binding: PracticeSyncBinding) -> PracticeSyncZoneContents {
    PracticeSyncZoneContents(manifest: PracticeSyncManifest(binding: binding), operations: source.baseline.operations.map {
        PracticeSyncStoredOperation(operation: $0, address: binding.address(for: $0.id), isBaseline: true)
    })
}
