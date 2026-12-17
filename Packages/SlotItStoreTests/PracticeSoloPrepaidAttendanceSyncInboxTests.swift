import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
import Testing

@Suite struct PracticeSoloPrepaidAttendanceSyncInboxTests {
    private typealias WireTests = PracticeSoloPrepaidAttendanceSyncWireTests
    private typealias Fixture = WireTests.Fixture

    @Test func optedInOrdinaryReplayRecoversTheExactBlockedReceiptAndWaitsForBookingConfirmation() throws {
        let fixture = try Fixture()
        let dir = Self.directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appending(path: "Ordinary receiver.sqlite")
        let receiver = try fixture.openPeer(at: file)
        let visit = try receiver.book(clientID: fixture.clientID, at: WireTests.time(540))
        let booking = try #require(try receiver.pendingBookingSyncOperations(for: fixture.binding).first)
        try fixture.author.applyReceivedPracticeSyncOperations([booking], for: fixture.binding)
        let expected = try #require(try fixture.author.previewAttendance(.init(.attended), appointmentID: visit.id).proposed)
        let id = UUID()
        #expect(try fixture.author.recordFirstSoloPrepaidAttendance(appointmentID: visit.id, expectedBookingCreateID: booking.operation.id,
            expectedDecision: expected, binding: fixture.binding, id: id) == expected)
        let receipt = try #require(try fixture.author.pendingFirstSoloPrepaidAttendance(for: fixture.binding).first)

        #expect(try fixture.author.pendingPracticeSyncOperations(for: fixture.binding, includesClientProfiles: true).isEmpty)
        #expect(try fixture.author.pendingPracticeSyncOperations(for: fixture.binding, includesClientProfiles: true,
            includesFirstSoloPrepaidAttendance: true) == [receipt])
        #expect(throws: PracticeSyncImportError.unsupportedStream(PracticeSoloPrepaidAttendanceSyncWire.recordType)) {
            try receiver.applyReceivedPracticeSyncOperations([receipt], for: fixture.binding)
        }
        #expect(try receiver.practiceSyncReplayBlockReason(for: fixture.binding) != nil)
        let cold = try PracticeStore(url: file, initialTimeZone: .gmt, now: WireTests.clock)
        try cold.applyReceivedPracticeSyncOperations([receipt, receipt], for: fixture.binding, includesFirstSoloPrepaidAttendance: true)
        #expect(try cold.practiceSyncReplayBlockReason(for: fixture.binding) == nil)
        #expect(try cold.attendanceReview(appointmentID: visit.id).decision == nil)
        // The booking acknowledgment changes action availability and replays the paid attendance.
        #expect(try cold.acknowledgeVerifiedPracticeSyncOperations([booking], for: fixture.binding,
            includesSessionNotes: false, includesFirstSoloPrepaidAttendance: true) == 2)
        #expect(try cold.attendanceReview(appointmentID: visit.id).decision == expected)
        #expect(try cold.soloPackageBalances()[fixture.clientID]?[fixture.package] == 0)
        try cold.applyReceivedPracticeSyncOperations([receipt], for: fixture.binding, includesFirstSoloPrepaidAttendance: true)
        #expect(try variants(of: receipt, in: cold) == [receipt])

        try fixture.author.acknowledgeVerifiedPracticeSyncOperations([receipt], for: fixture.binding, includesSessionNotes: false)
        #expect(try fixture.author.pendingFirstSoloPrepaidAttendance(for: fixture.binding) == [receipt])
        try fixture.author.acknowledgeVerifiedPracticeSyncOperations([receipt, receipt], for: fixture.binding,
            includesSessionNotes: false, includesFirstSoloPrepaidAttendance: true)
        #expect(try fixture.author.pendingFirstSoloPrepaidAttendance(for: fixture.binding).isEmpty)
    }

    @Test func optedInInitialDownloadAndReplacementProjectTheLaterPaidReceiptOnce() throws {
        let fixture = try Fixture()
        let input = try competingClaims(1, fixture: fixture)
        let downloaded = try PracticeStore(inMemoryWith: .gmt, now: WireTests.clock)
        let receipt = try #require(input.receipts.first)
        let visit = try #require(input.visits.first)
        let download = PracticeSyncDownload(binding: fixture.binding, baseline: fixture.baseline,
                                            laterOperations: [receipt, receipt] + input.bookings)
        try downloaded.importInitialSyncDownload(download, includesFirstSoloPrepaidAttendance: true)
        #expect(try downloaded.attendanceReview(appointmentID: visit.id).headIDs == [receipt.operation.id])
        #expect(try downloaded.soloPackageBalances()[fixture.clientID]?[fixture.package] == 0)
        #expect(try downloaded.pendingFirstSoloPrepaidAttendance(for: fixture.binding).isEmpty)

        let peer = try fixture.openPeer()
        let newer = PracticeSyncGeneration(number: 2, zone: .init(ownerName: fixture.binding.account.userRecordName),
                                          baseline: fixture.baseline)
        let replacement = PracticeSyncBinding(account: fixture.binding.account, practiceID: fixture.binding.practiceID, generation: newer)
        let head = PracticeSyncHeadRevision(head: .init(account: replacement.account, practiceID: replacement.practiceID,
            phase: .active(newer), highestAllocatedGeneration: newer.number, latestDisposition: .published(UUID())), changeTag: "replacement")
        let replacementDownload = PracticeSyncDownload(binding: replacement, baseline: fixture.baseline,
            laterOperations: download.laterOperations.map {
                .init(operation: $0.operation, address: replacement.address(for: $0.operation.id), isBaseline: false)
            })
        try peer.adoptVerifiedReplacement(replacementDownload, from: fixture.binding, authenticatedHead: head,
                                         includesFirstSoloPrepaidAttendance: true)
        #expect(try peer.attendanceReview(appointmentID: visit.id).headIDs == [receipt.operation.id])
        #expect(try peer.soloPackageBalances()[fixture.clientID]?[fixture.package] == 0)
        #expect(try peer.pendingFirstSoloPrepaidAttendance(for: replacement).isEmpty)
    }

    @Test func aReadyClaimUsesOneSessionOnlyAfterAnExactBookingAcknowledgment() throws {
        let fixture = try Fixture()
        let dir = Self.directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appending(path: "Fake receiver.sqlite")
        let receiver = try fixture.openPeer(at: file)
        let visit = try receiver.book(clientID: fixture.clientID, at: WireTests.time(540))
        let booking = try #require(try receiver.pendingBookingSyncOperations(for: fixture.binding).first)
        try fixture.author.applyReceivedPracticeSyncOperations([booking], for: fixture.binding)
        let receipt = try claim(for: visit, on: fixture.author, booking: booking, fixture: fixture)
        let raw = try PracticeSoloPrepaidAttendanceSyncWire.decode(receipt).ledger.payload

        #expect(try receiver.applyReceivedFirstSoloPrepaidAttendanceSyncOperations([receipt, receipt], for: fixture.binding) == 0)
        let cold = try PracticeStore(url: file, initialTimeZone: .gmt, now: WireTests.clock)
        #expect(try variants(of: receipt, in: cold) == [receipt])
        let waiting = try cold.attendanceReview(appointmentID: visit.id)
        #expect(waiting.decision == nil && waiting.hasPendingOutcome)
        #expect(try cold.soloPackageBalances()[fixture.clientID]?[fixture.package] == 1)
        #expect(throws: AttendanceError.outcomeNeedsReview) {
            try cold.recordAttendance(.init(.attended), appointmentID: visit.id)
        }
        #expect(throws: PracticeBackupError.attendanceChangesHeld) { try cold.prepareBackupExport() }
        #expect(throws: PracticeBackupError.attendanceChangesHeld) { try cold.captureInitialSyncSource() }
        try cold.acknowledgeVerifiedPracticeSyncOperations([booking], for: fixture.binding, includesSessionNotes: false)
        #expect(try cold.attendanceReview(appointmentID: visit.id) == waiting)
        #expect(try cold.applyReceivedFirstSoloPrepaidAttendanceSyncOperations([], for: fixture.binding) == 1)
        #expect(try cold.applyReceivedFirstSoloPrepaidAttendanceSyncOperations([receipt, receipt], for: fixture.binding) == 0)

        let again = try PracticeStore(url: file, initialTimeZone: .gmt, now: WireTests.clock)
        let review = try again.attendanceReview(appointmentID: visit.id)
        #expect(review.decision?.packagePayment == .prepaid(fixture.purchaseID))
        #expect(!review.hasLedgerConflict && !review.hasPendingOutcome)
        #expect(review.headIDs == [receipt.operation.id])
        #expect(try fixture.raw(receipt.operation.id, in: again).payload == raw)
        #expect(try again.soloPackageBalances()[fixture.clientID]?[fixture.package] == 0)
        #expect(try again.reviewVisitPayment(for: visit).first?.status == .covered)
        #expect(try again.pendingPracticeSyncOperations(for: fixture.binding, includesClientProfiles: true,
                                                       includesSoloAttendanceChoices: true).isEmpty)
        try assertOrdinaryCorrectionIsHeld(visit: visit, receipt: receipt, in: again)
        _ = try again.prepareBackupExport()
    }

    @Test func twoExactClaimsRemainInPaymentReviewInEitherDeliveryOrder() throws {
        let fixture = try Fixture()
        let inputs = try competingClaims(2, fixture: fixture)
        let directory = Self.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: "Second claim.sqlite")
        let left = try fixture.openPeer(), right = try fixture.openPeer(at: file), both = try fixture.openPeer()
        for store in [left, right, both] {
            try store.applyReceivedPracticeSyncOperations(inputs.bookings, for: fixture.binding)
        }
        let a = inputs.receipts[0], b = inputs.receipts[1]
        #expect(try left.applyReceivedFirstSoloPrepaidAttendanceSyncOperations([a], for: fixture.binding) == 1)
        #expect(try right.applyReceivedFirstSoloPrepaidAttendanceSyncOperations([b], for: fixture.binding) == 1)
        #expect(try left.applyReceivedFirstSoloPrepaidAttendanceSyncOperations([b], for: fixture.binding) == 1)
        #expect(try right.applyReceivedFirstSoloPrepaidAttendanceSyncOperations([a, a], for: fixture.binding) == 1)
        #expect(try both.applyReceivedFirstSoloPrepaidAttendanceSyncOperations([b, a], for: fixture.binding) == 2)
        let cold = try PracticeStore(url: file, initialTimeZone: .gmt, now: WireTests.clock)
        for peer in [left, cold, both] {
            for (visit, receipt) in zip(inputs.visits, inputs.receipts) {
                let review = try peer.attendanceReview(appointmentID: visit.id)
                #expect(review.headIDs == [receipt.operation.id])
                #expect(review.decision?.packagePayment == .prepaid(fixture.purchaseID))
                #expect(review.hasLedgerConflict && !review.hasPendingOutcome)
                #expect(try variants(of: receipt, in: peer) == [receipt])
                #expect(try fixture.raw(receipt.operation.id, in: peer).payload ==
                        PracticeSoloPrepaidAttendanceSyncWire.decode(receipt).ledger.payload)
                #expect(throws: AttendanceError.outcomeNeedsReview) { try peer.reviewVisitPayment(for: visit) }
                try assertOrdinaryCorrectionIsHeld(visit: visit, receipt: receipt, in: peer)
            }
            #expect(try peer.soloPackageBalances()[fixture.clientID]?[fixture.package] == 0)
            #expect(try peer.applyReceivedFirstSoloPrepaidAttendanceSyncOperations(inputs.receipts, for: fixture.binding) == 0)
            #expect(throws: PracticeBackupError.attendanceChangesHeld) { try peer.prepareBackupExport() }
            #expect(throws: PracticeBackupError.attendanceChangesHeld) { try peer.captureInitialSyncSource() }
        }
    }

    @Test(arguments: [false, true])
    func aMultiSessionPurchaseAppliesDistinctExactVisitsWithinItsCapacity(firstWasReceived: Bool) throws {
        let fixture = try Fixture(sessions: 5)
        let inputs = try competingClaims(2, fixture: fixture)
        let peer = try fixture.openPeer()
        try peer.applyReceivedPracticeSyncOperations(inputs.bookings, for: fixture.binding)
        let first = inputs.receipts[0], second = inputs.receipts[1]
        if firstWasReceived {
            #expect(try peer.applyReceivedFirstSoloPrepaidAttendanceSyncOperations([first], for: fixture.binding) == 1)
        }
        #expect(try peer.applyReceivedFirstSoloPrepaidAttendanceSyncOperations([first, second], for: fixture.binding) == (firstWasReceived ? 1 : 2))
        #expect(try peer.soloPackageBalances()[fixture.clientID]?[fixture.package] == 3)
        for (visit, receipt) in zip(inputs.visits, inputs.receipts) {
            #expect(try variants(of: receipt, in: peer) == [receipt])
            let review = try peer.attendanceReview(appointmentID: visit.id)
            #expect(review.headIDs == [receipt.operation.id] && !review.hasLedgerConflict)
            #expect(try peer.reviewDirectPrepaidConflict(for: visit.id, binding: fixture.binding) == nil)
        }
    }

    @Test func aPresentPurchaseCannotProjectUntilItsAcceptedGenerationProofIsAvailable() throws {
        let fixture = try Fixture()
        let inputs = try competingClaims(1, fixture: fixture)
        let receipt = inputs.receipts[0]
        let peer = try fixture.openPeer()
        try peer.applyReceivedPracticeSyncOperations(inputs.bookings, for: fixture.binding)
        try peer.db.write { db in
            try db.execute(sql: "UPDATE practice_sync_state SET direct_prepaid_baseline_membership = NULL WHERE id = 1")
        }
        #expect(try peer.applyReceivedFirstSoloPrepaidAttendanceSyncOperations([receipt], for: fixture.binding) == 0)
        #expect(try variants(of: receipt, in: peer) == [receipt])
        let waiting = try peer.attendanceReview(appointmentID: inputs.visits[0].id)
        #expect(waiting.hasPendingOutcome && waiting.decision == nil)
        #expect(try peer.soloPackageBalances()[fixture.clientID]?[fixture.package] == 1)
        try peer.db.write { db in
            try PracticeDirectPrepaidBaselineMembership.record(fixture.baseline, for: fixture.binding, in: db)
        }
        #expect(try peer.applyReceivedFirstSoloPrepaidAttendanceSyncOperations([], for: fixture.binding) == 1)
        #expect(try peer.soloPackageBalances()[fixture.clientID]?[fixture.package] == 0)
    }

    @Test func variantsAndUnsupportedExtraClaimsStayStagedWithoutChangingTheFirstUse() throws {
        let fixture = try Fixture()
        let inputs = try competingClaims(3, fixture: fixture)
        let clean = try fixture.openPeer(), afterFirst = try fixture.openPeer(), collision = try fixture.openPeer()
        for peer in [clean, afterFirst, collision] {
            try peer.applyReceivedPracticeSyncOperations(inputs.bookings, for: fixture.binding)
        }
        let first = inputs.receipts[0]
        #expect(try clean.applyReceivedFirstSoloPrepaidAttendanceSyncOperations(inputs.receipts, for: fixture.binding) == 0)
        #expect(try clean.soloPackageBalances()[fixture.clientID]?[fixture.package] == 1)
        for visit in inputs.visits {
            let review = try clean.attendanceReview(appointmentID: visit.id)
            #expect(review.hasPendingOutcome && review.decision == nil)
        }

        #expect(try afterFirst.applyReceivedFirstSoloPrepaidAttendanceSyncOperations([first], for: fixture.binding) == 1)
        #expect(try afterFirst.applyReceivedFirstSoloPrepaidAttendanceSyncOperations(Array(inputs.receipts.dropFirst()),
                                                                                    for: fixture.binding) == 0)
        let review = try afterFirst.attendanceReview(appointmentID: inputs.visits[0].id)
        #expect(review.headIDs == [first.operation.id] && review.hasPendingOutcome)
        #expect(review.decision?.packagePayment == .prepaid(fixture.purchaseID))
        #expect(try afterFirst.soloPackageBalances()[fixture.clientID]?[fixture.package] == 0)

        let variant = changed(first, payload: String(first.operation.payloadJSON.dropLast()) + ",\"optionalWitness\":true}")
        #expect(try collision.applyReceivedFirstSoloPrepaidAttendanceSyncOperations([first, variant], for: fixture.binding) == 0)
        let kept = try variants(of: first, in: collision)
        #expect(kept.count == 2 && kept.contains(first) && kept.contains(variant))
        #expect(try collision.db.read { try PracticeBookingSync.isQuarantined(first.operation.id, in: $0) })
        #expect(try collision.soloPackageBalances()[fixture.clientID]?[fixture.package] == 1)
        #expect(try collision.attendanceReview(appointmentID: inputs.visits[0].id).hasPendingOutcome)

        // The same ledger bytes enrolled through the ordinary queue have a different receipt identity.
        let ordinary = try #require(try variants(of: first, in: fixture.author).first)
        #expect(ordinary.operation.recordType == PracticeLedgerSyncWire.ordinaryRecordType)
        #expect(try PracticeLedgerSyncWire.decode(ordinary).payload == PracticeSoloPrepaidAttendanceSyncWire.decode(first).ledger.payload)
        #expect(try fixture.author.applyReceivedFirstSoloPrepaidAttendanceSyncOperations([first], for: fixture.binding) == 0)
        let local = try variants(of: first, in: fixture.author)
        #expect(local.count == 2 && local.contains(first) && local.contains(ordinary))
        #expect(try fixture.author.db.read { try PracticeBookingSync.isQuarantined(first.operation.id, in: $0) })
    }

    @Test func malformedAndUnsupportedOrdinaryReplayCannotLosePaidEvidence() throws {
        let fixture = try Fixture()
        let inputs = try competingClaims(1, fixture: fixture)
        let receipt = inputs.receipts[0]
        let peer = try fixture.openPeer()
        try peer.applyReceivedPracticeSyncOperations(inputs.bookings, for: fixture.binding)
        #expect(throws: PracticeSyncImportError.unsupportedPayload) {
            try peer.applyReceivedFirstSoloPrepaidAttendanceSyncOperations([receipt, changed(receipt, payload: "{}")],
                                                                           for: fixture.binding)
        }
        #expect(try variants(of: receipt, in: peer).isEmpty)
        #expect(try peer.soloPackageBalances()[fixture.clientID]?[fixture.package] == 1)
        try peer.saveBookingSyncCheckpoint(Data([1, 2]), for: fixture.binding)
        #expect(throws: PracticeSyncImportError.unsupportedStream(PracticeSoloPrepaidAttendanceSyncWire.recordType)) {
            try peer.applyReceivedPracticeSyncOperations([receipt], for: fixture.binding, includesSoloAttendanceChoices: true)
        }
        #expect(try peer.bookingSyncCheckpoint(for: fixture.binding) == Data([1, 2]))
        #expect(try variants(of: receipt, in: peer).isEmpty)
        #expect(throws: PracticeBackupError.attendanceChangesHeld) { try peer.prepareBackupExport() }
        #expect(throws: PracticeBackupError.attendanceChangesHeld) { try peer.captureInitialSyncSource() }
    }

    @Test func replacementArchivesTheExactStagedClaimAfterAnInterruptedAdoption() throws {
        let fixture = try Fixture()
        let inputs = try competingClaims(1, fixture: fixture)
        let peer = try fixture.openPeer()
        let receipt = inputs.receipts[0]
        #expect(try peer.applyReceivedFirstSoloPrepaidAttendanceSyncOperations([receipt], for: fixture.binding) == 0)
        let exactEnvelope = try peer.db.read { db in
            try #require(try Data.fetchOne(db, sql: "SELECT envelope FROM practice_sync_received WHERE op_id = ?",
                                           arguments: [receipt.operation.id]))
        }
        let generation = PracticeSyncGeneration(number: 2, zone: .init(ownerName: fixture.binding.account.userRecordName),
                                                baseline: fixture.baseline)
        let target = PracticeSyncBinding(account: fixture.binding.account, practiceID: fixture.binding.practiceID,
                                         generation: generation)
        let head = PracticeSyncHeadRevision(head: .init(account: target.account, practiceID: target.practiceID,
            phase: .active(generation), highestAllocatedGeneration: generation.number, latestDisposition: .published(UUID())),
            changeTag: "fake-prepaid-replacement")
        let unknownID = UUID()
        let unknown = PracticeSyncStoredOperation(operation: .init(id: unknownID, recordType: "fake-required-operation",
            payloadJSON: "{}"), address: target.address(for: unknownID), isBaseline: false)
        let incomplete = PracticeSyncDownload(binding: target, baseline: fixture.baseline, laterOperations: [unknown])
        #expect(throws: PracticeSyncImportError.unsupportedStream("fake-required-operation")) {
            try peer.adoptVerifiedReplacement(incomplete, from: fixture.binding, authenticatedHead: head)
        }
        #expect(try peer.syncInitializationStore.initializationState(for: fixture.binding.account).acceptedBinding == fixture.binding)
        #expect(try variants(of: receipt, in: peer) == [receipt])
        #expect(try peer.bookingSyncWriteFence(for: fixture.binding) != nil)
        #expect(try peer.soloPackageBalances()[fixture.clientID]?[fixture.package] == 1)
        #expect(try peer.db.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM practice_obsolete_pending") } == 0)

        let download = PracticeSyncDownload(binding: target, baseline: fixture.baseline, laterOperations: [])
        try peer.adoptVerifiedReplacement(download, from: fixture.binding, authenticatedHead: head)
        #expect(try peer.syncInitializationStore.initializationState(for: target.account).acceptedBinding == target)
        #expect(try variants(of: receipt, in: peer).isEmpty)
        let archive = try peer.db.read {
            try PracticeObsoletePendingInventory.items(from: fixture.binding, accessedFrom: target, in: $0)
        }
        #expect(archive.contains(.init(id: receipt.operation.id, record: .receivedEnvelope(exactEnvelope, quarantined: false))))
        #expect(try peer.soloPackageBalances()[fixture.clientID]?[fixture.package] == 1)
        _ = try peer.prepareBackupExport()
    }

    @Test(arguments: [false, true])
    func exactTypedClaimsCanEitherKeepTheSessionAfterReopen(keepingFirst: Bool) throws {
        let fixture = try Fixture()
        let inputs = try competingClaims(2, fixture: fixture)
        let directory = Self.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: "Exact paid review.sqlite")
        let peer = try fixture.openPeer(at: file)
        let binding = fixture.binding
        try peer.applyReceivedPracticeSyncOperations(inputs.bookings, for: binding)
        #expect(try peer.applyReceivedFirstSoloPrepaidAttendanceSyncOperations(inputs.receipts, for: binding) == 2)
        let bookingCreates = Dictionary(uniqueKeysWithValues: try inputs.bookings.map {
            (try PracticeBookingSyncWire.booking($0).appointmentID, $0)
        })
        let review = try #require(try peer.reviewDirectPrepaidConflict(for: inputs.visits[0].id, binding: binding))
        #expect(review.claims.map(\.attendanceReceipt) == inputs.receipts)
        #expect(review.claims.map(\.bookingReceipt) == inputs.visits.compactMap { bookingCreates[$0.id] })

        let reopened = try PracticeStore(url: file, initialTimeZone: .gmt, now: WireTests.clock)
        #expect(try reopened.reviewDirectPrepaidConflict(for: inputs.visits[1].id, binding: binding) == review)
        let winner = inputs.visits[keepingFirst ? 0 : 1], loser = inputs.visits[keepingFirst ? 1 : 0]
        let id = UUID()
        let settled = try reopened.settleDirectPrepaidConflict(review, keeping: winner.id, id: id)
        let again = try PracticeStore(url: file, initialTimeZone: .gmt, now: WireTests.clock)
        #expect(try again.settleDirectPrepaidConflict(review, keeping: winner.id, id: id) == settled)
        #expect(throws: PracticeSyncError.operationIdentityCollision) {
            try again.settleDirectPrepaidConflict(review, keeping: loser.id, id: id)
        }
        #expect(try again.reviewDirectPrepaidConflict(for: loser.id, binding: binding) == nil)
        let paid = try again.attendanceReview(appointmentID: winner.id)
        let released = try again.attendanceReview(appointmentID: loser.id)
        #expect(paid.decision?.kind == .attended && paid.decision?.packagePayment == .prepaid(fixture.purchaseID))
        #expect(released.decision?.kind == .attended && released.decision?.packagePayment == .needsPayment)
        #expect(!paid.hasLedgerConflict && !released.hasLedgerConflict)
        #expect(try again.soloPackageBalances()[fixture.clientID]?[fixture.package] == 0)
        #expect(try !again.reviewVisitPayment(for: loser).isEmpty)
        #expect(try again.ledgerHistory().filter { $0.fact == .settleDirectPrepaid(settled) }.map(\.id) == [id])
        for receipt in inputs.receipts {
            #expect(try variants(of: receipt, in: again) == [receipt])
            #expect(try fixture.raw(receipt.operation.id, in: again).payload ==
                    PracticeSoloPrepaidAttendanceSyncWire.decode(receipt).ledger.payload)
        }
        #expect(try again.pendingPracticeSyncOperations(for: binding, includesClientProfiles: true,
                                                       includesSoloAttendanceChoices: true).isEmpty)
        #expect(throws: PracticeBackupError.attendanceChangesHeld) { try again.prepareBackupExport() }
    }

    @Test(arguments: [true, false])
    func acknowledgedDirectChoicePreservesBothExactClaimsInPortableCopies(keepingFirst: Bool) throws {
        let fixture = try Fixture()
        let inputs = try competingClaims(2, fixture: fixture)
        let receipts = inputs.receipts.map { receipt in
            changed(receipt, payload: String(receipt.operation.payloadJSON.dropLast()) + ",\"futureWitness\":true}")
        }
        let binding = fixture.binding
        let owner = try fixture.openPeer()
        try owner.applyReceivedPracticeSyncOperations(inputs.bookings, for: binding)
        try owner.applyReceivedFirstSoloPrepaidAttendanceSyncOperations(receipts, for: binding)
        #expect(throws: PracticeBackupError.attendanceChangesHeld) { try owner.prepareBackupExport() }
        let winner = inputs.visits[keepingFirst ? 0 : 1]
        let loser = inputs.visits[keepingFirst ? 1 : 0]
        let review = try #require(try owner.reviewTypedDirectPrepaidConflict(for: winner.id, binding: binding))
        let id = UUID()
        let decision = try owner.settleTypedDirectPrepaidConflict(review, keeping: winner.id, id: id)
        let choice = try #require(try owner.pendingDirectPrepaidChoiceSyncOperations(for: binding).first)
        #expect(throws: PracticeBackupError.attendanceChangesHeld) { try owner.prepareBackupExport() }
        #expect(throws: PracticeBackupError.attendanceChangesHeld) { try owner.captureInitialSyncSource() }
        try owner.acknowledgeDirectPrepaidChoiceSyncOperations([choice], for: binding)
        _ = try owner.prepareBackupExport()

        let peer = try fixture.openPeer()
        let extended = changed(choice, payload: String(choice.operation.payloadJSON.dropLast()) + ",\"futureChoice\":true}")
        #expect(try peer.applyReceivedDirectPrepaidChoiceSyncOperations([extended], for: binding) == 0)
        #expect(throws: PracticeBackupError.attendanceChangesHeld) { try peer.captureInitialSyncSource() }
        try peer.applyReceivedPracticeSyncOperations(inputs.bookings, for: binding)
        try peer.applyReceivedFirstSoloPrepaidAttendanceSyncOperations(receipts, for: binding)
        _ = try peer.applyReceivedDirectPrepaidChoiceSyncOperations([], for: binding)
        #expect(throws: AttendanceError.outcomeNeedsReview) {
            try peer.previewAttendanceCorrection(appointmentID: loser.id, expectedHeads: [decision.releaseID], replacement: nil)
        }

        let baseline = try peer.captureInitialSyncSource().baseline
        #expect(baseline.operations.first { $0.id == id }?.recordType == PracticeDirectPrepaidChoiceWireEvidence.baselineRecordType)
        #expect(try PracticeStore.directPrepaidPurchases(in: baseline).allSatisfy { $0.id != fixture.purchaseID })
        let backup = try peer.prepareBackupExport().data
        let header = try Self.jsonObject(backup)
        #expect(header["appSchemaVersion"] as? Int == 11)
        let fileContents = String(decoding: backup, as: UTF8.self)
        #expect(!fileContents.contains(binding.account.userRecordName))
        #expect(!fileContents.contains(binding.generation.zone.zoneName))
        let file = FileManager.default.temporaryDirectory.appending(path: "\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: file) }
        try backup.write(to: file)
        let local = try PracticeStore(inMemoryWith: .gmt, now: WireTests.clock)
        try local.restoreBackup(local.previewRestore(from: file))

        func newBinding(for baseline: PracticeSyncBaseline) -> PracticeSyncBinding {
            .init(account: binding.account, practiceID: binding.practiceID,
                  generation: .init(number: binding.generation.number + 1,
                                    zone: .init(ownerName: binding.account.userRecordName), baseline: baseline))
        }
        let replacement = newBinding(for: baseline)
        let head = PracticeSyncHeadRevision(head: .init(account: replacement.account, practiceID: replacement.practiceID,
            phase: .active(replacement.generation), highestAllocatedGeneration: replacement.generation.number,
            latestDisposition: .published(UUID())), changeTag: "fake direct prepaid replacement")
        try peer.adoptVerifiedReplacement(.init(binding: replacement, baseline: baseline, laterOperations: []),
                                          from: binding, authenticatedHead: head)
        let expected = try PracticeDirectPrepaidChoiceSync.decode(extended)
        for restored in [local, peer] {
            #expect(try restored.captureInitialSyncSource().baseline == baseline)
            #expect(try restored.attendanceReview(appointmentID: winner.id).decision?.packagePayment == .prepaid(fixture.purchaseID))
            #expect(try restored.attendanceReview(appointmentID: loser.id).decision?.packagePayment == .needsPayment)
            #expect(try restored.attendanceReview(appointmentID: loser.id).headIDs == [decision.releaseID])
            #expect(try restored.soloPackageBalances()[fixture.clientID]?[fixture.package] == 0)
            let held = try #require(try restored.reviewVisitPayment(for: loser).first)
            #expect(held.paymentOnHold && !held.canRecordPurchase && held.settlement == nil)
            #expect(try variants(of: choice, in: restored).isEmpty)
            try restored.db.read { db in
                let payload = try #require(try String.fetchOne(db, sql: """
                    SELECT payload_json FROM \(PracticeDirectPrepaidChoiceWireEvidence.table) WHERE ledger_op_id = ?
                    """, arguments: [id]))
                #expect(payload.utf8.elementsEqual(extended.operation.payloadJSON.utf8))
                #expect(try PracticeLedgerSyncWire.stored(decision.releaseID, in: db)?.payload == expected.release.payload)
                for receipt in receipts {
                    #expect(try PracticeSoloPrepaidAttendanceWireEvidence.operation(for: receipt.operation.id, in: db) == receipt.operation)
                }
            }
        }
        #expect(throws: AttendanceError.outcomeNeedsReview) {
            try peer.previewAttendanceCorrection(appointmentID: loser.id, expectedHeads: [decision.releaseID], replacement: nil)
        }

        let missingRelation = try Self.changeBaseline(baseline, id: id) { body in
            var relations = try #require(body["relations"] as? [String: Any])
            relations.removeValue(forKey: PracticeDirectPrepaidChoiceWireEvidence.table)
            body["relations"] = relations
        }
        let changedClaim = try Self.changeBaseline(baseline, id: receipts[0].operation.id) { body in
            let table = PracticeSoloPrepaidAttendanceWireEvidence.table
            var relations = try #require(body["relations"] as? [String: Any])
            var rows = try #require(relations[table] as? [[String: Any]])
            let payload = try #require(rows[0]["payload_json"] as? String)
            rows[0]["payload_json"] = payload + " "
            relations[table] = rows
            body["relations"] = relations
        }
        let changedRelease = try Self.changeBaseline(baseline, id: decision.releaseID) { body in
            var release = try #require(body["record"] as? [String: Any])
            let payload = try #require(release["payload"] as? String)
            release["payload"] = payload + " "
            body["record"] = release
        }
        for damaged in [missingRelation, changedClaim, changedRelease] {
            let destination = try PracticeStore(inMemoryWith: .gmt, now: WireTests.clock)
            #expect(throws: (any Error).self) {
                try destination.importInitialSyncDownload(.init(binding: newBinding(for: damaged),
                                                                 baseline: damaged, laterOperations: []))
            }
            #expect(try destination.ledgerHistory().isEmpty)
            #expect(try destination.syncInitializationStore.initializationState(for: binding.account).acceptedBinding == nil)
        }
    }

    private static func jsonObject(_ bytes: Data) throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: bytes) as? [String: Any])
    }

    private static func changeBaseline(_ baseline: PracticeSyncBaseline, id: UUID,
                                       change: (inout [String: Any]) throws -> Void) throws -> PracticeSyncBaseline {
        try PracticeSyncBaseline(operations: baseline.operations.map { operation in
            guard operation.id == id else { return operation }
            var body = try jsonObject(Data(operation.payloadJSON.utf8))
            try change(&body)
            let encoded = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys, .withoutEscapingSlashes])
            return .init(id: id, recordType: operation.recordType, payloadJSON: String(decoding: encoded, as: UTF8.self))
        })
    }

    @Test func mixedOrChangedPaidReceiptsCannotAuthorizeAChoice() throws {
        let fixture = try Fixture()
        let inputs = try competingClaims(2, fixture: fixture)
        let binding = fixture.binding
        let mixed = try fixture.openPeer(), changedPeer = try fixture.openPeer()
        let first = inputs.receipts[0], second = inputs.receipts[1]
        let visit = inputs.visits[0]
        for peer in [mixed, changedPeer] {
            try peer.applyReceivedPracticeSyncOperations(inputs.bookings, for: binding)
            #expect(try peer.applyReceivedFirstSoloPrepaidAttendanceSyncOperations([first], for: binding) == 1)
        }
        let legacy = PracticeLedgerSyncWire.envelope(try PracticeSoloPrepaidAttendanceSyncWire.decode(second).ledger, for: binding)
        try mixed.applyReceivedLegacyLedgerSyncOperations([legacy], for: binding)
        #expect(try mixed.attendanceReview(appointmentID: visit.id).hasLedgerConflict)
        #expect(try mixed.reviewDirectPrepaidConflict(for: visit.id, binding: binding) == nil)

        #expect(try changedPeer.applyReceivedFirstSoloPrepaidAttendanceSyncOperations([second], for: binding) == 1)
        let review = try #require(try changedPeer.reviewDirectPrepaidConflict(for: visit.id, binding: binding))
        let before = try changedPeer.ledgerHistory()
        try changedPeer.db.write { try $0.execute(sql: "UPDATE practice_sync_state SET direct_prepaid_baseline_membership = NULL") }
        #expect(throws: AttendanceError.outcomeChanged) {
            try changedPeer.settleDirectPrepaidConflict(review, keeping: visit.id, id: UUID())
        }
        try changedPeer.db.write { try PracticeDirectPrepaidBaselineMembership.record(fixture.baseline, for: binding, in: $0) }
        #expect(try changedPeer.reviewDirectPrepaidConflict(for: visit.id, binding: binding) == review)
        let variant = changed(second, payload: second.operation.payloadJSON + "\n")
        #expect(try changedPeer.applyReceivedFirstSoloPrepaidAttendanceSyncOperations([variant], for: binding) == 0)
        #expect(try changedPeer.reviewDirectPrepaidConflict(for: visit.id, binding: binding) == nil)
        #expect(throws: PracticeSyncError.operationIdentityCollision) {
            try changedPeer.settleDirectPrepaidConflict(review, keeping: visit.id, id: UUID())
        }
        let retained = try variants(of: second, in: changedPeer)
        #expect(retained.count == 2 && retained.contains(second) && retained.contains(variant))
        #expect(try changedPeer.ledgerHistory() == before)
    }

    private func claim(for visit: Appointment, on author: PracticeStore, booking: PracticeSyncStoredOperation,
                       fixture: Fixture) throws -> PracticeSyncStoredOperation {
        let id = UUID()
        try author.recordAttendance(.init(.attended), appointmentID: visit.id, id: id)
        return try fixture.envelope(id, fixture.raw(id, in: author).payload, booking: booking)
    }

    private func competingClaims(_ count: Int, fixture: Fixture) throws
        -> (visits: [Appointment], bookings: [PracticeSyncStoredOperation], receipts: [PracticeSyncStoredOperation]) {
        let visits = try (0..<count).map {
            try fixture.author.book(clientID: fixture.clientID, at: WireTests.time(540 + $0 * 90))
        }
        let bookings = try fixture.author.pendingBookingSyncOperations(for: fixture.binding)
        let creates = Dictionary(uniqueKeysWithValues: try bookings.map { (try PracticeBookingSyncWire.booking($0).appointmentID, $0) })
        let receipts = try visits.enumerated().map { index, visit in
            let author = index == 0 ? fixture.author : try fixture.openPeer()
            try author.applyReceivedPracticeSyncOperations(bookings, for: fixture.binding)
            return try claim(for: visit, on: author, booking: #require(creates[visit.id]), fixture: fixture)
        }
        return (visits, bookings, receipts)
    }

    private func assertOrdinaryCorrectionIsHeld(visit: Appointment, receipt: PracticeSyncStoredOperation,
                                                in store: PracticeStore) throws {
        let heads = Set([receipt.operation.id])
        #expect(try store.previewAttendanceCorrections(for: visit, replacements: [nil]).isEmpty)
        #expect(throws: AttendanceError.outcomeNeedsReview) {
            try store.previewAttendanceCorrection(appointmentID: visit.id, expectedHeads: heads, replacement: nil)
        }
        #expect(throws: AttendanceError.outcomeNeedsReview) {
            try store.correctAttendance(appointmentID: visit.id, expectedHeads: heads, replacement: nil, note: "Fake correction")
        }
    }

    private func variants(of receipt: PracticeSyncStoredOperation, in store: PracticeStore) throws -> [PracticeSyncStoredOperation] {
        try store.db.read { try PracticeBookingSync.variants(for: receipt.operation.id, in: $0) }
    }

    private func changed(_ receipt: PracticeSyncStoredOperation, payload: String) -> PracticeSyncStoredOperation {
        .init(operation: .init(id: receipt.operation.id, recordType: receipt.operation.recordType, payloadJSON: payload),
              address: receipt.address, isBaseline: receipt.isBaseline)
    }

    private static func directory() -> URL {
        FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    }
}
