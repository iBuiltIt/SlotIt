import Foundation
@testable import SlotItStore
import Testing

@Suite struct PracticeSyncRestoreTests {
    @Test func laterRestoresKeepTheDiscardCutoffForDevicesThatMissedAnEarlierRestore() throws {
        let fixture = try RestoreFixture()
        let firstHead = fixture.cloud().head
        let first = try PracticeSyncRestore.claim(fixture.source, replacing: fixture.prior,
                                                   using: fixture.evidence(for: firstHead), discardUnsent: true)
        let attempt = try fixture.attempt(in: .init(head: first.replacement, changeTag: "staged"))
        let cutoff = fixture.prior.generation.number
        #expect(attempt.target.discardUnsentThroughGeneration == cutoff)
        let published = first.replacement.replacingPhase(.active(attempt.target), disposition: .published(attempt.id))
        let download = try JSONDecoder().decode(PracticeSyncHead.self, from: JSONEncoder().encode(published))
        let latest = PracticeSyncHeadRevision(head: download, changeTag: "published")
        let second = try PracticeSyncRestore.claim(fixture.source, replacing: fixture.binding(for: attempt.target),
                                                    using: fixture.evidence(for: latest))
        let following = try fixture.attempt(in: .init(head: second.replacement, changeTag: "next-staged"))
        #expect(following.target.discardUnsentThroughGeneration == cutoff)
    }

