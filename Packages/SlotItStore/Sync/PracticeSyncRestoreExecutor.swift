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

public actor PracticeSyncRestoreExecutor {
    private let transport: any PracticeSyncRestoreTransport
    private let store: any PracticeSyncRestoreJournalStore
    private var running = false

    public init(transport: any PracticeSyncRestoreTransport, store: any PracticeSyncRestoreJournalStore) {
        self.transport = transport
        self.store = store
    }

    /// Start an owner-approved Replace. A retry can omit the source and will
    /// retain the original attempt, target zone, and source already on disk.
    public func replace(_ binding: PracticeSyncBinding, source: PracticeSyncBaseline? = nil) async throws -> PracticeSyncRestorePublication {
        try await execute(account: binding.account, practiceID: binding.practiceID, accepted: binding, source: source)
    }

    /// Continue a server-observed attempt from a complete target. A fresh Mac
    /// has no local authority to create a missing target or replace the source.
    public func recover(account: PracticeSyncAccount, practiceID: UUID) async throws -> PracticeSyncRestorePublication {
        try await execute(account: account, practiceID: practiceID, accepted: nil, source: nil)
    }

    private func execute(account: PracticeSyncAccount, practiceID: UUID, accepted: PracticeSyncBinding?,
                         source: PracticeSyncBaseline?) async throws -> PracticeSyncRestorePublication {
        guard !running else { throw PracticeSyncRestoreError.actionUnavailable }
        running = true
        defer { running = false }
        guard try await transport.verifiedAccount() == account else { throw PracticeSyncError.wrongAccount }
        var state = try store.restoreState(for: account, practiceID: practiceID)
        try state.validate(for: account, practiceID: practiceID)
        var head = try await readHead(state: &state)
        if let source, state.attempt == nil, let accepted {
            let claim = try PracticeSyncRestore.claim(source, replacing: accepted, using: state.evidence)
            var next = state
            next.attempt = .init(claim: claim, source: source, confirmedTarget: false)
            try persist(next, in: &state)
        }

        var publishedAttempt: PracticeSyncHead.Attempt?
        if let pending = state.attempt {
            if let source, source != pending.source { throw PracticeSyncError.sourceChanged }
            guard case .staging(let staged) = pending.claim.replacement.phase else { throw PracticeSyncError.invalidHead }
            if let accepted, staged.prior != accepted.generation { throw PracticeSyncError.headChanged }
            if head == pending.claim.expected {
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
        guard let publishedAttempt, head.head.phase == .active(publishedAttempt.target),
              head.head.latestDisposition == .published(publishedAttempt.id) else { throw PracticeSyncRestoreError.actionUnavailable }
        let binding = state.evidence.binding(for: publishedAttempt.target)
        guard let contents = try await transport.contents(of: binding) else { throw PracticeSyncError.missingZone }
        _ = try contents.verifiedBaseline(for: binding)
        guard try await readHead(state: &state) == head else { throw PracticeSyncError.headChanged }
        return PracticeSyncRestorePublication(binding: binding, activeHead: head)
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

    private func readHead(state: inout PracticeSyncRestoreJournalState) async throws -> PracticeSyncHeadRevision {
        let account = state.evidence.account
        guard let revision = try await transport.head(for: account) else { throw PracticeSyncError.missingHead }
        var next = state
        try next.evidence.observe(revision, verifiedAccount: account)
        switch revision.head.phase {
        case .staging(let attempt), .cutover(let attempt): next.observedAttempt = attempt
        case .uninitialized, .active: break
        }
        try persist(next, in: &state)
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
