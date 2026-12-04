import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
import Testing

@Suite struct PracticeSoloPrepaidAttendanceSyncInboxTests {
    private typealias WireTests = PracticeSoloPrepaidAttendanceSyncWireTests
    private typealias Fixture = WireTests.Fixture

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

        // The same raw ledger body enrolled as legacy is distinct transport evidence.
        let legacy = try #require(try fixture.author.previewPendingLedgerSyncOperations(for: fixture.binding)
            .first { $0.operation.id == first.operation.id })
        #expect(try fixture.author.applyReceivedFirstSoloPrepaidAttendanceSyncOperations([first], for: fixture.binding) == 0)
        let local = try variants(of: first, in: fixture.author)
        #expect(local.count == 2 && local.contains(first) && local.contains(legacy))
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
        #expect(try store.attendanceCorrectionMenus(for: [visit.id])[visit.id, default: []].isEmpty)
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
