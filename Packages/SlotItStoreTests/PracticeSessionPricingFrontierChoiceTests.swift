import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
import Testing

@Suite struct PracticeSessionPricingFrontierChoiceTests {
    @Test(arguments: [false, true])
    func canSettleEitherOppositeOrEqualChoicesAndSendTheNextLinearEdit(equal: Bool) throws {
        let fixture = try Fixture()
        let pair = try fixture.exchangeChoices(keepingSameVersion: equal)
        let binding = fixture.binding
        let author = equal ? fixture.phone : fixture.mac
        let heads = Set(pair.map(\.operation.id))
        #expect(try fixture.mac.canResolveSessionPricingConflict(expectedHeads: heads, for: binding))
        #expect(try fixture.phone.canResolveSessionPricingConflict(expectedHeads: heads, for: binding))
        #expect(pair.allSatisfy { $0.operation.recordType == PracticeSessionPricingChoiceSync.recordType })

        let kept = try PracticeSessionPricingChoiceSync.decode(pair[1])
        let id = try #require(UUID(uuidString: "00000000-0000-0000-0000-000000000010"))
        let selected = try author.resolveSessionPricingConflict(keeping: kept.id, expectedHeads: heads, for: binding, id: id)
        #expect(selected.settings == kept.settings)
        #expect(try author.resolveSessionPricingConflict(keeping: kept.id, expectedHeads: heads, for: binding, id: id) == selected)
        let frontier = try #require(try author.pendingSessionPricingChoiceSyncOperations(for: binding).first)
        #expect(frontier.operation.recordType == PracticeSessionPricingChoiceSync.frontierRecordType)
        #expect(try PracticeSessionPricingChoiceSync.decode(frontier).heads == heads)

        let revised = fixture.pricing(cents: 11_000)
        let next = try author.editSessionPricing(revised, expectedRevisionID: id, sessionPricingSyncBinding: binding).after
        #expect(try author.pendingSessionPricingSyncOperations(for: binding).isEmpty)
        try author.acknowledgeSessionPricingChoiceSyncOperations([frontier], for: binding)
        let linear = try #require(try author.pendingSessionPricingSyncOperations(for: binding).first)
        #expect(linear.operation.id == next.revisionID)

        let copy = try fixture.newCopy()
        #expect(try copy.applyReceivedSessionPricingChoiceSyncOperations([frontier, frontier], for: binding) == 0)
        #expect(try copy.applyReceivedSessionPricingSyncOperations([linear], for: binding) == 0)
        #expect(try fixture.headIDs(copy) == [fixture.root])
        try copy.applyReceivedSessionPricingSyncOperations([fixture.right, fixture.left], for: binding)
        #expect(try copy.applyReceivedSessionPricingChoiceSyncOperations(Array(pair.reversed()), for: binding) == 3)
        #expect(try copy.sessionPricing().settings == kept.settings)
        #expect(try copy.sessionPricing().settings.plans.map(\.id) == kept.settings.plans.map(\.id))
        #expect(try copy.applyReceivedSessionPricingSyncOperations([], for: binding) == 1)
        #expect(try copy.applyReceivedSessionPricingChoiceSyncOperations([frontier], for: binding) == 0)
        #expect(try copy.sessionPricing().settings == revised)
        #expect(try fixture.headIDs(copy) == [linear.operation.id])
    }

    @Test func identicalOrdinaryPricingFromBothDevicesCanBecomeOneHead() throws {
        let fixture = try Fixture(equalOriginalPricing: true)
        let binding = fixture.binding
        try fixture.exchangeOriginals()
        let settings = try fixture.mac.sessionPricing().settings
        #expect(try fixture.mac.canResolveSessionPricingConflict(expectedHeads: fixture.originalHeads, for: binding))
        let result = try fixture.mac.resolveSessionPricingConflict(keeping: fixture.right.operation.id,
            expectedHeads: fixture.originalHeads, for: binding)
        let receipt = try #require(try fixture.mac.pendingSessionPricingChoiceSyncOperations(for: binding).first)
        #expect(receipt.operation.recordType == PracticeSessionPricingChoiceSync.frontierRecordType)
        #expect(result.settings == settings)
        #expect(try fixture.phone.applyReceivedSessionPricingChoiceSyncOperations([receipt], for: binding) == 1)
        #expect(try fixture.headIDs(fixture.phone) == [receipt.operation.id])
    }

