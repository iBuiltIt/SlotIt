import Foundation

public protocol PracticeSyncRestoreTransport: PracticeSyncInitializationTransport {
    /// Reverify the account and this exact confirmed Cutover immediately
    /// before acting. Authorizes retirement of only the prior binding.
    func retire(_ command: PracticeSyncRestoreRetirement) async throws
}

public struct PracticeSyncRestorePublication: Equatable, Sendable {
    public let binding: PracticeSyncBinding
    public let activeHead: PracticeSyncHeadRevision
}

/// The owner can authorize only an action checked against this exact cloud revision.
public struct PracticeSyncRecoveryReview: Equatable, Sendable {
    public enum Action: Sendable { case cancel, finish }

    public let revision: PracticeSyncHeadRevision
    public let canCancel: Bool
    public let canFinish: Bool
    public let discardsUnsent: Bool
    public var isCommitted: Bool {
        if case .cutover = revision.head.phase { return true }
        return false
    }
}

public actor PracticeSyncRestoreExecutor {
    private let transport: any PracticeSyncRestoreTransport
    private let store: any PracticeSyncRestoreJournalStore
    private let observeAuthenticatedHead: (@Sendable (PracticeSyncHeadRevision) async throws -> Void)?
    private let prepareClaim: (@Sendable (PracticeSyncRestoreChange) async throws -> Void)?
    private let authorizeClaim: (@Sendable (PracticeSyncRestoreChange) async throws -> Void)?
    private var running = false

    /// The observer runs after evidence is persisted. The idempotent preparation
    /// hook establishes the local hold before submission is started. The
    /// authorization hook runs after that journal change, before the cloud save.
    public init(transport: any PracticeSyncRestoreTransport, store: any PracticeSyncRestoreJournalStore,
                observeAuthenticatedHead: (@Sendable (PracticeSyncHeadRevision) async throws -> Void)? = nil,
                prepareClaim: (@Sendable (PracticeSyncRestoreChange) async throws -> Void)? = nil,
                authorizeClaim: (@Sendable (PracticeSyncRestoreChange) async throws -> Void)? = nil) {
        self.transport = transport
        self.store = store
        self.observeAuthenticatedHead = observeAuthenticatedHead
        self.prepareClaim = prepareClaim
        self.authorizeClaim = authorizeClaim
    }

    /// Start an owner-approved Replace. A retry can omit the source and will
    /// retain the original attempt, target zone, and source already on disk.
    /// Passing a reviewed attempt ID authorizes only continuing that attempt.
    public func replace(_ binding: PracticeSyncBinding, source: PracticeSyncBaseline? = nil,
                        discardUnsent: Bool? = nil, expectedAttemptID: UUID? = nil,
                        isStartOver: Bool = false) async throws -> PracticeSyncRestorePublication {
        try await execute(account: binding.account, practiceID: binding.practiceID, accepted: binding, source: source,
                          discardUnsent: discardUnsent, expectedAttemptID: expectedAttemptID, isStartOver: isStartOver)
    }

    /// Inspect both options without creating a zone, uploading a source or changing the head.
    public func reviewRecovery(_ revision: PracticeSyncHeadRevision) async throws -> PracticeSyncRecoveryReview {
        guard !running else { throw PracticeSyncRestoreError.actionUnavailable }
        running = true
        defer { running = false }
        let head = revision.head
        var state = try await loadVerifiedState(account: head.account, practiceID: head.practiceID)
        guard state.attempt == nil, try await readHead(state: &state) == revision,
              let attempt = state.observedAttempt else { throw PracticeSyncError.headChanged }
        guard let prior = attempt.prior else { throw PracticeSyncError.initializationInProgress }
        let target: PracticeSyncRestoreZoneEvidence?
        do {
            target = try await readZone(state.evidence.binding(for: attempt.target))
        } catch PracticeSyncError.invalidBaseline {
            // A malformed upload cannot authorize Cutover. A separately verified
            // prior copy can still authorize cancellation during Staging.
            target = nil
        }
        let canCancel: Bool
        let canFinish: Bool
        switch head.phase {
        case .staging:
            let earlier = try await readZone(state.evidence.binding(for: prior))
            canCancel = (try? PracticeSyncRestore.abort(using: state.evidence, prior: earlier)) != nil
            canFinish = state.abortIntent == nil && target.flatMap {
                try? PracticeSyncRestore.advanceStaging(using: state.evidence, target: $0)
            } != nil
        case .cutover:
            canCancel = false
            canFinish = target.flatMap {
                try? PracticeSyncRestore.advanceCutover(using: state.evidence, target: $0)
            } != nil
        default: throw PracticeSyncError.headChanged
        }
        guard try await readHead(state: &state) == revision else { throw PracticeSyncError.headChanged }
        guard canCancel || canFinish else { throw PracticeSyncRestoreError.recoveryRequired }
        return PracticeSyncRecoveryReview(revision: revision, canCancel: canCancel, canFinish: canFinish,
            discardsUnsent: attempt.target.discardUnsentThroughGeneration == prior.number)
    }

    public func resolveRecovery(_ review: PracticeSyncRecoveryReview, action: PracticeSyncRecoveryReview.Action)
        async throws -> PracticeSyncBinding {
        let head = review.revision.head
        switch action {
        case .cancel:
            guard review.canCancel, case .staging(let attempt) = head.phase, let prior = attempt.prior
            else { throw PracticeSyncRestoreError.actionUnavailable }
            let binding = PracticeSyncBinding(account: head.account, practiceID: head.practiceID, generation: prior)
            _ = try await abort(binding, attemptID: attempt.id, reviewed: review.revision)
            return binding
        case .finish:
            guard review.canFinish else { throw PracticeSyncRestoreError.actionUnavailable }
            return try await execute(account: head.account, practiceID: head.practiceID, accepted: nil,
                                     source: nil, expectedAttemptID: nil, reviewed: review.revision).binding
        }
    }

    /// Continue a server-observed attempt from a complete target. A fresh device
    /// has no local authority to create a missing target or replace the source.
    public func recover(account: PracticeSyncAccount, practiceID: UUID,
                        expectedAttemptID: UUID? = nil) async throws -> PracticeSyncRestorePublication {
        try await execute(account: account, practiceID: practiceID, accepted: nil, source: nil, expectedAttemptID: expectedAttemptID)
    }

    /// Cancel before any submission of the exact claim. The release callback
    /// must be idempotent so a restart can finish clearing its cancelled claim.
    public func cancelUnsubmittedClaim(_ binding: PracticeSyncBinding, attemptID: UUID,
                                       releaseHold: @Sendable (PracticeSyncRestoreChange) async throws -> Void)
        async throws -> PracticeSyncHeadRevision {
        guard !running else { throw PracticeSyncRestoreError.actionUnavailable }
        running = true
        defer { running = false }
        var state = try await loadVerifiedState(account: binding.account, practiceID: binding.practiceID)
        guard let pending = state.attempt, pending.canCancelBeforeSubmission,
              case .staging(let staged) = pending.claim.replacement.phase, staged.id == attemptID,
              staged.prior == binding.generation, state.abortIntent == nil
        else { throw PracticeSyncRestoreError.actionUnavailable }
        guard try await readHead(state: &state) == pending.claim.expected else { throw PracticeSyncError.headChanged }
        var cancelled = state
        cancelled.attempt?.submission = .cancelled
        try persist(cancelled, in: &state)
        try await releaseHold(pending.claim)
        var finished = state
        finished.attempt = nil
        try persist(finished, in: &state)
        return pending.claim.expected
    }

    /// Abort the exact attempt the owner reviewed. The same request can retry
    /// a lost receipt or finish clearing the journal after a restart.
    public func abort(_ binding: PracticeSyncBinding, attemptID: UUID,
                      reviewed: PracticeSyncHeadRevision? = nil) async throws -> PracticeSyncHeadRevision {
        guard !running else { throw PracticeSyncRestoreError.actionUnavailable }
        running = true
        defer { running = false }
        var state = try await loadVerifiedState(account: binding.account, practiceID: binding.practiceID)
        let head = try await readHead(state: &state)
        if let reviewed, head != reviewed || state.attempt != nil { throw PracticeSyncError.headChanged }
        if head.head.phase == .active(binding.generation), head.head.latestDisposition == .aborted(attemptID) {
            return try await finishAbort(head, restoring: binding, state: &state)
        }
        guard case .staging(let attempt) = head.head.phase, attempt.id == attemptID,
              attempt.prior == binding.generation else { throw PracticeSyncRestoreError.actionUnavailable }
        guard state.attempt.map({ $0.claim.replacement == head.head }) != false else { throw PracticeSyncError.headChanged }

        let prior = try await readZone(binding)
        let change = try PracticeSyncRestore.abort(using: state.evidence, prior: prior)
        guard try await readHead(state: &state) == head else { throw PracticeSyncError.headChanged }
        if let pending = state.abortIntent {
            guard pending == change else { throw PracticeSyncError.headChanged }
        } else {
            var next = state
            next.abortIntent = change
            try persist(next, in: &state)
        }
        let confirmed = try await transition(change, state: &state)
        return try await finishAbort(confirmed, restoring: binding, state: &state)
    }

    private func finishAbort(_ confirmed: PracticeSyncHeadRevision, restoring binding: PracticeSyncBinding,
                             state: inout PracticeSyncRestoreJournalState) async throws -> PracticeSyncHeadRevision {
        if let attempt = state.attempt {
            guard attempt.claim.replacement.abortReplacement == confirmed.head else { throw PracticeSyncError.headChanged }
        }
        if let intent = state.abortIntent {
            guard try intent.reconcile(with: confirmed, verifiedAccount: binding.account) == .applied(confirmed)
            else { throw PracticeSyncError.headChanged }
        }
        let prior = try await readZone(binding)
        guard case .present(_, let contents) = prior, (try? contents.verifiedBaseline(for: binding)) != nil
        else { throw PracticeSyncRestoreError.priorZoneUnverified }
        guard try await readHead(state: &state) == confirmed else { throw PracticeSyncError.headChanged }
        var next = state
        next.attempt = nil
        next.abortIntent = nil
        try persist(next, in: &state)
        return confirmed
    }

    private func execute(account: PracticeSyncAccount, practiceID: UUID, accepted: PracticeSyncBinding?,
                         source: PracticeSyncBaseline?, discardUnsent: Bool? = nil,
                         expectedAttemptID: UUID?, isStartOver: Bool = false,
                         reviewed: PracticeSyncHeadRevision? = nil) async throws -> PracticeSyncRestorePublication {
        guard !running else { throw PracticeSyncRestoreError.actionUnavailable }
        running = true
        defer { running = false }
        var state = try await loadVerifiedState(account: account, practiceID: practiceID)
        var head = try await readHead(state: &state)
        if let reviewed, head != reviewed || state.attempt != nil { throw PracticeSyncError.headChanged }
        guard state.abortIntent == nil, state.attempt?.submission != .cancelled
        else { throw PracticeSyncRestoreError.actionUnavailable }
        if let expectedAttemptID { try requireReviewedAttempt(expectedAttemptID, at: head, pending: state.attempt) }
        if expectedAttemptID == nil, let source, state.attempt == nil, let accepted {
            let claim = try PracticeSyncRestore.claim(source, replacing: accepted, using: state.evidence,
                                                      discardUnsent: discardUnsent == true)
            var next = state
            next.attempt = .init(claim: claim, source: source, confirmedTarget: false, submission: .unsubmitted,
                                 isStartOver: isStartOver ? true : nil)
            try persist(next, in: &state)
        }

        var publishedAttempt: PracticeSyncHead.Attempt?
        if let pending = state.attempt {
            if let source, source != pending.source { throw PracticeSyncError.sourceChanged }
            guard case .staging(let staged) = pending.claim.replacement.phase else { throw PracticeSyncError.invalidHead }
            if let accepted, staged.prior != accepted.generation { throw PracticeSyncError.headChanged }
            if let discardUnsent, let prior = staged.prior,
               discardUnsent != (staged.target.discardUnsentThroughGeneration == prior.number) {
                throw PracticeSyncError.sourceChanged
            }
            if head == pending.claim.expected {
                try await prepareClaim?(pending.claim)
                if pending.submission == .unsubmitted {
                    var submitted = state
                    submitted.attempt?.submission = .started
                    try persist(submitted, in: &state)
                }
                try await authorizeClaim?(pending.claim)
                head = try await transition(pending.claim, state: &state)
            } else {
                let staging = pending.claim.replacement
                let phases = [staging, staging.replacingPhase(.cutover(staged)),
                              staging.replacingPhase(.active(staged.target), disposition: .published(staged.id))]
                guard phases.contains(head.head), head.changeTag != pending.claim.expected.changeTag
                else { throw PracticeSyncError.headChanged }
            }
            publishedAttempt = staged
        } else {
            publishedAttempt = state.observedAttempt
        }

        if case .staging(let attempt) = head.head.phase {
            if let accepted, attempt.prior != accepted.generation { throw PracticeSyncError.headChanged }
            head = try await advanceStaging(attempt: attempt, head: head, state: &state)
        }
        if case .cutover(let attempt) = head.head.phase {
            if let accepted, attempt.prior != accepted.generation { throw PracticeSyncError.headChanged }
            head = try await advanceCutover(attempt: attempt, state: &state)
            publishedAttempt = attempt
        }
        guard let id = expectedAttemptID ?? publishedAttempt?.id, case .active(let active) = head.head.phase,
              head.head.latestDisposition == .published(id),
              publishedAttempt.map({ $0.id != id || $0.target == active }) != false
        else { throw PracticeSyncRestoreError.actionUnavailable }
        let binding = state.evidence.binding(for: active)
        guard let contents = try await transport.contents(of: binding) else { throw PracticeSyncError.missingZone }
        _ = try contents.verifiedBaseline(for: binding)
        guard try await readHead(state: &state) == head else { throw PracticeSyncError.headChanged }
        return PracticeSyncRestorePublication(binding: binding, activeHead: head)
    }

    private func requireReviewedAttempt(_ id: UUID, at head: PracticeSyncHeadRevision, pending: PracticeSyncRestoreJournalState.Attempt?) throws {
        if let pending {
            guard case .staging(let attempt) = pending.claim.replacement.phase, attempt.id == id else { throw PracticeSyncError.headChanged }
            if head == pending.claim.expected { return }
        }
        switch head.head.phase {
        case .staging(let attempt), .cutover(let attempt):
            if attempt.id == id { return }
        case .active:
            if head.head.latestDisposition == .published(id) { return }
        case .uninitialized: break
        }
        throw PracticeSyncError.headChanged
    }

    private func advanceStaging(attempt: PracticeSyncHead.Attempt, head: PracticeSyncHeadRevision,
                                state: inout PracticeSyncRestoreJournalState) async throws -> PracticeSyncHeadRevision {
        let binding = state.evidence.binding(for: attempt.target)
        var contents = try await transport.contents(of: binding)
        if let pending = state.attempt {
            if contents == nil {
                guard !pending.confirmedTarget else { throw PracticeSyncError.missingZone }
                try await transport.createStagingZone(binding, under: head)
                try confirmTarget(in: &state)
                contents = try await transport.contents(of: binding)
                guard contents != nil else { throw PracticeSyncError.missingZone }
            } else {
                try confirmTarget(in: &state)
            }
            if let contents, contents.operations.count < pending.source.operations.count {
                try verifyPartial(contents, of: pending.source, binding: binding)
                try await transport.saveBaseline(pending.source, in: binding, under: head)
                let uploaded = try await transport.contents(of: binding)
                return try await finishStaging(uploaded, binding: binding, state: &state)
            }
        }
        return try await finishStaging(contents, binding: binding, state: &state)
    }

    private func finishStaging(_ contents: PracticeSyncZoneContents?, binding: PracticeSyncBinding,
                               state: inout PracticeSyncRestoreJournalState) async throws -> PracticeSyncHeadRevision {
        guard let contents else { throw PracticeSyncRestoreError.stagedBaselineUnavailable }
        let target = PracticeSyncRestoreZoneEvidence.present(binding, contents)
        var step = try PracticeSyncRestore.advanceStaging(using: state.evidence, target: target)
        if case .writeManifest(let manifest, let staging) = step {
            try await transport.saveManifest(manifest, under: staging)
            let confirmed = try await readZone(binding)
            step = try PracticeSyncRestore.advanceStaging(using: state.evidence, target: confirmed)
        }
        guard case .cutover(let change) = step else { throw PracticeSyncRestoreError.stagedBaselineUnavailable }
        return try await transition(change, state: &state)
    }

    private func advanceCutover(attempt: PracticeSyncHead.Attempt,
                                state: inout PracticeSyncRestoreJournalState) async throws -> PracticeSyncHeadRevision {
        let binding = state.evidence.binding(for: attempt.target)
        let prior = attempt.prior.map { state.evidence.binding(for: $0) }
        let target = try await readZone(binding)
        let earlier = try await readPrior(prior)
        var step = try PracticeSyncRestore.advanceCutover(using: state.evidence, target: target, prior: earlier)
        if case .retire(let retirement) = step {
            let observed = try await readHead(state: &state)
            try retirement.verify(against: observed, verifiedAccount: binding.account)
            let missing = try await retire(retirement)
            let reverifiedTarget = try await readZone(binding)
            step = try PracticeSyncRestore.advanceCutover(using: state.evidence, target: reverifiedTarget, prior: missing)
        }
        guard case .publish(let change) = step else { throw PracticeSyncRestoreError.recoveryRequired }
        return try await transition(change, state: &state)
    }

    private func retire(_ request: PracticeSyncRestoreRetirement) async throws -> PracticeSyncRestoreZoneEvidence {
        var failure: (any Error)?
        do { try await transport.retire(request) }
        catch { failure = error }
        try rethrowScopeFailure(failure)
        let observed = try await readZone(request.binding)
        guard case .confirmedMissing = observed else { throw failure ?? PracticeSyncRestoreError.recoveryRequired }
        return observed
    }

    private func verifyPartial(_ contents: PracticeSyncZoneContents, of source: PracticeSyncBaseline,
                               binding: PracticeSyncBinding) throws {
        let original = Dictionary(uniqueKeysWithValues: source.operations.map { ($0.id, $0) })
        guard contents.manifest == nil, Set(contents.operations.map(\.operation.id)).count == contents.operations.count,
              contents.operations.allSatisfy({ entry in
                  entry.isBaseline && entry.address == binding.address(for: entry.operation.id)
                      && original[entry.operation.id] == entry.operation
              }) else { throw PracticeSyncRestoreError.stagedBaselineUnavailable }
    }

    private func readPrior(_ binding: PracticeSyncBinding?) async throws -> PracticeSyncRestoreZoneEvidence? {
        guard let binding else { return nil }
        return try await readZone(binding)
    }

    private func readZone(_ binding: PracticeSyncBinding) async throws -> PracticeSyncRestoreZoneEvidence {
        if let contents = try await transport.contents(of: binding) { return .present(binding, contents) }
        return .confirmedMissing(binding)
    }

    private func confirmTarget(in state: inout PracticeSyncRestoreJournalState) throws {
        var next = state
        next.attempt?.confirmedTarget = true
        try persist(next, in: &state)
    }

    private func loadVerifiedState(account: PracticeSyncAccount, practiceID: UUID) async throws -> PracticeSyncRestoreJournalState {
        guard try await transport.verifiedAccount() == account else { throw PracticeSyncError.wrongAccount }
        let state = try store.restoreState(for: account, practiceID: practiceID)
        try state.validate(for: account, practiceID: practiceID)
        return state
    }

    private func readHead(state: inout PracticeSyncRestoreJournalState) async throws -> PracticeSyncHeadRevision {
        let account = state.evidence.account
        guard let revision = try await transport.head(for: account) else { throw PracticeSyncError.missingHead }
        var next = state
        try next.evidence.observe(revision, verifiedAccount: account)
        switch revision.head.phase {
        case .staging(let attempt), .cutover(let attempt): next.observedAttempt = attempt
        case .uninitialized, .active: break
        }
        if next.abortIntent?.lostAbort(to: revision) == true { next.abortIntent = nil }
        try persist(next, in: &state)
        try await observeAuthenticatedHead?(revision)
        return revision
    }

    private func transition(_ change: PracticeSyncRestoreChange, state: inout PracticeSyncRestoreJournalState) async throws
        -> PracticeSyncHeadRevision {
        var failure: (any Error)?
        do { try await transport.saveHead(change.replacement, replacing: change.expected) }
        catch { failure = error }
        try rethrowScopeFailure(failure)
        let actual = try await readHead(state: &state)
        switch try change.reconcile(with: actual, verifiedAccount: state.evidence.account) {
        case .applied(let revision): return revision
        case .retrySameChange: throw failure ?? PracticeSyncError.headChanged
        }
    }

    private func rethrowScopeFailure(_ error: (any Error)?) throws {
        switch error as? PracticeSyncError {
        case .wrongAccount, .wrongPractice, .cloudDataPurged, .cloudEncryptionReset:
            if let error { throw error }
        default: break
        }
        if error is CancellationError { throw CancellationError() }
    }

    private func persist(_ next: PracticeSyncRestoreJournalState, in state: inout PracticeSyncRestoreJournalState) throws {
        guard next != state else { return }
        try store.saveRestoreState(next, replacing: state)
        state = next
    }
}
