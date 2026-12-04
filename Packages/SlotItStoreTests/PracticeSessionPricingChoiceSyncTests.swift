import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
import Testing

@Suite struct PracticeSessionPricingChoiceSyncTests {
    @Test(arguments: [true, false]) func choosingOneRevisionKeepsItsOrderAndWaitsForExactParents(keepLeft: Bool) throws {
        let fixture = try Fixture()
        let binding = fixture.binding
        let author = fixture.author
        try fixture.exchangeOriginals()
        let kept = keepLeft ? fixture.left : fixture.right
        let settings = keepLeft ? fixture.leftSettings : fixture.rightSettings
        let id = UUID()
        #expect(throws: AttendanceError.billingTermsNeedReview) {
            try author.resolveSessionPricingConflict(keeping: kept.operation.id, expectedHeads: fixture.heads, for: binding, id: id)
        }
        try fixture.acknowledgeOriginals()
        let choice = try author.resolveSessionPricingConflict(keeping: kept.operation.id, expectedHeads: fixture.heads, for: binding, id: id)
        #expect(choice.settings == settings && choice.revisionID == id)
        let queued = try author.pendingSessionPricingChoiceSyncOperations(for: binding)
        let receipt = try #require(queued.first)
        #expect(queued.count == 1)
        #expect(try author.resolveSessionPricingConflict(keeping: kept.operation.id, expectedHeads: fixture.heads,
                                                         for: binding, id: id) == choice)
        #expect(throws: SessionPricingError.settingsChanged) {
            try author.resolveSessionPricingConflict(keeping: kept.operation.id, expectedHeads: fixture.heads, for: binding)
        }
        let target = try fixture.newCopy()
        #expect(try target.applyReceivedSessionPricingChoiceSyncOperations([receipt, receipt], for: binding) == 0)
        #expect(try target.db.read { try PracticeSessionPricingChoiceSync.hasHeldReceipts(for: binding, in: $0) })
        try target.applyReceivedSessionPricingSyncOperations([fixture.right], for: binding)
        #expect(try target.applyReceivedSessionPricingChoiceSyncOperations([], for: binding) == 0)
        try target.applyReceivedSessionPricingSyncOperations([fixture.left], for: binding)
        #expect(try target.applyReceivedSessionPricingChoiceSyncOperations([], for: binding) == 1)
        #expect(try target.applyReceivedSessionPricingChoiceSyncOperations([receipt], for: binding) == 0)
        #expect(try target.sessionPricing().settings == settings)
        #expect(try target.sessionPricing().settings.plans.map(\.id) == settings.plans.map(\.id))
        #expect(try target.sessionPricing().revisionID == id)

        let record = try PracticeSessionPricingChoiceSync.decode(receipt)
        try target.db.read { db in
            let originalVariants = try PracticeBookingSync.variants(for: kept.operation.id, in: db)
            let choiceVariants = try PracticeBookingSync.variants(for: id, in: db)
            let installed = try PracticeLedgerSyncWire.stored(id, in: db)
            let hasUnportableEvidence = try PracticeSessionPricingChoiceSync.hasUnportableEvidence(in: db)
            #expect(originalVariants == [kept])
            #expect(choiceVariants == [receipt])
            #expect(installed?.payload == record.payload)
            #expect(hasUnportableEvidence)
        }
        try author.acknowledgeSessionPricingChoiceSyncOperations([receipt, receipt], for: binding)
        #expect(try author.pendingSessionPricingChoiceSyncOperations(for: binding).isEmpty)
    }

    @Test func bothAlreadySavedChoicesStayVisibleAfterTheOppositeChoiceArrives() throws {
        let fixture = try Fixture()
        let binding = fixture.binding
        try fixture.exchangeOriginals()
        try fixture.acknowledgeOriginals()
        let authorID = UUID()
        let peerID = UUID()
        try fixture.author.resolveSessionPricingConflict(keeping: fixture.left.operation.id, expectedHeads: fixture.heads,
                                                        for: binding, id: authorID)
        try fixture.peer.resolveSessionPricingConflict(keeping: fixture.right.operation.id, expectedHeads: fixture.heads,
                                                      for: binding, id: peerID)
        let left = try #require(try fixture.author.pendingSessionPricingChoiceSyncOperations(for: binding).first)
        let right = try #require(try fixture.peer.pendingSessionPricingChoiceSyncOperations(for: binding).first)
        #expect(try fixture.author.applyReceivedSessionPricingChoiceSyncOperations([right], for: binding) == 1)
        #expect(try fixture.peer.applyReceivedSessionPricingChoiceSyncOperations([left], for: binding) == 1)
        #expect(try fixture.author.pendingSessionPricingChoiceSyncOperations(for: binding) == [left])
        #expect(try fixture.peer.pendingSessionPricingChoiceSyncOperations(for: binding) == [right])
        for copy in [fixture.author, fixture.peer] {
            #expect(throws: AttendanceError.billingTermsNeedReview) { try copy.sessionPricing() }
            let heads = try copy.db.read { try copy.ledgerSnapshot($0).billingHeads(for: .sessionPricing).map(\.id) }
            #expect(Set(heads) == [authorID, peerID])
        }
    }

    @Test func exactChoiceCollisionKeepsBothEnvelopesAndRejectsTheChangedAcknowledgement() throws {
        let fixture = try Fixture()
        let binding = fixture.binding
        try fixture.exchangeOriginals()
        try fixture.acknowledgeOriginals()
        let id = UUID()
        try fixture.author.resolveSessionPricingConflict(keeping: fixture.left.operation.id, expectedHeads: fixture.heads,
                                                        for: binding, id: id)
        let original = try #require(try fixture.author.pendingSessionPricingChoiceSyncOperations(for: binding).first)
        let changed = PracticeSyncStoredOperation(operation: .init(id: id, recordType: original.operation.recordType,
            payloadJSON: String(original.operation.payloadJSON.dropLast()) + ",\"future\":1.125}"),
            address: original.address, isBaseline: false)
        #expect(throws: PracticeSyncError.operationIdentityCollision) {
            try fixture.author.acknowledgeSessionPricingChoiceSyncOperations([original, changed], for: binding)
        }
        #expect(try fixture.author.pendingSessionPricingChoiceSyncOperations(for: binding) == [original])
        #expect(try fixture.peer.applyReceivedSessionPricingChoiceSyncOperations([original, changed], for: binding) == 0)
        try fixture.peer.db.read { db in
            #expect(try PracticeBookingSync.isQuarantined(id, in: db))
            let variants = try PracticeBookingSync.variants(for: id, in: db)
            #expect(variants.count == 2 && variants.contains(original) && variants.contains(changed))
            #expect(try PracticeLedgerSyncWire.stored(id, in: db) == nil)
            #expect(try PracticeSessionPricingChoiceSync.hasUnportableEvidence(in: db))
        }
        #expect(throws: AttendanceError.billingTermsNeedReview) { try fixture.peer.sessionPricing() }
    }

    private struct Fixture {
        let author: PracticeStore
        let peer: PracticeStore
        let binding: PracticeSyncBinding
        let baseline: PracticeSyncBaseline
        let left: PracticeSyncStoredOperation
        let right: PracticeSyncStoredOperation
        let leftSettings: SessionPricing
        let rightSettings: SessionPricing

        init() throws {
            let source = try PracticeStore(inMemoryWith: .gmt, now: { Date(timeIntervalSince1970: 1_796_320_000) })
            let first = SessionPricing.Plan(name: "Example Standard", prices: [.init(duration: 60, people: 1, cents: 8_000)])
            let second = SessionPricing.Plan(name: "Example Early", prices: [.init(duration: 60, people: 1, cents: 6_000)])
            let root = try source.saveSessionPricing(.init(durations: [60], plans: [first]), expectedRevisionID: nil)
            leftSettings = .init(durations: [60], plans: [second, first], defaultPlanID: first.id, taxBasisPoints: 500)
            rightSettings = .init(durations: [60], plans: [first, second], defaultPlanID: second.id,
                                  taxBasisPoints: 1000, taxIncludedInPrice: false)
            let captured = try source.captureInitialSyncSource()
            baseline = captured.baseline
            let account = PracticeSyncAccount(containerIdentifier: "iCloud.dev.slotit.Test", environment: .development,
                                              userRecordName: "FakeOwner")
            let generation = PracticeSyncGeneration(number: 1, zone: .init(ownerName: account.userRecordName),
                                                    baseline: baseline)
            binding = PracticeSyncBinding(account: account, practiceID: captured.practiceID, generation: generation)
            let download = PracticeSyncDownload(binding: binding, baseline: baseline, laterOperations: [])
            author = try PracticeStore(inMemoryWith: .gmt, now: { Date(timeIntervalSince1970: 1_796_320_000) })
            peer = try PracticeStore(inMemoryWith: .gmt, now: { Date(timeIntervalSince1970: 1_796_320_000) })
            try author.importInitialSyncDownload(download)
            try peer.importInitialSyncDownload(download)
            _ = try author.editSessionPricing(leftSettings, expectedRevisionID: root, sessionPricingSyncBinding: binding)
            _ = try peer.editSessionPricing(rightSettings, expectedRevisionID: root, sessionPricingSyncBinding: binding)
            left = try #require(try author.pendingSessionPricingSyncOperations(for: binding).first)
            right = try #require(try peer.pendingSessionPricingSyncOperations(for: binding).first)
        }

        var heads: Set<UUID> { [left.operation.id, right.operation.id] }

        func exchangeOriginals() throws {
            try author.applyReceivedSessionPricingSyncOperations([right], for: binding)
            try peer.applyReceivedSessionPricingSyncOperations([left], for: binding)
        }

        func acknowledgeOriginals() throws {
            try author.acknowledgeSessionPricingSyncOperations([left], for: binding)
            try peer.acknowledgeSessionPricingSyncOperations([right], for: binding)
        }

        func newCopy() throws -> PracticeStore {
            let store = try PracticeStore(inMemoryWith: .gmt, now: { Date(timeIntervalSince1970: 1_796_320_000) })
            try store.importInitialSyncDownload(.init(binding: binding, baseline: baseline, laterOperations: []))
            return store
        }
    }
}
