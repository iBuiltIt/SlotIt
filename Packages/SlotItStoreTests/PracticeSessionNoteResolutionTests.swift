import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
import Testing

@Suite struct PracticeSessionNoteResolutionTests {
    @Test(arguments: [false, true])
    func keepsAnExistingVersionAndExactlyEnrollsAllTheReviewedHeads(keepClear: Bool) throws {
        let fixture = try NoteResolutionFixture()
        let store = try fixture.peer()
        try fixture.stageConflict(in: store)
        let draft = LocalPracticeDraft(id: UUID(), kind: .sessionNote, payload: Data("Unfinished fake note".utf8))
        try store.saveLocalDraft(draft)
        let bookings = try store.bookingStates()
        let ledger = try store.ledgerHistory()
        let selected = keepClear ? fixture.clear.operation.id : fixture.tail.operation.id
        let id = UUID()
        let note = try store.resolveSessionNoteConflict(for: fixture.visit.id, keeping: selected,
            expectedHeads: fixture.heads, binding: fixture.binding, id: id)
        #expect(note.revisionID == id)
        #expect(note.text.map { Data($0.utf8) } == (keepClear ? nil : Data(fixture.body.utf8)))
        #expect(try fixture.note(in: store) == note)
        #expect(try store.bookingStates() == bookings)
        #expect(try store.ledgerHistory() == ledger)
        #expect(try store.localDraft() == draft)
        #expect(try store.sessionNoteSyncConflictVisitIDs(for: fixture.binding).isEmpty)
        #expect(try store.reviewSessionNoteConflict(for: fixture.visit.id, binding: fixture.binding).status == .noConflict)

        let queued = try store.pendingSessionNoteConflictResolutions(for: fixture.binding)
        let entry = try #require(queued.first)
        #expect(queued.count == 1)
        #expect(entry.operation.id == id)
        #expect(entry.operation.recordType == PracticeSessionNoteResolutionRecords.recordType)
        #expect(entry.address == fixture.binding.address(for: id))
        #expect(!entry.isBaseline)
        let json = try #require(JSONSerialization.jsonObject(with: Data(entry.operation.payloadJSON.utf8)) as? [String: Any])
        #expect(json["parentIDs"] as? [String] == fixture.heads.map(\.uuidString).sorted())
        #expect(json["selectedHeadID"] as? String == selected.uuidString)
        #expect(keepClear ? json["body"] is NSNull : (json["body"] as? String)?.utf8.elementsEqual(fixture.body.utf8) == true)
        #expect(try fixture.variants(for: id, in: store) == [entry])
        #expect(try fixture.variants(for: fixture.tail.operation.id, in: store) == [fixture.tail])
        #expect(try fixture.revisionIDs(in: store) == fixture.branchIDs.union([id]))

        let ordinaryReceiver = try fixture.peer()
        if keepClear {
            try ordinaryReceiver.applyReceivedSessionNoteSyncOperations([entry, entry], for: fixture.binding)
            #expect(try ordinaryReceiver.reviewSessionNoteConflict(for: fixture.visit.id, binding: fixture.binding).status ==
                .unavailable(.missingPredecessors(fixture.heads)))
            #expect(try fixture.note(in: ordinaryReceiver)?.revisionID == fixture.rootID)
            try ordinaryReceiver.applyReceivedSessionNoteSyncOperations([fixture.tail, fixture.branch, fixture.clear], for: fixture.binding)
        } else {
            try fixture.stageConflict(in: ordinaryReceiver)
            try ordinaryReceiver.applyReceivedSessionNoteSyncOperations([entry], for: fixture.binding)
        }
        try ordinaryReceiver.applyReceivedSessionNoteSyncOperations([entry, entry], for: fixture.binding)
        #expect(try fixture.variants(for: entry.operation.id, in: ordinaryReceiver) == [entry])
        #expect(try fixture.note(in: ordinaryReceiver) == note)
        #expect(try ordinaryReceiver.pendingSessionNoteConflictResolutions(for: fixture.binding).isEmpty)

