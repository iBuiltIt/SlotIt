import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
import Testing

@Suite struct PracticeSessionNoteSyncTests {
    @Test func editingAndClearingEnrollExactlyAndAnInterruptedSaveKeepsTheDraft() throws {
        let fixture = try Fixture(bookVisit: true)
        let store = try fixture.peer()
        let visit = try #require(fixture.visit)
        let draft = LocalPracticeDraft(id: UUID(), kind: .sessionNote, payload: Data("Unfinished fake note".utf8))
        try store.saveLocalDraft(draft)
        try store.db.write { db in
            try db.execute(sql: """
                CREATE TRIGGER interrupt_note_enrollment BEFORE INSERT ON practice_sync_note_outbox
                BEGIN SELECT RAISE(ABORT, 'test interruption'); END
                """)
        }
        let raw = "  Cafe\u{301} follow-up\nLater text\t  "
        #expect(throws: DatabaseError.self) {
            try store.saveSessionNote(raw, for: visit.id, expectedRevisionID: nil, completingDraft: draft.id)
        }
        #expect(try Fixture.note(for: visit, in: store) == nil)
        #expect(try Fixture.localIntentIDs(in: store).isEmpty)
        #expect(try store.localDraft() == draft)
        try store.db.write { try $0.execute(sql: "DROP TRIGGER interrupt_note_enrollment") }
        try store.saveSessionNote(raw, for: visit.id, expectedRevisionID: nil, completingDraft: draft.id)
        let saved = try #require(try Fixture.note(for: visit, in: store))
        try store.saveSessionNote("", for: visit.id, expectedRevisionID: saved.revisionID)
        let pending = try store.pendingSessionNoteSyncOperations(for: fixture.binding)
        let first = try #require(pending.first)
        let clear = try #require(pending.last)
        #expect(pending.count == 2)
        #expect(first.operation.id == saved.revisionID)
        #expect(try PracticeSessionNoteSyncWire.decode(first).body?.utf8.elementsEqual(raw.utf8) == true)
        #expect(try PracticeSessionNoteSyncWire.decode(clear).predecessorID == first.operation.id)
        #expect(clear.operation.payloadJSON.contains(#""body":null"#))
        #expect(try store.localDraft() == nil)