    @Test func claimAndLostAcknowledgmentRetainTheSameAttemptAndAllocation() throws {
        let fixture = try RestoreFixture()
        var cloud = fixture.cloud()
        var evidence = try fixture.evidence(for: cloud.head)
        let claim = try PracticeSyncRestore.claim(fixture.source, replacing: fixture.prior, using: evidence)
        let otherClaim = try PracticeSyncRestore.claim(fixture.source, replacing: fixture.prior, using: evidence)
        #expect(claim.expected == otherClaim.expected)
        #expect(claim.replacement != otherClaim.replacement)
        #expect(try claim.reconcile(with: cloud.head, verifiedAccount: fixture.account) == .retrySameChange)

        #expect(throws: FakeRestoreCloudError.acknowledgmentLost) { try cloud.apply(claim, loseAcknowledgment: true) }
        #expect(try claim.reconcile(with: cloud.head, verifiedAccount: fixture.account) == .applied(cloud.head))
        #expect(throws: PracticeSyncError.headChanged) { try cloud.apply(otherClaim) }
        try evidence.observe(cloud.head, verifiedAccount: fixture.account)
        let attempt = try fixture.attempt(in: cloud.head)
        #expect(attempt.prior == fixture.prior.generation)
        #expect(attempt.target.number == 2)
        #expect(try PracticeSyncRestore.verifyStagingSource(fixture.source, using: evidence) == fixture.binding(for: attempt.target))
        #expect(throws: PracticeSyncRestoreError.stagedBaselineUnavailable) {
            try PracticeSyncRestore.verifyStagingSource(fixture.priorBaseline, using: evidence)
        }
    }

    @Test func abortWinsAgainstADelayedCutoverAndNeverFreesItsAllocation() throws {
        let fixture = try RestoreFixture()
        var cloud = fixture.cloud()
        var evidence = try fixture.evidence(for: cloud.head)
        let stagedZoneID = UUID()
        let claim = try PracticeSyncRestore.claim(fixture.source, replacing: fixture.prior, using: evidence, zoneID: stagedZoneID)
        try cloud.apply(claim)
        try evidence.observe(cloud.head, verifiedAccount: fixture.account)
        let stage = cloud.head
        let attempt = try fixture.attempt(in: stage)
        let target = fixture.binding(for: attempt.target)
        let completeTarget = fixture.contents(of: target, baseline: fixture.source)
        let step = try PracticeSyncRestore.advanceStaging(using: evidence, target: .present(target, completeTarget))
        let cutover = try requireCutover(step)
        #expect(throws: PracticeSyncRestoreError.priorZoneUnverified) {
            try PracticeSyncRestore.abort(using: evidence, prior: .confirmedMissing(fixture.prior))
        }
        let abort = try PracticeSyncRestore.abort(using: evidence, prior: cloud.read(fixture.prior))
        #expect(abort.expected == cutover.expected)

        #expect(throws: FakeRestoreCloudError.acknowledgmentLost) { try cloud.apply(abort, loseAcknowledgment: true) }
        #expect(try abort.reconcile(with: cloud.head, verifiedAccount: fixture.account) == .applied(cloud.head))
        #expect(throws: PracticeSyncError.headChanged) { try cloud.apply(cutover) }
        #expect(throws: PracticeSyncRestoreError.actionUnavailable) {
            try PracticeSyncRestore.advanceCutover(using: evidence, target: .present(target, completeTarget))
        }
        #expect(cloud.contains(fixture.prior))
        try evidence.observe(cloud.head, verifiedAccount: fixture.account)
        #expect(cloud.head.head.phase == .active(fixture.prior.generation))
        #expect(cloud.head.head.latestDisposition == .aborted(attempt.id))

        let restored = try JSONDecoder().decode(PracticeSyncRestoreEvidence.self, from: JSONEncoder().encode(evidence))
        #expect(restored == evidence && restored.highestObservedGeneration == 2)
        #expect(throws: PracticeSyncRestoreError.zoneAlreadyAllocated) {
            try PracticeSyncRestore.claim(fixture.source, replacing: fixture.prior, using: restored, zoneID: stagedZoneID)
        }
        let fabricated = PracticeSyncHead(account: fixture.account, practiceID: fixture.prior.practiceID,
            phase: .active(attempt.target), highestAllocatedGeneration: 3, latestDisposition: .aborted(UUID()))
        #expect(throws: PracticeSyncRestoreError.evidenceRegressed) {
            try evidence.observe(PracticeSyncHeadRevision(head: fabricated, changeTag: "abandoned-target"), verifiedAccount: fixture.account)
        }
        let next = try PracticeSyncRestore.claim(fixture.source, replacing: fixture.prior, using: restored)
        #expect(next.replacement.highestAllocatedGeneration == 3)
        #expect(throws: PracticeSyncRestoreError.evidenceRegressed) { try evidence.observe(stage, verifiedAccount: fixture.account) }
    }

    @Test func aReplacementMacCanFinishConfirmedCutoverAcrossBothLostAcknowledgments() throws {
        let fixture = try RestoreFixture()
        var cloud = fixture.cloud()
        var initiator = try fixture.evidence(for: cloud.head)
        let stage = try PracticeSyncRestore.claim(fixture.source, replacing: fixture.prior, using: initiator)
        try cloud.apply(stage)
        try initiator.observe(cloud.head, verifiedAccount: fixture.account)
        let recoveredStaging = cloud.head
        let attempt = try fixture.attempt(in: recoveredStaging)
        let target = fixture.binding(for: attempt.target)
        cloud.set(fixture.contents(of: target, baseline: fixture.source), for: target)
        let abort = try PracticeSyncRestore.abort(using: initiator, prior: cloud.read(fixture.prior))
        let cutover = try requireCutover(PracticeSyncRestore.advanceStaging(using: initiator, target: cloud.read(target)))
        #expect(throws: FakeRestoreCloudError.acknowledgmentLost) { try cloud.apply(cutover, loseAcknowledgment: true) }
        #expect(throws: PracticeSyncError.headChanged) { try cloud.apply(abort) }

        var recoveringMac = PracticeSyncRestoreEvidence(account: fixture.account, practiceID: fixture.prior.practiceID)
        try recoveringMac.observe(cloud.head, verifiedAccount: fixture.account)
        #expect(throws: PracticeSyncRestoreError.actionUnavailable) {
            try PracticeSyncRestore.abort(using: recoveringMac, prior: cloud.read(fixture.prior))
        }
        let step = try PracticeSyncRestore.advanceCutover(using: recoveringMac, target: cloud.read(target), prior: cloud.read(fixture.prior))
        guard case .retire(let retirement) = step else { Issue.record("Expected retirement of the verified prior zone"); return }
        #expect(retirement.binding == fixture.prior)
        #expect(throws: PracticeSyncError.headChanged) {
            try retirement.verify(against: recoveredStaging, verifiedAccount: fixture.account)
        }
        #expect(throws: FakeRestoreCloudError.acknowledgmentLost) { try cloud.retire(retirement, loseAcknowledgment: true) }
        #expect(!cloud.contains(fixture.prior) && cloud.contains(target))
        #expect(throws: PracticeSyncRestoreError.wrongZoneEvidence) {
            try PracticeSyncRestore.advanceCutover(using: recoveringMac, target: cloud.read(target), prior: .confirmedMissing(target))
        }

        let restarted = try fixture.evidence(for: cloud.head)
        let afterRetirement = try PracticeSyncRestore.advanceCutover(using: restarted, target: cloud.read(target), prior: cloud.read(fixture.prior))
        guard case .publish(let publish) = afterRetirement else { Issue.record("Expected publication after verified absence"); return }
        #expect(throws: FakeRestoreCloudError.acknowledgmentLost) { try cloud.apply(publish, loseAcknowledgment: true) }
        #expect(try publish.reconcile(with: cloud.head, verifiedAccount: fixture.account) == .applied(cloud.head))
        #expect(cloud.head.head.phase == .active(attempt.target))
        let delayed = fixture.prior.address(for: UUID())
        #expect(!cloud.canReceive(delayed))
        #expect(target.address(for: UUID()).zone != delayed.zone)
    }

    @Test func emptyInitializationRequiresAManifestAndCanAbortWithoutAPriorZone() throws {
        let fixture = try RestoreFixture()
        let empty = try PracticeSyncBaseline(operations: [])
        let generation = PracticeSyncGeneration(number: 1, zone: .init(ownerName: fixture.account.userRecordName), baseline: empty)
        let attempt = PracticeSyncHead.Attempt(id: UUID(), target: generation, prior: nil)
        let head = PracticeSyncHead(account: fixture.account, practiceID: fixture.prior.practiceID,
                                    phase: .staging(attempt), highestAllocatedGeneration: 1)
        let stage = PracticeSyncHeadRevision(head: head, changeTag: "first-stage")
        let target = fixture.binding(for: generation)
        var evidence = PracticeSyncRestoreEvidence(account: fixture.account, practiceID: fixture.prior.practiceID)
        try evidence.observe(stage, verifiedAccount: fixture.account)

        let abort = try PracticeSyncRestore.abort(using: evidence, prior: nil)
        #expect(abort.replacement.phase == .uninitialized)
        #expect(abort.replacement.latestDisposition == .aborted(attempt.id))
        #expect(abort.replacement.highestAllocatedGeneration == 1)
        let missingManifest = fixture.contents(of: target, baseline: empty, includeManifest: false)
        let step = try PracticeSyncRestore.advanceStaging(using: evidence, target: .present(target, missingManifest))
        guard case .writeManifest(let manifest, let revision) = step else { Issue.record("Expected an explicit empty manifest"); return }
        #expect(manifest == PracticeSyncManifest(binding: target) && revision == stage)
        let cutover = try requireCutover(PracticeSyncRestore.advanceStaging(using: evidence,
            target: .present(target, fixture.contents(of: target, baseline: empty))))
        try evidence.observe(PracticeSyncHeadRevision(head: cutover.replacement, changeTag: "first-cutover"), verifiedAccount: fixture.account)
        let forward = try PracticeSyncRestore.advanceCutover(using: evidence, target: .present(target, fixture.contents(of: target, baseline: empty)))
        guard case .publish(let publish) = forward else { Issue.record("Initialization has no zone to retire"); return }
        #expect(publish.replacement.phase == .active(generation))
    }

    @Test func damagedIrreversibleTargetStaysPausedAndOlderHeadProofCannotReactivateThePrior() throws {
        let fixture = try RestoreFixture()
        var cloud = fixture.cloud()
        var evidence = try fixture.evidence(for: cloud.head)
        let original = cloud.head
        let claim = try PracticeSyncRestore.claim(fixture.source, replacing: fixture.prior, using: evidence)
        try cloud.apply(claim)
        try evidence.observe(cloud.head, verifiedAccount: fixture.account)
        let attempt = try fixture.attempt(in: cloud.head)
        let target = fixture.binding(for: attempt.target)
        let baseline = fixture.contents(of: target, baseline: fixture.source)
        try cloud.apply(requireCutover(PracticeSyncRestore.advanceStaging(using: evidence, target: .present(target, baseline))))
        try evidence.observe(cloud.head, verifiedAccount: fixture.account)
        #expect(throws: PracticeSyncRestoreError.recoveryRequired) {
            try PracticeSyncRestore.advanceCutover(using: evidence, target: cloud.read(target))
        }
        #expect(throws: PracticeSyncRestoreError.recoveryRequired) {
            let damaged = fixture.contents(of: target, baseline: fixture.priorBaseline)
            _ = try PracticeSyncRestore.advanceCutover(using: evidence, target: .present(target, damaged))
        }
        #expect(cloud.contains(fixture.prior))
        #expect(throws: PracticeSyncError.headChanged) { try PracticeSyncRestore.claim(fixture.source, replacing: fixture.prior, using: evidence) }
        let saved = evidence
        #expect(throws: PracticeSyncError.missingHead) { try evidence.observe(nil, verifiedAccount: fixture.account) }
        #expect(throws: PracticeSyncRestoreError.evidenceRegressed) { try evidence.observe(original, verifiedAccount: fixture.account) }

        let falseHigherAbort = PracticeSyncHead(account: fixture.account, practiceID: fixture.prior.practiceID,
            phase: .active(fixture.prior.generation), highestAllocatedGeneration: 3, latestDisposition: .aborted(UUID()))
        #expect(throws: PracticeSyncRestoreError.evidenceRegressed) {
            try evidence.observe(PracticeSyncHeadRevision(head: falseHigherAbort, changeTag: "obsolete-binding"), verifiedAccount: fixture.account)
        }
        #expect(evidence == saved)
    }

    private func requireCutover(_ step: PracticeSyncRestoreStagingStep) throws -> PracticeSyncRestoreChange {
        guard case .cutover(let change) = step else { throw PracticeSyncRestoreError.actionUnavailable }
        return change
    }
}

