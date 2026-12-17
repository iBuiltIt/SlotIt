import Foundation
import GRDB
@testable import SlotItStore
import Testing

@Suite struct PracticeSyncRestoreExecutorTests {
    @Test func firstPublicationCannotBeReviewedAsAReplacement() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let attempt = PracticeSyncHead.Attempt(id: UUID(), target: fixture.prior.generation, prior: nil)
        let head = PracticeSyncHead(account: fixture.account, practiceID: fixture.prior.practiceID,
                                    phase: .staging(attempt), highestAllocatedGeneration: 1)
        let revision = PracticeSyncHeadRevision(head: head, changeTag: "first")
        let cloud = FakeRestoreTransport(account: fixture.account, revision: revision, zones: [:])
        let executor = PracticeSyncRestoreExecutor(transport: cloud, store: try fixture.journal())
        await #expect(throws: PracticeSyncError.initializationInProgress) {
            try await executor.reviewRecovery(revision)
        }
        #expect(await cloud.revision == revision)
    }

    @Test func unreadableStagingStillAllowsKeepingAVerifiedPrior() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let staged = try fixture.staging()
        let cloud = fixture.cloud(with: staged)
        await cloud.failReading(staged.target, with: .invalidBaseline)
        let executor = PracticeSyncRestoreExecutor(transport: cloud, store: try fixture.journal())
        let review = try await executor.reviewRecovery(staged.head)
        #expect(review.canCancel && !review.canFinish)
        await cloud.failReading(staged.target, with: .cloudEncryptionReset)
        await #expect(throws: PracticeSyncError.cloudEncryptionReset) {
            try await executor.reviewRecovery(staged.head)
        }
        #expect(await cloud.revision == staged.head)
    }

    @Test func cleanSetupShowsTheCloudDiscardDecisionAndHonorsAnUnconfirmedAbort() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let staged = try fixture.staging(discardUnsent: true)
        let cloud = fixture.cloud(with: staged)
        let executor = PracticeSyncRestoreExecutor(transport: cloud, store: try fixture.journal())
        let review = try await executor.reviewRecovery(staged.head)
        #expect(review.discardsUnsent && review.canFinish && review.canCancel)
        await cloud.failBeforeAbort()
        await #expect(throws: FakeLoss.interrupted) {
            try await executor.resolveRecovery(review, action: .cancel)
        }
        let reopened = PracticeSyncRestoreExecutor(transport: cloud, store: try fixture.journal())
        let retry = try await reopened.reviewRecovery(staged.head)
        #expect(retry.canCancel && !retry.canFinish)
        #expect(try await reopened.resolveRecovery(retry, action: .cancel) == fixture.prior)
    }

    @Test func cleanSetupCanOnlyCancelAnIncompleteUploadWithVerifiedPrior() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let staged = try fixture.staging()
        let cloud = fixture.cloud(with: staged)
        await cloud.dropZone(staged.target)
        let executor = PracticeSyncRestoreExecutor(transport: cloud, store: try fixture.journal())
        let review = try await executor.reviewRecovery(staged.head)
        #expect(review.canCancel && !review.canFinish && !review.isCommitted)
        await #expect(throws: PracticeSyncRestoreError.actionUnavailable) {
            try await executor.resolveRecovery(review, action: .finish)
        }
        #expect(try await executor.resolveRecovery(review, action: .cancel) == fixture.prior)
        #expect(await cloud.revision.head.phase == .active(fixture.prior.generation))
        #expect(await cloud.created.isEmpty)
        #expect(await cloud.retired.isEmpty)
    }

    @Test func cleanSetupCanFinishCompleteStagingWithoutInitiatorsManifestOrJournal() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let staged = try fixture.staging()
        let cloud = fixture.cloud(with: staged, manifest: false)
        let review = try await PracticeSyncRestoreExecutor(transport: cloud, store: fixture.journal()).reviewRecovery(staged.head)
        #expect(review.canCancel && review.canFinish && !review.isCommitted)
        #expect(try await cloud.contents(of: staged.target)?.manifest == nil)
        let executor = PracticeSyncRestoreExecutor(transport: cloud, store: try fixture.journal())
        #expect(try await executor.resolveRecovery(review, action: .finish) == staged.target)
        #expect(await cloud.retired.map(\.binding) == [fixture.prior])
        #expect(await cloud.created.isEmpty)
    }

    @Test func cleanSetupRechecksBothCopiesAndTheExactReviewedRevision() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let staged = try fixture.staging()
        let cloud = fixture.cloud(with: staged)
        let executor = PracticeSyncRestoreExecutor(transport: cloud, store: try fixture.journal())
        let review = try await executor.reviewRecovery(staged.head)
        await cloud.dropZone(fixture.prior)
        await #expect(throws: PracticeSyncRestoreError.priorZoneUnverified) {
            try await executor.resolveRecovery(review, action: .cancel)
        }
        #expect(try await !executor.reviewRecovery(staged.head).canCancel)
        try await cloud.saveHead(staged.head.head, replacing: staged.head)
        for action in [PracticeSyncRecoveryReview.Action.cancel, .finish] {
            await #expect(throws: PracticeSyncError.headChanged) {
                try await executor.resolveRecovery(review, action: action)
            }
        }
        #expect(await cloud.retired.isEmpty)
        #expect(await cloud.submittedAborts.isEmpty)
    }

    @Test(arguments: [false, true])
    func cleanSetupAfterCutoverCanOnlyFinishTheVerifiedTarget(priorRetired: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let cutover = try fixture.cutover()
        let cloud = fixture.cloud(with: cutover)
        if priorRetired { await cloud.dropZone(fixture.prior) }
        let executor = PracticeSyncRestoreExecutor(transport: cloud, store: try fixture.journal())
        let review = try await executor.reviewRecovery(cutover.head)
        #expect(review.isCommitted && !review.canCancel && review.canFinish)
        await #expect(throws: PracticeSyncRestoreError.actionUnavailable) {
            try await executor.resolveRecovery(review, action: .cancel)
        }
        #expect(try await executor.resolveRecovery(review, action: .finish) == cutover.target)
        #expect(await cloud.retired.count == (priorRetired ? 0 : 1))
    }

    @Test func lostTargetOrChangedAccountCannotAuthorizeRetirement() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let cutover = try fixture.cutover()
        let cloud = fixture.cloud(with: cutover)
        let executor = PracticeSyncRestoreExecutor(transport: cloud, store: try fixture.journal())
        let review = try await executor.reviewRecovery(cutover.head)
        let other = PracticeSyncAccount(containerIdentifier: fixture.account.containerIdentifier,
                                        environment: .development, userRecordName: "Other")
        let switched = FakeRestoreTransport(account: other, revision: cutover.head, zones: [:])
        await #expect(throws: PracticeSyncError.wrongAccount) {
            try await PracticeSyncRestoreExecutor(transport: switched, store: fixture.journal())
                .resolveRecovery(review, action: .finish)
        }
        await cloud.dropZone(cutover.target)
        await #expect(throws: PracticeSyncRestoreError.recoveryRequired) {
            try await executor.resolveRecovery(review, action: .finish)
        }
        await #expect(throws: PracticeSyncRestoreError.recoveryRequired) {
            try await executor.reviewRecovery(cutover.head)
        }
        #expect(await cloud.contains(fixture.prior))
        #expect(await cloud.retired.isEmpty)
    }

    @Test func startOverTargetSurvivesReopenInOnlyTheInitiatingJournal() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let empty = try PracticeSyncBaseline(operations: [])
        let cloud = fixture.cloud()
        await cloud.failBeforeClaim()
        let journal = try fixture.journal()
        let executor = PracticeSyncRestoreExecutor(transport: cloud, store: journal)
        await #expect(throws: FakeLoss.interrupted) {
            try await executor.replace(fixture.prior, source: empty, discardUnsent: true, isStartOver: true)
        }
        let reopened = try fixture.journal()
        let old = try reopened.restoreState(for: fixture.account, practiceID: fixture.prior.practiceID)
        let intendedTarget = try #require(old.startOverTarget)
        let publication = try await PracticeSyncRestoreExecutor(transport: cloud, store: reopened).replace(fixture.prior)
        #expect(publication.binding == intendedTarget)
        #expect(try reopened.restoreState(for: fixture.account, practiceID: fixture.prior.practiceID).startOverTarget == intendedTarget)

        let peer = try PracticeSyncRestoreLocalJournal(url: fixture.directory.appending(path: "peer.sqlite"))
        #expect(try peer.restoreState(for: fixture.account, practiceID: fixture.prior.practiceID).startOverTarget == nil)
    }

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
        #expect(try journal.restoreState(for: fixture.account, practiceID: fixture.prior.practiceID).startOverTarget == nil)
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

    @Test func restartConfirmsALostAbortReceiptAndTheNextReplaceUsesANewGeneration() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let cloud = fixture.cloud()
        await cloud.interruptUpload()
        let journal = try fixture.journal()
        let executor = PracticeSyncRestoreExecutor(transport: cloud, store: journal)
        await #expect(throws: FakeLoss.interrupted) {
            try await executor.replace(fixture.prior, source: fixture.source)
        }
        let staged = await cloud.revision
        let attempt = try fixture.stagedAttempt(in: staged.head)
        let saved = try journal.restoreState(for: fixture.account, practiceID: fixture.prior.practiceID)
        let original = try #require(saved.attempt)
        let abandoned = try fixture.target(from: original)
        await cloud.loseAbortReceiptAndReadback()
        await #expect(throws: FakeLoss.interrupted) { try await executor.abort(fixture.prior, attemptID: attempt.id) }

        let reopened = try fixture.journal()
        let interrupted = try reopened.restoreState(for: fixture.account, practiceID: fixture.prior.practiceID)
        #expect(interrupted.attempt == original)
        #expect(interrupted.abortIntent?.expected == staged)
        let resumed = PracticeSyncRestoreExecutor(transport: cloud, store: reopened)
        let confirmed = try await resumed.abort(fixture.prior, attemptID: attempt.id)
        #expect(confirmed.head.phase == .active(fixture.prior.generation))
        #expect(confirmed.head.latestDisposition == .aborted(attempt.id))
        #expect(try await resumed.abort(fixture.prior, attemptID: attempt.id) == confirmed)
        #expect(await cloud.submittedAborts.count == 1)
        #expect(await cloud.retired.isEmpty)
        #expect(await cloud.contains(abandoned))
        let cleared = try reopened.restoreState(for: fixture.account, practiceID: fixture.prior.practiceID)
        #expect(cleared.attempt == nil && cleared.abortIntent == nil)
        #expect(cleared.evidence.highestObservedGeneration == abandoned.generation.number)
        #expect(cleared.evidence.hasAllocated(abandoned.generation.zone))

        let replacement = try await resumed.replace(fixture.prior, source: fixture.priorSource)
        #expect(replacement.binding.generation.number == abandoned.generation.number + 1)
        #expect(replacement.binding.generation.zone != abandoned.generation.zone)
        #expect(await cloud.retired.map(\.binding) == [fixture.prior])
    }

    @Test func aPendingAbortFencesForwardProgressAndRetriesTheExactCompareAndSwap() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let staged = try fixture.staging()
        let attempt = try fixture.stagedAttempt(in: staged.head.head)
        let cloud = fixture.cloud(with: staged)
        let journal = try fixture.journal()
        let executor = PracticeSyncRestoreExecutor(transport: cloud, store: journal)
        await cloud.failBeforeAbort()
        await #expect(throws: FakeLoss.interrupted) { try await executor.abort(fixture.prior, attemptID: attempt.id) }
        let pending = try journal.restoreState(for: fixture.account, practiceID: fixture.prior.practiceID)
        let intent = try #require(pending.abortIntent)
        var erased = pending
        erased.abortIntent = nil
        #expect(throws: PracticeSyncError.headChanged) { try journal.saveRestoreState(erased, replacing: pending) }
        await #expect(throws: PracticeSyncRestoreError.actionUnavailable) {
            try await executor.recover(account: fixture.account, practiceID: fixture.prior.practiceID)
        }
        #expect(await cloud.revision == staged.head)
        #expect(await cloud.retired.isEmpty)

        let confirmed = try await executor.abort(fixture.prior, attemptID: attempt.id)
        #expect(confirmed.head == intent.replacement)
        #expect(await cloud.submittedAborts == [intent, intent])
    }

    @Test func cutoverWinningTheAbortRaceLeavesForwardRecoveryAvailable() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let staged = try fixture.staging()
        let attempt = try fixture.stagedAttempt(in: staged.head.head)
        let cloud = fixture.cloud(with: staged)
        let journal = try fixture.journal()
        let executor = PracticeSyncRestoreExecutor(transport: cloud, store: journal)
        await cloud.cutoverOnAbort()
        await #expect(throws: PracticeSyncError.headChanged) { try await executor.abort(fixture.prior, attemptID: attempt.id) }
        let confirmed = await cloud.revision
        #expect(confirmed.head.phase == .cutover(attempt))
        let observed = try journal.restoreState(for: fixture.account, practiceID: fixture.prior.practiceID)
        #expect(observed.evidence.latest == confirmed && observed.abortIntent == nil)
        #expect(await cloud.retired.isEmpty)
        await #expect(throws: PracticeSyncRestoreError.actionUnavailable) {
            try await executor.abort(fixture.prior, attemptID: attempt.id)
        }
        #expect(try await executor.recover(account: fixture.account, practiceID: fixture.prior.practiceID).binding == staged.target)
        #expect(await cloud.retired.map(\.binding) == [fixture.prior])
    }

    @Test func abortRequiresTheReviewedAttemptAndVerifiedPriorBaseline() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let staged = try fixture.staging()
        let attempt = try fixture.stagedAttempt(in: staged.head.head)
        let cloud = fixture.cloud(with: staged)
        let journal = try fixture.journal()
        let executor = PracticeSyncRestoreExecutor(transport: cloud, store: journal)
        await #expect(throws: PracticeSyncRestoreError.actionUnavailable) {
            try await executor.abort(fixture.prior, attemptID: UUID())
        }
        await cloud.dropZone(fixture.prior)
        await #expect(throws: PracticeSyncRestoreError.priorZoneUnverified) {
            try await executor.abort(fixture.prior, attemptID: attempt.id)
        }
        #expect(await cloud.revision == staged.head)
        #expect(await cloud.retired.isEmpty)
        #expect(await cloud.submittedAborts.isEmpty)
        #expect(try journal.restoreState(for: fixture.account, practiceID: fixture.prior.practiceID).abortIntent == nil)
    }

    @Test func authorizationAndObservationRunAfterDurableEvidenceAndCanPauseRemoteEffects() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let cloud = fixture.cloud()
        let journal = try fixture.journal()
        let hooks = RestoreHooks(journal: journal)
        let executor = PracticeSyncRestoreExecutor(transport: cloud, store: journal,
            observeAuthenticatedHead: { try await hooks.observe($0) }, prepareClaim: { try await hooks.prepare($0) },
            authorizeClaim: { try await hooks.authorize($0) })

        await #expect(throws: FakeLoss.interrupted) { try await executor.replace(fixture.prior, source: fixture.source) }
        let journaled = try journal.restoreState(for: fixture.account, practiceID: fixture.prior.practiceID)
        let exact = try #require(journaled.attempt?.claim)
        #expect(await cloud.claimedHeads.isEmpty)
        #expect(await cloud.created.isEmpty)
        #expect(await cloud.revision == fixture.active)

        await #expect(throws: FakeLoss.interrupted) { try await executor.replace(fixture.prior) }
        #expect(await cloud.claimedHeads == [exact.replacement])
        let staged = await cloud.revision
        #expect(try journal.restoreState(for: fixture.account, practiceID: fixture.prior.practiceID).evidence.latest == staged)
        #expect(await cloud.created.isEmpty)

        let confirmed = try await executor.replace(fixture.prior)
        #expect(await hooks.prepared == [.unsubmitted, .started])
        #expect(await hooks.claims == [exact, exact])
        #expect(await hooks.observed.last == confirmed.activeHead)
        #expect(await cloud.created == [confirmed.binding])
    }

    @Test func cancellingAnUnsubmittedClaimSurvivesAnInterruptionAfterReleasingTheHold() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let cloud = fixture.cloud()
        let journal = try fixture.journal()
        let hold = RestoreHold(journal: journal)
        let executor = PracticeSyncRestoreExecutor(transport: cloud, store: journal, prepareClaim: { try await hold.prepare($0) })
        await #expect(throws: FakeLoss.interrupted) { try await executor.replace(fixture.prior, source: fixture.source) }
        let saved = try journal.restoreState(for: fixture.account, practiceID: fixture.prior.practiceID)
        let pending = try #require(saved.attempt)
        let attempt = try fixture.stagedAttempt(in: pending.claim.replacement)
        #expect(pending.submission == .unsubmitted)
        #expect(pending.canCancelBeforeSubmission)
        #expect(await hold.held == pending.claim)

        await #expect(throws: FakeLoss.interrupted) {
            try await executor.cancelUnsubmittedClaim(fixture.prior, attemptID: attempt.id, releaseHold: { try await hold.release($0) })
        }
        let reopened = try fixture.journal()
        let paused = try reopened.restoreState(for: fixture.account, practiceID: fixture.prior.practiceID)
        #expect(paused.attempt?.submission == .cancelled)
        #expect(paused.attempt?.canCancelBeforeSubmission == true)
        #expect(paused.attempt?.claim == pending.claim)
        #expect(await hold.held == nil)
        let resumed = PracticeSyncRestoreExecutor(transport: cloud, store: reopened)
        await #expect(throws: PracticeSyncRestoreError.actionUnavailable) { try await resumed.replace(fixture.prior) }
        let active = try await resumed.cancelUnsubmittedClaim(fixture.prior, attemptID: attempt.id,
                                                              releaseHold: { try await hold.release($0) })
        #expect(active == fixture.active)
        #expect(await hold.releases == [pending.claim, pending.claim])
        #expect(await cloud.claimedHeads.isEmpty)
        #expect(await cloud.created.isEmpty)
        #expect(try reopened.restoreState(for: fixture.account, practiceID: fixture.prior.practiceID).attempt == nil)
        let replacement = try await resumed.replace(fixture.prior, source: fixture.priorSource)
        #expect(replacement.binding.generation.number == 2)
    }

    @Test(arguments: [false, true])
    func cancellingAClaimWithPossibleSubmissionLeavesItsExactJournalAndHold(legacy: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let cloud = fixture.cloud()
        await cloud.failBeforeClaim()
        let journal = try fixture.journal()
        let executor = PracticeSyncRestoreExecutor(transport: cloud, store: journal)
        await #expect(throws: FakeLoss.interrupted) { try await executor.replace(fixture.prior, source: fixture.source) }
        var saved = try journal.restoreState(for: fixture.account, practiceID: fixture.prior.practiceID)
        #expect(saved.attempt?.submission == .started)
        if legacy {
            saved.attempt?.submission = nil
            let json = try JSONEncoder().encode(saved)
            let db = try DatabaseQueue(path: fixture.journalURL.path)
            try await db.write { try $0.execute(sql: "UPDATE practice_sync_restore SET state = ?", arguments: [json]) }
        }
        let pending = try #require(saved.attempt)
        let attempt = try fixture.stagedAttempt(in: pending.claim.replacement)
        #expect(!pending.canCancelBeforeSubmission)
        #expect(await cloud.revision == pending.claim.expected)
        let reopened = try fixture.journal()
        let resumed = PracticeSyncRestoreExecutor(transport: cloud, store: reopened)
        await #expect(throws: PracticeSyncRestoreError.actionUnavailable) {
            try await resumed.cancelUnsubmittedClaim(fixture.prior, attemptID: attempt.id, releaseHold: { _ in throw FakeLoss.interrupted })
        }
        #expect(try reopened.restoreState(for: fixture.account, practiceID: fixture.prior.practiceID) == saved)
        #expect(await cloud.claimedHeads == [pending.claim.replacement])
        #expect(await cloud.created.isEmpty)
    }

    @Test func aReviewedResumeRequiresTheExactRemoteAttemptAndAcceptsItsPublication() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let staged = try fixture.staging()
        let attempt = try fixture.stagedAttempt(in: staged.head.head)
        let cloud = fixture.cloud(with: staged, manifest: false)
        let journal = try fixture.journal()
        let executor = PracticeSyncRestoreExecutor(transport: cloud, store: journal)
        await #expect(throws: PracticeSyncError.headChanged) {
            try await executor.recover(account: fixture.account, practiceID: fixture.prior.practiceID, expectedAttemptID: UUID())
        }
        #expect(await cloud.revision == staged.head)
        #expect(try await cloud.contents(of: staged.target)?.manifest == nil)
        #expect(await cloud.retired.isEmpty)

        let published = try await executor.recover(account: fixture.account, practiceID: fixture.prior.practiceID,
                                                  expectedAttemptID: attempt.id)
        let fresh = try PracticeSyncRestoreLocalJournal(url: fixture.directory.appending(path: "after-publication.sqlite"))
        let freshExecutor = PracticeSyncRestoreExecutor(transport: cloud, store: fresh)
        #expect(try await freshExecutor.recover(account: fixture.account, practiceID: fixture.prior.practiceID,
                                                expectedAttemptID: attempt.id) == published)
        #expect(await cloud.retired.map(\.binding) == [fixture.prior])
    }

    @Test func aReviewedResumeRequiresTheExactJournaledClaimBeforeItCanRetrySubmission() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let cloud = fixture.cloud()
        await cloud.failBeforeClaim()
        let journal = try fixture.journal()
        let executor = PracticeSyncRestoreExecutor(transport: cloud, store: journal)
        await #expect(throws: FakeLoss.interrupted) { try await executor.replace(fixture.prior, source: fixture.source) }
        let pending = try #require(journal.restoreState(for: fixture.account, practiceID: fixture.prior.practiceID).attempt)
        let reviewed = try fixture.stagedAttempt(in: pending.claim.replacement)
        await #expect(throws: PracticeSyncError.headChanged) { try await executor.replace(fixture.prior, expectedAttemptID: UUID()) }
        #expect(await cloud.claimedHeads == [pending.claim.replacement])
        #expect(await cloud.created.isEmpty)
        let published = try await executor.replace(fixture.prior, expectedAttemptID: reviewed.id)
        #expect(published.binding.generation == reviewed.target)
        #expect(try await executor.replace(fixture.prior, expectedAttemptID: reviewed.id) == published)
        #expect(await cloud.claimedHeads == [pending.claim.replacement, pending.claim.replacement])
    }
}

