import Foundation
@testable import SlotItStore
import Testing

@Suite struct PracticeSyncRestoreExecutorTests {
    @Test func restartRetriesTheExactClaimAndResumesAPartiallyUploadedSource() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let cloud = fixture.cloud()
        await cloud.failBeforeClaim()
        await cloud.interruptUpload()
        let first = try fixture.journal()
        let executor = PracticeSyncRestoreExecutor(transport: cloud, store: first)
        await #expect(throws: FakeLoss.interrupted) {
            try await executor.replace(fixture.prior, source: fixture.source)
        }
        let saved = try #require(first.restoreState(for: fixture.account, practiceID: fixture.prior.practiceID).attempt)
        let second = try fixture.journal()
        let resumed = PracticeSyncRestoreExecutor(transport: cloud, store: second)
        await #expect(throws: PracticeSyncError.sourceChanged) {
            try await resumed.replace(fixture.prior, source: fixture.priorSource)
        }
        await #expect(throws: FakeLoss.interrupted) { try await resumed.replace(fixture.prior) }
        let interrupted = try second.restoreState(for: fixture.account, practiceID: fixture.prior.practiceID)
        #expect(interrupted.attempt?.confirmedTarget == true)
        #expect(interrupted.attempt?.claim == saved.claim)
        #expect(interrupted.attempt?.source == fixture.source)
        let target = try fixture.target(from: saved)
        #expect(await cloud.operationCount(in: target) == 1)

        let last = try fixture.journal()
        let publication = try await PracticeSyncRestoreExecutor(transport: cloud, store: last).replace(fixture.prior)
        #expect(publication.binding == target)
        #expect(try last.restoreState(for: fixture.account, practiceID: fixture.prior.practiceID).attempt?.source == fixture.source)
        #expect(await cloud.claimedHeads == [saved.claim.replacement, saved.claim.replacement])
        #expect(await cloud.created == [target])
        #expect(await cloud.operationCount(in: target) == fixture.source.operations.count)
    }

    @Test func retirementAndPublicationSurviveLostAcknowledgmentsWithReadback() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let cloud = fixture.cloud()
        await cloud.loseCutoverAndPublishAcknowledgments()
        await cloud.loseRetirementAcknowledgment()
        let journal = try fixture.journal()
        let executor = PracticeSyncRestoreExecutor(transport: cloud, store: journal)
        let finished = try await executor.replace(fixture.prior, source: fixture.source)
        #expect(await cloud.retired.map(\.binding) == [fixture.prior])
        #expect(await cloud.contains(finished.binding))
        #expect(await !cloud.contains(fixture.prior))
        #expect(await cloud.revision == finished.activeHead)

        let events = await cloud.events
        let retirement = try #require(events.firstIndex(of: .retirement(fixture.prior)))
        let foundMissing = try #require(events.firstIndex(of: .missing(fixture.prior)))
        let publication = try #require(events.firstIndex(of: .publication(finished.binding)))
        let cutover = try #require(await cloud.retired.first?.confirmedCutover)
        let verifiedCutover = try #require(events.firstIndex(of: .readHead(cutover)))
        #expect(verifiedCutover < retirement && retirement < foundMissing && foundMissing < publication)
    }

    @Test func aMissingPreviouslyConfirmedZoneKeepsTheSameAttemptAndNeverRecreatesIt() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let cloud = fixture.cloud()
        await cloud.interruptUpload()
        let first = try fixture.journal()
        await #expect(throws: FakeLoss.interrupted) {
            try await PracticeSyncRestoreExecutor(transport: cloud, store: first).replace(fixture.prior, source: fixture.source)
        }
        let attempt = try #require(first.restoreState(for: fixture.account, practiceID: fixture.prior.practiceID).attempt)
        let target = try fixture.target(from: attempt)
        await cloud.dropZone(target)
        let joined = try fixture.journal()
        await #expect(throws: PracticeSyncError.missingZone) {
            try await PracticeSyncRestoreExecutor(transport: cloud, store: joined).replace(fixture.prior)
        }
        #expect(await cloud.created == [target])
        #expect(await cloud.retired.isEmpty)
        #expect(await cloud.contains(fixture.prior))
        #expect(try joined.restoreState(for: fixture.account, practiceID: fixture.prior.practiceID).attempt == attempt)
    }

    @Test func recoveryReadsBackPriorAbsenceAndRetainsTheObservedAttemptWithoutLocalSource() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let state = try fixture.cutover()
        let cloud = fixture.cloud(with: state)
        await cloud.removeNothingOnRetirement()
        let first = try fixture.journal()
        let executor = PracticeSyncRestoreExecutor(transport: cloud, store: first)
        await #expect(throws: PracticeSyncRestoreError.recoveryRequired) {
            try await executor.recover(account: fixture.account, practiceID: fixture.prior.practiceID)
        }
        #expect(await cloud.revision == state.head)
        #expect(await cloud.contains(fixture.prior))
        #expect(await cloud.retired.map(\.binding) == [fixture.prior])
        let saved = try first.restoreState(for: fixture.account, practiceID: fixture.prior.practiceID)
        #expect(saved.attempt == nil && saved.observedAttempt != nil)

        await cloud.allowRetirement()
        let reopened = try fixture.journal()
        let second = PracticeSyncRestoreExecutor(transport: cloud, store: reopened)
        let adopted = try await second.recover(account: fixture.account, practiceID: fixture.prior.practiceID)
        #expect(adopted.binding == state.target)
        #expect(try await second.recover(account: fixture.account, practiceID: fixture.prior.practiceID) == adopted)
        #expect(await cloud.retired.map(\.binding) == [fixture.prior, fixture.prior])
        #expect(try reopened.restoreState(for: fixture.account, practiceID: fixture.prior.practiceID).attempt == nil)
    }

    @Test func damageAndACompetingAbortAuthorizeNoRetirement() async throws {
        let damaged = try Fixture()
        defer { damaged.cleanUp() }
        let state = try damaged.cutover()
        let damagedCloud = damaged.cloud(with: state)
        await damagedCloud.dropZone(state.target)
        let recovery = try damaged.journal()
        await #expect(throws: PracticeSyncRestoreError.recoveryRequired) {
            try await PracticeSyncRestoreExecutor(transport: damagedCloud, store: recovery)
                .recover(account: damaged.account, practiceID: damaged.prior.practiceID)
        }
        #expect(await damagedCloud.retired.isEmpty)
        #expect(await damagedCloud.contains(damaged.prior))
        #expect(try recovery.restoreState(for: damaged.account, practiceID: damaged.prior.practiceID).evidence.latest == state.head)

        let aborted = try Fixture()
        defer { aborted.cleanUp() }
        let competingCloud = aborted.cloud()
        await competingCloud.abortOnCutover()
        let journal = try aborted.journal()
        await #expect(throws: PracticeSyncError.headChanged) {
            try await PracticeSyncRestoreExecutor(transport: competingCloud, store: journal).replace(aborted.prior, source: aborted.source)
        }
        #expect(await competingCloud.retired.isEmpty)
        #expect(await competingCloud.contains(aborted.prior))
        #expect(await competingCloud.revision.head.phase == .active(aborted.prior.generation))
    }

    @Test func aReplacementMacRequiresAnObservedManifestBeforeAdvancingStaging() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let staged = try fixture.staging()
        let cloud = fixture.cloud(with: staged, manifest: false)
        await cloud.skipNextManifestWrite()
        let journal = try fixture.journal()
        let executor = PracticeSyncRestoreExecutor(transport: cloud, store: journal)
        await #expect(throws: PracticeSyncRestoreError.stagedBaselineUnavailable) {
            try await executor.recover(account: fixture.account, practiceID: fixture.prior.practiceID)
        }
        #expect(await cloud.revision == staged.head)
        #expect(await cloud.retired.isEmpty)
        #expect(await cloud.created.isEmpty)
        #expect(try await executor.recover(account: fixture.account, practiceID: fixture.prior.practiceID).binding == staged.target)
        #expect(await cloud.retired.map(\.binding) == [fixture.prior])
        #expect(await cloud.created.isEmpty)
    }

    @Test func lossOfTheTargetDuringRetirementLeavesConfirmedCutoverPaused() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let forced = try fixture.cutover()
        let cloud = fixture.cloud(with: forced)
        await cloud.dropTargetOnRetirement()
        let journal = try fixture.journal()
        let executor = PracticeSyncRestoreExecutor(transport: cloud, store: journal)
        await #expect(throws: PracticeSyncRestoreError.recoveryRequired) {
            try await executor.recover(account: fixture.account, practiceID: fixture.prior.practiceID)
        }
        #expect(await cloud.retired.map(\.binding) == [fixture.prior])
        #expect(await cloud.revision == forced.head)
        #expect(try journal.restoreState(for: fixture.account, practiceID: fixture.prior.practiceID).evidence.latest == forced.head)
    }

    @Test func persistentJournalRejectsAnotherOwnerAndAConcurrentStaleWrite() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let first = try fixture.journal()
        let second = try fixture.journal()
        let empty = try first.restoreState(for: fixture.account, practiceID: fixture.prior.practiceID)
        var active = empty
        try active.evidence.observe(fixture.active, verifiedAccount: fixture.account)
        try first.saveRestoreState(active, replacing: empty)
        #expect(throws: PracticeSyncError.headChanged) { try second.saveRestoreState(active, replacing: empty) }
        let other = PracticeSyncAccount(containerIdentifier: fixture.account.containerIdentifier, environment: .development,
                                        userRecordName: "AnotherFakeOwner")
        #expect(throws: PracticeSyncError.wrongAccount) {
            try second.restoreState(for: other, practiceID: fixture.prior.practiceID)
        }
        let cloud = fixture.cloud()
        await #expect(throws: PracticeSyncError.wrongAccount) {
            try await PracticeSyncRestoreExecutor(transport: cloud, store: second).recover(account: other, practiceID: fixture.prior.practiceID)
        }
        #expect(await cloud.events.isEmpty)
    }
}

