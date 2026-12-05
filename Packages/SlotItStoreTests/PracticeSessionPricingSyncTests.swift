import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
import Testing

@Suite struct PracticeSessionPricingSyncTests {
    @Test func adoptsOnlyTheReviewedPendingRevisionOutsideTheAuthenticatedBaseline() async throws {
        let fixture = try Fixture()
        let source = fixture.author
        let binding = fixture.binding
        let price = fixture.pricing(cents: 8_800)
        let id = try source.saveSessionPricing(price, expectedRevisionID: nil)
        // Recreate a revision from before ordinary pricing saves enrolled automatically.
        try await source.db.write { try $0.execute(sql: "DELETE FROM practice_sync_received WHERE op_id = ?", arguments: [id]) }
        let reviewed = try source.previewPendingSessionPricingRevision(id, for: binding)
        #expect(try source.pendingSessionPricingSyncOperations(for: binding).isEmpty)

        #expect(throws: PracticeSyncError.invalidBaseline) {
            try source.adoptPendingSessionPricingRevision(reviewed, from: fixture.localDownload)
        }
        let verified = try await fixture.download()
        let altered = Self.withExtension(fixture.entry(reviewed)).operation
        #expect(throws: PracticeSyncError.sourceChanged) {
            try source.adoptPendingSessionPricingRevision(altered, from: verified)
        }
        let occupied = try await fixture.download(later: [fixture.entry(reviewed)])
        #expect(throws: PracticeSyncError.operationIdentityCollision) {
            try source.adoptPendingSessionPricingRevision(reviewed, from: occupied)
        }

        let receipt = try source.adoptPendingSessionPricingRevision(reviewed, from: verified)
        #expect(try source.adoptPendingSessionPricingRevision(reviewed, from: verified) == receipt)
        #expect(try source.pendingSessionPricingSyncOperations(for: binding) == [receipt])
        #expect(try source.pendingLedgerSyncOperations(for: binding).isEmpty)
        let changes = try source.pendingProfileSyncOperations(for: binding)
        #expect(changes.count == 1)

        let peer = fixture.peer
        let original = try peer.clientProfile(id: fixture.client.id)
        #expect(original.details.soloPricingPlanID == nil)
        try peer.applyReceivedPracticeSyncOperations(changes, for: binding, includesSessionPricing: true)
        #expect(try peer.clientProfile(id: fixture.client.id) == original)
        #expect(throws: PracticeSyncImportError.unsupportedStream(PracticeSessionPricingSync.recordType)) {
            try peer.applyReceivedPracticeSyncOperations([receipt], for: binding)
        }
        #expect(try peer.sessionPricing().revisionID == nil)
        try peer.applyReceivedPracticeSyncOperations([receipt, receipt], for: binding, includesSessionPricing: true)
        #expect(try peer.sessionPricing().settings == price)
        #expect(try peer.clientProfile(id: fixture.client.id).details.soloPricingPlanID == price.defaultPlanID)
        #expect(try peer.clientProfile(id: fixture.client.id).revisionID == changes.first?.operation.id)
    }

    @Test func pricingSaveAndUndoEnrollWithTheirLocalChanges() throws {
        let fixture = try Fixture()
        let source = fixture.author
        let binding = fixture.binding
        let price = fixture.pricing(cents: 8_800)
        let original = try source.clientProfile(id: fixture.client.id)
        try source.db.write { db in
            try db.execute(sql: """
                CREATE TRIGGER reject_price_assignment BEFORE INSERT ON client_profile_op
                WHEN NEW.predecessor_id IS NOT NULL
                BEGIN SELECT RAISE(ABORT, 'fake interrupted pricing save'); END;
                """)
        }
        #expect(throws: DatabaseError.self) {
            try source.editSessionPricing(price, expectedRevisionID: nil)
        }
        #expect(try source.sessionPricing().revisionID == nil)
        #expect(try source.clientProfile(id: fixture.client.id) == original)
        #expect(try source.pendingSessionPricingSyncOperations(for: binding).isEmpty)
        try source.db.write { try $0.execute(sql: "DROP TRIGGER reject_price_assignment") }

        let pair = try source.editSessionPricing(price, expectedRevisionID: nil)
        let root = try #require(try source.pendingSessionPricingSyncOperations(for: binding).first)
        #expect(root.operation.id == pair.after.revisionID)
        #expect(try source.pendingProfileSyncOperations(for: binding).count == 1)
        let undone = try source.restoreSessionPricing(pair.before, ifCurrent: pair.after)
        #expect(try source.pendingSessionPricingSyncOperations(for: binding) == [root])
        try source.acknowledgeVerifiedPracticeSyncOperations([root], for: binding, includesSessionNotes: false,
                                                             includesSessionPricing: true)
        let undo = try #require(try source.pendingSessionPricingSyncOperations(for: binding).first)
        #expect(undo.operation.id == undone.revisionID)
        try fixture.peer.applyReceivedPracticeSyncOperations([undo, root, undo], for: binding, includesSessionPricing: true)
        #expect(try fixture.peer.sessionPricing().revisionID == undone.revisionID)
        #expect(try fixture.peer.sessionPricing().settings == pair.before.settings)
    }

    @Test func outOfOrderLinearReceiptsRetainOriginalBytesAndTheEditorCompareAndSave() throws {
        let fixture = try Fixture()
        let binding = fixture.binding
        let initial = fixture.pricing(cents: 8_800)
        let latest = fixture.pricing(cents: 9_500)
        let root = try fixture.save(initial, after: nil, in: fixture.author)
        let child = try fixture.save(latest, after: root.operation.id, in: fixture.author)
        #expect(try fixture.author.pendingSessionPricingSyncOperations(for: binding) == [root])
        #expect(throws: PracticeSyncError.operationIdentityCollision) {
            try fixture.author.acknowledgeSessionPricingSyncOperations([root, Self.withExtension(child)], for: binding)
        }
        #expect(try fixture.author.pendingSessionPricingSyncOperations(for: binding) == [root])
        try fixture.author.acknowledgeSessionPricingSyncOperations([root, root], for: binding)
        #expect(try fixture.author.pendingSessionPricingSyncOperations(for: binding) == [child])

        let receivedChild = Self.withExtension(child)
        let peer = fixture.peer
        #expect(try peer.applyReceivedSessionPricingSyncOperations([receivedChild], for: binding) == 0)
        #expect(try peer.sessionPricing().revisionID == nil)
        #expect(try peer.db.read { try PracticeSessionPricingSync.hasHeldReceipts(for: binding, in: $0) })
        #expect(throws: AttendanceError.billingTermsNeedReview) {
            try peer.editSessionPricing(fixture.pricing(cents: 9_000), expectedRevisionID: nil)
        }
        #expect(try peer.pendingSessionPricingSyncOperations(for: binding).isEmpty)
        #expect(try peer.applyReceivedSessionPricingSyncOperations([root, receivedChild], for: binding) == 2)
        #expect(try peer.applyReceivedSessionPricingSyncOperations([receivedChild, root], for: binding) == 0)
        #expect(try peer.sessionPricing().settings == latest)
        #expect(try peer.db.read { try PracticeLedgerSyncWire.stored(child.operation.id, in: $0)?.payload } ==
                Data(receivedChild.operation.payloadJSON.utf8))
        #expect(try peer.pendingSessionPricingSyncOperations(for: binding).isEmpty)
        #expect(throws: SessionPricingError.settingsChanged) {
            try peer.saveSessionPricing(fixture.pricing(cents: 9_000), expectedRevisionID: root.operation.id)
        }

        let foreign = PracticeSyncBinding(account: binding.account, practiceID: binding.practiceID,
            generation: .init(number: 2, zone: .init(ownerName: binding.account.userRecordName), baseline: fixture.baseline))
        #expect(throws: PracticeSyncError.headChanged) {
            try peer.applyReceivedSessionPricingSyncOperations([root], for: foreign)
        }
    }

    @Test func competingRevisionsKeepBothHeadsAndAConflictingIdentityQuarantinesItsDescendant() throws {
        let fixture = try Fixture()
        let binding = fixture.binding
        let source = fixture.author
        let peer = fixture.peer
        let first = try fixture.save(fixture.pricing(cents: 8_800), after: nil, in: source)
        let rival = try fixture.save(fixture.pricing(cents: 9_500), after: nil, in: peer)
        try source.applyReceivedSessionPricingSyncOperations([rival], for: binding)
        try peer.applyReceivedSessionPricingSyncOperations([first], for: binding)
        for store in [source, peer] {
            #expect(throws: AttendanceError.billingTermsNeedReview) { try store.sessionPricing() }
            let review = try #require(try store.reviewSessionPricingConflict())
            let amounts = Dictionary(uniqueKeysWithValues: review.versions.map { version in
                (version.id, version.settings.plans.first?.price(duration: 60, people: 1))
            })
            #expect(amounts == [first.operation.id: 8_800, rival.operation.id: 9_500])
        }
        #expect(try source.reviewSessionPricingConflict() == peer.reviewSessionPricingConflict())
        #expect(try source.pendingSessionPricingSyncOperations(for: binding) == [first])

        let settlement = try fixture.receipt(fixture.pricing(cents: 9_000), parents: [first.operation.id, rival.operation.id])
        #expect(try source.applyReceivedSessionPricingSyncOperations([settlement], for: binding) == 0)
        let altered = Self.withExtension(first)
        let child = try fixture.receipt(fixture.pricing(cents: 9_200), parents: [first.operation.id])
        #expect(try source.applyReceivedSessionPricingSyncOperations([child, first, altered], for: binding) == 0)
        #expect(try source.pendingSessionPricingSyncOperations(for: binding).isEmpty)
        #expect(try source.db.read { db in
            let stored = try PracticeBookingSync.variants(for: first.operation.id, in: db)
            let held = try PracticeSessionPricingSync.hasHeldReceipts(for: binding, in: db)
            return stored.count == 2 && stored.contains(first) && stored.contains(altered) && held
        })
    }

    private static func withExtension(_ receipt: PracticeSyncStoredOperation) -> PracticeSyncStoredOperation {
        let op = receipt.operation
        let payload = String(op.payloadJSON.dropLast()) + ",\"optionalFutureAmount\":1234567890123456789.125}"
        return .init(operation: .init(id: op.id, recordType: op.recordType, payloadJSON: payload),
                     address: receipt.address, isBaseline: false)
    }

    private struct Fixture {
        let baseline: PracticeSyncBaseline
        let binding: PracticeSyncBinding
        let client: Client
        let author: PracticeStore
        let peer: PracticeStore
        let planID = UUID()
        static let date = Date(timeIntervalSince1970: 1_796_320_000)

        init() throws {
            let source = try PracticeStore(inMemoryWith: .gmt, now: { Self.date })
            client = try source.addClient(name: "Taylor Example")
            let captured = try source.captureInitialSyncSource()
            baseline = captured.baseline
            let account = PracticeSyncAccount(containerIdentifier: "iCloud.dev.slotit.Test", environment: .development,
                                              userRecordName: "FakeOwner")
            let generation = PracticeSyncGeneration(number: 1, zone: .init(ownerName: account.userRecordName),
                                                    baseline: baseline)
            binding = PracticeSyncBinding(account: account, practiceID: captured.practiceID, generation: generation)
            author = try PracticeStore(inMemoryWith: .gmt, now: { Self.date })
            peer = try PracticeStore(inMemoryWith: .gmt, now: { Self.date })
            try author.importInitialSyncDownload(localDownload)
            try peer.importInitialSyncDownload(localDownload)
        }

        var localDownload: PracticeSyncDownload {
            .init(binding: binding, baseline: baseline, laterOperations: [])
        }

        func entry(_ operation: PracticeSyncOperation) -> PracticeSyncStoredOperation {
            .init(operation: operation, address: binding.address(for: operation.id), isBaseline: false)
        }

        func download(later: [PracticeSyncStoredOperation] = []) async throws -> PracticeSyncDownload {
            let contents = PracticeSyncZoneContents(manifest: .init(binding: binding), operations: baseline.operations.map {
                .init(operation: $0, address: binding.address(for: $0.id), isBaseline: true)
            } + later)
            return try await PracticeSyncDownloader(transport: ReadOnlyTransport(binding: binding, zone: contents))
                .download(account: binding.account, expectedPracticeID: binding.practiceID)
        }

        func pricing(cents: Int) -> SessionPricing {
            .init(durations: [60], plans: [.init(id: planID, name: "Example Rates", prices: [.init(duration: 60, people: 1, cents: cents)])],
                  taxBasisPoints: 500, taxIncludedInPrice: false)
        }

        func save(_ settings: SessionPricing, after revision: UUID?, in store: PracticeStore) throws
            -> PracticeSyncStoredOperation {
            let saved = try store.editSessionPricing(settings, expectedRevisionID: revision)
            let id = try #require(saved.after.revisionID)
            return entry(try store.previewPendingSessionPricingRevision(id, for: binding))
        }

        func receipt(_ settings: SessionPricing, parents: Set<UUID>) throws -> PracticeSyncStoredOperation {
            let ledger = LedgerEntry(clientID: nil, recordedAt: Self.date,
                                     fact: .billing(.init(change: .sessionPricing(settings), predecessors: parents)))
            let record = PracticeLedgerSyncWire.Record(entry: ledger, payload: try JSONEncoder().encode(ledger),
                                                        recordType: PracticeSessionPricingSync.recordType)
            return PracticeLedgerSyncWire.envelope(record, for: binding)
        }
    }

    private struct ReadOnlyTransport: PracticeSyncInitializationTransport {
        let binding: PracticeSyncBinding
        let zone: PracticeSyncZoneContents
        let attempt = UUID()

        func verifiedAccount() async throws -> PracticeSyncAccount { binding.account }
        func head(for account: PracticeSyncAccount) async throws -> PracticeSyncHeadRevision? {
            guard account == binding.account else { throw PracticeSyncError.wrongAccount }
            return .init(head: .init(account: account, practiceID: binding.practiceID, phase: .active(binding.generation),
                                    highestAllocatedGeneration: binding.generation.number, latestDisposition: .published(attempt)),
                         changeTag: "example")
        }
        func contents(of binding: PracticeSyncBinding) async throws -> PracticeSyncZoneContents? {
            guard binding == self.binding else { throw PracticeSyncError.headChanged }
            return zone
        }
        func saveHead(_ head: PracticeSyncHead, replacing revision: PracticeSyncHeadRevision?) async throws { try noWrite() }
        func createStagingZone(_ binding: PracticeSyncBinding, under staging: PracticeSyncHeadRevision) async throws { try noWrite() }
        func saveBaseline(_ baseline: PracticeSyncBaseline, in binding: PracticeSyncBinding, under staging: PracticeSyncHeadRevision)
            async throws { try noWrite() }
        func saveManifest(_ manifest: PracticeSyncManifest, under staging: PracticeSyncHeadRevision) async throws { try noWrite() }

        private func noWrite() throws {
            Issue.record("A verified pricing download attempted to write")
            throw PracticeSyncError.headChanged
        }
    }
}
