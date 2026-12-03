import Foundation
@testable import SlotItStore
import Testing

@Suite struct PracticeSyncTests {
    private let account = PracticeSyncAccount(containerIdentifier: "iCloud.dev.slotit.Test",
                                              environment: .development, userRecordName: "FakeAppleID")
    private let practiceID = UUID()
    private var ownerName: String { account.userRecordName }

    @Test func baselineUsesOriginalWirePayloadAndCanonicalEnvelopeOrder() throws {
        let first = PracticeSyncOperation(id: try #require(UUID(uuidString: "00000000-0000-4000-8000-000000000001")),
                                          recordType: "ClientProfileOp",
                                          payloadJSON: #"{"client":"Taylor Example","future":"\t雪"# + "e\u{301}" +
                                            #"/","number":1.2345678901234567890123456789}"#)
        let firstOnly = try PracticeSyncBaseline(operations: [first])
        #expect(firstOnly.digest == "1667098076a42459cf26c0ae5d8db17c90c5b54e0afa2c5f8eb501a3bd223506")
        let decoded = try JSONDecoder().decode(PracticeSyncBaseline.self, from: JSONEncoder().encode(firstOnly))
        #expect(decoded == firstOnly)

        let second = sampleOperation()
        let baseline = try PracticeSyncBaseline(operations: [first, second])
        #expect(try PracticeSyncBaseline(operations: [second, first]) == baseline)
        #expect(throws: PracticeSyncError.operationIdentityCollision) {
            try PracticeSyncBaseline(operations: [first, first])
        }
        let changed = PracticeSyncOperation(id: first.id, recordType: first.recordType,
                                            payloadJSON: first.payloadJSON.precomposedStringWithCanonicalMapping)
        #expect(changed != first)
        #expect(try PracticeSyncBaseline(operations: [changed]).digest != firstOnly.digest)
    }