private struct Fixture {
    let account = PracticeSyncAccount(containerIdentifier: "iCloud.dev.slotit.Fake", environment: .development, userRecordName: "FakeOwner")
    let priorSource: PracticeSyncBaseline
    let source: PracticeSyncBaseline
    let prior: PracticeSyncBinding
    let active: PracticeSyncHeadRevision
    let directory: URL

    init() throws {
        let practiceID = UUID()
        let root = PracticeSyncOperation(id: UUID(), recordType: "fake-profile", payloadJSON: #"{"name":"Taylor Example"}"#)
        let snapshot = PracticeSyncOperation(id: UUID(), recordType: "fake-booking", payloadJSON: #"{"future":1.0000000000000000001}"#)
        let priorSource = try PracticeSyncBaseline(operations: [root])
        self.priorSource = priorSource
        source = try PracticeSyncBaseline(operations: [root, snapshot])
        let priorGeneration = PracticeSyncGeneration(number: 1, zone: .init(ownerName: account.userRecordName), baseline: priorSource)
        prior = PracticeSyncBinding(account: account, practiceID: practiceID, generation: priorGeneration)
        active = PracticeSyncHeadRevision(head: PracticeSyncHead(account: account, practiceID: practiceID,
            phase: .active(priorGeneration), highestAllocatedGeneration: 1, latestDisposition: .published(UUID())), changeTag: "initial")
        directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    func journal() throws -> PracticeSyncRestoreLocalJournal {
        try PracticeSyncRestoreLocalJournal(url: directory.appending(path: "restore.sqlite"))
    }

    func cleanUp() { try? FileManager.default.removeItem(at: directory) }

    func staging() throws -> (head: PracticeSyncHeadRevision, target: PracticeSyncBinding) {
        var evidence = PracticeSyncRestoreEvidence(accepted: prior)
        try evidence.observe(active, verifiedAccount: account)
        let claim = try PracticeSyncRestore.claim(source, replacing: prior, using: evidence)
        guard case .staging(let attempt) = claim.replacement.phase else { throw PracticeSyncError.invalidHead }
        return (PracticeSyncHeadRevision(head: claim.replacement, changeTag: "staging"),
                evidence.binding(for: attempt.target))
    }

    func cutover() throws -> (head: PracticeSyncHeadRevision, target: PracticeSyncBinding) {
        let (staged, target) = try staging()
        guard case .staging(let attempt) = staged.head.phase else { throw PracticeSyncError.invalidHead }
        return (PracticeSyncHeadRevision(head: staged.head.replacingPhase(.cutover(attempt)), changeTag: "cutover"), target)
    }

    func target(from saved: PracticeSyncRestoreJournalState.Attempt) throws -> PracticeSyncBinding {
        guard case .staging(let attempt) = saved.claim.replacement.phase else { throw PracticeSyncError.invalidHead }
        return PracticeSyncBinding(account: account, practiceID: prior.practiceID, generation: attempt.target)
    }

    func cloud(with restored: (head: PracticeSyncHeadRevision, target: PracticeSyncBinding)? = nil,
               manifest: Bool = true) -> FakeRestoreTransport {
        var zones = [prior.generation.zone: FakeRestoreTransport.contents(priorSource, for: prior)]
        if let restored {
            let target = FakeRestoreTransport.contents(source, for: restored.target)
            zones[restored.target.generation.zone] = PracticeSyncZoneContents(manifest: manifest ? target.manifest : nil,
                                                                             operations: target.operations)
        }
        return FakeRestoreTransport(account: account, revision: restored?.head ?? active, zones: zones)
    }
}

private enum FakeLoss: Error { case interrupted }

private actor FakeRestoreTransport: PracticeSyncRestoreTransport {
    enum Event: Equatable {
        case readHead(PracticeSyncHeadRevision)
        case missing(PracticeSyncBinding)
        case retirement(PracticeSyncBinding)
        case publication(PracticeSyncBinding)
    }

    let account: PracticeSyncAccount
    private(set) var revision: PracticeSyncHeadRevision
    private(set) var created: [PracticeSyncBinding] = []
    private(set) var claimedHeads: [PracticeSyncHead] = []
    private(set) var retired: [PracticeSyncRestoreRetirement] = []
    private(set) var events: [Event] = []
    private var zones: [PracticeSyncZoneID: PracticeSyncZoneContents]
    private var failClaim = false
    private var failUpload = false
    private var loseHeadAcknowledgments = false
    private var loseDeleteAcknowledgment = false
    private var applyRetirement = true
    private var raceAbort = false
    private var omitManifest = false
    private var loseTarget = false

    init(account: PracticeSyncAccount, revision: PracticeSyncHeadRevision, zones: [PracticeSyncZoneID: PracticeSyncZoneContents]) {
        self.account = account
        self.revision = revision
        self.zones = zones
    }

    func failBeforeClaim() { failClaim = true }
    func interruptUpload() { failUpload = true }
    func loseCutoverAndPublishAcknowledgments() { loseHeadAcknowledgments = true }
    func loseRetirementAcknowledgment() { loseDeleteAcknowledgment = true }
    func removeNothingOnRetirement() { applyRetirement = false }
    func allowRetirement() { applyRetirement = true }
    func abortOnCutover() { raceAbort = true }
    func skipNextManifestWrite() { omitManifest = true }
    func dropTargetOnRetirement() { loseTarget = true }
    func contains(_ binding: PracticeSyncBinding) -> Bool { zones[binding.generation.zone] != nil }
    func dropZone(_ binding: PracticeSyncBinding) { zones.removeValue(forKey: binding.generation.zone) }
    func operationCount(in binding: PracticeSyncBinding) -> Int { zones[binding.generation.zone]?.operations.count ?? 0 }

    func verifiedAccount() -> PracticeSyncAccount { account }

    func head(for account: PracticeSyncAccount) throws -> PracticeSyncHeadRevision? {
        guard account == self.account else { throw PracticeSyncError.wrongAccount }
        events.append(.readHead(revision))
        return revision
    }

    func saveHead(_ head: PracticeSyncHead, replacing previous: PracticeSyncHeadRevision?) throws {
        guard self.revision == previous else { throw PracticeSyncError.headChanged }
        try head.verify(for: account)
        if case .staging = head.phase {
            claimedHeads.append(head)
            if failClaim {
                failClaim = false
                throw FakeLoss.interrupted
            }
        }
        if raceAbort, case .cutover(let attempt) = head.phase, let prior = attempt.prior {
            revision = PracticeSyncHeadRevision(head: head.replacingPhase(.active(prior), disposition: .aborted(attempt.id)),
                                                changeTag: UUID().uuidString)
            throw PracticeSyncError.headChanged
        }
        revision = PracticeSyncHeadRevision(head: head, changeTag: UUID().uuidString)
        if case .active(let generation) = head.phase {
            events.append(.publication(PracticeSyncBinding(account: account, practiceID: head.practiceID, generation: generation)))
        }
        if loseHeadAcknowledgments {
            switch head.phase {
            case .cutover, .active: throw FakeLoss.interrupted
            default: break
            }
        }
    }

    func createStagingZone(_ binding: PracticeSyncBinding, under staging: PracticeSyncHeadRevision) throws {
        try checkStaging(staging, binding: binding)
        created.append(binding)
        if !contains(binding) { zones[binding.generation.zone] = PracticeSyncZoneContents(manifest: nil, operations: []) }
    }

    func saveBaseline(_ baseline: PracticeSyncBaseline, in binding: PracticeSyncBinding, under staging: PracticeSyncHeadRevision) throws {
        try checkStaging(staging, binding: binding)
        let operations = Self.contents(baseline, for: binding).operations
        if failUpload {
            failUpload = false
            zones[binding.generation.zone] = PracticeSyncZoneContents(manifest: nil, operations: Array(operations.prefix(1)))
            throw FakeLoss.interrupted
        }
        zones[binding.generation.zone] = PracticeSyncZoneContents(manifest: nil, operations: operations)
    }

    func saveManifest(_ manifest: PracticeSyncManifest, under staging: PracticeSyncHeadRevision) throws {
        try checkStaging(staging, binding: manifest.binding)
        let zone = manifest.binding.generation.zone
        guard let data = zones[zone] else { throw PracticeSyncError.missingZone }
        if omitManifest {
            omitManifest = false
            return
        }
        zones[zone] = PracticeSyncZoneContents(manifest: manifest, operations: data.operations)
    }

    func contents(of binding: PracticeSyncBinding) throws -> PracticeSyncZoneContents? {
        guard binding.account == account else { throw PracticeSyncError.wrongAccount }
        if !contains(binding) { events.append(.missing(binding)) }
        return zones[binding.generation.zone]
    }

    func retire(_ command: PracticeSyncRestoreRetirement) throws {
        try command.verify(against: revision, verifiedAccount: account)
        retired.append(command)
        events.append(.retirement(command.binding))
        if applyRetirement { dropZone(command.binding) }
        if loseTarget, case .cutover(let attempt) = revision.head.phase { zones.removeValue(forKey: attempt.target.zone) }
        if loseDeleteAcknowledgment { throw FakeLoss.interrupted }
    }

    private func checkStaging(_ staging: PracticeSyncHeadRevision, binding: PracticeSyncBinding) throws {
        guard staging == revision, binding.account == account, binding.practiceID == revision.head.practiceID,
              case .staging(let attempt) = revision.head.phase, attempt.target == binding.generation
        else { throw PracticeSyncError.headChanged }
    }

    static func contents(_ source: PracticeSyncBaseline, for binding: PracticeSyncBinding) -> PracticeSyncZoneContents {
        PracticeSyncZoneContents(manifest: PracticeSyncManifest(binding: binding), operations: source.operations.map {
            PracticeSyncStoredOperation(operation: $0, address: binding.address(for: $0.id), isBaseline: true)
        })
    }
}