    @Test func aKnownThirdHeadRejectsTheOldReviewAndCanJoinTheWholeFrontier() throws {
        let fixture = try Fixture()
        let binding = fixture.binding
        try fixture.exchangeOriginals()
        let previous = fixture.originalHeads
        let additional = try fixture.newCopy()
        let thirdPricing = fixture.pricing(cents: 12_000)
        _ = try additional.editSessionPricing(thirdPricing, expectedRevisionID: fixture.root, sessionPricingSyncBinding: binding)
        let third = try #require(try additional.pendingSessionPricingSyncOperations(for: binding).first)
        try fixture.mac.applyReceivedSessionPricingSyncOperations([third], for: binding)

        #expect(throws: SessionPricingError.settingsChanged) {
            try fixture.mac.resolveSessionPricingConflict(keeping: fixture.left.operation.id, expectedHeads: previous, for: binding)
        }
        let expected = previous.union([third.operation.id])
        #expect(try fixture.mac.canResolveSessionPricingConflict(expectedHeads: expected, for: binding))
        let kept = try fixture.mac.resolveSessionPricingConflict(keeping: third.operation.id, expectedHeads: expected, for: binding)
        #expect(kept.settings == thirdPricing)
        let receipt = try #require(try fixture.mac.pendingSessionPricingChoiceSyncOperations(for: binding).first)
        #expect(receipt.operation.recordType == PracticeSessionPricingChoiceSync.frontierRecordType)
        let record = try PracticeSessionPricingChoiceSync.decode(receipt)
        #expect(record.heads == expected)
        #expect(try fixture.mac.db.read { try PracticeSessionPricingChoiceSync.matchesHistoricalOriginals(record, in: $0) })