        let wrong = fixture.differentBinding(owner: "AnotherFakeOwner")
        #expect(throws: PracticeSyncError.wrongAccount) { try store.pendingSessionNoteSyncOperations(for: wrong) }
        let obsolete = fixture.differentBinding(generation: 2)
        #expect(throws: PracticeSyncError.headChanged) {
            try store.acknowledgeSessionNoteSyncOperations([first.address, obsolete.address(for: clear.operation.id)], for: fixture.binding)
        }
        #expect(throws: PracticeSyncError.headChanged) {
            try store.applyReceivedSessionNoteSyncOperations([first], for: obsolete)
        }
        #expect(try store.pendingSessionNoteSyncOperations(for: fixture.binding) == pending)
        try store.acknowledgeSessionNoteSyncOperations([first.address, first.address], for: fixture.binding)
        #expect(try store.pendingSessionNoteSyncOperations(for: fixture.binding) == [clear])
        #expect(try Fixture.variants(for: first, in: store) == [first])
        #expect(try Fixture.localIntentIDs(in: store) == [clear.operation.id])
    }

    @Test(arguments: [false, true])
    func anOpenNoteCannotSaveAcrossAccountsOrWorkspaceReplacements(repeatVisit: Bool) throws {
        let fixture = try Fixture(bookVisit: !repeatVisit, body: "Original")
        let store = try fixture.peer()
        let save: (PracticeSyncBinding) throws -> Void
        if let visit = fixture.visit {
            let revision = try #require(try Fixture.note(for: visit, in: store)).revisionID
            save = { binding in
                try store.saveSessionNote("Changed", for: visit.id, expectedRevisionID: revision,
                                          inBoundPractice: binding)
            }
        } else {
            let slot = try store.addStandingSlot(clientID: fixture.client.id, startingAt: Fixture.time())
            let visit = try #require(slot.visit(on: slot.firstTime.start))
            save = { binding in
                _ = try store.bookStandingVisit(visit, withSessionNote: "Changed", expectedRevisionID: nil,
                                                inBoundPractice: binding)
            }
        }
        let before = try store.appointments()
        #expect(throws: PracticeSyncError.wrongAccount) { try save(fixture.differentBinding(owner: "OtherFakeOwner")) }
        #expect(throws: PracticeSyncError.headChanged) { try save(fixture.differentBinding(generation: 2)) }
        #expect(try Fixture.localIntentIDs(in: store).isEmpty)
        #expect(try store.appointments() == before)
        if let visit = fixture.visit {
            #expect(try Fixture.note(for: visit, in: store)?.text == "Original")
        }

        try save(fixture.binding)
        let visits = try store.appointments()
        #expect(visits.count == 1)
        let saved = try #require(visits.first)
        #expect(try Fixture.note(for: saved, in: store)?.text == "Changed")
        #expect(try Fixture.localIntentIDs(in: store).count == 1)
    }

    @Test func aBoundStandingBookingAndItsNoteRollBackTogetherWhenEnrollmentFails() throws {
        let fixture = try Fixture(bookVisit: false)
        let store = try fixture.peer()
        let slot = try store.addStandingSlot(clientID: fixture.client.id, startingAt: Fixture.time())
        let proposal = try #require(slot.visit(on: slot.firstTime.start))
        let draft = LocalPracticeDraft(id: UUID(), kind: .sessionNote, payload: Data("Saved with the visit".utf8))
        try store.saveLocalDraft(draft)
        func recover() throws -> SessionNoteDraftVisit? {
            try store.sessionNoteDraftVisit(visitID: proposal.id, slotID: slot.id, start: slot.firstTime.start,
                                            duration: slot.firstTime.duration, expectedRevisionID: nil)
        }
        func save(binding: PracticeSyncBinding? = nil) throws -> Appointment {
            try store.bookStandingVisit(proposal, withSessionNote: "Saved with the visit", expectedRevisionID: nil,
                                        completingDraft: draft.id, inBoundPractice: binding ?? fixture.binding)
        }
        #expect(try recover() == .proposal(proposal))
        #expect(try store.appointments().isEmpty)
        #expect(throws: PracticeSyncError.wrongAccount) {
            try save(binding: fixture.differentBinding(owner: "OtherFakeOwner"))
        }
        #expect(try store.localDraft() == draft)
        try store.db.write { db in
            try db.execute(sql: """
                CREATE TRIGGER interrupt_note_enrollment BEFORE INSERT ON practice_sync_note_outbox
                BEGIN SELECT RAISE(ABORT, 'test interruption'); END
                """)
        }
        #expect(throws: DatabaseError.self) {
            try save()
        }
        #expect(try store.localDraft() == draft)
        #expect(try store.appointments().isEmpty)
        #expect(try Fixture.localIntentIDs(in: store).isEmpty)
        #expect(try store.db.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM appointment_outbox") } == 0)
        try store.db.write { try $0.execute(sql: "DROP TRIGGER interrupt_note_enrollment") }

        let visit = try save()
        #expect(visit.id == proposal.id)
        #expect(try store.localDraft() == nil)
        #expect(try recover() == nil)
        #expect(throws: LocalPracticeDraftError.changed) { try save() }
        #expect(try store.appointments() == [visit])
        #expect(try Fixture.note(for: visit, in: store)?.text == "Saved with the visit")
        #expect(try Fixture.localIntentIDs(in: store).count == 1)
        #expect(try store.pendingSessionNoteSyncOperations(for: fixture.binding).isEmpty)
    }

    @Test func exactNotesWaitForTheVisitAndTheirPredecessorsAcrossReopen() throws {
        let fixture = try Fixture(bookVisit: false)
        let sender = try fixture.peer()
        let visit = try sender.book(clientID: fixture.client.id, at: Fixture.time())
        let booking = try #require(try sender.pendingBookingSyncOperations(for: fixture.binding).first)
        try sender.saveSessionNote("First note", for: visit.id, expectedRevisionID: nil)
        let first = try #require(try Fixture.note(for: visit, in: sender))
        try sender.saveSessionNote("Later note", for: visit.id, expectedRevisionID: first.revisionID)
        let second = try #require(try Fixture.note(for: visit, in: sender))
        try sender.saveSessionNote("", for: visit.id, expectedRevisionID: second.revisionID)
        #expect(try sender.pendingSessionNoteSyncOperations(for: fixture.binding).isEmpty)
        #expect(try Fixture.localIntentIDs(in: sender).count == 3)
        try sender.acknowledgeBookingSyncOperations([booking.address], for: fixture.binding)
        let pending = try sender.pendingSessionNoteSyncOperations(for: fixture.binding)
        #expect(pending.count == 3)
        let last = try #require(pending.last)
        let exactClear = Fixture.replacingPayload(in: last, with:
            String(last.operation.payloadJSON.dropLast()) + #", "futureOptional":1.00000000000000000003}"#)
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "practice.sqlite")
        do {
            let receiver = try fixture.peer(at: url)
            try receiver.applyReceivedSessionNoteSyncOperations([exactClear, exactClear], for: fixture.binding)
            #expect(try Fixture.variants(for: exactClear, in: receiver) == [exactClear])
        }
        let reopened = try PracticeStore(url: url, now: Fixture.clock)
        try reopened.applyReceivedSessionNoteSyncOperations([pending[0]], for: fixture.binding)
        #expect(try Fixture.note(for: visit, in: reopened) == nil)
        try reopened.applyReceivedBookingSyncOperations([booking], for: fixture.binding)
        try reopened.applyReceivedSessionNoteSyncOperations([], for: fixture.binding)
        #expect(try Fixture.note(for: visit, in: reopened)?.revisionID == first.revisionID)
        try reopened.applyReceivedSessionNoteSyncOperations([pending[1], exactClear], for: fixture.binding)
        let received = try #require(try Fixture.note(for: visit, in: reopened))
        #expect(received.revisionID == exactClear.operation.id && received.text == nil)
        #expect(try Fixture.variants(for: exactClear, in: reopened) == [exactClear])
        #expect(try Fixture.localIntentIDs(in: reopened).isEmpty)
    }

    @Test func concurrentEditAndClearStayInTheJournalWithoutReplacingTheProjection() throws {
        let fixture = try Fixture(bookVisit: true, body: "Before the edits")
        let left = try fixture.peer()
        let right = try fixture.peer()
        let receiver = try fixture.peer()
        let visit = try #require(fixture.visit)
        let common = try #require(try Fixture.note(for: visit, in: left))
        try left.saveSessionNote("One edit", for: visit.id, expectedRevisionID: common.revisionID)
        try right.saveSessionNote("", for: visit.id, expectedRevisionID: common.revisionID)
        let edit = try #require(try left.pendingSessionNoteSyncOperations(for: fixture.binding).first)
        let clear = try #require(try right.pendingSessionNoteSyncOperations(for: fixture.binding).first)

        try receiver.applyReceivedSessionNoteSyncOperations([clear, edit], for: fixture.binding)
        #expect(try Fixture.note(for: visit, in: receiver) == common)
        #expect(try receiver.sessionNoteSyncConflictVisitIDs(for: fixture.binding) == [visit.id])
        #expect(try Fixture.variants(for: edit, in: receiver) == [edit])
        #expect(try Fixture.variants(for: clear, in: receiver) == [clear])
        try left.applyReceivedSessionNoteSyncOperations([clear], for: fixture.binding)
        try left.acknowledgeSessionNoteSyncOperations([edit.address], for: fixture.binding)
        #expect(try left.sessionNoteSyncConflictVisitIDs(for: fixture.binding) == [visit.id])
        #expect(try left.pendingSessionNoteSyncOperations(for: fixture.binding).isEmpty)
        #expect(try Fixture.localIntentIDs(in: left) == [edit.operation.id])
        #expect(try Fixture.note(for: visit, in: left)?.text == "One edit")
        #expect(throws: SessionNoteError.changed) {
            try left.saveSessionNote("Third edit", for: visit.id, expectedRevisionID: edit.operation.id)
        }
    }

    @Test func missingBodyIsInvalidAndDivergentBytesAtTheSameIdentityAreQuarantined() throws {
        let fixture = try Fixture(bookVisit: true, body: "Before the edit")
        let sender = try fixture.peer()
        let peer = try fixture.peer()
        let visit = try #require(fixture.visit)
        let common = try #require(try Fixture.note(for: visit, in: sender))
        try sender.saveSessionNote("First candidate", for: visit.id, expectedRevisionID: common.revisionID)
        let edit = try #require(try sender.pendingSessionNoteSyncOperations(for: fixture.binding).first)
        let malformed = Fixture.replacingPayload(in: edit,
            with: "{\"visitID\":\"\(visit.id)\",\"predecessorID\":\"\(common.revisionID)\"}")
        #expect(throws: PracticeSyncImportError.unsupportedPayload) {
            try peer.applyReceivedSessionNoteSyncOperations([edit, malformed], for: fixture.binding)
        }
        #expect(try Fixture.variants(for: edit, in: peer).isEmpty)
        let rival = Fixture.replacingPayload(in: edit, with: String(edit.operation.payloadJSON.dropLast()) + #", "future":2}"#)
        try peer.applyReceivedSessionNoteSyncOperations([rival, edit, rival], for: fixture.binding)
        let variants = try Fixture.variants(for: edit, in: peer)
        #expect(variants.count == 2 && variants.contains(edit) && variants.contains(rival))
        #expect(try Fixture.note(for: visit, in: peer) == common)
        #expect(try peer.sessionNoteSyncConflictVisitIDs(for: fixture.binding) == [visit.id])
    }

    @Test func anIncomingEchoNeverEnrollsOlderLocalPendingWork() throws {
        let fixture = try Fixture(bookVisit: true)
        let store = try fixture.peer()
        let visit = try #require(fixture.visit)
        let legacyID = UUID()
        try store.db.write { db in
            try db.execute(sql: "INSERT INTO session_note_op VALUES (?, ?, NULL, ?)",
                           arguments: [legacyID, visit.id, "Earlier local note"])
            try db.execute(sql: "INSERT INTO session_note_outbox VALUES (?)", arguments: [legacyID])
        }
        let echo = try PracticeSessionNoteSyncWire(visitID: visit.id, predecessorID: nil, body: "Earlier local note")
            .entry(id: legacyID, binding: fixture.binding)
        try store.applyReceivedSessionNoteSyncOperations([echo], for: fixture.binding)
        try store.acknowledgeSessionNoteSyncOperations([echo.address], for: fixture.binding)
        try store.saveSessionNote("A newer edit", for: visit.id, expectedRevisionID: legacyID)
        #expect(try store.pendingSessionNoteSyncOperations(for: fixture.binding).isEmpty)
        #expect(try Fixture.localIntentIDs(in: store).count == 2)
        #expect(try Fixture.variants(for: echo, in: store) == [echo])
    }

    @Test(arguments: [false, true])
    func noteReviewComparesTheSameEditAndClearInBothDeliveryOrders(clearFirst: Bool) throws {
        let fixture = try Fixture(bookVisit: true, body: "Before the edits")
        let visit = try #require(fixture.visit)
        let left = try fixture.peer()
        let right = try fixture.peer()
        let receiver = try fixture.peer()
        let common = try #require(try Fixture.note(for: visit, in: left))
        try left.saveSessionNote("One edit", for: visit.id, expectedRevisionID: common.revisionID)
        try right.saveSessionNote("", for: visit.id, expectedRevisionID: common.revisionID)
        let edit = try #require(try left.pendingSessionNoteSyncOperations(for: fixture.binding).first)
        let clear = try #require(try right.pendingSessionNoteSyncOperations(for: fixture.binding).first)
        let order = clearFirst ? [clear, edit] : [edit, clear]
        for entry in order { try receiver.applyReceivedSessionNoteSyncOperations([entry], for: fixture.binding) }

        let firstVisible = try Fixture.note(for: visit, in: receiver)
        let review = try receiver.reviewSessionNoteConflict(for: visit.id, binding: fixture.binding)
        #expect(review.visibleNote == firstVisible)
        #expect(review.visibleNote?.revisionID == order.first?.operation.id)
        #expect(review.visibleNote?.text == (clearFirst ? nil : "One edit"))
        let expected = [SessionNote(revisionID: edit.operation.id, text: "One edit"),
                        SessionNote(revisionID: clear.operation.id, text: nil)]
            .sorted { $0.revisionID.uuidString < $1.revisionID.uuidString }
        #expect(review.status == .choices(expected))
        #expect(try receiver.reviewSessionNoteConflict(for: visit.id, binding: fixture.binding) == review)
        #expect(try Fixture.note(for: visit, in: receiver) == firstVisible)
        #expect(try Fixture.localIntentIDs(in: receiver).isEmpty)
        for entry in order { #expect(try Fixture.variants(for: entry, in: receiver) == [entry]) }
    }

    @Test(arguments: [false, true])
    func noteReviewUsesTheStagedDescendantOnlyWhenItsParentIsKnown(newestFirst: Bool) throws {
        let fixture = try Fixture(bookVisit: true, body: "Before the edits")
        let visit = try #require(fixture.visit)
        let receiver = try fixture.peer()
        let common = try #require(try Fixture.note(for: visit, in: receiver))
        let leftID = UUID()
        let branchID = UUID()
        let newestID = UUID()
        let left = try PracticeSessionNoteSyncWire(visitID: visit.id, predecessorID: common.revisionID, body: "Left edit")
            .entry(id: leftID, binding: fixture.binding)
        let branch = try PracticeSessionNoteSyncWire(visitID: visit.id, predecessorID: common.revisionID, body: "Earlier draft")
            .entry(id: branchID, binding: fixture.binding)
        let newest = try PracticeSessionNoteSyncWire(visitID: visit.id, predecessorID: branchID, body: nil)
            .entry(id: newestID, binding: fixture.binding)

        try receiver.applyReceivedSessionNoteSyncOperations([left, newestFirst ? newest : branch], for: fixture.binding)
        let before = try receiver.reviewSessionNoteConflict(for: visit.id, binding: fixture.binding)
        if newestFirst {
            #expect(before.status == .unavailable(.missingPredecessors([branchID])))
            #expect(try receiver.reviewableSessionNoteConflictVisitIDs(for: fixture.binding).isEmpty)
        } else if case .choices(let notes) = before.status {
            #expect(Set(notes.map(\.revisionID)) == [leftID, branchID])
        } else {
            Issue.record("Expected the two known branch heads")
        }
        try receiver.applyReceivedSessionNoteSyncOperations([newestFirst ? branch : newest], for: fixture.binding)
        let review = try receiver.reviewSessionNoteConflict(for: visit.id, binding: fixture.binding)
        guard case .choices(let notes) = review.status else {
            Issue.record("Expected the latest head of each branch")
            return
        }
        #expect(Set(notes.map(\.revisionID)) == [leftID, newestID])
        #expect(notes.first(where: { $0.revisionID == newestID })?.text == nil)
        #expect(try Fixture.variants(for: newest, in: receiver) == [newest])
    }

    @Test func noteReviewDistinguishesAnUnknownBookingFromABookedVisitWithNoVisibleNote() throws {
        let fixture = try Fixture(bookVisit: true)
        let visit = try #require(fixture.visit)
        let receiver = try fixture.peer()
        let absentID = UUID()
        let missing = try receiver.reviewSessionNoteConflict(for: absentID, binding: fixture.binding)
        #expect(missing.visitID == absentID)
        #expect(missing.status == .unavailable(.missingBooking))
        #expect(missing.visibleNote == nil)
        let empty = try receiver.reviewSessionNoteConflict(for: visit.id, binding: fixture.binding)
        #expect(empty.status == .noConflict)
        #expect(empty.visibleNote == nil)
        #expect(try receiver.reviewableSessionNoteConflictVisitIDs(for: fixture.binding).isEmpty)

        let first = try PracticeSessionNoteSyncWire(visitID: visit.id, predecessorID: nil, body: "One first note")
            .entry(id: UUID(), binding: fixture.binding)
        let second = try PracticeSessionNoteSyncWire(visitID: visit.id, predecessorID: nil, body: "Another first note")
            .entry(id: UUID(), binding: fixture.binding)
        try receiver.applyReceivedSessionNoteSyncOperations([first, second], for: fixture.binding)
        let review = try receiver.reviewSessionNoteConflict(for: visit.id, binding: fixture.binding)
        #expect(review.visibleNote == nil)
        guard case .choices(let notes) = review.status else { Issue.record("Expected both first notes"); return }
        #expect(Set(notes.map(\.revisionID)) == [first.operation.id, second.operation.id])
        #expect(try receiver.reviewableSessionNoteConflictVisitIDs(for: fixture.binding) == [visit.id])
    }

    @Test func noteReviewRefusesDifferentAccountsAndStaleGenerations() throws {
        let fixture = try Fixture(bookVisit: true, body: "Known note")
        let visit = try #require(fixture.visit)
        let receiver = try fixture.peer()
        #expect(throws: PracticeSyncError.wrongAccount) {
            try receiver.reviewSessionNoteConflict(for: visit.id, binding: fixture.differentBinding(owner: "AnotherFakeOwner"))
        }
        #expect(throws: PracticeSyncError.headChanged) {
            try receiver.reviewSessionNoteConflict(for: visit.id, binding: fixture.differentBinding(generation: 2))
        }
    }

    @Test func noteReviewSeparatesQuarantineAndUnsupportedHistoryFromComparableChoices() throws {
        let fixture = try Fixture(bookVisit: true, body: "Before the edits")
        let visit = try #require(fixture.visit)
        let receiver = try fixture.peer()
        let common = try #require(try Fixture.note(for: visit, in: receiver))
        let edit = try PracticeSessionNoteSyncWire(visitID: visit.id, predecessorID: common.revisionID, body: "First bytes")
            .entry(id: UUID(), binding: fixture.binding)
        let rival = Fixture.replacingPayload(in: edit, with: edit.operation.payloadJSON.replacingOccurrences(of: "First bytes", with: "Other bytes"))
        try receiver.applyReceivedSessionNoteSyncOperations([edit, rival], for: fixture.binding)
        let blocked = try receiver.reviewSessionNoteConflict(for: visit.id, binding: fixture.binding)
        #expect(blocked.status == .unavailable(.quarantined))
        #expect(blocked.visibleNote == common)
        #expect(try receiver.reviewableSessionNoteConflictVisitIDs(for: fixture.binding).isEmpty)

        let olderReader = try fixture.peer()
        let recordType = "session-note-revision-v2"
        let newer = PracticeSyncStoredOperation(operation: PracticeSyncOperation(id: edit.operation.id, recordType: recordType,
            payloadJSON: edit.operation.payloadJSON), address: edit.address, isBaseline: false)
        #expect(throws: PracticeSyncImportError.unsupportedStream(recordType)) {
            try olderReader.applyReceivedPracticeSyncOperations([newer], for: fixture.binding)
        }
        let unsupported = try olderReader.reviewSessionNoteConflict(for: visit.id, binding: fixture.binding)
        #expect(unsupported.status == .unavailable(.unsupportedHistory))
        #expect(unsupported.visibleNote == common)
    }
}