    @Test func requiringTheManifestDistinguishesAnEmptyBaselineFromAMissingFetch() throws {
        let empty = try PracticeSyncBaseline(operations: [])
        #expect(empty.digest == "4f53cda18c2baa0c0354bb5f9a3ecbe5ed12ab4d8e11ba873c2f11161202b945")
        let binding = binding(number: 1, baseline: empty)
        let sample = sampleOperation()
        let later = PracticeSyncStoredOperation(operation: sample, address: binding.address(for: sample.id), isBaseline: false)
        let manifest = PracticeSyncManifest(binding: binding)
        #expect(throws: PracticeSyncError.invalidBaseline) {
            try PracticeSyncZoneContents(manifest: nil, operations: []).verifiedBaseline(for: binding)
        }
        #expect(try PracticeSyncZoneContents(manifest: manifest, operations: [later]).verifiedBaseline(for: binding) == empty)
        #expect(throws: PracticeSyncError.operationIdentityCollision) {
            try PracticeSyncZoneContents(manifest: manifest, operations: [later, later]).verifiedBaseline(for: binding)
        }
        let old = self.binding(number: 1, baseline: empty)
        let wrongZone = PracticeSyncStoredOperation(operation: sample, address: old.address(for: sample.id), isBaseline: false)
        #expect(throws: PracticeSyncError.invalidBaseline) {
            try PracticeSyncZoneContents(manifest: manifest, operations: [wrongZone]).verifiedBaseline(for: binding)
        }
    }

    @Test func interruptedInitializationResumesTheSameZoneAndHandlesLostAcknowledgments() async throws {
        let store = InitializationStoreFixture()
        let transport = InitializationTransportFixture(account: account, interruptsBaseline: true,
                                                        losesHeadAcknowledgments: true)
        let source = try PracticeSyncBaseline(operations: [sampleOperation(), sampleOperation()])
        let original = PracticeSyncInitializer(transport: transport, store: store)
        await #expect(throws: InitializationFailure.interrupted) {
            try await original.publish(account: account, practiceID: practiceID, zoneOwnerName: ownerName, source: source)
        }
        let journal = try #require(store.initializationState(for: account).journal)
        #expect(journal.confirmedZoneCreation)
        #expect(await transport.savedOperationCount == 1)

        let restarted = PracticeSyncInitializer(transport: transport, store: store)
        let differentSource = try PracticeSyncBaseline(operations: [])
        await #expect(throws: PracticeSyncError.sourceChanged) {
            try await restarted.publish(account: account, practiceID: practiceID, zoneOwnerName: ownerName, source: differentSource)
        }
        let adopted = try await restarted.publish(account: account, practiceID: practiceID, zoneOwnerName: ownerName)
        let head = try #require(await transport.revision?.head)
        guard case .staging(let attempt) = journal.stagingHead.phase else { Issue.record("Expected staging"); return }
        #expect(head.phase == .active(attempt.target))
        #expect(head.latestDisposition == .published(attempt.id))
        #expect(adopted.generation == attempt.target)
        #expect(await transport.createdZones == [attempt.target.zone])
        #expect(await transport.savedOperationCount == 2)
        #expect(await transport.savedHeadCount == 3)
        let download = try await PracticeSyncDownloader(transport: transport).download(account: account)
        #expect(download.binding == adopted)
        #expect(download.baseline == source)
        #expect(download.laterOperations.isEmpty)
        #expect(try await restarted.publish(account: account, practiceID: practiceID, zoneOwnerName: ownerName) == adopted)
        #expect(await transport.savedHeadCount == 3)
    }

    @Test func existingPracticeAndDisappearingHeadNeverAuthorizeFirstPublication() async throws {
        let store = InitializationStoreFixture()
        let source = try PracticeSyncBaseline(operations: [sampleOperation()])
        let existing = revision(phase: .active(binding(number: 1, baseline: source).generation), highest: 1,
                                disposition: .published(UUID()))
        let transport = InitializationTransportFixture(account: account, revision: existing)
        let initializer = PracticeSyncInitializer(transport: transport, store: store)
        await #expect(throws: PracticeSyncError.initializationUnavailable) {
            try await initializer.publish(account: account, practiceID: practiceID, zoneOwnerName: ownerName, source: source)
        }
        #expect(try store.initializationState(for: account).hasObservedHead)
        await transport.removeHead()
        await #expect(throws: PracticeSyncError.missingHead) {
            try await initializer.publish(account: account, practiceID: practiceID, zoneOwnerName: ownerName, source: source)
        }
        let wrong = PracticeSyncAccount(containerIdentifier: account.containerIdentifier, environment: .production,
                                       userRecordName: account.userRecordName)
        await #expect(throws: PracticeSyncError.wrongAccount) {
            try await initializer.publish(account: wrong, practiceID: practiceID, zoneOwnerName: ownerName, source: source)
        }
        #expect(await transport.savedHeadCount == 0)
        #expect(await transport.createdZones.isEmpty)
    }

    @Test func aPreviouslyConfirmedStagingZoneIsNeverRecreatedAfterItVanishes() async throws {
        let store = InitializationStoreFixture()
        let transport = InitializationTransportFixture(account: account, interruptsBaseline: true)
        let source = try PracticeSyncBaseline(operations: [sampleOperation()])
        let initializer = PracticeSyncInitializer(transport: transport, store: store)
        await #expect(throws: InitializationFailure.interrupted) {
            try await initializer.publish(account: account, practiceID: practiceID, zoneOwnerName: ownerName, source: source)
        }
        await transport.removeZone()
        await #expect(throws: PracticeSyncError.missingZone) {
            try await initializer.publish(account: account, practiceID: practiceID, zoneOwnerName: ownerName)
        }
        #expect(await transport.createdZones.count == 1)
        #expect(await transport.savedHeadCount == 1)
    }

    @Test func concurrentFirstPublicationsCanClaimOnlyOneTarget() async throws {
        let transport = InitializationTransportFixture(account: account)
        let source = try PracticeSyncBaseline(operations: [sampleOperation()])
        let first = PracticeSyncInitializer(transport: transport, store: InitializationStoreFixture())
        let second = PracticeSyncInitializer(transport: transport, store: InitializationStoreFixture())
        let firstTask = Task {
            try await first.publish(account: account, practiceID: practiceID, zoneOwnerName: ownerName, source: source)
        }
        let secondTask = Task {
            try await second.publish(account: account, practiceID: UUID(), zoneOwnerName: ownerName, source: source)
        }
        let outcomes = await [firstTask.result, secondTask.result]
        #expect(outcomes.compactMap { try? $0.get() }.count == 1)
        #expect(await transport.createdZones.count == 1)
        #expect(await transport.savedHeadCount == 3)
    }

    @Test(arguments: [PracticeSyncError.invalidHead, .cloudDataPurged, .cloudEncryptionReset])
    func confirmedCloudEvidencePreventsAFirstUploadAfterAnAbsentHead(error: PracticeSyncError) async throws {
        let store = InitializationStoreFixture()
        let transport = InitializationTransportFixture(account: account)
        await transport.failNextHeadLookup(with: error)
        let source = try PracticeSyncBaseline(operations: [sampleOperation()])
        let initializer = PracticeSyncInitializer(transport: transport, store: store)
        await #expect(throws: error) {
            try await initializer.publish(account: account, practiceID: practiceID, zoneOwnerName: ownerName, source: source)
        }
        await #expect(throws: PracticeSyncError.missingHead) {
            try await initializer.publish(account: account, practiceID: practiceID, zoneOwnerName: ownerName, source: source)
        }
        #expect(await transport.savedHeadCount == 0)
    }

    @Test func reconnectRequiresTheSameBindingAndNeverRetargetsAnOldPendingWrite() throws {
        let baseline = try PracticeSyncBaseline(operations: [])
        let accepted = binding(number: 1, baseline: baseline)
        let target = binding(number: 2, baseline: baseline)
        var fence = PracticeSyncWriteFence(binding: accepted)
        let operationID = UUID()
        let originalAddress = accepted.address(for: operationID)
        let acceptedHead = revision(phase: .active(accepted.generation), highest: 1, disposition: .published(UUID()))
        #expect(throws: PracticeSyncError.missingHead) { try fence.maySend(originalAddress, under: nil, verifiedAccount: account) }
        #expect(!fence.isRestorePending)
        #expect(try fence.maySend(originalAddress, under: acceptedHead, verifiedAccount: account))

        let attempt = PracticeSyncHead.Attempt(id: UUID(), target: target.generation, prior: accepted.generation)
        let staging = revision(phase: .staging(attempt), highest: 2)
        #expect(try !fence.maySend(originalAddress, under: staging, verifiedAccount: account))
        #expect(fence.isRestorePending)
        var restarted = try JSONDecoder().decode(PracticeSyncWriteFence.self, from: JSONEncoder().encode(fence))
        #expect(restarted.isRestorePending)
        #expect(throws: PracticeSyncError.invalidHead) {
            try restarted.maySend(originalAddress, under: acceptedHead, verifiedAccount: account)
        }
        let abort = revision(phase: .active(accepted.generation), highest: 2, disposition: .aborted(attempt.id))
        #expect(try restarted.maySend(originalAddress, under: abort, verifiedAccount: account))
        #expect(!restarted.isRestorePending)

        let cutover = revision(phase: .cutover(attempt), highest: 2)
        #expect(try !fence.maySend(originalAddress, under: cutover, verifiedAccount: account))
        #expect(throws: PracticeSyncError.invalidHead) { try fence.maySend(originalAddress, under: abort, verifiedAccount: account) }
        let replacement = revision(phase: .active(target.generation), highest: 2, disposition: .published(attempt.id))
        #expect(try fence.observe(replacement, verifiedAccount: account) == .adoptionRequired(target))
        var adopted = PracticeSyncWriteFence(binding: target)
        let newAddress = target.address(for: operationID)
        #expect(try !adopted.maySend(originalAddress, under: replacement, verifiedAccount: account))
        #expect(try adopted.maySend(newAddress, under: replacement, verifiedAccount: account))
        #expect(!originalAddress.matchesAcknowledgment(newAddress))
    }

    private func sampleOperation() -> PracticeSyncOperation {
        PracticeSyncOperation(id: UUID(), recordType: "ClientProfileOp", payloadJSON: #"{"client":"Fake Example"}"#)
    }

    private func binding(number: Int, baseline: PracticeSyncBaseline) -> PracticeSyncBinding {
        let generation = PracticeSyncGeneration(number: number, zone: PracticeSyncZoneID(ownerName: ownerName), baseline: baseline)
        return PracticeSyncBinding(account: account, practiceID: practiceID, generation: generation)
    }

    private func revision(phase: PracticeSyncHead.Phase, highest: Int,
                          disposition: PracticeSyncHead.Disposition? = nil) -> PracticeSyncHeadRevision {
        let head = PracticeSyncHead(account: account, practiceID: practiceID, phase: phase,
                                    highestAllocatedGeneration: highest, latestDisposition: disposition)
        return PracticeSyncHeadRevision(head: head, changeTag: UUID().uuidString)
    }
}