private struct RestoreFixture {
    let account = PracticeSyncAccount(containerIdentifier: "iCloud.dev.slotit.Test", environment: .development, userRecordName: "FakeOwner")
    let prior: PracticeSyncBinding
    let priorBaseline: PracticeSyncBaseline
    let source: PracticeSyncBaseline

    init() throws {
        priorBaseline = try PracticeSyncBaseline(operations: [.init(id: UUID(), recordType: "appointment-v1", payloadJSON: #"{"client":"Taylor Example"}"#)])
        source = try PracticeSyncBaseline(operations: [.init(id: UUID(), recordType: "appointment-v1",
            payloadJSON: #"{"client":"Avery Example","futureOptional":1.000000000000000002}"#)])
        let generation = PracticeSyncGeneration(number: 1, zone: .init(ownerName: account.userRecordName), baseline: priorBaseline)
        prior = PracticeSyncBinding(account: account, practiceID: UUID(), generation: generation)
    }

    func cloud() -> FakeRestoreCloud {
        let head = PracticeSyncHead(account: account, practiceID: prior.practiceID, phase: .active(prior.generation),
                                    highestAllocatedGeneration: 1, latestDisposition: .published(UUID()))
        return FakeRestoreCloud(head: PracticeSyncHeadRevision(head: head, changeTag: "active"),
                                zones: [prior.generation.zone: contents(of: prior, baseline: priorBaseline)])
    }

    func evidence(for revision: PracticeSyncHeadRevision) throws -> PracticeSyncRestoreEvidence {
        var evidence = PracticeSyncRestoreEvidence(accepted: prior)
        try evidence.observe(revision, verifiedAccount: account)
        return evidence
    }

    func attempt(in revision: PracticeSyncHeadRevision) throws -> PracticeSyncHead.Attempt {
        guard case .staging(let attempt) = revision.head.phase else { throw PracticeSyncRestoreError.actionUnavailable }
        return attempt
    }

    func binding(for generation: PracticeSyncGeneration) -> PracticeSyncBinding {
        PracticeSyncBinding(account: account, practiceID: prior.practiceID, generation: generation)
    }

    func contents(of binding: PracticeSyncBinding, baseline: PracticeSyncBaseline, includeManifest: Bool = true) -> PracticeSyncZoneContents {
        let records = baseline.operations.map { PracticeSyncStoredOperation(operation: $0,
            address: binding.address(for: $0.id), isBaseline: true) }
        return PracticeSyncZoneContents(manifest: includeManifest ? PracticeSyncManifest(binding: binding) : nil, operations: records)
    }
}

private enum FakeRestoreCloudError: Error {
    case acknowledgmentLost
}

private struct FakeRestoreCloud {
    private(set) var head: PracticeSyncHeadRevision
    private var zones: [PracticeSyncZoneID: PracticeSyncZoneContents]

    init(head: PracticeSyncHeadRevision, zones: [PracticeSyncZoneID: PracticeSyncZoneContents]) {
        self.head = head
        self.zones = zones
    }

    mutating func apply(_ change: PracticeSyncRestoreChange, loseAcknowledgment: Bool = false) throws {
        guard head == change.expected else { throw PracticeSyncError.headChanged }
        head = PracticeSyncHeadRevision(head: change.replacement, changeTag: UUID().uuidString)
        if loseAcknowledgment { throw FakeRestoreCloudError.acknowledgmentLost }
    }

    mutating func retire(_ authority: PracticeSyncRestoreRetirement, loseAcknowledgment: Bool) throws {
        try authority.verify(against: head, verifiedAccount: head.head.account)
        zones.removeValue(forKey: authority.binding.generation.zone)
        if loseAcknowledgment { throw FakeRestoreCloudError.acknowledgmentLost }
    }

    mutating func set(_ contents: PracticeSyncZoneContents, for binding: PracticeSyncBinding) {
        zones[binding.generation.zone] = contents
    }

    func read(_ binding: PracticeSyncBinding) -> PracticeSyncRestoreZoneEvidence {
        if let contents = zones[binding.generation.zone] { return .present(binding, contents) }
        return .confirmedMissing(binding)
    }

    func contains(_ binding: PracticeSyncBinding) -> Bool { zones[binding.generation.zone] != nil }

    func canReceive(_ address: PracticeSyncRecordAddress) -> Bool { zones[address.zone] != nil }
}