        try store.acknowledgeSessionNoteSyncOperations([entry.address], for: fixture.binding)
        try store.saveSessionNote("Later fake follow-up", for: fixture.visit.id, expectedRevisionID: id)
        #expect(try store.pendingSessionNoteSyncOperations(for: fixture.binding).isEmpty)
        #expect(try store.resolveSessionNoteConflict(for: fixture.visit.id, keeping: selected,
            expectedHeads: fixture.heads, binding: fixture.binding, id: id) == note)
        #expect(try fixture.note(in: store)?.text == "Later fake follow-up")
        #expect(try store.pendingSessionNoteConflictResolutions(for: fixture.binding) == queued)
        let unselected = keepClear ? fixture.tail.operation.id : fixture.clear.operation.id
        #expect(throws: PracticeSyncError.operationIdentityCollision) {
            try store.resolveSessionNoteConflict(for: fixture.visit.id, keeping: unselected,
                expectedHeads: fixture.heads, binding: fixture.binding, id: id)
        }
    }

    @Test func refusesMissingStaleQuarantinedAndWrongScopeSelections() throws {
        let fixture = try NoteResolutionFixture()
        let store = try fixture.peer()
        let visitID = fixture.visit.id
        func resolve(_ selection: UUID, heads: Set<UUID>, binding: PracticeSyncBinding) throws {
            _ = try store.resolveSessionNoteConflict(for: visitID, keeping: selection, expectedHeads: heads, binding: binding)
        }
        try store.applyReceivedSessionNoteSyncOperations([fixture.clear, fixture.tail], for: fixture.binding)
        #expect(throws: SessionNoteError.changed) {
            try resolve(fixture.clear.operation.id, heads: fixture.heads, binding: fixture.binding)
        }
        try store.applyReceivedSessionNoteSyncOperations([fixture.branch], for: fixture.binding)
        let unknown = UUID()
        #expect(throws: SessionNoteError.changed) {
            try resolve(unknown, heads: [unknown, fixture.clear.operation.id], binding: fixture.binding)
        }
        #expect(throws: SessionNoteError.changed) {
            try resolve(fixture.clear.operation.id, heads: [fixture.clear.operation.id, fixture.branch.operation.id], binding: fixture.binding)
        }
        #expect(throws: PracticeSyncError.headChanged) {
            try resolve(fixture.clear.operation.id, heads: fixture.heads, binding: fixture.alternateBinding())
        }
        #expect(throws: PracticeSyncError.wrongAccount) {
            try resolve(fixture.clear.operation.id, heads: fixture.heads, binding: fixture.alternateBinding(owner: "AnotherFakeOwner"))
        }
        let bookedOperation = try #require(fixture.baseline.operations.first { $0.recordType == "visit-v1" })
        #expect(throws: PracticeSyncError.operationIdentityCollision) {
            try store.resolveSessionNoteConflict(for: visitID, keeping: fixture.clear.operation.id,
                expectedHeads: fixture.heads, binding: fixture.binding, id: bookedOperation.id)
        }

        let rival = try PracticeSessionNoteSyncWire(visitID: visitID, predecessorID: fixture.branch.operation.id, body: "Rival receipt")
            .entry(id: fixture.tail.operation.id, binding: fixture.binding)
        try store.applyReceivedSessionNoteSyncOperations([rival], for: fixture.binding)
        #expect(try store.reviewSessionNoteConflict(for: visitID, binding: fixture.binding).status == .unavailable(.quarantined))
        #expect(throws: SessionNoteError.changed) {
            try resolve(fixture.clear.operation.id, heads: fixture.heads, binding: fixture.binding)
        }
        #expect(try store.pendingSessionNoteConflictResolutions(for: fixture.binding).isEmpty)
    }

    @Test func deliveryKeepsLocalParentChoiceAndFollowUpTogetherAndAcknowledgesExactBytes() throws {
        let fixture = try NoteResolutionFixture()
        let source = try fixture.peer()
        let receiver = try fixture.peer()
        try source.saveSessionNote("Local fake edit", for: fixture.visit.id, expectedRevisionID: fixture.rootID)
        let local = try #require(try source.pendingSessionNoteSyncOperations(for: fixture.binding).first)
        try source.applyReceivedSessionNoteSyncOperations([fixture.clear], for: fixture.binding)
        try receiver.applyReceivedSessionNoteSyncOperations([fixture.clear], for: fixture.binding)
        #expect(try source.pendingSessionNoteSyncOperationsIncludingResolutions(for: fixture.binding) == [local])

        let note = try source.resolveSessionNoteConflict(for: fixture.visit.id, keeping: fixture.clear.operation.id,
            expectedHeads: [local.operation.id, fixture.clear.operation.id], binding: fixture.binding)
        let choice = try #require(try source.pendingSessionNoteConflictResolutions(for: fixture.binding).first)
        try source.saveSessionNote("New fake follow-up", for: fixture.visit.id, expectedRevisionID: note.revisionID)
        let queued = try source.pendingSessionNoteSyncOperationsIncludingResolutions(for: fixture.binding)
        let followUp = try #require(queued.last)
        #expect(queued.count == 3)
        #expect(queued.map(\.operation.id).prefix(2).elementsEqual([local.operation.id, choice.operation.id]))
        #expect(try PracticeSessionNoteSyncWire.decode(followUp).predecessorID == choice.operation.id)

        let variant = try fixture.replacingPayload(of: choice, fields: ["futureOptional": "changed bytes"])
        #expect(throws: PracticeSyncError.operationIdentityCollision) {
            try source.acknowledgeExactSessionNoteSyncOperations([local, variant], for: fixture.binding)
        }
        #expect(try source.pendingSessionNoteSyncOperationsIncludingResolutions(for: fixture.binding) == queued)

        try receiver.applyReceivedSessionNoteSyncOperations([followUp, choice], for: fixture.binding)
        #expect(try fixture.note(in: receiver)?.revisionID == fixture.clear.operation.id)
        try source.acknowledgeExactSessionNoteSyncOperations([followUp, choice, choice], for: fixture.binding)
        #expect(try source.pendingSessionNoteSyncOperationsIncludingResolutions(for: fixture.binding) == [local])
        try receiver.applyReceivedSessionNoteSyncOperations([local], for: fixture.binding)
        #expect(try fixture.note(in: receiver) == fixture.note(in: source))
        try source.acknowledgeExactSessionNoteSyncOperations([local], for: fixture.binding)
        #expect(try source.pendingSessionNoteSyncOperationsIncludingResolutions(for: fixture.binding).isEmpty)
        #expect(try source.pendingSessionNoteConflictResolutions(for: fixture.binding).isEmpty)
        #expect(try source.resolveSessionNoteConflict(for: fixture.visit.id, keeping: fixture.clear.operation.id,
            expectedHeads: [local.operation.id, fixture.clear.operation.id], binding: fixture.binding,
            id: note.revisionID) == note)
        #expect(try fixture.note(in: source)?.revisionID == followUp.operation.id)
    }

    @Test func deliveryRetainsChoiceWhenAnExactParentStillHasUnenrolledLocalIntent() throws {
        let fixture = try NoteResolutionFixture()
        let store = try fixture.peer()
        try store.saveSessionNote("Local fake edit", for: fixture.visit.id, expectedRevisionID: fixture.rootID)
        let local = try #require(try store.pendingSessionNoteSyncOperations(for: fixture.binding).first)
        try store.applyReceivedSessionNoteSyncOperations([fixture.clear], for: fixture.binding)
        let choice = try store.resolveSessionNoteConflict(for: fixture.visit.id, keeping: local.operation.id,
            expectedHeads: [local.operation.id, fixture.clear.operation.id], binding: fixture.binding)
        try store.saveSessionNote("Follow-up on the retained edit", for: fixture.visit.id, expectedRevisionID: choice.revisionID)
        try store.db.write { db in
            try db.execute(sql: "DELETE FROM practice_sync_note_outbox WHERE op_id = ?", arguments: [local.operation.id])
        }
        try store.acknowledgeExactSessionNoteSyncOperations([local], for: fixture.binding)
        #expect(try store.pendingSessionNoteSyncOperationsIncludingResolutions(for: fixture.binding).isEmpty)
        #expect(try store.pendingSessionNoteConflictResolutions(for: fixture.binding).map(\.operation.id) == [choice.revisionID])
        #expect(try fixture.note(in: store)?.text == "Follow-up on the retained edit")
    }

    @Test func failureAtEnrollmentRollsBackBranchesAndLeavesTheDraftAndRawReceipts() throws {
        let fixture = try NoteResolutionFixture()
        let store = try fixture.peer()
        try fixture.stageConflict(in: store)
        let beforeIDs = try fixture.revisionIDs(in: store)
        let beforeReview = try store.reviewSessionNoteConflict(for: fixture.visit.id, binding: fixture.binding)
        let rawDraft = LocalPracticeDraft(id: UUID(), kind: .sessionNote, payload: Data("Draft".utf8))
        try store.saveLocalDraft(rawDraft)
        try store.db.write {
            try $0.execute(sql: """
                CREATE TRIGGER interrupt_resolution BEFORE INSERT ON practice_sync_note_resolution_outbox
                BEGIN SELECT RAISE(ABORT, 'fake interruption'); END
                """)
        }
        let id = UUID()
        func resolve() throws -> SessionNote {
            try store.resolveSessionNoteConflict(for: fixture.visit.id, keeping: fixture.tail.operation.id,
                expectedHeads: fixture.heads, binding: fixture.binding, id: id)
        }
        #expect(throws: DatabaseError.self) { try resolve() }
        #expect(try fixture.revisionIDs(in: store) == beforeIDs)
        #expect(try store.reviewSessionNoteConflict(for: fixture.visit.id, binding: fixture.binding) == beforeReview)
        #expect(try store.localDraft() == rawDraft)
        #expect(try fixture.variants(for: fixture.tail.operation.id, in: store) == [fixture.tail])
        #expect(try fixture.variants(for: id, in: store).isEmpty)
        #expect(try store.db.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM session_note_resolution_evidence") } == 0)
        try store.db.write { try $0.execute(sql: "DROP TRIGGER interrupt_resolution") }
        #expect(try resolve().revisionID == id)
    }

    @Test func exactParentEvidenceSurvivesReopenPortableBackupAndVerifiedBaseline() throws {
        let fixture = try NoteResolutionFixture()
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "Book.sqlite")
        let file = directory.appending(path: "Backup.json")
        let saved: SessionNote
        let outbox: [PracticeSyncStoredOperation]
        do {
            let store = try fixture.peer(at: url)
            try fixture.stageConflict(in: store)
            saved = try store.resolveSessionNoteConflict(for: fixture.visit.id, keeping: fixture.clear.operation.id,
                expectedHeads: fixture.heads, binding: fixture.binding)
            outbox = try store.pendingSessionNoteConflictResolutions(for: fixture.binding)
            _ = try store.exportBackup(to: file)
        }
        let reopened = try PracticeStore(url: url, now: NoteResolutionFixture.clock)
        #expect(try reopened.pendingSessionNoteConflictResolutions(for: fixture.binding) == outbox)
        #expect(try fixture.variants(for: fixture.tail.operation.id, in: reopened) == [fixture.tail])
        #expect(try reopened.resolveSessionNoteConflict(for: fixture.visit.id, keeping: fixture.clear.operation.id,
            expectedHeads: fixture.heads, binding: fixture.binding, id: saved.revisionID) == saved)

        let restored = try PracticeStore(inMemoryWith: .gmt, now: NoteResolutionFixture.clock)
        try restored.restoreBackup(restored.previewRestore(from: file))
        try fixture.checkRestored(restored, note: saved)
        let fileJSON = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        let contents = try #require(fileJSON["content"] as? [String: Any])
        let tables = try #require(contents["tables"] as? [String: Any])
        #expect(tables[PracticeSessionNoteResolutionRecords.outboxTable] == nil)
        #expect(try fixture.revisionIDs(in: restored) == fixture.revisionIDs(in: reopened))

        let fresh = try PracticeStore(inMemoryWith: .gmt, now: NoteResolutionFixture.clock)
        let snapshot = try reopened.captureInitialSyncSource()
        let newBinding = fixture.alternateBinding(baseline: snapshot.baseline)
        try fresh.importInitialSyncBaseline(fixture.contents(snapshot.baseline, binding: newBinding), for: newBinding)
        try fixture.checkRestored(fresh, note: saved)
        #expect(try fresh.reviewSessionNoteConflict(for: fixture.visit.id, binding: newBinding).status == .noConflict)
        #expect(try fresh.pendingSessionNoteConflictResolutions(for: newBinding).isEmpty)
    }

    @Test func refusesExportWhenASettledBodyDiffersFromItsRetainedSelection() throws {
        let fixture = try NoteResolutionFixture()
        let source = try fixture.peer()
        try fixture.stageConflict(in: source)
        let resolved = try source.resolveSessionNoteConflict(for: fixture.visit.id, keeping: fixture.tail.operation.id,
            expectedHeads: fixture.heads, binding: fixture.binding)
        let composed = fixture.body.precomposedStringWithCanonicalMapping
        #expect(composed == fixture.body)
        #expect(!composed.utf8.elementsEqual(fixture.body.utf8))
        try source.db.write {
            try $0.execute(sql: "UPDATE session_note_op SET body = ? WHERE id = ?", arguments: [composed, resolved.revisionID])
        }
        #expect(throws: PracticeBackupError.damaged) { try source.prepareBackupExport() }
        #expect(throws: PracticeSyncImportError.unsupportedPayload) { try source.captureInitialSyncSource() }
    }

    @Test func anOrdinaryNoteBackupKeepsThePreviousPortableSchema() throws {
        let fixture = try NoteResolutionFixture()
        let source = try fixture.peer()
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: "Legacy-shaped.json")
        _ = try source.exportBackup(to: file)
        let archive = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        let contents = try #require(archive["content"] as? [String: Any])
        let tables = try #require(contents["tables"] as? [String: Any])
        #expect(tables[PracticeSessionNoteResolutionRecords.parentsTable] == nil)
        #expect(tables[PracticeSessionNoteResolutionRecords.evidenceTable] == nil)
        let restored = try PracticeStore(inMemoryWith: .gmt, now: NoteResolutionFixture.clock)
        try restored.restoreBackup(restored.previewRestore(from: file))
        #expect(try fixture.note(in: restored) == fixture.note(in: source))
    }

    @Test(arguments: [false, true])
    func anIndependentThirdBranchStaysReviewable(thirdArrivesFirst: Bool) throws {
        let fixture = try NoteResolutionFixture()
        let receiver = try fixture.peer()
        try fixture.stageConflict(in: receiver)
        let settlement = try fixture.settlement(keeping: fixture.clear.operation.id)
        let third = try PracticeSessionNoteSyncWire(visitID: fixture.visit.id, predecessorID: fixture.rootID, body: "Third fake version")
            .entry(id: UUID(), binding: fixture.binding)
        let deliveries = thirdArrivesFirst ? [third, settlement] : [settlement, third]
        for entry in deliveries { try receiver.applyReceivedSessionNoteSyncOperations([entry], for: fixture.binding) }
        let review = try receiver.reviewSessionNoteConflict(for: fixture.visit.id, binding: fixture.binding)
        #expect(review.visibleNote?.revisionID == (thirdArrivesFirst ? fixture.rootID : settlement.operation.id))
        let choices = try #require(review.choices)
        #expect(Set(choices.map(\.revisionID)) == [third.operation.id, settlement.operation.id])
        #expect(try receiver.sessionNoteSyncConflictVisitIDs(for: fixture.binding) == [fixture.visit.id])
        #expect(throws: SessionNoteError.changed) {
            try receiver.saveSessionNote("Unreviewed edit", for: fixture.visit.id, expectedRevisionID: review.visibleNote?.revisionID)
        }
        let new = try receiver.resolveSessionNoteConflict(for: fixture.visit.id, keeping: third.operation.id,
            expectedHeads: Set(choices.map(\.revisionID)), binding: fixture.binding)
        #expect(new.text == "Third fake version")
        #expect(try fixture.note(in: receiver) == new)
        #expect(try fixture.variants(for: settlement.operation.id, in: receiver) == [settlement])
    }

    @Test(arguments: [false, true])
    func competingSettlementsKeepThePreviouslyVisibleNote(clearFirst: Bool) throws {
        let fixture = try NoteResolutionFixture()
        let clear = try fixture.settlement(keeping: fixture.clear.operation.id)
        let edit = try fixture.settlement(keeping: fixture.tail.operation.id)
        let deliveries = clearFirst ? [clear, edit] : [edit, clear]
        let heads = Set(deliveries.map(\.operation.id))

        let together = try fixture.peer()
        try fixture.stageConflict(in: together)
        try together.applyReceivedSessionNoteSyncOperations(deliveries, for: fixture.binding)
        #expect(try fixture.note(in: together)?.revisionID == fixture.rootID)
        let simultaneous = try together.reviewSessionNoteConflict(for: fixture.visit.id, binding: fixture.binding)
        #expect(Set(try #require(simultaneous.choices).map(\.revisionID)) == heads)

        let separately = try fixture.peer()
        try fixture.stageConflict(in: separately)
        for entry in deliveries { try separately.applyReceivedSessionNoteSyncOperations([entry], for: fixture.binding) }
        #expect(try fixture.note(in: separately)?.revisionID == deliveries[0].operation.id)
        let later = try separately.reviewSessionNoteConflict(for: fixture.visit.id, binding: fixture.binding)
        #expect(Set(try #require(later.choices).map(\.revisionID)) == heads)

        let chosen = try together.resolveSessionNoteConflict(for: fixture.visit.id, keeping: edit.operation.id,
            expectedHeads: heads, binding: fixture.binding)
        let final = try #require(together.pendingSessionNoteConflictResolutions(for: fixture.binding).first)
        let delayed = try fixture.peer()
        try delayed.applyReceivedSessionNoteSyncOperations([final, deliveries[1]], for: fixture.binding)
        #expect(try fixture.note(in: delayed)?.revisionID == fixture.rootID)
        try delayed.applyReceivedSessionNoteSyncOperations([fixture.tail, deliveries[0], fixture.clear, fixture.branch], for: fixture.binding)
        #expect(try fixture.note(in: delayed) == chosen)
        #expect(try delayed.pendingSessionNoteConflictResolutions(for: fixture.binding).isEmpty)
    }

    @Test func malformedOrCorruptSettlementsRollBackTheirReceiptBatch() throws {
        let fixture = try NoteResolutionFixture()
        let receiver = try fixture.peer()
        let entry = try fixture.settlement(keeping: fixture.tail.operation.id)
        let body = fixture.body.precomposedStringWithCanonicalMapping
        let corrupt: [[String: Any]] = [
            ["body": body],
            ["selectedHeadID": fixture.rootID.uuidString],
            ["parentIDs": [fixture.rootID, fixture.tail.operation.id].map(\.uuidString)],
            ["parentIDs": [fixture.tail.operation.id, fixture.tail.operation.id].map(\.uuidString)],
            ["parentIDs": [entry.operation.id, fixture.tail.operation.id].map(\.uuidString)],
        ]
        for replacements in corrupt {
            let invalid = try fixture.replacingPayload(of: entry, fields: replacements)
            #expect(throws: PracticeSyncImportError.unsupportedPayload) {
                try receiver.applyReceivedSessionNoteSyncOperations([fixture.clear, fixture.tail, fixture.branch, invalid], for: fixture.binding)
            }
            #expect(try fixture.variants(for: fixture.clear.operation.id, in: receiver).isEmpty)
            #expect(try fixture.variants(for: entry.operation.id, in: receiver).isEmpty)
            #expect(try fixture.note(in: receiver)?.revisionID == fixture.rootID)
        }
    }

    @Test func aWaitingSettlementSurvivesReopenAndRetriesAnInterruptedProjection() throws {
        let fixture = try NoteResolutionFixture()
        let entry = try fixture.settlement(keeping: fixture.clear.operation.id)
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "Pending.sqlite")
        do {
            let store = try fixture.peer(at: url)
            try store.applyReceivedSessionNoteSyncOperations([entry], for: fixture.binding)
        }
        let reopened = try PracticeStore(url: url, now: NoteResolutionFixture.clock)
        #expect(try fixture.note(in: reopened)?.revisionID == fixture.rootID)
        #expect(try fixture.variants(for: entry.operation.id, in: reopened) == [entry])
        try reopened.db.write {
            try $0.execute(sql: """
                CREATE TRIGGER interrupt_received_resolution BEFORE INSERT ON session_note_resolution_parent
                BEGIN SELECT RAISE(ABORT, 'fake interruption'); END
                """)
        }
        let parents = [fixture.tail, fixture.clear, fixture.branch]
        #expect(throws: DatabaseError.self) {
            try reopened.applyReceivedSessionNoteSyncOperations(parents, for: fixture.binding)
        }
        #expect(try fixture.revisionIDs(in: reopened) == [fixture.rootID])
        #expect(try fixture.variants(for: fixture.clear.operation.id, in: reopened).isEmpty)
        #expect(try fixture.variants(for: entry.operation.id, in: reopened) == [entry])
        try reopened.db.write { try $0.execute(sql: "DROP TRIGGER interrupt_received_resolution") }
        try reopened.applyReceivedSessionNoteSyncOperations(parents, for: fixture.binding)
        #expect(try fixture.note(in: reopened)?.revisionID == entry.operation.id)
        #expect(try fixture.note(in: reopened)?.text == nil)
    }

    @Test func receivedSettlementProofSurvivesPortableAndInstalledHistoryAndQuarantinesByteVariants() throws {
        let fixture = try NoteResolutionFixture()
        let receiver = try fixture.peer()
        let canonical = try fixture.settlement(keeping: fixture.clear.operation.id)
        let payload = String(canonical.operation.payloadJSON.dropLast()) + #", "futureOptional":1.00000000000000000003}"#
        let original = PracticeSyncOperation(id: canonical.operation.id, recordType: canonical.operation.recordType, payloadJSON: payload)
        let entry = PracticeSyncStoredOperation(operation: original, address: canonical.address, isBaseline: false)
        for pair in [[entry, canonical], [canonical, entry]] {
            let conflicted = try fixture.peer()
            try fixture.stageConflict(in: conflicted)
            try conflicted.applyReceivedSessionNoteSyncOperations(pair, for: fixture.binding)
            #expect(try fixture.note(in: conflicted)?.revisionID == fixture.rootID)
            #expect(try fixture.variants(for: entry.operation.id, in: conflicted).count == 2)
            #expect(try conflicted.reviewSessionNoteConflict(for: fixture.visit.id, binding: fixture.binding).status == .unavailable(.quarantined))
        }
        try receiver.applyReceivedSessionNoteSyncOperations([fixture.tail, fixture.branch], for: fixture.binding)
        #expect(try fixture.note(in: receiver)?.revisionID == fixture.tail.operation.id)
        try receiver.applyReceivedSessionNoteSyncOperations([entry, fixture.clear], for: fixture.binding)
        let chosen = try #require(try fixture.note(in: receiver))
        #expect(chosen.revisionID == entry.operation.id && chosen.text == nil)

        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appending(path: "Notes.json")
        _ = try receiver.exportBackup(to: file)
        let restored = try PracticeStore(inMemoryWith: .gmt, now: NoteResolutionFixture.clock)
        try restored.restoreBackup(restored.previewRestore(from: file))
        try fixture.checkRestored(restored, note: chosen)
        #expect(try restored.db.read { try PracticeSessionNoteResolutionRecords.evidence(for: chosen.revisionID, in: $0) }?
            .utf8.elementsEqual(payload.utf8) == true)

        let baseline = try restored.captureInitialSyncSource().baseline
        let installed = try PracticeStore(inMemoryWith: .gmt, now: NoteResolutionFixture.clock)
        let binding = fixture.alternateBinding(baseline: baseline)
        try installed.importInitialSyncBaseline(fixture.contents(baseline, binding: binding), for: binding)
        try fixture.checkRestored(installed, note: chosen)
        #expect(try fixture.variants(for: chosen.revisionID, in: installed).isEmpty)
        let alternateBytes = PracticeSyncStoredOperation(operation: canonical.operation,
            address: binding.address(for: chosen.revisionID), isBaseline: false)
        try installed.applyReceivedSessionNoteSyncOperations([alternateBytes], for: binding)
        let variants = try fixture.variants(for: chosen.revisionID, in: installed)
        #expect(variants.count == 2)
        #expect(variants.contains { $0.operation == original })
        #expect(variants.contains(alternateBytes))
        #expect(try installed.reviewSessionNoteConflict(for: fixture.visit.id, binding: binding).status == .unavailable(.quarantined))
        #expect(try fixture.note(in: installed) == chosen)
    }
}