private enum InitializationFailure: Error {
    case interrupted
}

private final class InitializationStoreFixture: PracticeSyncInitializationStore, @unchecked Sendable {
    private let lock = NSLock()
    private var states: [PracticeSyncAccount: PracticeSyncInitializationState] = [:]

    func initializationState(for account: PracticeSyncAccount) throws -> PracticeSyncInitializationState {
        lock.withLock { states[account] ?? PracticeSyncInitializationState() }
    }

    func saveInitializationState(_ state: PracticeSyncInitializationState, for account: PracticeSyncAccount,
                                 replacing previous: PracticeSyncInitializationState) throws {
        try lock.withLock {
            guard (states[account] ?? PracticeSyncInitializationState()) == previous else { throw PracticeSyncError.headChanged }
            states[account] = state
        }
    }
}

private actor InitializationTransportFixture: PracticeSyncInitializationTransport {
    private let account: PracticeSyncAccount
    private var interruptsBaseline: Bool
    private let losesHeadAcknowledgments: Bool
    private var nextHeadFailure: PracticeSyncError?
    private var zoneExists = false
    private var operations: [PracticeSyncRecordAddress: PracticeSyncStoredOperation] = [:]
    private var manifest: PracticeSyncManifest?
    private(set) var revision: PracticeSyncHeadRevision?
    private(set) var createdZones: [PracticeSyncZoneID] = []
    private(set) var savedHeadCount = 0
    var savedOperationCount: Int { operations.count }

    init(account: PracticeSyncAccount, revision: PracticeSyncHeadRevision? = nil, interruptsBaseline: Bool = false,
         losesHeadAcknowledgments: Bool = false) {
        self.account = account
        self.revision = revision
        self.interruptsBaseline = interruptsBaseline
        self.losesHeadAcknowledgments = losesHeadAcknowledgments
    }

    func verifiedAccount() -> PracticeSyncAccount { account }

    func head(for account: PracticeSyncAccount) throws -> PracticeSyncHeadRevision? {
        guard self.account == account else { throw PracticeSyncError.wrongAccount }
        if let nextHeadFailure {
            self.nextHeadFailure = nil
            throw nextHeadFailure
        }
        return revision
    }

    func saveHead(_ head: PracticeSyncHead, replacing previous: PracticeSyncHeadRevision?) throws {
        guard previous == revision else { throw PracticeSyncError.headChanged }
        try head.verify(for: account)
        savedHeadCount += 1
        revision = PracticeSyncHeadRevision(head: head, changeTag: String(savedHeadCount))
        if losesHeadAcknowledgments { throw InitializationFailure.interrupted }
    }

    func createStagingZone(_ binding: PracticeSyncBinding, under staging: PracticeSyncHeadRevision) throws {
        try verifyStaging(staging, for: binding)
        zoneExists = true
        createdZones.append(binding.generation.zone)
    }

    func saveBaseline(_ baseline: PracticeSyncBaseline, in binding: PracticeSyncBinding,
                      under staging: PracticeSyncHeadRevision) throws {
        try verifyStaging(staging, for: binding)
        guard zoneExists else { throw PracticeSyncError.missingZone }
        for operation in baseline.operations {
            let address = binding.address(for: operation.id)
            let record = PracticeSyncStoredOperation(operation: operation, address: address, isBaseline: true)
            if let existing = operations[address], existing != record { throw PracticeSyncError.operationIdentityCollision }
            operations[address] = record
            if interruptsBaseline {
                interruptsBaseline = false
                throw InitializationFailure.interrupted
            }
        }
    }

    func saveManifest(_ manifest: PracticeSyncManifest, under staging: PracticeSyncHeadRevision) throws {
        try verifyStaging(staging, for: manifest.binding)
        guard zoneExists else { throw PracticeSyncError.missingZone }
        guard self.manifest == nil || self.manifest == manifest else { throw PracticeSyncError.invalidBaseline }
        self.manifest = manifest
    }

    func contents(of binding: PracticeSyncBinding) throws -> PracticeSyncZoneContents? {
        guard binding.account == account else { throw PracticeSyncError.wrongAccount }
        guard zoneExists, createdZones.contains(binding.generation.zone) else { return nil }
        return PracticeSyncZoneContents(manifest: manifest, operations: Array(operations.values))
    }

    func removeHead() { revision = nil }
    func removeZone() { zoneExists = false }
    func failNextHeadLookup(with error: PracticeSyncError) { nextHeadFailure = error }

    private func verifyStaging(_ staging: PracticeSyncHeadRevision, for binding: PracticeSyncBinding) throws {
        guard staging == revision, case .staging(let attempt) = staging.head.phase,
              staging.head.practiceID == binding.practiceID, attempt.target == binding.generation
        else { throw PracticeSyncError.headChanged }
        guard account == binding.account else { throw PracticeSyncError.wrongAccount }
    }
}