private struct Fixture {
    let client: Client
    let visit: Appointment?
    let contents: PracticeSyncZoneContents
    let binding: PracticeSyncBinding
    let baseline: PracticeSyncBaseline

    static func time() throws -> AppointmentTime {
        try AppointmentTime(civilDate: "2026-12-03", minuteOfDay: 600, zone: .gmt, duration: 60)
    }

    static func clock() -> Date { Date(timeIntervalSince1970: 1_796_202_000) }

    init(bookVisit: Bool, body: String? = nil) throws {
        let source = try PracticeStore(inMemoryWith: .gmt, now: Self.clock)
        client = try source.addClient(name: "Taylor Example")
        let created = try bookVisit ? source.book(clientID: client.id, at: Self.time()) : nil
        visit = created
        if let created, let body { try source.saveSessionNote(body, for: created.id, expectedRevisionID: nil) }
        let snapshot = try source.captureInitialSyncSource()
        baseline = snapshot.baseline
        let account = PracticeSyncAccount(containerIdentifier: "iCloud.dev.slotit.Test", environment: .development,
                                          userRecordName: "FakeOwner")
        let binding = PracticeSyncBinding(account: account, practiceID: snapshot.practiceID, generation:
            .init(number: 1, zone: .init(ownerName: account.userRecordName), baseline: snapshot.baseline))
        self.binding = binding
        contents = PracticeSyncZoneContents(manifest: .init(binding: binding), operations: snapshot.baseline.operations.map {
            PracticeSyncStoredOperation(operation: $0, address: binding.address(for: $0.id), isBaseline: true)
        })
    }

