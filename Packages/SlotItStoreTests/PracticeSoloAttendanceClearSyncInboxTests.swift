import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
import Testing

@Suite struct PracticeSoloAttendanceClearSyncInboxTests {
    @Test func theOrdinarySyncEntryPointsAcknowledgeAndReplayTheExactClear() throws {
        let fixture = try Fixture(acknowledgesFirst: false)
        let (source, binding, visit) = (fixture.author, fixture.binding, fixture.visit.id)
        #expect(try source.acknowledgeVerifiedPracticeSyncOperations([fixture.first], for: binding,
            includesSessionNotes: false, includesSoloAttendanceChoices: true, includesSequentialNoShowClear: true) == 1)
        #expect(try source.acknowledgeVerifiedPracticeSyncOperations([fixture.first], for: binding,
            includesSessionNotes: false, includesSoloAttendanceChoices: true, includesSequentialNoShowClear: true) == 0)
        let preview = try #require(try source.previewSequentialNoShowClear(appointmentID: visit, for: binding))
        try source.clearSequentialNoShow(preview, for: binding)
        #expect(try source.pendingPracticeSyncOperations(for: binding, includesClientProfiles: false,
            includesSoloAttendanceChoices: true).isEmpty)
        let pending = try source.pendingPracticeSyncOperations(for: binding, includesClientProfiles: false,
            includesSoloAttendanceChoices: true, includesSequentialNoShowClear: true)
        #expect(pending.count == 1)
        let clear = try #require(pending.first)
        #expect(clear.operation.recordType == PracticeSoloAttendanceClearSyncWire.recordType)
        try source.acknowledgeVerifiedPracticeSyncOperations([clear], for: binding,
            includesSessionNotes: false, includesSoloAttendanceChoices: true, includesSequentialNoShowClear: true)
        #expect(try source.pendingPracticeSyncOperations(for: binding, includesClientProfiles: false,
            includesSoloAttendanceChoices: true, includesSequentialNoShowClear: true).isEmpty)

        let peer = try fixture.peer()
        #expect(throws: PracticeSyncImportError.unsupportedStream(clear.operation.recordType)) {
            try peer.applyReceivedPracticeSyncOperations([clear], for: binding, includesSoloAttendanceChoices: true)
        }
        try peer.applyReceivedPracticeSyncOperations([clear], for: binding, includesSoloAttendanceChoices: true,
            includesSequentialNoShowClear: true)
        try peer.applyReceivedPracticeSyncOperations([fixture.first, fixture.root], for: binding, includesSoloAttendanceChoices: true,
            includesSequentialNoShowClear: true)
        try peer.applyReceivedPracticeSyncOperations([clear, clear], for: binding, includesSoloAttendanceChoices: true,
            includesSequentialNoShowClear: true)
        #expect(try peer.attendanceReview(appointmentID: visit).headIDs == [clear.operation.id])
        #expect(try peer.attendanceReview(appointmentID: visit).decision == nil)
        #expect(try peer.appointments() == [fixture.visit])
        #expect(try peer.ledgerHistory().filter { $0.id == clear.operation.id }.count == 1)
    }

    @Test func aConnectedClearIsAtomicAndOnlyItsExactReceiptAcknowledgesIt() throws {
        let unsent = try Fixture(acknowledgesFirst: false)
        #expect(try unsent.author.previewSequentialNoShowClear(appointmentID: unsent.visit.id, for: unsent.binding) == nil)
        let fixture = try Fixture()
        let file = fixture.directory.appending(path: "OrdinaryAuthor.sqlite")
        let author = try fixture.peerWithFirst(at: file)
        let visit = fixture.visit.id, binding = fixture.binding
        let preview = try #require(try author.previewSequentialNoShowClear(appointmentID: visit, for: binding))
        #expect(preview.bookingHeadID == fixture.root.operation.id && preview.noShowID == fixture.first.operation.id)
        #expect(preview.impact.proposed == nil && preview.impact.balanceChangeInQuarterUnits == 0)
        let id = UUID()
        try author.db.write { db in
            try db.execute(sql: """
                CREATE TRIGGER fail_connected_clear BEFORE INSERT ON \(PracticeSoloAttendanceClearDelivery.table)
                BEGIN SELECT RAISE(ABORT, 'fake interrupted connected Clear'); END;
                """)
        }
        #expect(throws: DatabaseError.self) { try author.clearSequentialNoShow(preview, for: binding, id: id) }
        #expect(try author.attendanceReview(appointmentID: visit).headIDs == [preview.noShowID])
        #expect(try author.db.read { try PracticeBookingSync.variants(for: id, in: $0).isEmpty })
        try author.db.write { try $0.execute(sql: "DROP TRIGGER fail_connected_clear") }
        try author.clearSequentialNoShow(preview, for: binding, id: id)
        try author.clearSequentialNoShow(preview, for: binding, id: id)

        let cold = try PracticeStore(url: file, initialTimeZone: .gmt, now: Fixture.clock)
        let pending = try #require(try cold.db.read { try PracticeSoloAttendanceClearDelivery.pending(for: binding, in: cold, db: $0).first })
        let ledger = try PracticeSoloAttendanceClearSyncWire.decode(pending).ledger
        let legacy = PracticeLedgerSyncWire.envelope(ledger, for: binding)
        try cold.acknowledgeLedgerSyncReceipts([legacy], for: binding)
        let variant = Fixture.replacingPayload(of: pending, with: pending.operation.payloadJSON + "\n")
        #expect(throws: PracticeSyncError.operationIdentityCollision) {
            try cold.db.write { try PracticeSoloAttendanceClearDelivery.acknowledge([pending, variant], for: binding, in: cold, db: $0) }
        }
        #expect(try cold.db.read { try PracticeSoloAttendanceClearDelivery.pending(for: binding, in: cold, db: $0) } == [pending])
        try cold.db.write { try PracticeSoloAttendanceClearDelivery.acknowledge([pending, pending], for: binding, in: cold, db: $0) }
        #expect(try cold.db.read { try PracticeSoloAttendanceClearDelivery.pending(for: binding, in: cold, db: $0).isEmpty })
        #expect(try cold.attendanceReview(appointmentID: visit).headIDs == [id])
        #expect(try cold.attendanceReview(appointmentID: visit).decision == nil)
        #expect(throws: AttendanceError.outcomeNeedsReview) { try cold.previewAttendance(.init(.attended), appointmentID: visit) }
        #expect(throws: AttendanceError.outcomeNeedsReview) { try cold.recordAttendance(.init(.attended), appointmentID: visit) }
        #expect(throws: AttendanceError.outcomeNeedsReview) { try cold.groupAttendanceSession(for: fixture.visit) }
        #expect(try !cold.eligibleForReconciliation(on: fixture.visit.time.civilDate).contains(visit))

        let fileBytes = try cold.prepareBackupExport().data
        let header = try #require(try JSONSerialization.jsonObject(with: fileBytes) as? [String: Any])
        #expect(header["appSchemaVersion"] as? Int == 3)
        let baseline = try cold.captureInitialSyncSource().baseline
        let replacement = try fixture.peer(replacingWith: baseline)
        #expect(throws: AttendanceError.outcomeNeedsReview) { try replacement.recordAttendance(.init(.attended), appointmentID: visit) }
        let backup = fixture.directory.appending(path: "OrdinaryClear.slotitbackup")
        try fileBytes.write(to: backup)
        let local = try PracticeStore(inMemoryWith: .gmt, now: Fixture.clock)
        try local.restoreBackup(local.previewRestore(from: backup))
        #expect(try local.attendanceReview(appointmentID: visit).headIDs == [id])
        #expect(try local.previewAttendance(.init(.attended), appointmentID: visit).proposed != nil)
        #expect(try local.db.read { try PracticeLedgerSyncWire.stored(id, in: $0)?.payload } == ledger.payload)
    }

    @Test(arguments: [false, true])
    func aClearArrivingFirstReplaysOnlyItsExactNoShowAndRetainsOuterBytes(optionalField: Bool) throws {
        let fixture = try Fixture()
        let file = fixture.directory.appending(path: "OrdinaryReceiver.sqlite")
        let initial = try fixture.clear()
        let clear = optionalField ? Fixture.replacingPayload(of: initial,
            with: String(initial.operation.payloadJSON.dropLast()) + ",\"fixtureField\":[5.1263456,true]}") : initial
        let peer = try fixture.peer(at: file)
        let binding = fixture.binding, visit = fixture.visit.id
        try peer.db.write { db in
            try PracticeSoloAttendanceClearSyncInbox.remember([clear], for: binding, in: db)
            #expect(try PracticeSoloAttendanceClearSyncInbox.applyReadyOrdinary(for: binding, in: peer, db: db) == 0)
        }
        #expect(throws: PracticeSoloAttendanceClearReplayError.portableEvidenceRequired) { try peer.prepareBackupExport() }
        let cold = try PracticeStore(url: file, initialTimeZone: .gmt, now: Fixture.clock)
        try fixture.deliver(fixture.root, to: cold)
        try cold.db.write { db in
            try PracticeSoloAttendanceConflictSync.remember([fixture.first], for: binding, in: db)
            #expect(try PracticeSoloAttendanceConflictSync.applyReady(for: binding, in: cold, db: db) == 0)
            #expect(try PracticeSoloAttendanceConflictSync.applyReady(for: binding, in: cold, db: db,
                allowsSequentialNoShowClear: true) == 1)
            #expect(try PracticeSoloAttendanceClearSyncInbox.applyReadyOrdinary(for: binding, in: cold, db: db) == 1)
            #expect(try PracticeSoloAttendanceClearSyncInbox.applyReadyOrdinary(for: binding, in: cold, db: db) == 0)
            #expect(try PracticeBookingSync.variants(for: clear.operation.id, in: db) == [clear])
        }
        #expect(try cold.appointments() == [fixture.visit])
        #expect(try cold.attendanceReview(appointmentID: visit).headIDs == [clear.operation.id])
        #expect(try cold.attendanceReview(appointmentID: visit).decision == nil)
        #expect(try cold.sessionBalance(for: fixture.visit.client.id).usedQuarterUnits == 0)
        if optionalField {
            #expect(throws: PracticeSoloAttendanceClearReplayError.portableEvidenceRequired) { try cold.captureInitialSyncSource() }
        } else {
            _ = try cold.captureInitialSyncSource()
        }
    }

    @Test func theClearWaitsForItsFirstOutcomeAndBookingAcrossReopen() throws {
        let fixture = try Fixture()
        let file = fixture.directory.appending(path: "Peer.sqlite")
        let clear = try fixture.clear()
        let checkpoint = Data("Fake verified cursor".utf8)
        do {
            let peer = try fixture.peer(at: file)
            try peer.saveBookingSyncCheckpoint(checkpoint, for: fixture.binding)
            #expect(try peer.applyReceivedSequentialAttendanceClearSyncOperations([clear, clear], for: fixture.binding)
                == [clear.operation.id: .waitingForEvidence])
            #expect(try peer.db.read { try PracticeBookingSync.variants(for: clear.operation.id, in: $0) } == [clear])
            #expect(try peer.db.read { try PracticeLedgerSyncWire.stored(clear.operation.id, in: $0) } == nil)
        }

        let peer = try PracticeStore(url: file, initialTimeZone: .gmt, now: Fixture.clock)
        try fixture.deliverFirst(to: peer)
        #expect(try peer.applyReceivedSequentialAttendanceClearSyncOperations([], for: fixture.binding)
            == [clear.operation.id: .waitingForEvidence])
        #expect(try peer.appointments().isEmpty)
        try fixture.deliver(fixture.root, to: peer)
        #expect(try peer.db.read { try PracticeLedgerSyncWire.stored(clear.operation.id, in: $0) } == nil)
        try peer.applyReceivedFirstSoloAttendanceSyncOperations([], for: fixture.binding)
        #expect(try peer.attendanceReview(appointmentID: fixture.visit.id).headIDs == [clear.operation.id])
        #expect(try peer.attendanceReview(appointmentID: fixture.visit.id).decision == nil)
        #expect(try peer.applyReceivedSequentialAttendanceClearSyncOperations([clear], for: fixture.binding)
            == [clear.operation.id: .applied])
        let raw = try PracticeSoloAttendanceClearSyncWire.decode(clear).ledger.payload
        #expect(try peer.db.read { try PracticeLedgerSyncWire.stored(clear.operation.id, in: $0)?.payload } == raw)
        #expect(try peer.ledgerHistory().filter { $0.id == clear.operation.id }.count == 1)
        #expect(try peer.bookingSyncCheckpoint(for: fixture.binding) == checkpoint)
        #expect(try peer.sessionBalance(for: fixture.visit.client.id).usedQuarterUnits == 0)
        #expect(try peer.previewPendingLedgerSyncOperations(for: fixture.binding).isEmpty)
        _ = try peer.prepareBackupExport()
        #expect(try peer.captureInitialSyncSource().baseline.operations.contains {
            $0.id == clear.operation.id && $0.recordType == AttendanceSequentialClearRecords.baselineRecordType
        })
    }

    @Test(arguments: [false, true])
    func pendingOrQuarantinedBytesPreventCopiesAcrossReopen(malformed: Bool) throws {
        let fixture = try Fixture()
        let file = fixture.directory.appending(path: "HeldPeer.sqlite")
        let original = try fixture.clear()
        let receipt = malformed ? Fixture.replacingPayload(of: original, with: "{}\n") : original
        let expected = [receipt.operation.id: malformed ? PracticeSoloAttendanceClearReplayStatus.quarantined : .waitingForEvidence]
        do {
            let peer = try fixture.peer(at: file)
            #expect(try peer.applyReceivedSequentialAttendanceClearSyncOperations([receipt], for: fixture.binding) == expected)
            #expect(throws: PracticeSoloAttendanceClearReplayError.portableEvidenceRequired) { try peer.prepareBackupExport() }
            #expect(throws: PracticeSoloAttendanceClearReplayError.portableEvidenceRequired) { try peer.captureInitialSyncSource() }
        }

        let reopened = try PracticeStore(url: file, initialTimeZone: .gmt, now: Fixture.clock)
        #expect(try reopened.db.read { try PracticeBookingSync.variants(for: receipt.operation.id, in: $0) } == [receipt])
        #expect(try reopened.applyReceivedSequentialAttendanceClearSyncOperations([], for: fixture.binding) == expected)
        #expect(throws: PracticeSoloAttendanceClearReplayError.portableEvidenceRequired) { try reopened.prepareBackupExport() }
        #expect(throws: PracticeSoloAttendanceClearReplayError.portableEvidenceRequired) { try reopened.captureInitialSyncSource() }
    }

    @Test(arguments: [false, true], [false, true])
    func theMoveWitnessDeterminesWhetherAReplayedClearNeedsReview(sawClear: Bool, moveFirst: Bool) throws {
        let fixture = try Fixture()
        let clear = try fixture.clear()
        let sender = try fixture.peerWithFirst()
        if sawClear {
            #expect(try sender.applyReceivedSequentialAttendanceClearSyncOperations([clear], for: fixture.binding)
                == [clear.operation.id: .applied])
        }
        let move = try fixture.move(in: sender)
        #expect(try PracticeBookingSyncWire.booking(move).observedOutcomeHeads == [sawClear ? clear.operation.id : fixture.first.operation.id])
        let peer = try fixture.peerWithFirst()

        if moveFirst { try fixture.deliver(move, to: peer) }
        let result = try peer.applyReceivedSequentialAttendanceClearSyncOperations([clear], for: fixture.binding)
        if !moveFirst { try fixture.deliver(move, to: peer) }
        #expect(try peer.appointments().first?.time == fixture.moved)
        #expect(result == [clear.operation.id: .applied])
        #expect(try peer.attendanceReview(appointmentID: fixture.visit.id).decision == nil)
        let review = try peer.terminalAttendanceClearReview(appointmentID: fixture.visit.id)
        #expect(review?.clears[clear.operation.id]?.recordedAttendance.kind == (sawClear ? nil : .noShow))
        if !sawClear {
            #expect(throws: AttendanceError.outcomeNeedsReview) {
                try peer.recordAttendance(.init(.attended), appointmentID: fixture.visit.id)
            }
        }
        #expect(try peer.sessionBalance(for: fixture.visit.client.id).usedQuarterUnits == 0)
    }

    @Test(arguments: [AttendanceKind.noShow, .attended])
    func aCompetingMoveAndTypedClearConvergeAcrossReopen(kind: AttendanceKind) throws {
        let fixture = try Fixture(firstKind: kind)
        let mover = try fixture.peerWithFirst()
        let move = try fixture.move(in: mover)
        let clear = try fixture.clear()
        let movesFirstFile = fixture.directory.appending(path: "MovesFirst.sqlite")
        let clearsFirstFile = fixture.directory.appending(path: "ClearsFirst.sqlite")

        do {
            let movesFirst = try fixture.peerWithFirst(at: movesFirstFile)
            let clearsFirst = try fixture.peerWithFirst(at: clearsFirstFile)
            try fixture.deliver(move, to: movesFirst)
            try movesFirst.applyReceivedSequentialAttendanceClearSyncOperations([clear, clear], for: fixture.binding)
            try clearsFirst.applyReceivedSequentialAttendanceClearSyncOperations([clear, clear], for: fixture.binding)
            try fixture.deliver(move, to: clearsFirst)
        }
        // This origin's exact move is still in its local booking outbox.
        #expect(try mover.applyReceivedSequentialAttendanceClearSyncOperations([clear], for: fixture.binding)
                == [clear.operation.id: .applied])
        #expect(try mover.pendingBookingSyncOperations(for: fixture.binding).isEmpty)

        let movesFirst = try PracticeStore(url: movesFirstFile, initialTimeZone: .gmt, now: Fixture.clock)
        let clearsFirst = try PracticeStore(url: clearsFirstFile, initialTimeZone: .gmt, now: Fixture.clock)
        #expect(try movesFirst.ledgerHistory() == clearsFirst.ledgerHistory())
        #expect(try movesFirst.appointments() == clearsFirst.appointments())
        let review = try #require(try movesFirst.terminalAttendanceClearReview(appointmentID: fixture.visit.id))
        #expect(try clearsFirst.terminalAttendanceClearReview(appointmentID: fixture.visit.id) == review)
        #expect(try mover.terminalAttendanceClearReview(appointmentID: fixture.visit.id) == review)
        #expect(review.bookingHeads == [move.operation.id] && review.bookingTime == fixture.moved)
        #expect(review.outcomeHeads == [clear.operation.id])
        #expect(review.clears[clear.operation.id]?.recordedAttendance.kind == kind)
        #expect(review.clears[clear.operation.id]?.reviewedBookingTime == fixture.visit.time)
        #expect(review.clears[clear.operation.id]?.competingMoveIDs == [move.operation.id])
        let raw = try PracticeSoloAttendanceClearSyncWire.decode(clear).ledger.payload
        let evidence = try movesFirst.db.read { try AttendanceSequentialClearRecords.evidence(for: clear.operation.id, in: $0) }
        for store in [movesFirst, clearsFirst] {
            #expect(try store.applyReceivedSequentialAttendanceClearSyncOperations([clear, clear], for: fixture.binding)
                    == [clear.operation.id: .applied])
            #expect(try store.db.read { try PracticeLedgerSyncWire.stored(clear.operation.id, in: $0)?.payload } == raw)
            #expect(try store.db.read { try AttendanceSequentialClearRecords.evidence(for: clear.operation.id, in: $0) } == evidence)
            #expect(try store.db.read { try PracticeBookingSync.variants(for: move.operation.id, in: $0) } == [move])
            #expect(try store.db.read { try PracticeBookingSync.variants(for: clear.operation.id, in: $0) } == [clear])
            #expect(throws: AttendanceError.outcomeNeedsReview) {
                try store.recordAttendance(.init(.attended), appointmentID: fixture.visit.id)
            }
            #expect(try store.sessionBalance(for: fixture.visit.client.id).usedQuarterUnits == 0)
            _ = try store.prepareBackupExport()
        }
        #expect(try movesFirst.captureInitialSyncSource().baseline == clearsFirst.captureInitialSyncSource().baseline)
    }

    @Test func anUnprovenMoveAndAPlannedRosterCannotAdmitACompetingClear() throws {
        let fixture = try Fixture()
        let clear = try fixture.clear()
        let move = try fixture.move(in: fixture.peerWithFirst())
        let unproven = try fixture.peerWithFirst()
        try unproven.replayBookingOperations([PracticeBookingSyncWire.booking(move)])
        #expect(try unproven.applyReceivedSequentialAttendanceClearSyncOperations([clear], for: fixture.binding)
                == [clear.operation.id: .needsReview])
        #expect(try unproven.db.read { try AttendanceSequentialClearRecords.evidence(for: clear.operation.id, in: $0) } == nil)

        let disputed = try fixture.peerWithFirst()
        try fixture.deliver(move, to: disputed)
        let variant = Fixture.replacingPayload(of: move, with: move.operation.payloadJSON + "\n")
        try fixture.deliver(variant, to: disputed)
        #expect(try disputed.db.read { try PracticeBookingSync.isQuarantined(move.operation.id, in: $0) })
        #expect(try disputed.applyReceivedSequentialAttendanceClearSyncOperations([clear], for: fixture.binding)
                == [clear.operation.id: .needsReview])

        let hadNoAttendance = try fixture.peer()
        try fixture.deliver(fixture.root, to: hadNoAttendance)
        let weakWitness = try fixture.move(in: hadNoAttendance)
        #expect(try PracticeBookingSyncWire.booking(weakWitness).observedOutcomeHeads == [])
        let unobserved = try fixture.peerWithFirst()
        try fixture.deliver(weakWitness, to: unobserved)
        #expect(try unobserved.applyReceivedSequentialAttendanceClearSyncOperations([clear], for: fixture.binding)
                == [clear.operation.id: .needsReview])

        let roster = try fixture.peerWithFirst()
        try fixture.deliver(move, to: roster)
        try roster.db.write { db in
            try PlannedAttendeeRecords.append(id: UUID(), visitID: fixture.visit.id, after: nil,
                                              away: [.client(fixture.visit.client.id)], dropIns: [], removed: [], in: db)
        }
        #expect(try roster.applyReceivedSequentialAttendanceClearSyncOperations([clear], for: fixture.binding)
                == [clear.operation.id: .needsReview])
        #expect(try roster.attendanceReview(appointmentID: fixture.visit.id).headIDs == [fixture.first.operation.id])
    }

    @Test func aSecondMoveKeepsTheRacingClearInTheInbox() throws {
        let fixture = try Fixture()
        let mover = try fixture.peerWithFirst()
        let firstMove = try fixture.move(in: mover)
        let later = try Fixture.time("2026-12-17")
        _ = try mover.move(appointmentID: fixture.visit.id, to: later)
        let last = try #require(try mover.bookingHistory(appointmentID: fixture.visit.id).first { $0.time == later })
        let otherMove = try #require(try mover.db.read { try PracticeBookingSync.pendingEntry(last.id, in: $0) })
        let peer = try fixture.peerWithFirst()
        try fixture.deliver(firstMove, to: peer)
        try fixture.deliver(otherMove, to: peer)
        let clear = try fixture.clear()
        #expect(try peer.applyReceivedSequentialAttendanceClearSyncOperations([clear], for: fixture.binding)
                == [clear.operation.id: .needsReview])
        #expect(try peer.attendanceReview(appointmentID: fixture.visit.id).headIDs == [fixture.first.operation.id])
        #expect(try peer.appointments().first?.time == later)
    }

    @Test func anEvidenceWriteFailureRollsBackTheFirstOutcomeMoveAndRacingClear() throws {
        let fixture = try Fixture()
        let peer = try fixture.peer()
        let move = try fixture.move(in: fixture.peerWithFirst())
        let clear = try fixture.clear()
        try fixture.deliver(fixture.root, to: peer)
        try fixture.deliver(move, to: peer)
        #expect(try peer.applyReceivedSequentialAttendanceClearSyncOperations([clear], for: fixture.binding)
                == [clear.operation.id: .waitingForEvidence])
        try peer.db.write { db in
            try db.execute(sql: """
                CREATE TRIGGER interrupt_sequential_clear BEFORE INSERT ON \(AttendanceSequentialClearRecords.table)
                BEGIN SELECT RAISE(ABORT, 'Fake interrupted Clear evidence'); END;
                """)
        }

        #expect(throws: DatabaseError.self) {
            try fixture.deliverFirst(to: peer)
        }
        #expect(try peer.appointments().first?.time == fixture.visit.time)
        #expect(try peer.attendanceReview(appointmentID: fixture.visit.id).headIDs.isEmpty)
        #expect(try peer.db.read { try PracticeBookingSync.variants(for: move.operation.id, in: $0) } == [move])
        #expect(try peer.db.read { try PracticeBookingSync.variants(for: clear.operation.id, in: $0) } == [clear])
        #expect(try peer.db.read { try PracticeLedgerSyncWire.stored(clear.operation.id, in: $0) } == nil)
        #expect(try peer.db.read { try AttendanceSequentialClearRecords.evidence(for: clear.operation.id, in: $0) } == nil)
        try peer.db.write { try $0.execute(sql: "DROP TRIGGER interrupt_sequential_clear") }
        try fixture.deliverFirst(to: peer)
        #expect(try peer.appointments().first?.time == fixture.moved)
        #expect(try peer.attendanceReview(appointmentID: fixture.visit.id).headIDs == [clear.operation.id])
        #expect(try peer.terminalAttendanceClearReview(appointmentID: fixture.visit.id)?.clears[clear.operation.id]?.competingMoveIDs
                == [move.operation.id])
    }

    @Test func anEarlierStagedBookingDescendantKeepsTheClearHeld() throws {
        let fixture = try Fixture()
        let clear = try fixture.clear()
        let sender = try fixture.peerWithFirst()
        _ = try sender.applyReceivedSequentialAttendanceClearSyncOperations([clear], for: fixture.binding)
        let move = try fixture.move(in: sender)
        try sender.confirm(appointmentID: fixture.visit.id)
        let history = try sender.bookingHistory(appointmentID: fixture.visit.id)
        let descendant = try #require(history.first { $0.kind == .confirm })
        let receipt = try #require(try sender.db.read { try PracticeBookingSync.pendingEntry(descendant.id, in: $0) })
        let peer = try fixture.peerWithFirst()
        try fixture.deliver(receipt, to: peer)
        try fixture.deliver(move, to: peer)

        #expect(try peer.applyReceivedSequentialAttendanceClearSyncOperations([clear], for: fixture.binding)
            == [clear.operation.id: .needsReview])
        #expect(try peer.appointments().first?.time == fixture.visit.time)
        #expect(try peer.attendanceReview(appointmentID: fixture.visit.id).headIDs == [fixture.first.operation.id])
        #expect(try peer.db.read { try PracticeBookingSync.variants(for: descendant.id, in: $0) } == [receipt])
    }

    @Test func aBadProofDiscoveredAfterStagingPreservesTheExactRejectedReceipt() throws {
        let fixture = try Fixture()
        let peer = try fixture.peer()
        let checkpoint = Data("Fake checkpoint".utf8)
        try peer.saveBookingSyncCheckpoint(checkpoint, for: fixture.binding)
        try fixture.deliver(fixture.root, to: peer)
        let clear = try fixture.clear(firstDigest: String(repeating: "0", count: 64))
        #expect(try peer.applyReceivedSequentialAttendanceClearSyncOperations([clear], for: fixture.binding)
            == [clear.operation.id: .waitingForEvidence])

        try fixture.deliverFirst(to: peer)
        #expect(try peer.applyReceivedSequentialAttendanceClearSyncOperations([], for: fixture.binding)
            == [clear.operation.id: .quarantined])
        #expect(try peer.db.read { try PracticeBookingSync.variants(for: clear.operation.id, in: $0) } == [clear])
        #expect(try peer.attendanceReview(appointmentID: fixture.visit.id).headIDs == [fixture.first.operation.id])
        #expect(try peer.bookingSyncCheckpoint(for: fixture.binding) == checkpoint)
        #expect(try peer.practiceSyncReplayBlockReason(for: fixture.binding) == nil)
    }

    @Test func malformedAndDivergentVariantsCannotPickAnArrivalWinner() throws {
        let fixture = try Fixture()
        let peer = try fixture.peerWithFirst()
        let clear = try fixture.clear()
        let invalid = Fixture.replacingPayload(of: clear, with: "{}")
        #expect(try peer.applyReceivedSequentialAttendanceClearSyncOperations([clear, invalid], for: fixture.binding)
            == [clear.operation.id: .quarantined])
        let retained = try peer.db.read { try PracticeBookingSync.variants(for: clear.operation.id, in: $0) }
        #expect(retained.count == 2 && retained.contains(clear) && retained.contains(invalid))
        #expect(try peer.attendanceReview(appointmentID: fixture.visit.id).headIDs == [fixture.first.operation.id])
        #expect(try peer.db.read { try PracticeLedgerSyncWire.stored(clear.operation.id, in: $0) } == nil)

        let other = try fixture.peerWithFirst()
        let different = Fixture.replacingPayload(of: clear, with: clear.operation.payloadJSON + "\n")
        #expect(try other.applyReceivedSequentialAttendanceClearSyncOperations([different, clear], for: fixture.binding)
            == [clear.operation.id: .quarantined])
        #expect(try other.db.read { try PracticeBookingSync.variants(for: clear.operation.id, in: $0) }.count == 2)
        #expect(try other.attendanceReview(appointmentID: fixture.visit.id).headIDs == [fixture.first.operation.id])
    }

    @Test func anExistingLedgerRivalKeepsAClearHeld() throws {
        let fixture = try Fixture()
        let clear = try fixture.clear()
        let edited = try fixture.peerWithFirst()
        let corrected = UUID()
        let legacy = try fixture.peerWithLegacyFirst()
        try legacy.correctAttendance(appointmentID: fixture.visit.id, expectedHeads: [fixture.first.operation.id],
                                      replacement: .init(.attended), note: "Fake paid correction", id: corrected)
        let existing = try #require(try legacy.ledgerHistory().first { $0.id == corrected })
        try edited.replayLedgerEntries([existing])
        let balance = try edited.sessionBalance(for: fixture.visit.client.id)
        #expect(balance.usedQuarterUnits == 4)
        #expect(try edited.applyReceivedSequentialAttendanceClearSyncOperations([clear], for: fixture.binding)
            == [clear.operation.id: .needsReview])
        #expect(try edited.attendanceReview(appointmentID: fixture.visit.id).headIDs == [corrected])
        #expect(try edited.sessionBalance(for: fixture.visit.client.id) == balance)
    }

    @Test(arguments: [AttendanceKind.noShow, .attended])
    func twoEquivalentClearsConvergeInBatchAndSplitAcrossReopen(kind: AttendanceKind) throws {
        let fixture = try Fixture(firstKind: kind)
        let pair = [try fixture.clear(note: "First fake correction"), try fixture.clear(note: "Second fake correction")]
        let heads = Set(pair.map(\.operation.id))
        var verified: PracticeSyncBaseline?
        for split in [false, true] {
            for reversed in [false, true] {
                let ordered = reversed ? Array(pair.reversed()) : pair
                let expected: [UUID: PracticeSoloAttendanceClearReplayStatus] =
                    Dictionary(uniqueKeysWithValues: ordered.map { ($0.operation.id, .applied) })
                let file = fixture.directory.appending(path: UUID().uuidString + ".sqlite")
                let peer = try fixture.peerWithFirst(at: file)
                if split {
                    #expect(try peer.applyReceivedSequentialAttendanceClearSyncOperations([ordered[0]], for: fixture.binding)
                            == [ordered[0].operation.id: .applied])
                    let cold = try PracticeStore(url: file, initialTimeZone: .gmt, now: Fixture.clock)
                    #expect(try cold.applyReceivedSequentialAttendanceClearSyncOperations([ordered[1]], for: fixture.binding)
                            == [ordered[1].operation.id: .applied])
                } else {
                    #expect(try peer.applyReceivedSequentialAttendanceClearSyncOperations(ordered, for: fixture.binding) == expected)
                }
                let cold = try PracticeStore(url: file, initialTimeZone: .gmt, now: Fixture.clock)
                #expect(try cold.applyReceivedSequentialAttendanceClearSyncOperations(ordered + ordered, for: fixture.binding) == expected)
                let review = try cold.attendanceReview(appointmentID: fixture.visit.id)
                #expect(review.headIDs == heads && review.decision == nil && !review.hasLedgerConflict && !review.hasPendingOutcome)
                #expect(try cold.terminalAttendanceClearReview(appointmentID: fixture.visit.id) == nil)
                #expect(try cold.sessionBalance(for: fixture.visit.client.id).usedQuarterUnits == 0)
                #expect(try cold.previewAttendance(.init(.attended), appointmentID: fixture.visit.id).proposed?.kind == .attended)
                for receipt in pair {
                    let id = receipt.operation.id
                    let bytes = try PracticeSoloAttendanceClearSyncWire.decode(receipt).ledger.payload
                    #expect(try cold.db.read { try PracticeBookingSync.variants(for: id, in: $0) } == [receipt])
                    #expect(try cold.db.read { try PracticeLedgerSyncWire.stored(id, in: $0)?.payload } == bytes)
                    #expect(try cold.db.read { try AttendanceSequentialClearRecords.evidence(for: id, in: $0)?.firstOutcomeID }
                            == fixture.first.operation.id)
                }
                _ = try cold.prepareBackupExport()
                let baseline = try cold.captureInitialSyncSource().baseline
                #expect(Set(baseline.operations.filter { $0.recordType == AttendanceSequentialClearRecords.baselineRecordType }
                    .map(\.id)) == heads)
                if let verified { #expect(baseline == verified) }
                else { verified = baseline }
            }
        }
        let baseline = try #require(verified)
        let restored = try fixture.peer(replacingWith: baseline)
        #expect(try restored.attendanceReview(appointmentID: fixture.visit.id).headIDs == heads)
        for receipt in pair {
            let id = receipt.operation.id
            let bytes = try PracticeSoloAttendanceClearSyncWire.decode(receipt).ledger.payload
            #expect(try restored.db.read { try PracticeLedgerSyncWire.stored(id, in: $0)?.payload } == bytes)
            #expect(try restored.db.read { try AttendanceSequentialClearRecords.evidence(for: id, in: $0)?.firstOutcomeID }
                    == fixture.first.operation.id)
        }
    }

    @Test func twoClearsWaitForTheExactFirstOutcomeAcknowledgment() throws {
        let fixture = try Fixture(acknowledgesFirst: false)
        let author = fixture.author
        let pair = [try fixture.clear(), try fixture.clear()]
        let heads = Set(pair.map(\.operation.id))
        let waiting: [UUID: PracticeSoloAttendanceClearReplayStatus] =
            Dictionary(uniqueKeysWithValues: pair.map { ($0.operation.id, .waitingForEvidence) })
        #expect(try author.applyReceivedSequentialAttendanceClearSyncOperations(pair, for: fixture.binding) == waiting)
        #expect(try author.attendanceReview(appointmentID: fixture.visit.id).headIDs == [fixture.first.operation.id])
        try author.acknowledgeVerifiedPracticeSyncOperations([fixture.first], for: fixture.binding, includesSessionNotes: false,
                                                             includesSoloAttendanceChoices: true)
        let applied: [UUID: PracticeSoloAttendanceClearReplayStatus] =
            Dictionary(uniqueKeysWithValues: pair.map { ($0.operation.id, .applied) })
        #expect(try author.applyReceivedSequentialAttendanceClearSyncOperations([], for: fixture.binding) == applied)
        #expect(try author.attendanceReview(appointmentID: fixture.visit.id).headIDs == heads)
    }

    @Test func theSecondEvidenceWriteRollsBackBothNewClears() throws {
        let fixture = try Fixture()
        let firstID = try #require(UUID(uuidString: "00000000-0000-0000-0000-000000000010"))
        let secondID = try #require(UUID(uuidString: "00000000-0000-0000-0000-000000000020"))
        let pair = [try fixture.clear(id: firstID), try fixture.clear(id: secondID)]
        let peer = try fixture.peerWithFirst()
        try peer.db.write { db in
            try db.execute(sql: """
                CREATE TRIGGER fail_second_clear BEFORE INSERT ON \(AttendanceSequentialClearRecords.table)
                WHEN (SELECT COUNT(*) FROM \(AttendanceSequentialClearRecords.table)) = 1
                BEGIN SELECT RAISE(ABORT, 'Fake interrupted second Clear'); END;
                """)
        }
        #expect(throws: DatabaseError.self) {
            try peer.applyReceivedSequentialAttendanceClearSyncOperations(pair, for: fixture.binding)
        }
        #expect(try peer.attendanceReview(appointmentID: fixture.visit.id).headIDs == [fixture.first.operation.id])
        for receipt in pair {
            #expect(try peer.db.read { try PracticeBookingSync.variants(for: receipt.operation.id, in: $0) }.isEmpty)
            #expect(try peer.db.read { try AttendanceSequentialClearRecords.evidence(for: receipt.operation.id, in: $0) } == nil)
        }
        try peer.db.write { try $0.execute(sql: "DROP TRIGGER fail_second_clear") }
        #expect(try peer.applyReceivedSequentialAttendanceClearSyncOperations(pair, for: fixture.binding)
                == [firstID: .applied, secondID: .applied])
    }

    @Test func threeClearsAMoveAndADisputedIdentityStayOutsideThePair() throws {
        let fixture = try Fixture()
        let pair = [try fixture.clear(), try fixture.clear()]
        let third = try fixture.clear()
        let fresh = try fixture.peerWithFirst()
        let all = pair + [third]
        let staged = try fresh.applyReceivedSequentialAttendanceClearSyncOperations(all, for: fixture.binding)
        #expect(staged == Dictionary(uniqueKeysWithValues: all.map { ($0.operation.id, .needsReview) }))
        #expect(try fresh.attendanceReview(appointmentID: fixture.visit.id).headIDs == [fixture.first.operation.id])
        let settledPair = try fixture.peerWithFirst()
        try settledPair.applyReceivedSequentialAttendanceClearSyncOperations(pair, for: fixture.binding)
        #expect(try settledPair.applyReceivedSequentialAttendanceClearSyncOperations([third], for: fixture.binding)
                == [third.operation.id: .needsReview])
        #expect(try settledPair.attendanceReview(appointmentID: fixture.visit.id).headIDs == Set(pair.map(\.operation.id)))

        let moved = try fixture.peerWithFirst()
        try fixture.deliver(fixture.move(in: fixture.peerWithFirst()), to: moved)
        let results = try moved.applyReceivedSequentialAttendanceClearSyncOperations(pair, for: fixture.binding)
        #expect(results == Dictionary(uniqueKeysWithValues: pair.map { ($0.operation.id, .needsReview) }))
        #expect(try moved.attendanceReview(appointmentID: fixture.visit.id).headIDs == [fixture.first.operation.id])

        let disputed = try fixture.peerWithFirst()
        let variant = Fixture.replacingPayload(of: pair[0], with: pair[0].operation.payloadJSON + "\n")
        let collision = try disputed.applyReceivedSequentialAttendanceClearSyncOperations(pair + [variant], for: fixture.binding)
        #expect(collision == [pair[0].operation.id: .quarantined, pair[1].operation.id: .needsReview])
        #expect(try disputed.attendanceReview(appointmentID: fixture.visit.id).headIDs == [fixture.first.operation.id])
    }

    @Test func aLateSiblingDoesNotRewriteAnUnseenSuccessor() throws {
        let fixture = try Fixture()
        let peer = try fixture.peerWithFirst()
        let first = try fixture.clear(), sibling = try fixture.clear()
        try peer.applyReceivedSequentialAttendanceClearSyncOperations([first], for: fixture.binding)
        let successor = UUID()
        try peer.recordAttendance(.init(.attended), appointmentID: fixture.visit.id, id: successor)
        let balance = try peer.sessionBalance(for: fixture.visit.client.id)
        #expect(try peer.applyReceivedSequentialAttendanceClearSyncOperations([sibling], for: fixture.binding)
                == [sibling.operation.id: .needsReview])
        let review = try peer.attendanceReview(appointmentID: fixture.visit.id)
        #expect(review.headIDs == [successor] && !review.hasPendingOutcome)
        #expect(try peer.sessionBalance(for: fixture.visit.client.id) == balance)
        #expect(try peer.db.read { try PracticeBookingSync.variants(for: sibling.operation.id, in: $0) } == [sibling])
        #expect(throws: PracticeSoloAttendanceClearReplayError.portableEvidenceRequired) { try peer.prepareBackupExport() }
    }

    @Test func lateSameIDVariantsKeepAppliedBytesAndHoldDisputedProofs() throws {
        let fixture = try Fixture()
        let peer = try fixture.peerWithFirst()
        let clear = try fixture.clear()
        let original = try PracticeSoloAttendanceClearSyncWire.decode(clear).ledger.payload
        _ = try peer.applyReceivedSequentialAttendanceClearSyncOperations([clear], for: fixture.binding)
        let rival = Fixture.replacingPayload(of: clear, with: clear.operation.payloadJSON + "\n")
        #expect(try peer.applyReceivedSequentialAttendanceClearSyncOperations([rival, clear], for: fixture.binding)
            == [clear.operation.id: .quarantined])
        #expect(try Set(peer.db.read { try PracticeBookingSync.variants(for: clear.operation.id, in: $0) }.map(\.operation.payloadJSON))
            == Set([clear.operation.payloadJSON, rival.operation.payloadJSON]))
        #expect(try peer.db.read { try PracticeLedgerSyncWire.stored(clear.operation.id, in: $0)?.payload } == original)
        #expect(try peer.sessionBalance(for: fixture.visit.client.id).usedQuarterUnits == 0)
        #expect(throws: PracticeSoloAttendanceClearReplayError.portableEvidenceRequired) { try peer.prepareBackupExport() }
        #expect(throws: PracticeSoloAttendanceClearReplayError.portableEvidenceRequired) { try peer.captureInitialSyncSource() }

        let missingProof = try fixture.peerWithFirst()
        let disputedFirst = Fixture.replacingPayload(of: fixture.first, with: fixture.first.operation.payloadJSON + "\n")
        try missingProof.applyReceivedFirstSoloAttendanceSyncOperations([disputedFirst], for: fixture.binding)
        #expect(try missingProof.applyReceivedSequentialAttendanceClearSyncOperations([clear], for: fixture.binding)
            == [clear.operation.id: .needsReview])
        #expect(try missingProof.db.read { try PracticeBookingSync.variants(for: clear.operation.id, in: $0) } == [clear])
        #expect(try missingProof.attendanceReview(appointmentID: fixture.visit.id).headIDs == [fixture.first.operation.id])
    }

    @Test func aSettledPaidSuccessorStillOwnsItsSingleDebit() throws {
        let fixture = try Fixture()
        let peer = try fixture.peerWithFirst()
        let clear = try fixture.clear()
        _ = try peer.applyReceivedSequentialAttendanceClearSyncOperations([clear], for: fixture.binding)
        let successor = UUID()
        try peer.recordAttendance(.init(.attended), appointmentID: fixture.visit.id, id: successor)
        let mover = try fixture.peerWithFirst()
        try fixture.deliver(fixture.move(in: mover), to: peer)
        #expect(try peer.attendanceMoveReview(appointmentID: fixture.visit.id)?.outcomeHeads == [successor])
        #expect(try peer.applyReceivedSequentialAttendanceClearSyncOperations([clear], for: fixture.binding)
            == [clear.operation.id: .applied])
        #expect(try peer.sessionBalance(for: fixture.visit.client.id).usedQuarterUnits == 4)
    }

    @Test func aDifferentGenerationBaselineOrOrdinaryReceiverCannotAdmitTheClear() throws {
        let fixture = try Fixture()
        let peer = try fixture.peerWithFirst()
        let clear = try fixture.clear()
        let foreign = PracticeSyncBinding(account: fixture.binding.account, practiceID: fixture.binding.practiceID,
            generation: .init(number: 2, zone: .init(ownerName: fixture.binding.account.userRecordName), baseline: fixture.baseline))
        let stale = PracticeSyncStoredOperation(operation: clear.operation, address: foreign.address(for: clear.operation.id),
                                                isBaseline: false)
        #expect(throws: PracticeSyncError.headChanged) {
            try peer.applyReceivedSequentialAttendanceClearSyncOperations([stale], for: fixture.binding)
        }
        let baseline = PracticeSyncStoredOperation(operation: clear.operation, address: clear.address, isBaseline: true)
        #expect(throws: PracticeSyncError.headChanged) {
            try peer.applyReceivedSequentialAttendanceClearSyncOperations([baseline], for: fixture.binding)
        }
        #expect(throws: PracticeSyncImportError.unsupportedStream(PracticeSoloAttendanceClearSyncWire.recordType)) {
            try peer.applyReceivedLegacyLedgerSyncOperations([clear], for: fixture.binding)
        }
        #expect(throws: PracticeSyncImportError.unsupportedStream(PracticeSoloAttendanceClearSyncWire.recordType)) {
            try peer.applyReceivedPracticeSyncOperations([clear], for: fixture.binding)
        }
        #expect(try peer.db.read { try PracticeBookingSync.variants(for: clear.operation.id, in: $0) }.isEmpty)
        #expect(try peer.attendanceReview(appointmentID: fixture.visit.id).headIDs == [fixture.first.operation.id])
    }

    private final class Fixture {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let visit: Appointment
        let binding: PracticeSyncBinding
        let baseline: PracticeSyncBaseline
        let root: PracticeSyncStoredOperation
        let first: PracticeSyncStoredOperation
        let moved: AppointmentTime
        let author: PracticeStore

        init(firstKind: AttendanceKind = .noShow, acknowledgesFirst: Bool = true) throws {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let seed = try PracticeStore(inMemoryWith: .gmt, now: Self.clock)
            let client = try seed.addClientProfile(name: "Taylor Example", details: .init(noCharge: firstKind == .attended ? true : nil)).client
            try seed.recordPurchase(.init(date: "2026-12-01", sessions: 2, amount: 15_000), clientID: client.id)
            let captured = try seed.captureInitialSyncSource()
            baseline = captured.baseline
            let account = PracticeSyncAccount(containerIdentifier: "iCloud.dev.slotit.Fake", environment: .development,
                                              userRecordName: "FakeClearInboxOwner")
            binding = .init(account: account, practiceID: captured.practiceID,
                generation: .init(number: 1, zone: .init(ownerName: account.userRecordName), baseline: baseline))
            let author = try PracticeStore(inMemoryWith: .gmt, now: Self.clock)
            self.author = author
            try author.importInitialSyncDownload(.init(binding: binding, baseline: baseline, laterOperations: []))
            visit = try author.book(clientID: client.id, at: Self.time("2026-12-03"))
            moved = try Self.time("2026-12-10")
            let booking = try #require(try author.pendingBookingSyncOperations(for: binding).first)
            root = booking
            try author.acknowledgeVerifiedPracticeSyncOperations([booking], for: binding, includesSessionNotes: false)
            try author.recordAttendance(.init(firstKind), appointmentID: visit.id, expectedBookingHeads: [booking.operation.id],
                                        soloAttendanceTrialBinding: binding)
            let exact = try #require(try author.pendingPracticeSyncOperations(for: binding, includesClientProfiles: false,
                                                                               includesSoloAttendanceChoices: true).first)
            first = exact
            if acknowledgesFirst {
                try author.acknowledgeVerifiedPracticeSyncOperations([exact], for: binding, includesSessionNotes: false,
                                                                     includesSoloAttendanceChoices: true)
            }
            #expect(try author.pendingPracticeSyncOperations(for: binding, includesClientProfiles: false,
                                                            includesSoloAttendanceChoices: true) == (acknowledgesFirst ? [] : [exact]))
        }

        deinit { try? FileManager.default.removeItem(at: directory) }

        static func clock() -> Date { Date(timeIntervalSince1970: 1_798_560_000) }

        static func time(_ date: String) throws -> AppointmentTime {
            try AppointmentTime(civilDate: date, minuteOfDay: 540, zone: .gmt, duration: 60)
        }

        func peer(at file: URL? = nil) throws -> PracticeStore {
            let store = try file.map { try PracticeStore(url: $0, initialTimeZone: .gmt, now: Self.clock) }
                ?? PracticeStore(inMemoryWith: .gmt, now: Self.clock)
            try store.importInitialSyncDownload(.init(binding: binding, baseline: baseline, laterOperations: []))
            return store
        }

        func peer(replacingWith baseline: PracticeSyncBaseline) throws -> PracticeStore {
            let store = try PracticeStore(inMemoryWith: .gmt, now: Self.clock)
            let replacement = PracticeSyncBinding(account: binding.account, practiceID: binding.practiceID,
                generation: .init(number: 2, zone: .init(ownerName: binding.account.userRecordName), baseline: baseline))
            try store.importInitialSyncDownload(.init(binding: replacement, baseline: baseline, laterOperations: []))
            return store
        }

        func peerWithFirst(at file: URL? = nil) throws -> PracticeStore {
            let store = try peer(at: file)
            try deliver(root, to: store)
            try deliverFirst(to: store)
            return store
        }

        func peerWithLegacyFirst() throws -> PracticeStore {
            let store = try peer()
            try deliver(root, to: store)
            try store.replayLedgerEntries([PracticeSoloAttendanceSyncWire.decode(first).ledger.entry])
            return store
        }

        func deliverFirst(to store: PracticeStore) throws {
            try store.applyReceivedFirstSoloAttendanceSyncOperations([first], for: binding)
        }

        func deliver(_ receipt: PracticeSyncStoredOperation, to store: PracticeStore) throws {
            try store.applyReceivedPracticeSyncOperations([receipt], for: binding)
        }

        func clear(firstDigest: String? = nil, id: UUID = UUID(), note: String = "Fake ordinary correction") throws
            -> PracticeSyncStoredOperation {
            let store = try peerWithLegacyFirst()
            try store.correctAttendance(appointmentID: visit.id, expectedHeads: [first.operation.id], replacement: nil,
                                         note: note, id: id)
            let raw = try #require(try store.db.read { try PracticeLedgerSyncWire.stored(id, in: $0)?.payload })
            let proof = PracticeSoloAttendanceClearSyncWire.Payload(firstOutcomeID: first.operation.id,
                firstOutcomeDigest: firstDigest ?? PracticeSoloAttendanceClearSyncWire.firstOutcomeDigest(first.operation),
                ledgerPayload: String(decoding: raw, as: UTF8.self) + "\n")
            let operation = PracticeSyncOperation(id: id, recordType: PracticeSoloAttendanceClearSyncWire.recordType,
                payloadJSON: String(decoding: try JSONEncoder().encode(proof), as: UTF8.self))
            return .init(operation: operation, address: binding.address(for: id), isBaseline: false)
        }

        func move(in store: PracticeStore) throws -> PracticeSyncStoredOperation {
            _ = try store.move(appointmentID: visit.id, to: moved)
            let move = try #require(try store.bookingHistory(appointmentID: visit.id).first { $0.kind == .move })
            return try #require(try store.db.read { try PracticeBookingSync.pendingEntry(move.id, in: $0) })
        }

        static func replacingPayload(of receipt: PracticeSyncStoredOperation, with payload: String) -> PracticeSyncStoredOperation {
            .init(operation: .init(id: receipt.operation.id, recordType: receipt.operation.recordType, payloadJSON: payload),
                  address: receipt.address, isBaseline: receipt.isBaseline)
        }
    }
}
