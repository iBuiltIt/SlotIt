import CloudKit
import Foundation
import SlotItDomain
@testable import SlotItStore
@testable import SlotItSync
import Testing

/// Exercises real CloudKit record encoding and the development adapter with an
/// in-memory private zone that can return changes in a controlled order.
private actor FakeProfileCloudTransport: PracticeSyncInitializationTransport {
    private let account: PracticeSyncAccount
    private var currentHead: PracticeSyncHeadRevision?
    private var zone: PracticeSyncZoneID?
    private var records: [CKRecord.ID: CKRecord] = [:]
    private var manifest: CKRecord?

    init(account: PracticeSyncAccount) { self.account = account }

    func verifiedAccount() -> PracticeSyncAccount { account }

    func head(for account: PracticeSyncAccount) throws -> PracticeSyncHeadRevision? {
        guard self.account == account else { throw PracticeSyncError.wrongAccount }
        return currentHead
    }

    func saveHead(_ head: PracticeSyncHead, replacing revision: PracticeSyncHeadRevision?) throws {
        try head.verify(for: account)
        guard currentHead == revision else { throw PracticeSyncError.headChanged }
        currentHead = .init(head: head, changeTag: UUID().uuidString)
    }

    func createStagingZone(_ binding: PracticeSyncBinding, under staging: PracticeSyncHeadRevision) throws {
        try requireStaging(staging, for: binding)
        zone = binding.generation.zone
    }

    func saveBaseline(_ baseline: PracticeSyncBaseline, in binding: PracticeSyncBinding,
                      under staging: PracticeSyncHeadRevision) throws {
        try requireStaging(staging, for: binding)
        guard zone == binding.generation.zone else { throw PracticeSyncError.missingZone }
        let baselineEntries = baseline.operations.map {
            PracticeSyncStoredOperation(operation: $0, address: binding.address(for: $0.id), isBaseline: true)
        }
        try saveRecords(baselineEntries, for: binding)
    }

    func saveManifest(_ manifest: PracticeSyncManifest, under staging: PracticeSyncHeadRevision) throws {
        try requireStaging(staging, for: manifest.binding)
        guard zone == manifest.binding.generation.zone else { throw PracticeSyncError.missingZone }
        self.manifest = try CloudKitPracticeRecordCodec.manifestRecord(manifest)
    }

    func contents(of binding: PracticeSyncBinding) throws -> PracticeSyncZoneContents? {
        guard binding.account == account else { throw PracticeSyncError.wrongAccount }
        guard zone == binding.generation.zone else { return nil }
        var verifiedManifest: PracticeSyncManifest?
        if let manifest, case .manifest(let decoded) = try CloudKitPracticeRecordCodec.readEntry(manifest, for: binding) {
            verifiedManifest = decoded
        }
        return try .init(manifest: verifiedManifest, operations: records.values.map { try entry($0, for: binding) })
    }

    func save(_ entries: [PracticeSyncStoredOperation], for binding: PracticeSyncBinding) throws {
        try requireActive(binding)
        _ = try PracticeSyncEngineRecords.pending(entries, for: binding)
        try saveRecords(entries, for: binding)
    }

    func fetch(_ ids: [UUID], for binding: PracticeSyncBinding) throws -> [PracticeSyncStoredOperation] {
        try requireActive(binding)
        return try ids.map { id in
            let recordID = CloudKitPracticeRecordCodec.recordID(binding.address(for: id))
            let record = try #require(records[recordID], "Fake zone has no record \(id)")
            return try entry(record, for: binding)
        }
    }

    private func saveRecords(_ entries: [PracticeSyncStoredOperation], for binding: PracticeSyncBinding) throws {
        for submitted in entries {
            let record = try CloudKitPracticeRecordCodec.operationRecord(submitted)
            if let existing = records[record.recordID] {
                let confirmed = try entry(existing, for: binding)
                guard try PracticeSyncEngineRecords.receiptMatches(submitted, confirmed) else {
                    throw PracticeSyncError.operationIdentityCollision
                }
            } else {
                records[record.recordID] = record
            }
        }
    }

    private func entry(_ record: CKRecord, for binding: PracticeSyncBinding) throws -> PracticeSyncStoredOperation {
        guard case .operation(let decoded) = try CloudKitPracticeRecordCodec.readEntry(record, for: binding) else {
            throw PracticeSyncError.invalidBaseline
        }
        return decoded
    }

    private func requireStaging(_ staging: PracticeSyncHeadRevision, for binding: PracticeSyncBinding) throws {
        guard binding.account == account else { throw PracticeSyncError.wrongAccount }
        guard currentHead == staging, staging.head.practiceID == binding.practiceID,
              case .staging(let attempt) = staging.head.phase, attempt.target == binding.generation
        else { throw PracticeSyncError.headChanged }
    }

    private func requireActive(_ binding: PracticeSyncBinding) throws {
        guard binding.account == account else { throw PracticeSyncError.wrongAccount }
        guard zone == binding.generation.zone, currentHead?.head.practiceID == binding.practiceID,
              currentHead?.head.phase == .active(binding.generation)
        else { throw PracticeSyncError.headChanged }
    }
}

