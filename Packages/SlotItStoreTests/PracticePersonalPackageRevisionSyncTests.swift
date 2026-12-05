import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
import Testing

@Suite struct PracticePersonalPackageRevisionSyncTests {
    @Test func reorderedVoidAndCorrectionKeepTheirExactPayloads() throws {
        let fixture = try Fixture()
        let purchase = try fixture.recordPurchase()
        try fixture.source.acknowledgeLedgerSyncReceipts([purchase], for: fixture.binding)
        let original = try fixture.source.packagePurchaseVersion(id: purchase.operation.id)
        let correctionID = UUID()
        let corrected = try fixture.corrected(sessions: 3)
        let edited = try fixture.source.revisePackagePurchase(id: purchase.operation.id, to: corrected, ifCurrent: original,
                                                             operationID: correctionID)
        let correction = try fixture.pending(correctionID, in: fixture.source)
        let voidID = UUID()
        let removed = try fixture.source.revisePackagePurchase(id: purchase.operation.id, to: nil, ifCurrent: edited, operationID: voidID)
        let void = try fixture.pending(voidID, in: fixture.source)
        let extendedVoid = fixture.payload(String(void.operation.payloadJSON.dropLast()) +
            ",\"future\":1234567890123456789.123456789}", for: void)

        try fixture.peer.applyReceivedLegacyLedgerSyncOperations([extendedVoid, extendedVoid], for: fixture.binding)
        #expect(try fixture.variants(voidID, in: fixture.peer) == [extendedVoid])
        #expect(try fixture.peer.ledgerHistory().isEmpty)
        try fixture.peer.applyReceivedLegacyLedgerSyncOperations([purchase], for: fixture.binding)
        #expect(try fixture.peer.packagePurchaseVersion(id: purchase.operation.id) == original)
        try fixture.peer.applyReceivedLegacyLedgerSyncOperations([correction, extendedVoid, correction], for: fixture.binding)
        #expect(try fixture.peer.packagePurchaseVersion(id: purchase.operation.id) == removed)
        #expect(try fixture.peer.soloPackages(clientID: fixture.buyer.id).balances.isEmpty)
        #expect(try fixture.peer.previewPendingLedgerSyncOperations(for: fixture.binding).isEmpty)
        let stored = try #require(try fixture.peer.db.read { try PracticeLedgerSyncWire.stored(voidID, in: $0) })
        #expect(stored.payload == Data(extendedVoid.operation.payloadJSON.utf8))
        #expect(try fixture.variants(correctionID, in: fixture.peer) == [correction])
        #expect(throws: PracticeSyncError.operationIdentityCollision) {
            try fixture.source.acknowledgeLedgerSyncReceipts([correction, extendedVoid], for: fixture.binding)
        }
        #expect(try fixture.pending(correctionID, in: fixture.source) == correction)
        try fixture.source.acknowledgeLedgerSyncReceipts([correction, void, correction], for: fixture.binding)
        #expect(try fixture.source.pendingLedgerSyncOperations(for: fixture.binding).isEmpty)
    }

    @Test func bothPeersHoldCompetingEditsAndRefuseAStaleSettlement() throws {
        let fixture = try Fixture()
        let purchase = try fixture.recordPurchase()
        let root = purchase.operation.id
        try fixture.source.acknowledgeLedgerSyncReceipts([purchase], for: fixture.binding)
        try fixture.peer.applyReceivedLegacyLedgerSyncOperations([purchase], for: fixture.binding)
        let original = try fixture.source.packagePurchaseVersion(id: root)
        let editID = UUID()
        let voidID = UUID()
        let corrected = try fixture.corrected(sessions: 3)
        let stale = try fixture.source.revisePackagePurchase(id: root, to: corrected, ifCurrent: original, operationID: editID)
        _ = try fixture.peer.revisePackagePurchase(id: root, to: nil, ifCurrent: original, operationID: voidID)
        let first = try fixture.pending(editID, in: fixture.source)
        let second = try fixture.pending(voidID, in: fixture.peer)
        try fixture.source.applyReceivedLegacyLedgerSyncOperations([second, second], for: fixture.binding)
        try fixture.peer.applyReceivedLegacyLedgerSyncOperations([first, first], for: fixture.binding)
        let held = try fixture.source.packagePurchaseVersion(id: root)
        #expect(held.purchase == original.purchase)
        #expect(held.headIDs == [editID, voidID] && held.needsReview)
        #expect(try fixture.peer.packagePurchaseVersion(id: root) == held)
        #expect(try fixture.source.soloPackages(clientID: fixture.buyer.id).balances == [fixture.package: 4])
        #expect(try fixture.peer.soloPackages(clientID: fixture.buyer.id).balances == [fixture.package: 4])
        #expect(throws: GroupPurchaseEditError.changed) {
            try fixture.source.revisePackagePurchase(id: root, to: nil, ifCurrent: stale)
        }
        let resolvedID = UUID()
        let resolved = try fixture.source.revisePackagePurchase(id: root, to: corrected, ifCurrent: held, operationID: resolvedID)
        let settlement = try fixture.pending(resolvedID, in: fixture.source)
        try fixture.peer.applyReceivedLegacyLedgerSyncOperations([settlement], for: fixture.binding)
        #expect(try fixture.peer.packagePurchaseVersion(id: root) == resolved)
        #expect(try fixture.peer.soloPackages(clientID: fixture.buyer.id).balances == [fixture.package: 3])
    }

    @Test func aVoidReceivedAroundAttendancePreservesTheSettledDebit() throws {
        let fixture = try Fixture()
        let purchase = try fixture.recordPurchase()
        let root = purchase.operation.id
        try fixture.source.acknowledgeLedgerSyncReceipts([purchase], for: fixture.binding)
        try fixture.peer.applyReceivedLegacyLedgerSyncOperations([purchase], for: fixture.binding)
        let original = try fixture.source.packagePurchaseVersion(id: root)
        let voidID = UUID()
        _ = try fixture.source.revisePackagePurchase(id: root, to: nil, ifCurrent: original, operationID: voidID)
        let void = try fixture.pending(voidID, in: fixture.source)

        let time = try AppointmentTime(civilDate: fixture.date, minuteOfDay: 540, zone: .gmt, duration: 60)
        let visit = try fixture.peer.book(clientID: fixture.buyer.id, at: time)
        let debitID = UUID()
        try fixture.peer.recordAttendance(.init(.attended), appointmentID: visit.id, id: debitID)
        let debit = try #require(try fixture.peer.previewPendingLedgerSyncOperations(for: fixture.binding)
            .first { $0.operation.id == debitID })
        try fixture.peer.applyReceivedLegacyLedgerSyncOperations([void], for: fixture.binding)
        try fixture.source.applyReceivedPracticeSyncOperations(fixture.peer.pendingBookingSyncOperations(for: fixture.binding),
                                                            for: fixture.binding)
        try fixture.source.applyReceivedLegacyLedgerSyncOperations([debit, debit], for: fixture.binding)
        for store in [fixture.source, fixture.peer] {
            let held = try store.packagePurchaseVersion(id: root)
            #expect(held.purchase == original.purchase && held.needsReview)
            #expect(held.headIDs == [voidID])
            #expect(try store.attendanceReview(appointmentID: visit.id).decision?.packagePayment?.purchaseID == root)
            #expect(try store.soloPackages(clientID: fixture.buyer.id).balances == [fixture.package: 3])
        }
    }

    @Test func aReviewableUnsentReceiptCanBeRepairedLocallyWhileDeliveryStaysHeld() throws {
        let fixture = try Fixture()
        let pending = try fixture.recordPurchase()
        let root = pending.operation.id
        let corrected = try fixture.corrected(sessions: 3)
        let first = LedgerEntry(clientID: fixture.buyer.id, recordedAt: Fixture.now(),
            fact: .reviseGroupPurchase(.init(purchaseID: root, predecessors: [root], purchase: corrected)))
        let second = LedgerEntry(clientID: fixture.buyer.id, recordedAt: Fixture.now(),
            fact: .reviseGroupPurchase(.init(purchaseID: root, predecessors: [root], purchase: nil)))
        try fixture.source.replayLedgerEntries([first, second])
        let review = try fixture.source.packagePurchaseVersion(id: root)
        #expect(review.needsReview && review.headIDs == [first.id, second.id])
        let repairID = UUID()
        let repaired = try fixture.source.revisePackagePurchase(id: root, to: corrected, ifCurrent: review, operationID: repairID)
        #expect(repaired.purchase == corrected && !repaired.needsReview)
        #expect(try fixture.source.soloPackages(clientID: fixture.buyer.id).balances == [fixture.package: 3])
        #expect(try fixture.source.pendingLedgerSyncOperations(for: fixture.binding).isEmpty)
        #expect(try fixture.variants(repairID, in: fixture.source).isEmpty)
        try fixture.source.acknowledgeLedgerSyncReceipts([pending], for: fixture.binding)
        let raw = try fixture.source.previewPendingLedgerSyncOperations(for: fixture.binding)
        #expect(Set(raw.map(\.operation.id)).isSuperset(of: [root, repairID]))
        #expect(try fixture.source.revisePackagePurchase(id: root, to: corrected, ifCurrent: review, operationID: repairID) == repaired)
    }

    @Test func aReceivedVoidPreservesBothSidesOfAnExistingTransfer() throws {
        let fixture = try Fixture()
        let purchase = try fixture.recordPurchase()
        let root = purchase.operation.id
        try fixture.source.acknowledgeLedgerSyncReceipts([purchase], for: fixture.binding)
        try fixture.peer.applyReceivedLegacyLedgerSyncOperations([purchase], for: fixture.binding)
        let original = try fixture.source.packagePurchaseVersion(id: root)
        let voidID = UUID()
        _ = try fixture.source.revisePackagePurchase(id: root, to: nil, ifCurrent: original, operationID: voidID)
        let void = try fixture.pending(voidID, in: fixture.source)

        let transferID = UUID()
        try fixture.peer.movePackageCredit(from: .personal(fixture.buyer.id), to: fixture.recipient.id, package: fixture.package,
                                            sessions: 2, expectedBalance: 4, id: transferID)
        try fixture.peer.applyReceivedLegacyLedgerSyncOperations([void], for: fixture.binding)
        let held = try fixture.peer.packagePurchaseVersion(id: root)
        #expect(held.purchase == original.purchase && held.needsReview)
        #expect(try fixture.peer.soloPackages(clientID: fixture.buyer.id).balances == [fixture.package: 2])
        #expect(try fixture.peer.soloPackages(clientID: fixture.recipient.id).balances == [fixture.package: 2])
        let senderHistory = try fixture.peer.sessionLog(for: fixture.buyer.id).first { $0.id == .transaction(transferID) }
        let recipientHistory = try fixture.peer.sessionLog(for: fixture.recipient.id).first { $0.id == .transaction(transferID) }
        #expect(senderHistory != nil && senderHistory == recipientHistory)
        #expect(try fixture.peer.pendingLedgerSyncOperations(for: fixture.binding).map(\.operation.id) == [transferID])
    }

    @Test func aTransferWaitsForTheCorrectionThatFundedIt() throws {
        let fixture = try Fixture()
        let purchase = try fixture.recordPurchase()
        let root = purchase.operation.id
        try fixture.source.acknowledgeLedgerSyncReceipts([purchase], for: fixture.binding)
        let original = try fixture.source.packagePurchaseVersion(id: root)
        let id = UUID()
        let increased = try fixture.corrected(sessions: 6)
        _ = try fixture.source.revisePackagePurchase(id: root, to: increased, ifCurrent: original, operationID: id)
        let revision = try fixture.pending(id, in: fixture.source)
        let transferID = UUID()
        try fixture.source.movePackageCredit(from: .personal(fixture.buyer.id), to: fixture.recipient.id, package: fixture.package,
                                             sessions: 6, expectedBalance: 6, id: transferID)
        #expect(try fixture.source.soloPackages(clientID: fixture.buyer.id).balances == [fixture.package: 0])
        #expect(try fixture.source.soloPackages(clientID: fixture.recipient.id).balances == [fixture.package: 6])
        let transfer = try fixture.pending(transferID, in: fixture.source)
        #expect(Set(try fixture.source.pendingLedgerSyncOperations(for: fixture.binding).map(\.operation.id)) == [id, transferID])
        try fixture.peer.applyReceivedLegacyLedgerSyncOperations([purchase, transfer], for: fixture.binding)
        #expect(try fixture.peer.soloPackages(clientID: fixture.buyer.id).balances == [fixture.package: 4])
        #expect(try fixture.peer.ledgerHistory().allSatisfy { $0.id != transferID })
        try fixture.peer.applyReceivedLegacyLedgerSyncOperations([revision], for: fixture.binding)
        #expect(try fixture.peer.soloPackages(clientID: fixture.recipient.id).balances == [fixture.package: 6])
        try fixture.source.acknowledgeLedgerSyncReceipts([revision], for: fixture.binding)
        #expect(try fixture.source.pendingLedgerSyncOperations(for: fixture.binding) == [transfer])
        #expect(try fixture.variants(id, in: fixture.source) == [revision])
    }

    @Test func revisionEnrollmentFailureRollsBackAndReusesTheOperationID() throws {
        let fixture = try Fixture()
        let purchase = try fixture.recordPurchase()
        let root = purchase.operation.id
        try fixture.source.acknowledgeLedgerSyncReceipts([purchase], for: fixture.binding)
        let original = try fixture.source.packagePurchaseVersion(id: root)
        let id = UUID()
        try fixture.source.db.write { db in
            try db.execute(sql: """
                CREATE TRIGGER interrupt_revision_enrollment BEFORE INSERT ON practice_sync_ledger_outbox
                BEGIN SELECT RAISE(ABORT, 'test interruption'); END
                """)
        }
        #expect(throws: DatabaseError.self) {
            try fixture.source.revisePackagePurchase(id: root, to: nil, ifCurrent: original, operationID: id)
        }
        #expect(try fixture.source.packagePurchaseVersion(id: root) == original)
        #expect(try fixture.variants(id, in: fixture.source).isEmpty)
        try fixture.source.db.write { try $0.execute(sql: "DROP TRIGGER interrupt_revision_enrollment") }
        let removed = try fixture.source.revisePackagePurchase(id: root, to: nil, ifCurrent: original, operationID: id)
        #expect(try fixture.source.revisePackagePurchase(id: root, to: nil, ifCurrent: original, operationID: id) == removed)
        let saved = try fixture.pending(id, in: fixture.source)
        #expect(saved.operation.recordType == PracticeLedgerSyncWire.personalPurchaseRevisionType)
        #expect(try fixture.variants(id, in: fixture.source) == [saved])
    }

    @Test func aShapeMatchingUnprovenRootKeepsTheExactRevisionStaged() throws {
        let fixture = try Fixture()
        let purchase = try fixture.recordPurchase()
        let root = purchase.operation.id
        try fixture.peer.replayLedgerEntries([PracticeLedgerSyncWire.decode(purchase).entry])
        try fixture.source.acknowledgeLedgerSyncReceipts([purchase], for: fixture.binding)
        let original = try fixture.source.packagePurchaseVersion(id: root)
        let voidID = UUID()
        _ = try fixture.source.revisePackagePurchase(id: root, to: nil, ifCurrent: original, operationID: voidID)
        let void = try fixture.pending(voidID, in: fixture.source)
        try fixture.peer.applyReceivedLegacyLedgerSyncOperations([void, void], for: fixture.binding)
        #expect(try fixture.variants(voidID, in: fixture.peer) == [void])
        #expect(try fixture.peer.packagePurchaseVersion(id: root) == original)
        #expect(try fixture.peer.soloPackages(clientID: fixture.buyer.id).balances == [fixture.package: 4])

        let local = UUID()
        let removed = try fixture.peer.revisePackagePurchase(id: root, to: nil, ifCurrent: original, operationID: local)
        #expect(removed.purchase == nil && !removed.needsReview)
        #expect(try fixture.peer.pendingLedgerSyncOperations(for: fixture.binding).isEmpty)
        #expect(try fixture.variants(local, in: fixture.peer).isEmpty)
    }

    private struct Fixture {
        let date = "2026-11-25"
        let package = GroupPackage(duration: 60, people: 1)
        let plan = SessionPricing.Plan(name: "Original Example", prices: [.init(duration: 60, people: 1, cents: 8_800)])
        let buyer: Client
        let recipient: Client
        let binding: PracticeSyncBinding
        let source: PracticeStore
        let peer: PracticeStore

        init() throws {
            let seed = try PracticeStore(inMemoryWith: .gmt, now: Self.now)
            buyer = try seed.addClient(name: "Jamie Example")
            recipient = try seed.addClient(name: "Robin Example")
            let capture = try seed.captureInitialSyncSource()
            let account = PracticeSyncAccount(containerIdentifier: "iCloud.dev.slotit.Test", environment: .development,
                                              userRecordName: "FakeReceiptRevisionOwner")
            binding = .init(account: account, practiceID: capture.practiceID,
                            generation: .init(number: 1, zone: .init(ownerName: account.userRecordName), baseline: capture.baseline))
            source = try PracticeStore(inMemoryWith: .gmt, now: Self.now)
            peer = try PracticeStore(inMemoryWith: .gmt, now: Self.now)
            for store in [source, peer] {
                try store.importInitialSyncDownload(.init(binding: binding, baseline: capture.baseline, laterOperations: []))
            }
            try source.saveSessionPricing(.init(durations: [60], plans: [plan]), expectedRevisionID: nil)
        }

        static func now() -> Date { Date(timeIntervalSince1970: 1_796_300_000) }

        func corrected(sessions: Int) throws -> GroupPackagePurchase {
            let offer = try source.packagePurchaseOffer(for: .personal(buyer.id))
            return try #require(offer.quote(package, sessions: sessions, date: date, planID: plan.id))
        }

        func recordPurchase() throws -> PracticeSyncStoredOperation {
            let id = UUID()
            #expect(try source.recordPackagePurchase(corrected(sessions: 4), for: .personal(buyer.id), id: id) == .recorded)
            return try pending(id, in: source)
        }

        func pending(_ id: UUID, in store: PracticeStore) throws -> PracticeSyncStoredOperation {
            try #require(try store.pendingLedgerSyncOperations(for: binding).first { $0.operation.id == id })
        }

        func variants(_ id: UUID, in store: PracticeStore) throws -> [PracticeSyncStoredOperation] {
            try store.db.read { try PracticeBookingSync.variants(for: id, in: $0) }
        }

        func payload(_ payload: String, for receipt: PracticeSyncStoredOperation) -> PracticeSyncStoredOperation {
            let operation = PracticeSyncOperation(id: receipt.operation.id, recordType: receipt.operation.recordType, payloadJSON: payload)
            return .init(operation: operation, address: receipt.address, isBaseline: false)
        }
    }
}