private extension SessionNoteConflictReviewState {
    var choices: [SessionNote]? {
        if case .choices(let notes) = status { notes } else { nil }
    }
}

private struct NoteResolutionFixture {
    let visit: Appointment
    let binding: PracticeSyncBinding
    let baseline: PracticeSyncBaseline
    let rootID: UUID
    let clear: PracticeSyncStoredOperation
    let branch: PracticeSyncStoredOperation
    let tail: PracticeSyncStoredOperation
    let body = "  Cafe\u{301} follow-up\n  "
    var heads: Set<UUID> { [clear.operation.id, tail.operation.id] }
    var branchIDs: Set<UUID> { [rootID, clear.operation.id, branch.operation.id, tail.operation.id] }

    static func clock() -> Date { Date(timeIntervalSince1970: 1_796_202_000) }

    init() throws {
        let store = try PracticeStore(inMemoryWith: .gmt, now: Self.clock)
        let client = try store.addClient(name: "Taylor Example")
        visit = try store.book(clientID: client.id,
            at: AppointmentTime(civilDate: "2026-12-03", minuteOfDay: 600, zone: .gmt, duration: 60))
        try store.saveSessionNote("Original fake note", for: visit.id, expectedRevisionID: nil)
        rootID = try #require(store.calendarSessionNotes(for: [visit], proposals: []).current[visit.id]).revisionID
        let snapshot = try store.captureInitialSyncSource()
        baseline = snapshot.baseline
        let account = PracticeSyncAccount(containerIdentifier: "iCloud.dev.slotit.Test", environment: .development,
                                          userRecordName: "FakeOwner")
        binding = PracticeSyncBinding(account: account, practiceID: snapshot.practiceID,
            generation: .init(number: 1, zone: .init(ownerName: account.userRecordName), baseline: baseline))
        clear = try PracticeSessionNoteSyncWire(visitID: visit.id, predecessorID: rootID, body: nil).entry(id: UUID(), binding: binding)
        branch = try PracticeSessionNoteSyncWire(visitID: visit.id, predecessorID: rootID, body: "Competing fake note")
            .entry(id: UUID(), binding: binding)
        let canonical = try PracticeSessionNoteSyncWire(visitID: visit.id, predecessorID: branch.operation.id, body: body)
            .entry(id: UUID(), binding: binding)
        let operation = PracticeSyncOperation(id: canonical.operation.id, recordType: canonical.operation.recordType,
            payloadJSON: String(canonical.operation.payloadJSON.dropLast()) + #", "futureOptional":1.00000000000000000003}"#)
        tail = PracticeSyncStoredOperation(operation: operation, address: canonical.address, isBaseline: false)
    }

    func contents(_ baseline: PracticeSyncBaseline, binding: PracticeSyncBinding) -> PracticeSyncZoneContents {
        PracticeSyncZoneContents(manifest: .init(binding: binding), operations: baseline.operations.map {
            PracticeSyncStoredOperation(operation: $0, address: binding.address(for: $0.id), isBaseline: true)
        })
    }

    func peer(at url: URL? = nil) throws -> PracticeStore {
        let store: PracticeStore
        if let url { store = try PracticeStore(url: url, initialTimeZone: .gmt, now: Self.clock) }
        else { store = try PracticeStore(inMemoryWith: .gmt, now: Self.clock) }
        try store.importInitialSyncBaseline(contents(baseline, binding: binding), for: binding)
        return store
    }

    func stageConflict(in store: PracticeStore) throws {
        try store.applyReceivedSessionNoteSyncOperations([tail, branch, clear], for: binding)
    }

    func settlement(keeping selection: UUID) throws -> PracticeSyncStoredOperation {
        let store = try peer()
        try stageConflict(in: store)
        _ = try store.resolveSessionNoteConflict(for: visit.id, keeping: selection, expectedHeads: heads, binding: binding)
        return try #require(store.pendingSessionNoteConflictResolutions(for: binding).first)
    }

    func replacingPayload(of entry: PracticeSyncStoredOperation, fields: [String: Any]) throws -> PracticeSyncStoredOperation {
        var json = try #require(JSONSerialization.jsonObject(with: Data(entry.operation.payloadJSON.utf8)) as? [String: Any])
        for (key, value) in fields { json[key] = value }
        let bytes = try JSONSerialization.data(withJSONObject: json, options: [.sortedKeys])
        let operation = PracticeSyncOperation(id: entry.operation.id, recordType: entry.operation.recordType,
                                              payloadJSON: String(decoding: bytes, as: UTF8.self))
        return PracticeSyncStoredOperation(operation: operation, address: entry.address, isBaseline: false)
    }

    func alternateBinding(owner: String = "FakeOwner", baseline: PracticeSyncBaseline? = nil) -> PracticeSyncBinding {
        let account = PracticeSyncAccount(containerIdentifier: binding.account.containerIdentifier,
            environment: .development, userRecordName: owner)
        return PracticeSyncBinding(account: account, practiceID: binding.practiceID,
            generation: .init(number: 2, zone: .init(ownerName: owner), baseline: baseline ?? self.baseline))
    }

    func note(in store: PracticeStore) throws -> SessionNote? {
        try store.calendarSessionNotes(for: [visit], proposals: []).current[visit.id]
    }

    func variants(for id: UUID, in store: PracticeStore) throws -> [PracticeSyncStoredOperation] {
        try store.db.read { try PracticeBookingSync.variants(for: id, in: $0) }
    }

    func revisionIDs(in store: PracticeStore) throws -> Set<UUID> {
        try store.db.read { try Set(UUID.fetchAll($0, sql: "SELECT id FROM session_note_op")) }
    }

    func checkRestored(_ store: PracticeStore, note expected: SessionNote) throws {
        #expect(try note(in: store) == expected)
        #expect(try revisionIDs(in: store) == branchIDs.union([expected.revisionID]))
        try store.db.read { db in
            let parents = try PracticeSessionNoteResolutionRecords.parents(for: visit.id, in: db)
            #expect(parents[expected.revisionID] == heads)
            let evidence = try PracticeSessionNoteResolutionRecords.evidence(for: tail.operation.id, in: db)
            #expect(evidence?.utf8.elementsEqual(tail.operation.payloadJSON.utf8) == true)
        }
    }
}