    func peer(at url: URL? = nil) throws -> PracticeStore {
        let destination: PracticeStore
        if let url { destination = try PracticeStore(url: url, initialTimeZone: .gmt, now: Self.clock) }
        else { destination = try PracticeStore(inMemoryWith: .gmt, now: Self.clock) }
        try destination.importInitialSyncBaseline(contents, for: binding)
        return destination
    }

    func differentBinding(owner: String? = nil, generation: Int = 1) -> PracticeSyncBinding {
        let account = PracticeSyncAccount(containerIdentifier: binding.account.containerIdentifier, environment: .development,
                                          userRecordName: owner ?? binding.account.userRecordName)
        return PracticeSyncBinding(account: account, practiceID: binding.practiceID, generation:
            .init(number: generation, zone: .init(ownerName: account.userRecordName), baseline: baseline))
    }

    static func replacingPayload(in entry: PracticeSyncStoredOperation, with payload: String) -> PracticeSyncStoredOperation {
        let operation = PracticeSyncOperation(id: entry.operation.id, recordType: entry.operation.recordType, payloadJSON: payload)
        return PracticeSyncStoredOperation(operation: operation, address: entry.address, isBaseline: false)
    }

    static func note(for visit: Appointment, in store: PracticeStore) throws -> SessionNote? {
        try store.calendarSessionNotes(for: [visit], proposals: []).current[visit.id]
    }

    static func localIntentIDs(in store: PracticeStore) throws -> Set<UUID> {
        try store.db.read { try Set(UUID.fetchAll($0, sql: "SELECT op_id FROM session_note_outbox")) }
    }

    static func variants(for entry: PracticeSyncStoredOperation, in store: PracticeStore) throws -> [PracticeSyncStoredOperation] {
        try store.db.read { try PracticeBookingSync.variants(for: entry.operation.id, in: $0) }
    }
}