        #expect(try fixture.phone.applyReceivedSessionPricingChoiceSyncOperations([receipt], for: binding) == 0)
        try fixture.phone.applyReceivedSessionPricingSyncOperations([third], for: binding)
        #expect(try fixture.phone.applyReceivedSessionPricingChoiceSyncOperations([], for: binding) == 1)
        #expect(try fixture.phone.sessionPricing().settings == thirdPricing)
    }

    @Test func aChangedParentWrapperCannotSatisfyTheExactFrontierDigest() throws {
        let fixture = try Fixture()
        let binding = fixture.binding
        let pair = try fixture.exchangeChoices(keepingSameVersion: false)
        let keep = pair[0].operation.id
        let heads = Set(pair.map(\.operation.id))
        try fixture.mac.resolveSessionPricingConflict(keeping: keep, expectedHeads: heads, for: binding)
        let frontier = try #require(try fixture.mac.pendingSessionPricingChoiceSyncOperations(for: binding).first)
        let record = try PracticeSessionPricingChoiceSync.decode(frontier)
        let original = pair[0]
        let changed = PracticeSyncStoredOperation(operation: .init(id: keep, recordType: original.operation.recordType,
            payloadJSON: String(original.operation.payloadJSON.dropLast()) + ",\"future\":1.125}"),
            address: original.address, isBaseline: false)
        #expect(try PracticeSessionPricingChoiceSync.decode(original).payload ==
                PracticeSessionPricingChoiceSync.decode(changed).payload)
        let copy = try fixture.newCopy()
        try copy.applyReceivedSessionPricingSyncOperations([fixture.left, fixture.right], for: binding)
        #expect(try copy.applyReceivedSessionPricingChoiceSyncOperations([frontier, changed, pair[1]], for: binding) == 2)
        #expect(try fixture.headIDs(copy) == heads)
        try copy.db.read { db in
            let archived = try [changed, pair[1]].map { try PracticeSessionPricingChoiceSync.decode($0) }
            let byID = Dictionary(uniqueKeysWithValues: archived.map { ($0.id, $0) })
            #expect(try !PracticeSessionPricingChoiceSync.matchesHistoricalOriginals(record, choicesByID: byID, in: db))
            #expect(try PracticeSessionPricingChoiceSync.hasHeldReceipts(for: binding, in: db))
        }
        #expect(try copy.applyReceivedSessionPricingChoiceSyncOperations([original], for: binding) == 0)
        #expect(try copy.db.read { try PracticeBookingSync.isQuarantined(keep, in: $0) })
    }

    private struct Fixture {
        let mac: PracticeStore
        let phone: PracticeStore
        let binding: PracticeSyncBinding
        let baseline: PracticeSyncBaseline
        let root: UUID
        let left: PracticeSyncStoredOperation
        let right: PracticeSyncStoredOperation
        let plan: SessionPricing.Plan

        static func now() -> Date { Date(timeIntervalSince1970: 1_796_320_000) }

        init(equalOriginalPricing: Bool = false) throws {
            let source = try PracticeStore(inMemoryWith: .gmt, now: Self.now)
            plan = .init(name: "Example Prices", prices: [.init(duration: 60, people: 1, cents: 8_000)])
            root = try source.saveSessionPricing(.init(durations: [60], plans: [plan]), expectedRevisionID: nil)
            let captured = try source.captureInitialSyncSource()
            baseline = captured.baseline
            let account = PracticeSyncAccount(containerIdentifier: "iCloud.dev.slotit.Test", environment: .development,
                                              userRecordName: "FakeOwner")
            let generation = PracticeSyncGeneration(number: 1, zone: .init(ownerName: account.userRecordName), baseline: baseline)
            binding = PracticeSyncBinding(account: account, practiceID: captured.practiceID, generation: generation)
            let download = PracticeSyncDownload(binding: binding, baseline: baseline, laterOperations: [])
            mac = try PracticeStore(inMemoryWith: .gmt, now: Self.now)
            phone = try PracticeStore(inMemoryWith: .gmt, now: Self.now)
            try mac.importInitialSyncDownload(download)
            try phone.importInitialSyncDownload(download)
            let alternate = SessionPricing.Plan(name: "Example Alternate", prices: [.init(duration: 60, people: 1, cents: 7_000)])
            let leftSettings = SessionPricing(durations: [60], plans: [plan, alternate], defaultPlanID: alternate.id)
            let rightSettings = equalOriginalPricing ? leftSettings :
                SessionPricing(durations: [60], plans: [alternate, plan], defaultPlanID: plan.id)
            _ = try mac.editSessionPricing(leftSettings, expectedRevisionID: root, sessionPricingSyncBinding: binding)
            _ = try phone.editSessionPricing(rightSettings, expectedRevisionID: root, sessionPricingSyncBinding: binding)
            left = try #require(try mac.pendingSessionPricingSyncOperations(for: binding).first)
            right = try #require(try phone.pendingSessionPricingSyncOperations(for: binding).first)
        }

        var originalHeads: Set<UUID> { [left.operation.id, right.operation.id] }

        func exchangeOriginals() throws {
            try mac.applyReceivedSessionPricingSyncOperations([right], for: binding)
            try phone.applyReceivedSessionPricingSyncOperations([left], for: binding)
            try mac.acknowledgeSessionPricingSyncOperations([left], for: binding)
            try phone.acknowledgeSessionPricingSyncOperations([right], for: binding)
        }

        func exchangeChoices(keepingSameVersion: Bool) throws -> [PracticeSyncStoredOperation] {
            try exchangeOriginals()
            let leftID = try #require(UUID(uuidString: "00000000-0000-0000-0000-000000000020"))
            let rightID = try #require(UUID(uuidString: "00000000-0000-0000-0000-000000000030"))
            try mac.resolveSessionPricingConflict(keeping: left.operation.id, expectedHeads: originalHeads, for: binding, id: leftID)
            let picked = keepingSameVersion ? left.operation.id : right.operation.id
            try phone.resolveSessionPricingConflict(keeping: picked, expectedHeads: originalHeads, for: binding, id: rightID)
            let macChoice = try #require(try mac.pendingSessionPricingChoiceSyncOperations(for: binding).first)
            let phoneChoice = try #require(try phone.pendingSessionPricingChoiceSyncOperations(for: binding).first)
            try mac.applyReceivedSessionPricingChoiceSyncOperations([phoneChoice], for: binding)
            try phone.applyReceivedSessionPricingChoiceSyncOperations([macChoice], for: binding)
            try mac.acknowledgeSessionPricingChoiceSyncOperations([macChoice], for: binding)
            try phone.acknowledgeSessionPricingChoiceSyncOperations([phoneChoice], for: binding)
            return [macChoice, phoneChoice]
        }

        func pricing(cents: Int) -> SessionPricing {
            .init(durations: [60], plans: [.init(id: plan.id, name: plan.name, prices: [.init(duration: 60, people: 1, cents: cents)])])
        }

        func headIDs(_ store: PracticeStore) throws -> Set<UUID> {
            try store.db.read { Set(try store.ledgerSnapshot($0).billingHeads(for: .sessionPricing).map(\.id)) }
        }

        func newCopy() throws -> PracticeStore {
            let store = try PracticeStore(inMemoryWith: .gmt, now: Self.now)
            try store.importInitialSyncDownload(.init(binding: binding, baseline: baseline, laterOperations: []))
            return store
        }
    }
}