private struct Fixture {
    let account = PracticeSyncAccount(containerIdentifier: "iCloud.dev.slotit.Fake", environment: .development, userRecordName: "FakeOwner")
    let priorSource: PracticeSyncBaseline
    let source: PracticeSyncBaseline
    let prior: PracticeSyncBinding
    let active: PracticeSyncHeadRevision
    let directory: URL
    var journalURL: URL { directory.appending(path: "restore.sqlite") }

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
        try PracticeSyncRestoreLocalJournal(url: journalURL)
    }

    func cleanUp() { try? FileManager.default.removeItem(at: directory) }

    func staging(discardUnsent: Bool = false) throws -> (head: PracticeSyncHeadRevision, target: PracticeSyncBinding) {
        var evidence = PracticeSyncRestoreEvidence(accepted: prior)
        try evidence.observe(active, verifiedAccount: account)
        let claim = try PracticeSyncRestore.claim(source, replacing: prior, using: evidence, discardUnsent: discardUnsent)
        guard case .staging(let attempt) = claim.replacement.phase else { throw PracticeSyncError.invalidHead }
        return (PracticeSyncHeadRevision(head: claim.replacement, changeTag: "staging"),
                evidence.binding(for: attempt.target))
    }

    func cutover() throws -> (head: PracticeSyncHeadRevision, target: PracticeSyncBinding) {
        let (staged, target) = try staging()
        guard case .staging(let attempt) = staged.head.phase else { throw PracticeSyncError.invalidHead }
        return (PracticeSyncHeadRevision(head: staged.head.replacingPhase(.cutover(attempt)), changeTag: "cutover"), target)
    }

    func stagedAttempt(in head: PracticeSyncHead) throws -> PracticeSyncHead.Attempt {
        guard case .staging(let attempt) = head.phase else { throw PracticeSyncError.invalidHead }
        return attempt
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

private actor RestoreHold {
    let journal: PracticeSyncRestoreLocalJournal
    private(set) var held: PracticeSyncRestoreChange?
    private(set) var releases: [PracticeSyncRestoreChange] = []

    init(journal: PracticeSyncRestoreLocalJournal) { self.journal = journal }

    func prepare(_ claim: PracticeSyncRestoreChange) throws {
        let state = try journal.restoreState(for: claim.expected.head.account, practiceID: claim.expected.head.practiceID)
        guard state.attempt?.submission == .unsubmitted, state.attempt?.claim == claim else { throw PracticeSyncError.headChanged }
        held = claim
        throw FakeLoss.interrupted
    }

    func release(_ claim: PracticeSyncRestoreChange) throws {
        let state = try journal.restoreState(for: claim.expected.head.account, practiceID: claim.expected.head.practiceID)
        guard state.attempt?.submission == .cancelled, state.attempt?.claim == claim else { throw PracticeSyncError.headChanged }
        releases.append(claim)
        if held == claim {
            held = nil
            throw FakeLoss.interrupted
        }
    }
}

private actor RestoreHooks {
    let journal: PracticeSyncRestoreLocalJournal
    private(set) var prepared: [PracticeSyncRestoreJournalState.Attempt.Submission] = []
    private(set) var claims: [PracticeSyncRestoreChange] = []
    private(set) var observed: [PracticeSyncHeadRevision] = []
    private var pauseStaging = true

    init(journal: PracticeSyncRestoreLocalJournal) { self.journal = journal }

    func prepare(_ claim: PracticeSyncRestoreChange) throws {
        let state = try journal.restoreState(for: claim.expected.head.account, practiceID: claim.expected.head.practiceID)
        guard state.attempt?.claim == claim, let submission = state.attempt?.submission else { throw PracticeSyncError.headChanged }
        prepared.append(submission)
    }

    func authorize(_ claim: PracticeSyncRestoreChange) throws {
        let state = try journal.restoreState(for: claim.expected.head.account, practiceID: claim.expected.head.practiceID)
        guard state.attempt?.claim == claim, state.attempt?.submission == .started else { throw PracticeSyncError.headChanged }
        claims.append(claim)
        if claims.count == 1 { throw FakeLoss.interrupted }
    }

    func observe(_ head: PracticeSyncHeadRevision) throws {
        let state = try journal.restoreState(for: head.head.account, practiceID: head.head.practiceID)
        guard state.evidence.latest == head else { throw PracticeSyncError.headChanged }
        observed.append(head)
        if pauseStaging, case .staging = head.head.phase {
            pauseStaging = false
            throw FakeLoss.interrupted
        }
    }
}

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
    private(set) var submittedAborts: [PracticeSyncRestoreChange] = []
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
    private var failAbort = false
    private var loseAbortAndNextRead = false
    private var failRead = false
    private var raceCutover = false
    private var readErrors: [PracticeSyncZoneID: PracticeSyncError] = [:]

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
    func failBeforeAbort() { failAbort = true }
    func loseAbortReceiptAndReadback() { loseAbortAndNextRead = true }
    func cutoverOnAbort() { raceCutover = true }
    func contains(_ binding: PracticeSyncBinding) -> Bool { zones[binding.generation.zone] != nil }
    func dropZone(_ binding: PracticeSyncBinding) { zones.removeValue(forKey: binding.generation.zone) }
    func failReading(_ binding: PracticeSyncBinding, with error: PracticeSyncError) { readErrors[binding.generation.zone] = error }
    func operationCount(in binding: PracticeSyncBinding) -> Int { zones[binding.generation.zone]?.operations.count ?? 0 }

    func verifiedAccount() -> PracticeSyncAccount { account }

    func head(for account: PracticeSyncAccount) throws -> PracticeSyncHeadRevision? {
        guard account == self.account else { throw PracticeSyncError.wrongAccount }
        if failRead {
            failRead = false
            throw FakeLoss.interrupted
        }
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
        if case .aborted = head.latestDisposition, let previous, case .staging(let attempt) = previous.head.phase {
            submittedAborts.append(.init(expected: previous, replacement: head))
            if failAbort {
                failAbort = false
                throw FakeLoss.interrupted
            }
            if raceCutover {
                revision = PracticeSyncHeadRevision(head: previous.head.replacingPhase(.cutover(attempt)), changeTag: UUID().uuidString)
                throw PracticeSyncError.headChanged
            }
            if loseAbortAndNextRead {
                loseAbortAndNextRead = false
                failRead = true
                revision = PracticeSyncHeadRevision(head: head, changeTag: UUID().uuidString)
                throw FakeLoss.interrupted
            }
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
        if let error = readErrors[binding.generation.zone] { throw error }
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