@MainActor
struct DevelopmentProfileCloudFixture {
    struct Peer {
        let store: PracticeStore
        let adapter: DevelopmentPracticeSyncStore

        @MainActor init(store: PracticeStore, binding: PracticeSyncBinding) {
            self.store = store
            // Match the signed launch with profile and pricing flags enabled.
            adapter = DevelopmentPracticeSyncStore(store: store, binding: binding, includesClientProfiles: true,
                                                  includesSessionPricing: true, observedWriteAccess: { _ in },
                                                  hasAccess: { true })
        }
    }

    static let originalName = "Taylor Example"
    static let originalPhone = "604-555-0100"
    static let originalEmail = "taylor@example.invalid"
    static let independentEmail = "taylor.new@example.invalid"
    static let package = GroupPackage(duration: 60, people: 1)
    static let originalBalance = 2

    let clientID: UUID
    let originalRevisionID: UUID
    let originalPlan: SessionPricing.Plan
    let purchaseID: UUID
    let binding: PracticeSyncBinding
    let first: Peer
    let second: Peer
    private let cloud: FakeProfileCloudTransport

    init() async throws {
        let author = try Self.makeStore()
        let plan = SessionPricing.Plan(name: "Fake default", prices: [.init(duration: 60, people: 1, cents: 5_000)])
        try author.saveSessionPricing(.init(durations: [60], plans: [plan]), expectedRevisionID: nil)
        let client = try author.addClientProfile(name: Self.originalName,
            details: .init(email: Self.originalEmail, phone: Self.originalPhone, firstName: "Taylor", lastName: "Example"))
        _ = try author.addClientProfile(name: "Robin Example")
        let purchaseID = UUID()
        let quote = try #require(author.packagePurchaseOffer(for: .personal(client.client.id))
            .quote(Self.package, sessions: Self.originalBalance, date: "2026-11-29", planID: plan.id))
        try author.recordPackagePurchase(quote, for: .personal(client.client.id), id: purchaseID)
        try await self.init(author: author, clientID: client.client.id, originalRevisionID: client.revisionID,
                            originalPlan: plan, purchaseID: purchaseID)
    }

    private init(author: PracticeStore, clientID: UUID, originalRevisionID: UUID, originalPlan: SessionPricing.Plan,
                 purchaseID: UUID) async throws {
        self.clientID = clientID
        self.originalRevisionID = originalRevisionID
        self.originalPlan = originalPlan
        self.purchaseID = purchaseID
        let account = PracticeSyncAccount(containerIdentifier: DevelopmentPracticeSyncSession.containerIdentifier,
                                          environment: .development, userRecordName: "FakeProfileOwner")
        let cloud = FakeProfileCloudTransport(account: account)
        self.cloud = cloud
        let source = try author.captureInitialSyncSource()
        let initializer = PracticeSyncInitializer(transport: cloud, store: author.syncInitializationStore)
        let published = try await initializer.publish(account: account, practiceID: source.practiceID,
                                                       zoneOwnerName: account.userRecordName, source: source.baseline)
        let download = try await PracticeSyncDownloader(transport: cloud).download(account: account,
                                                                                  expectedPracticeID: source.practiceID)
        #expect(download.binding == published)
        try author.syncInitializationStore.finalizeInitialization(published, activeHead: #require(download.activeHead))
        binding = published
        first = Peer(store: author, binding: published)
        let recipient = try Self.makeStore()
        try recipient.importInitialSyncDownload(download, includesSessionPricing: true)
        second = Peer(store: recipient, binding: published)
    }

    func anotherPeer() async throws -> Peer {
        let download = try await PracticeSyncDownloader(transport: cloud).download(account: binding.account,
                                                                                  expectedPracticeID: binding.practiceID)
        let store = try Self.makeStore()
        try store.importInitialSyncDownload(download, includesSessionPricing: true)
        return Peer(store: store, binding: binding)
    }

    func restore(from store: PracticeStore) async throws -> Self {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).slotitbackup")
        defer { try? FileManager.default.removeItem(at: url) }
        let summary = try store.exportBackup(to: url)
        #expect(summary.remainingSessions == Decimal(Self.originalBalance))
        let restored = try Self.makeStore()
        let preview = try restored.previewRestore(from: url)
        #expect(preview.summary.remainingSessions == summary.remainingSessions)
        try restored.restoreBackup(preview)
        let next = try await Self(author: restored, clientID: clientID, originalRevisionID: originalRevisionID,
                                  originalPlan: originalPlan, purchaseID: purchaseID)
        #expect(next.binding.practiceID == binding.practiceID)
        #expect(next.binding.generation.zone != binding.generation.zone)
        return next
    }

    func edit(_ peer: Peer, name: String? = nil, updating edit: (inout ClientDetails) -> Void = { _ in }) throws -> UUID {
        let before = try peer.store.clientProfile(id: clientID)
        var details = before.details
        if let name { details.firstName = name.split(separator: " ").first.map(String.init) }
        edit(&details)
        return try peer.store.updateClientProfile(clientID: clientID, expectedRevisionID: before.revisionID,
                                                  name: name ?? before.client.name, details: details).revisionID
    }

    func pending(_ peer: Peer) async throws -> [PracticeSyncStoredOperation] {
        try await peer.adapter.pendingOperations(for: binding)
    }

    @discardableResult
    func upload(_ peer: Peer, acknowledge: Bool = true) async throws -> [PracticeSyncStoredOperation] {
        try await checkActiveHead(on: peer)
        let submitted = try await pending(peer)
        try await cloud.save(submitted, for: binding)
        if acknowledge {
            let receipts = try await cloud.fetch(submitted.map(\.operation.id), for: binding)
            for (local, remote) in zip(submitted, receipts) {
                #expect(try PracticeSyncEngineRecords.receiptMatches(local, remote))
            }
            try await peer.adapter.acknowledgeOperations(receipts, for: binding)
        }
        return submitted
    }

    func fetch(_ ids: [UUID], on peer: Peer) async throws {
        try await checkActiveHead(on: peer)
        let entries = try await cloud.fetch(ids, for: binding)
        try await peer.adapter.applyReceivedOperations(entries, for: binding)
        #expect(try await peer.adapter.replayBlockReason(for: binding) == nil)
    }

    func checkCaughtUp() async throws {
        #expect(try await pending(first).isEmpty)
        #expect(try await pending(second).isEmpty)
        for peer in [first, second] {
            #expect(try peer.store.pendingProfilePricingDependencyCount(for: binding) == 0)
            #expect(try await peer.store.db.read { try !PracticeStore.hasStagedProfileReceipts(in: $0) })
        }
    }

    func checkRetained(_ expected: [PracticeSyncStoredOperation], on peer: Peer) throws {
        for entry in expected {
            let variants = try peer.store.db.read { try PracticeBookingSync.variants(for: entry.operation.id, in: $0) }
            #expect(variants == [entry])
        }
    }

    private func checkActiveHead(on peer: Peer) async throws {
        let head = try await cloud.head(for: binding.account)
        let observation = try await peer.adapter.observeHead(head, for: binding, verifiedAccount: binding.account)
        #expect(observation == .active)
    }

    private static func makeStore() throws -> PracticeStore {
        try PracticeStore(inMemoryWith: .gmt, now: { Date(timeIntervalSince1970: 1_796_300_000) })
    }
}
