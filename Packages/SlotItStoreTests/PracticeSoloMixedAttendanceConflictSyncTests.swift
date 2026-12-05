import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
import Testing

@Suite struct PracticeSoloMixedAttendanceConflictSyncTests {
    private typealias WireTests = PracticeSoloPrepaidAttendanceSyncWireTests

    @Test(arguments: [true, false])
    func optInDeliveryKeepsBothOriginalReceiptsEligibleAfterTheRivalArrives(paidArrivesFirst: Bool) throws {
        let fixture = try Fixture()
        let first = paidArrivesFirst ? fixture.paidAuthor : fixture.noShowAuthor
        let second = paidArrivesFirst ? fixture.noShowAuthor : fixture.paidAuthor
        let firstReceipt = paidArrivesFirst ? fixture.paid : fixture.noShow
        let secondReceipt = paidArrivesFirst ? fixture.noShow : fixture.paid
        let binding = fixture.binding

        try second.applyReceivedPracticeSyncOperations([firstReceipt], for: binding,
            includesSoloAttendanceChoices: true, includesFirstSoloPrepaidAttendance: true)
        #expect(try second.pendingPracticeSyncOperations(for: binding, includesClientProfiles: true,
            includesSoloAttendanceChoices: true).isEmpty)
        #expect(try second.pendingPracticeSyncOperations(for: binding, includesClientProfiles: true,
            includesSoloAttendanceChoices: true, includesFirstSoloPrepaidAttendance: true) == [secondReceipt])

        try first.applyReceivedPracticeSyncOperations([secondReceipt, secondReceipt], for: binding,
            includesSoloAttendanceChoices: true, includesFirstSoloPrepaidAttendance: true)
        #expect(try first.pendingPracticeSyncOperations(for: binding, includesClientProfiles: true,
            includesSoloAttendanceChoices: true, includesFirstSoloPrepaidAttendance: true) == [firstReceipt])
        for (peer, local) in [(first, firstReceipt), (second, secondReceipt)] {
            try peer.acknowledgeVerifiedPracticeSyncOperations([local, local], for: binding, includesSessionNotes: false,
                includesSoloAttendanceChoices: true, includesFirstSoloPrepaidAttendance: true)
            #expect(try peer.pendingPracticeSyncOperations(for: binding, includesClientProfiles: true,
                includesSoloAttendanceChoices: true, includesFirstSoloPrepaidAttendance: true).isEmpty)
            let review = try peer.attendanceReview(appointmentID: fixture.visit.id)
            #expect(review.headIDs == fixture.heads && review.hasLedgerConflict && review.decision == nil)
            #expect(try fixture.remainingSessions(in: peer) == 0)
            try fixture.assertExact(fixture.paid, in: peer)
            try fixture.assertExact(fixture.noShow, in: peer)
        }
    }

    @Test(arguments: [true, false])
    func ordinaryExactMixedChoiceRoundTrip(choosingPaid: Bool) throws {
        let fixture = try Fixture()
        let binding = fixture.binding
        let author = fixture.paidAuthor
        func receive(_ receipts: [PracticeSyncStoredOperation], on store: PracticeStore) throws {
            try store.applyReceivedPracticeSyncOperations(receipts, for: binding,
                includesSoloAttendanceChoices: true, includesFirstSoloPrepaidAttendance: true)
        }
        func ack(_ receipts: [PracticeSyncStoredOperation], on store: PracticeStore) throws -> Int {
            try store.acknowledgeVerifiedPracticeSyncOperations(receipts, for: binding, includesSessionNotes: false,
                includesSoloAttendanceChoices: true, includesFirstSoloPrepaidAttendance: true)
        }
        func pending(on store: PracticeStore) throws -> [PracticeSyncStoredOperation] {
            try store.pendingPracticeSyncOperations(for: binding, includesClientProfiles: true,
                includesSoloAttendanceChoices: true, includesFirstSoloPrepaidAttendance: true)
        }
        try receive([fixture.noShow], on: author)
        let pair = try readPair(on: author, fixture: fixture)
        let selected = choosingPaid ? fixture.paid : fixture.noShow
        let id = UUID()
        let waiting = try #require(try author.reviewSoloMixedAttendanceConflict(appointmentID: fixture.visit.id, binding: binding))
        #expect(!waiting.canChoose)
        #expect(throws: AttendanceError.outcomeNeedsReview) {
            try author.settleSoloMixedAttendanceConflict(pair, choosing: selected.operation.id, for: binding, id: id, enrollForSync: true)
        }
        #expect(try pending(on: author) == [fixture.paid])
        _ = try ack([fixture.paid], on: author)
        let review = try #require(try author.reviewSoloMixedAttendanceConflict(appointmentID: fixture.visit.id, binding: binding))
        #expect(review.canChoose)
        try author.resolveSoloMixedAttendanceConflict(review, choosing: selected.operation.id, id: id)
        let decision = try #require(try author.attendanceReview(appointmentID: fixture.visit.id).decision)
        let outbound = try #require(try pending(on: author).first)
        #expect(outbound.operation.id == id)
        #expect(try author.pendingPracticeSyncOperations(for: binding, includesClientProfiles: true,
            includesSoloAttendanceChoices: true).isEmpty)
        #expect(try author.settleSoloMixedAttendanceConflict(pair, choosing: selected.operation.id,
            for: binding, id: id, enrollForSync: true) == decision)
        #expect(try pending(on: author) == [outbound])
        #expect(throws: PracticeBackupError.attendanceChangesHeld) { try author.prepareBackupExport() }
        #expect(throws: PracticeBackupError.attendanceChangesHeld) { try author.captureInitialSyncSource() }
        #expect(throws: PracticeSyncError.operationIdentityCollision) { try ack([outbound, changed(outbound)], on: author) }
        #expect(try pending(on: author) == [outbound])
        _ = try ack([outbound, outbound], on: author)
        #expect(try pending(on: author).isEmpty)
        #expect(try author.settleSoloMixedAttendanceConflict(pair, choosing: selected.operation.id,
            for: binding, id: id, enrollForSync: true) == decision)

        let folder = Self.directory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "Fake mixed choice receiver.sqlite")
        let peer = try fixture.peer(at: file)
        let receivedChoice = changed(outbound)
        try receive([receivedChoice], on: peer)
        #expect(throws: PracticeBackupError.attendanceChangesHeld) { try peer.prepareBackupExport() }
        #expect(throws: PracticeBackupError.attendanceChangesHeld) { try peer.captureInitialSyncSource() }
        let firstRoot = choosingPaid ? fixture.paid : fixture.noShow
        let lastRoot = choosingPaid ? fixture.noShow : fixture.paid
        try receive([firstRoot], on: peer)
        #expect(try peer.attendanceReview(appointmentID: fixture.visit.id).headIDs.isEmpty)
        let cold = try PracticeStore(url: file, initialTimeZone: .gmt, now: WireTests.clock)
        try cold.db.write { db in
            try db.execute(sql: """
                CREATE TRIGGER interrupt_mixed_choice_delivery BEFORE INSERT ON ledger_op
                WHEN (SELECT COUNT(*) FROM ledger_op
                    WHERE json_type(CAST(payload AS TEXT), '$.fact.outcome') IS NOT NULL) = 2
                BEGIN SELECT RAISE(ABORT, 'fake interrupted choice delivery'); END;
                """)
        }
        #expect(throws: DatabaseError.self) { try receive([lastRoot], on: cold) }
        #expect(try fixture.variants(lastRoot, in: cold).isEmpty)
        #expect(try fixture.variants(receivedChoice, in: cold) == [receivedChoice])
        #expect(try cold.attendanceReview(appointmentID: fixture.visit.id).headIDs.isEmpty)
        try cold.db.write { try $0.execute(sql: "DROP TRIGGER interrupt_mixed_choice_delivery") }
        try receive([lastRoot, receivedChoice, receivedChoice], on: cold)

        // The other author needs an exact acknowledgment of its own No-show
        // before the incoming choice can become the recorded outcome.
        let other = fixture.noShowAuthor
        try receive([outbound, fixture.paid], on: other)
        #expect(try other.attendanceReview(appointmentID: fixture.visit.id).headIDs == fixture.heads)
        #expect(try pending(on: other) == [fixture.noShow])
        #expect(try ack([fixture.noShow], on: other) == 1)
        for (store, choice) in [(author, outbound), (cold, receivedChoice), (other, outbound)] {
            try fixture.assertExact(fixture.paid, in: store)
            try fixture.assertExact(fixture.noShow, in: store)
            #expect(try fixture.variants(choice, in: store) == [choice])
            let review = try store.attendanceReview(appointmentID: fixture.visit.id)
            #expect(review.headIDs == [id] && review.decision == decision && !review.hasLedgerConflict)
            #expect(try fixture.remainingSessions(in: store) == (choosingPaid ? 0 : 1))
            #expect(throws: AttendanceError.outcomeNeedsReview) {
                try store.previewAttendanceCorrection(appointmentID: fixture.visit.id, expectedHeads: [id], replacement: nil)
            }
        }

        try assertPortableChoice(receivedChoice, decision: decision, choosingPaid: choosingPaid,
                                 fixture: fixture, source: cold, folder: folder)

        let collided = try fixture.peer()
        try receive([changed(outbound), outbound, lastRoot, firstRoot], on: collided)
        #expect(try fixture.variants(outbound, in: collided).count == 2)
        #expect(try collided.attendanceReview(appointmentID: fixture.visit.id).headIDs == fixture.heads)
        #expect(try fixture.remainingSessions(in: collided) == 0)
    }

    private func assertPortableChoice(_ choice: PracticeSyncStoredOperation, decision: AttendanceDecision,
                                      choosingPaid: Bool, fixture: Fixture, source: PracticeStore, folder: URL) throws {
        let original = try source.captureInitialSyncSource()
        let backup = folder.appending(path: "Fake settled mixed choice.slotitbackup")
        _ = try source.exportBackup(to: backup)
        let header = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: backup)) as? [String: Any])
        #expect(header["appSchemaVersion"] as? Int == 8)
        let restored = try PracticeStore(inMemoryWith: .gmt, now: WireTests.clock)
        try restored.restoreBackup(restored.previewRestore(from: backup))

        let baseline = try restored.captureInitialSyncSource().baseline
        #expect(baseline == original.baseline)
        let previous = fixture.binding
        let target = PracticeSyncBinding(account: previous.account, practiceID: previous.practiceID,
            generation: .init(number: previous.generation.number + 1,
                              zone: .init(ownerName: previous.account.userRecordName), baseline: baseline))
        try assertBaselineRequiresMixedChoiceEvidence(baseline, choiceID: choice.operation.id, binding: target)
        let download = PracticeSyncDownload(binding: target, baseline: baseline, laterOperations: [])
        let initial = try PracticeStore(inMemoryWith: .gmt, now: WireTests.clock)
        try initial.importInitialSyncDownload(download)
        let head = PracticeSyncHeadRevision(head: .init(account: target.account, practiceID: target.practiceID,
            phase: .active(target.generation), highestAllocatedGeneration: target.generation.number,
            latestDisposition: .published(UUID())), changeTag: "Fake settled mixed choice replacement")
        try source.adoptVerifiedReplacement(download, from: previous, authenticatedHead: head)

        let id = choice.operation.id
        for store in [restored, initial, source] {
            let review = try store.attendanceReview(appointmentID: fixture.visit.id)
            #expect(review.headIDs == [id] && review.decision == decision && !review.hasLedgerConflict)
            #expect(try fixture.remainingSessions(in: store) == (choosingPaid ? 0 : 1))
            try store.db.read { db in
                let evidence = try #require(try Row.fetchOne(db, sql: """
                    SELECT no_show_payload_json, choice_payload_json
                    FROM ledger_mixed_attendance_choice_wire_evidence WHERE ledger_op_id = ?
                    """, arguments: [id]))
                let noShowPayload: String = evidence["no_show_payload_json"]
                let choicePayload: String = evidence["choice_payload_json"]
                #expect(noShowPayload.utf8.elementsEqual(fixture.noShow.operation.payloadJSON.utf8))
                #expect(choicePayload.utf8.elementsEqual(choice.operation.payloadJSON.utf8))
                #expect(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM practice_sync_received") == 0)
                #expect(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM ledger_outbox") == 0)
            }
            #expect(try store.captureInitialSyncSource().baseline == baseline)
        }
    }

    private func assertBaselineRequiresMixedChoiceEvidence(_ baseline: PracticeSyncBaseline, choiceID: UUID,
                                                           binding: PracticeSyncBinding) throws {
        let choice = try #require(baseline.operations.first { $0.id == choiceID })
        #expect(choice.recordType == "ledger-with-mixed-attendance-choice-wire-v1")
        var body = try #require(try JSONSerialization.jsonObject(with: Data(choice.payloadJSON.utf8)) as? [String: Any])
        var relations = try #require(body["relations"] as? [String: Any])
        let removed = relations.removeValue(forKey: "ledger_mixed_attendance_choice_wire_evidence")
        try #require(removed != nil)
        body["relations"] = relations
        let payload = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        let incomplete = try PracticeSyncBaseline(operations: baseline.operations.map { operation in
            guard operation.id == choiceID else { return operation }
            return .init(id: choiceID, recordType: choice.recordType, payloadJSON: String(decoding: payload, as: UTF8.self))
        })
        let incompleteBinding = PracticeSyncBinding(account: binding.account, practiceID: binding.practiceID,
            generation: .init(number: binding.generation.number, zone: binding.generation.zone, baseline: incomplete))
        let empty = try PracticeStore(inMemoryWith: .gmt, now: WireTests.clock)
        #expect(throws: PracticeSyncImportError.unsupportedPayload) {
            try empty.importInitialSyncDownload(.init(binding: incompleteBinding, baseline: incomplete, laterOperations: []))
        }
        #expect(try empty.clients().isEmpty)
        #expect(try empty.appointments().isEmpty)
        #expect(try empty.ledgerHistory().isEmpty)
        #expect(try empty.syncInitializationStore.initializationState(for: binding.account).acceptedBinding == nil)
    }

    @Test func aMultiSessionPurchaseCannotOpenTheSingleSessionMixedReview() throws {
        let fixture = try Fixture(sessions: 5)
        let peer = try fixture.peer()
        #expect(try peer.applyReceivedSoloMixedAttendanceConflictOperations([fixture.paid, fixture.noShow],
                                                                              for: fixture.binding) == 0)
        #expect(try fixture.variants(fixture.paid, in: peer) == [fixture.paid])
        #expect(try fixture.variants(fixture.noShow, in: peer) == [fixture.noShow])
        #expect(try fixture.remainingSessions(in: peer) == 5)
        let comparison = try peer.db.read { db in
            try PracticeSoloMixedAttendanceConflictSync.exactOpenPair(for: fixture.visit.id, binding: fixture.binding,
                snapshot: peer.ledgerSnapshot(db), in: peer, db: db)
        }
        #expect(comparison == nil)
    }

    @Test func bothFirstOutcomesConvergeWithoutADebitAndHoldTheExactSession() throws {
        let folder = Self.directory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "Fake mixed pair.sqlite")
        let fixture = try Fixture(paidAuthorAt: file)
        #expect(try fixture.remainingSessions(in: fixture.paidAuthor) == 0)
        #expect(try fixture.remainingSessions(in: fixture.noShowAuthor) == 1)
        #expect(try fixture.paidAuthor.applyReceivedSoloMixedAttendanceConflictOperations([fixture.noShow], for: fixture.binding) == 1)
        #expect(try fixture.noShowAuthor.applyReceivedSoloMixedAttendanceConflictOperations([fixture.paid], for: fixture.binding) == 1)

        let receivedTogether = try fixture.peer()
        #expect(try receivedTogether.applyReceivedSoloMixedAttendanceConflictOperations([fixture.noShow, fixture.paid, fixture.paid],
                                                                                         for: fixture.binding) == 2)
        let cold = try PracticeStore(url: file, initialTimeZone: .gmt, now: WireTests.clock)
        let expected = try cold.attendanceReview(appointmentID: fixture.visit.id)
        #expect(expected.headIDs == fixture.heads)
        #expect(expected.hasLedgerConflict && !expected.hasPendingOutcome && expected.decision == nil)
        for store in [cold, fixture.noShowAuthor, receivedTogether] {
            #expect(try store.attendanceReview(appointmentID: fixture.visit.id) == expected)
            #expect(try store.db.read { db in
                let snapshot = try store.ledgerSnapshot(db)
                return snapshot.soloPackageClaims[fixture.purchaseID, default: 0] == 0 &&
                    snapshot.heldAttendanceReviewPurchasesByVisit == [fixture.visit.id: fixture.purchaseID]
            })
            #expect(try fixture.remainingSessions(in: store) == 0)
            for receipt in [fixture.paid, fixture.noShow] { try fixture.assertExact(receipt, in: store) }
            #expect(try store.applyReceivedSoloMixedAttendanceConflictOperations([fixture.paid, fixture.noShow], for: fixture.binding) == 0)
            #expect(throws: PracticeBackupError.attendanceChangesHeld) { try store.prepareBackupExport() }
        }

        let another = try cold.previewAttendance(.init(.attended), appointmentID: fixture.otherVisit.id)
        #expect(another.proposed?.packagePayment == .needsPayment)
        let transferID = UUID()
        #expect(throws: AttendanceError.outcomeChanged) {
            try cold.movePackageCredit(from: .personal(fixture.clientID), to: fixture.recipientID,
                                       package: fixture.package, sessions: 1, expectedBalance: 1, id: transferID)
        }
        #expect(try cold.db.read { try PracticeLedgerSyncWire.stored(transferID, in: $0) } == nil)
        let purchase = try cold.packagePurchaseVersion(id: fixture.purchaseID)
        #expect(throws: GroupPurchaseEditError.sessionsInUse) {
            try cold.revisePackagePurchase(id: fixture.purchaseID, to: nil, ifCurrent: purchase)
        }
        #expect(throws: AttendanceError.outcomeNeedsReview) {
            try cold.resolveAttendance(appointmentID: fixture.visit.id, expectedHeads: fixture.heads, choosing: fixture.paid.operation.id)
        }
        #expect(throws: AttendanceError.outcomeNeedsReview) {
            try cold.groupAttendanceSession(for: fixture.visit)
        }
        #expect(try cold.attendanceReview(appointmentID: fixture.visit.id) == expected)
        #expect(try cold.pendingPracticeSyncOperations(for: fixture.binding, includesClientProfiles: true).isEmpty)
    }

    @Test func wrongBindingAndChangedBytesCannotInstallAPairOrReplenishAHeldSession() throws {
        let fixture = try Fixture()
        let destination = try fixture.peer()
        let generation = PracticeSyncGeneration(number: fixture.binding.generation.number + 1,
            zone: .init(ownerName: fixture.binding.account.userRecordName), baseline: fixture.baseline)
        let other = PracticeSyncBinding(account: fixture.binding.account, practiceID: fixture.binding.practiceID, generation: generation)
        let foreign = PracticeSyncStoredOperation(operation: fixture.noShow.operation,
                                                    address: other.address(for: fixture.noShow.operation.id), isBaseline: false)
        #expect(throws: PracticeSyncError.headChanged) {
            try destination.applyReceivedSoloMixedAttendanceConflictOperations([fixture.paid, foreign], for: fixture.binding)
        }
        #expect(try fixture.variants(fixture.paid, in: destination).isEmpty)
        #expect(try fixture.remainingSessions(in: destination) == 1)

        let changedPaid = changed(fixture.paid)
        #expect(try destination.applyReceivedSoloMixedAttendanceConflictOperations(
            [fixture.paid, changedPaid, fixture.noShow], for: fixture.binding) == 0)
        #expect(try fixture.variants(fixture.paid, in: destination).count == 2)
        #expect(try destination.db.read { try PracticeBookingSync.isQuarantined(fixture.paid.operation.id, in: $0) })
        #expect(try destination.attendanceReview(appointmentID: fixture.visit.id).decision == nil)
        #expect(try fixture.remainingSessions(in: destination) == 1)

        let installed = try fixture.peer()
        #expect(try installed.applyReceivedSoloMixedAttendanceConflictOperations([fixture.paid, fixture.noShow],
                                                                                   for: fixture.binding) == 2)
        #expect(try installed.applyReceivedSoloMixedAttendanceConflictOperations([changed(fixture.noShow)],
                                                                                   for: fixture.binding) == 0)
        let waiting = try installed.attendanceReview(appointmentID: fixture.visit.id)
        #expect(waiting.headIDs == fixture.heads && waiting.hasLedgerConflict && waiting.decision == nil)
        #expect(try fixture.variants(fixture.noShow, in: installed).count == 2)
        #expect(try fixture.remainingSessions(in: installed) == 0)
    }

    @Test func interruptedProjectionRollsBackBothRowsAndKeepsPreviouslyStagedEvidence() throws {
        let fixture = try Fixture()
        let destination = try fixture.peer()
        #expect(try destination.applyReceivedSoloMixedAttendanceConflictOperations([fixture.paid], for: fixture.binding) == 0)
        try destination.db.write { db in
            try db.execute(sql: """
                CREATE TRIGGER interrupt_mixed_outcomes BEFORE INSERT ON ledger_op
                WHEN EXISTS(SELECT 1 FROM ledger_op WHERE json_type(CAST(payload AS TEXT), '$.fact.outcome') IS NOT NULL)
                BEGIN SELECT RAISE(ABORT, 'fake interruption'); END;
                """)
        }
        #expect(throws: DatabaseError.self) {
            try destination.applyReceivedSoloMixedAttendanceConflictOperations([fixture.noShow], for: fixture.binding)
        }
        #expect(try fixture.variants(fixture.paid, in: destination) == [fixture.paid])
        #expect(try fixture.variants(fixture.noShow, in: destination).isEmpty)
        #expect(try destination.attendanceReview(appointmentID: fixture.visit.id).headIDs.isEmpty)
        #expect(try fixture.remainingSessions(in: destination) == 1)
        try destination.db.write { try $0.execute(sql: "DROP TRIGGER interrupt_mixed_outcomes") }
        #expect(try destination.applyReceivedSoloMixedAttendanceConflictOperations([fixture.noShow], for: fixture.binding) == 2)
        #expect(try destination.attendanceReview(appointmentID: fixture.visit.id).headIDs == fixture.heads)
        #expect(try fixture.remainingSessions(in: destination) == 0)
    }

    @Test(arguments: [true, false])
    func localChoiceKeepsOneExactDecisionAndTheSameSaveIDAcrossReopen(choosingPaid: Bool) throws {
        let fixture = try Fixture()
        let folder = Self.directory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "Fake mixed choice.sqlite")
        let store = try fixture.peer(at: file)
        let pair = try openPair(on: store, fixture: fixture)
        let selected = choosingPaid ? fixture.paid.operation.id : fixture.noShow.operation.id
        let other = choosingPaid ? fixture.noShow.operation.id : fixture.paid.operation.id
        let id = UUID()
        let decision = try store.settleSoloMixedAttendanceConflict(pair, choosing: selected, for: fixture.binding, id: id)
        #expect(decision.packagePayment == (choosingPaid ? .prepaid(fixture.purchaseID) : nil))
        let cold = try PracticeStore(url: file, initialTimeZone: .gmt, now: WireTests.clock)
        #expect(try cold.settleSoloMixedAttendanceConflict(pair, choosing: selected, for: fixture.binding, id: id) == decision)
        #expect(throws: PracticeSyncError.operationIdentityCollision) {
            try cold.settleSoloMixedAttendanceConflict(pair, choosing: other, for: fixture.binding, id: id)
        }
        let after = try cold.attendanceReview(appointmentID: fixture.visit.id)
        #expect(after.headIDs == [id] && after.decision == decision && !after.hasLedgerConflict)
        #expect(try fixture.remainingSessions(in: cold) == (choosingPaid ? 0 : 1))
        let saved = try cold.db.read { db in
            let snapshot = try cold.ledgerSnapshot(db)
            #expect(snapshot.heldAttendanceReviewPurchasesByVisit.isEmpty)
            #expect(snapshot.soloPackageClaims[fixture.purchaseID, default: 0] == (choosingPaid ? 1 : 0))
            #expect(try UUID.fetchAll(db, sql: "SELECT op_id FROM ledger_outbox") == [id])
            #expect(try PracticeLedgerSyncOutbox.enrolled(for: fixture.binding, in: db).isEmpty)
            return try #require(snapshot.byID[id])
        }
        guard case .outcome(let outcome) = saved.fact else { throw AttendanceError.invalidEntry }
        #expect(outcome.predecessors == fixture.heads && outcome.chosenOperationID == selected)
        #expect(outcome.observedBookingHeads == [pair.paid.record.proof.bookingCreateID])
        for receipt in [fixture.paid, fixture.noShow] { try fixture.assertExact(receipt, in: cold) }
        #expect(throws: AttendanceError.outcomeNeedsReview) {
            try cold.previewAttendanceCorrection(appointmentID: fixture.visit.id, expectedHeads: [id], replacement: nil)
        }
        #expect(try cold.pendingPracticeSyncOperations(for: fixture.binding, includesClientProfiles: true,
            includesSoloAttendanceChoices: true, includesFirstSoloPrepaidAttendance: true).isEmpty)
        #expect(throws: PracticeBackupError.attendanceChangesHeld) { try cold.prepareBackupExport() }
    }

    @Test func openPairIsReviewableBeforeBothAcknowledgmentsButCannotBeChosen() throws {
        let fixture = try Fixture()
        let author = fixture.paidAuthor
        #expect(try author.applyReceivedSoloMixedAttendanceConflictOperations([fixture.noShow], for: fixture.binding) == 1)
        let pair = try readPair(on: author, fixture: fixture)
        let id = UUID()
        #expect(throws: AttendanceError.outcomeNeedsReview) {
            try author.settleSoloMixedAttendanceConflict(pair, choosing: fixture.noShow.operation.id, for: fixture.binding, id: id)
        }
        #expect(try author.db.read { try PracticeLedgerSyncWire.stored(id, in: $0) } == nil)
        #expect(try fixture.remainingSessions(in: author) == 0)
    }

    @Test func aChangedReceiptAndAnExistingOperationIDCannotSaveAStaleChoice() throws {
        let fixture = try Fixture()
        let store = try fixture.peer()
        let pair = try openPair(on: store, fixture: fixture)
        #expect(throws: PracticeSyncError.operationIdentityCollision) {
            try store.settleSoloMixedAttendanceConflict(pair, choosing: fixture.noShow.operation.id,
                                                       for: fixture.binding, id: fixture.purchaseID)
        }
        let id = UUID()
        let before = try store.ledgerHistory()
        #expect(try store.applyReceivedSoloMixedAttendanceConflictOperations([changed(fixture.noShow)], for: fixture.binding) == 0)
        #expect(throws: AttendanceError.outcomeChanged) {
            try store.settleSoloMixedAttendanceConflict(pair, choosing: fixture.paid.operation.id, for: fixture.binding, id: id)
        }
        #expect(try store.ledgerHistory() == before)
        #expect(try store.attendanceReview(appointmentID: fixture.visit.id).headIDs == fixture.heads)
        #expect(try fixture.remainingSessions(in: store) == 0)
    }

    @Test func interruptedChoiceSaveRollsBackTheDecisionAndKeepsTheHeldSession() throws {
        let fixture = try Fixture()
        let store = try fixture.peer()
        let pair = try openPair(on: store, fixture: fixture)
        let id = UUID()
        try store.db.write { db in
            try db.execute(sql: """
                CREATE TRIGGER interrupt_mixed_choice BEFORE INSERT ON ledger_outbox
                BEGIN SELECT RAISE(ABORT, 'fake interruption'); END;
                """)
        }
        #expect(throws: DatabaseError.self) {
            try store.settleSoloMixedAttendanceConflict(pair, choosing: fixture.noShow.operation.id, for: fixture.binding, id: id)
        }
        #expect(try store.db.read { try PracticeLedgerSyncWire.stored(id, in: $0) } == nil)
        #expect(try store.attendanceReview(appointmentID: fixture.visit.id).headIDs == fixture.heads)
        #expect(try fixture.remainingSessions(in: store) == 0)
        try store.db.write { try $0.execute(sql: "DROP TRIGGER interrupt_mixed_choice") }
        _ = try store.settleSoloMixedAttendanceConflict(pair, choosing: fixture.noShow.operation.id, for: fixture.binding, id: id)
        #expect(try fixture.remainingSessions(in: store) == 1)
    }

    private func openPair(on store: PracticeStore, fixture: Fixture) throws -> PracticeSoloMixedAttendanceConflictSync.Pair {
        #expect(try store.applyReceivedSoloMixedAttendanceConflictOperations([fixture.paid, fixture.noShow], for: fixture.binding) == 2)
        return try readPair(on: store, fixture: fixture)
    }

    private func readPair(on store: PracticeStore, fixture: Fixture) throws -> PracticeSoloMixedAttendanceConflictSync.Pair {
        try store.db.read { db in
            let snapshot = try store.ledgerSnapshot(db)
            return try #require(try PracticeSoloMixedAttendanceConflictSync.exactOpenPair(for: fixture.visit.id,
                binding: fixture.binding, snapshot: snapshot, in: store, db: db))
        }
    }

    private func changed(_ receipt: PracticeSyncStoredOperation) -> PracticeSyncStoredOperation {
        .init(operation: .init(id: receipt.operation.id, recordType: receipt.operation.recordType,
                              payloadJSON: receipt.operation.payloadJSON + "\n"),
              address: receipt.address, isBaseline: receipt.isBaseline)
    }

    private static func directory() -> URL {
        FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    }

    private struct Fixture {
        let binding: PracticeSyncBinding
        let baseline: PracticeSyncBaseline
        let clientID: UUID
        let recipientID: UUID
        let purchaseID: UUID
        let package: GroupPackage
        let visit: Appointment
        let otherVisit: Appointment
        let bookings: [PracticeSyncStoredOperation]
        let paidAuthor: PracticeStore
        let noShowAuthor: PracticeStore
        let paid: PracticeSyncStoredOperation
        let noShow: PracticeSyncStoredOperation

        var heads: Set<UUID> { [paid.operation.id, noShow.operation.id] }

        init(paidAuthorAt file: URL? = nil, sessions: Int = 1) throws {
            let source = try PracticeStore(inMemoryWith: .gmt, now: WireTests.clock)
            let client = try source.addClient(name: "Robin Example")
            clientID = client.id
            recipientID = try source.addClient(name: "Morgan Example").id
            let package = GroupPackage(duration: 60, people: 1)
            self.package = package
            let plan = SessionPricing.Plan(name: "Example session", prices: [.init(duration: 60, people: 1, cents: 8_800)])
            try source.saveSessionPricing(.init(durations: [60], plans: [plan]), expectedRevisionID: nil)
            let quote = try #require(try source.packagePurchaseOffer(for: .personal(client.id))
                .quote(package, sessions: sessions, date: "2026-11-29", planID: plan.id))
            purchaseID = UUID()
            try source.recordPackagePurchase(quote, for: .personal(client.id), id: purchaseID)
            let captured = try source.captureInitialSyncSource()
            baseline = captured.baseline
            let account = PracticeSyncAccount(containerIdentifier: "iCloud.dev.slotit.Test", environment: .development,
                                              userRecordName: "FakeMixedReceiptOwner")
            let binding = PracticeSyncBinding(account: account, practiceID: captured.practiceID,
                generation: .init(number: 1, zone: .init(ownerName: account.userRecordName), baseline: captured.baseline))
            self.binding = binding
            let download = PracticeSyncDownload(binding: binding, baseline: captured.baseline, laterOperations: [])
            let paidAuthor = try file.map { try PracticeStore(url: $0, initialTimeZone: .gmt, now: WireTests.clock) }
                ?? PracticeStore(inMemoryWith: .gmt, now: WireTests.clock)
            self.paidAuthor = paidAuthor
            let noShowAuthor = try PracticeStore(inMemoryWith: .gmt, now: WireTests.clock)
            self.noShowAuthor = noShowAuthor
            try paidAuthor.importInitialSyncDownload(download)
            try noShowAuthor.importInitialSyncDownload(download)
            let visit = try paidAuthor.book(clientID: client.id, at: WireTests.time(540))
            self.visit = visit
            otherVisit = try paidAuthor.book(clientID: client.id, at: WireTests.time(660))
            let bookings = try paidAuthor.pendingBookingSyncOperations(for: binding)
            self.bookings = bookings
            let create = try #require(try bookings.first { try PracticeBookingSyncWire.booking($0).appointmentID == visit.id })
            try paidAuthor.acknowledgeVerifiedPracticeSyncOperations(bookings, for: binding, includesSessionNotes: false)
            try noShowAuthor.applyReceivedPracticeSyncOperations(bookings, for: binding)
            let decision = try #require(try paidAuthor.previewAttendance(.init(.attended), appointmentID: visit.id).proposed)
            _ = try paidAuthor.recordFirstSoloPrepaidAttendance(appointmentID: visit.id,
                expectedBookingCreateID: create.operation.id, expectedDecision: decision, binding: binding, id: UUID())
            paid = try #require(try paidAuthor.pendingFirstSoloPrepaidAttendance(for: binding).first)
            try noShowAuthor.recordAttendance(.init(.noShow), appointmentID: visit.id, soloAttendanceTrialBinding: binding)
            noShow = try #require(try noShowAuthor.pendingTypedSoloAttendanceSyncOperations(for: binding).first)
        }

        func peer(at file: URL? = nil) throws -> PracticeStore {
            let store = try file.map { try PracticeStore(url: $0, initialTimeZone: .gmt, now: WireTests.clock) }
                ?? PracticeStore(inMemoryWith: .gmt, now: WireTests.clock)
            try store.importInitialSyncDownload(.init(binding: binding, baseline: baseline, laterOperations: []))
            try store.applyReceivedPracticeSyncOperations(bookings, for: binding)
            return store
        }

        func variants(_ receipt: PracticeSyncStoredOperation, in store: PracticeStore) throws -> [PracticeSyncStoredOperation] {
            try store.db.read { try PracticeBookingSync.variants(for: receipt.operation.id, in: $0) }
        }

        func assertExact(_ receipt: PracticeSyncStoredOperation, in store: PracticeStore) throws {
            #expect(try variants(receipt, in: store) == [receipt])
            let raw = try receipt == paid ? PracticeSoloPrepaidAttendanceSyncWire.decode(receipt).ledger.payload
                : PracticeSoloAttendanceSyncWire.decode(receipt).ledger.payload
            #expect(try store.db.read { try PracticeLedgerSyncWire.stored(receipt.operation.id, in: $0)?.payload } == raw)
        }

        func remainingSessions(in store: PracticeStore) throws -> Int? {
            try store.soloPackageBalances()[clientID]?[package]
        }
    }
}
