import Foundation

/// The transport verifies the expected account for every request. A nil head or
/// zone means confirmed absence. Account, network, and data-loss errors throw.
public protocol PracticeSyncInitializationTransport: Sendable {
    func verifiedAccount() async throws -> PracticeSyncAccount
    func head(for account: PracticeSyncAccount) async throws -> PracticeSyncHeadRevision?

    /// Save conditionally against the exact server revision, or only if absent when it is nil.
    func saveHead(_ head: PracticeSyncHead, replacing revision: PracticeSyncHeadRevision?) async throws

    /// Only the named staging attempt can create this zone. Accept the same existing
    /// zone after a lost acknowledgment. Never create a zone for an ordinary edit.
    func createStagingZone(_ binding: PracticeSyncBinding, under staging: PracticeSyncHeadRevision) async throws

    /// Immutable, idempotent saves. A record already present must match the original payload and address.
    func saveBaseline(_ baseline: PracticeSyncBaseline, in binding: PracticeSyncBinding,
                      under staging: PracticeSyncHeadRevision) async throws
    func saveManifest(_ manifest: PracticeSyncManifest, under staging: PracticeSyncHeadRevision) async throws

    /// Read the entire zone, following all continuation tokens before returning.
    func contents(of binding: PracticeSyncBinding) async throws -> PracticeSyncZoneContents?
}

public struct PracticeSyncInitializationState: Codable, Equatable, Sendable {
    public struct Journal: Codable, Equatable, Sendable {
        public let stagingHead: PracticeSyncHead
        public let expectedPrevious: PracticeSyncHeadRevision?
        public let baseline: PracticeSyncBaseline
        public fileprivate(set) var confirmedZoneCreation: Bool
    }

    public var acceptedBinding: PracticeSyncBinding?
    public fileprivate(set) var hasObservedHead: Bool
    public fileprivate(set) var observedPracticeID: UUID?
    public fileprivate(set) var highestObservedGeneration: Int?
    public fileprivate(set) var journal: Journal?

    public init(acceptedBinding: PracticeSyncBinding? = nil, hasObservedHead: Bool = false) {
        self.acceptedBinding = acceptedBinding
        self.hasObservedHead = hasObservedHead || acceptedBinding != nil
        self.observedPracticeID = acceptedBinding?.practiceID
        self.highestObservedGeneration = acceptedBinding?.generation.number
    }
}

public protocol PracticeSyncInitializationStore: Sendable {
    func initializationState(for account: PracticeSyncAccount) throws -> PracticeSyncInitializationState

    /// Persist the state for its verified owner. A new journal must be recorded
    /// atomically with pausing local edits and confirming its source still matches the practice.
    /// Throw if another session changed the previous state.
    func saveInitializationState(_ state: PracticeSyncInitializationState, for account: PracticeSyncAccount,
                                 replacing previous: PracticeSyncInitializationState) throws
}

public actor PracticeSyncInitializer {
    private let transport: any PracticeSyncInitializationTransport
    private let store: any PracticeSyncInitializationStore
    private var isPublishing = false

    public init(transport: any PracticeSyncInitializationTransport, store: any PracticeSyncInitializationStore) {
        self.transport = transport
        self.store = store
    }

    /// Call from the approved Mac setup flow. A retry can omit the source because
    /// the first attempt already recorded its exact baseline and target locally.
    /// The local store clears the journal only as part of adopting the returned binding.
    public func publish(account: PracticeSyncAccount, practiceID: UUID, zoneOwnerName: String,
                        source: PracticeSyncBaseline? = nil) async throws -> PracticeSyncBinding {
        guard !isPublishing else { throw PracticeSyncError.initializationInProgress }
        isPublishing = true
        defer { isPublishing = false }
        guard try await transport.verifiedAccount() == account else { throw PracticeSyncError.wrongAccount }

        var state = try store.initializationState(for: account)
        guard state.acceptedBinding == nil else { throw PracticeSyncError.initializationUnavailable }
        var current = try await readHead(for: account, state: &state)

        if state.journal == nil {
            guard let source else { throw PracticeSyncError.initializationUnavailable }
            if let current {
                guard current.head.practiceID == practiceID else { throw PracticeSyncError.wrongPractice }
                guard current.head.phase == .uninitialized else { throw PracticeSyncError.initializationUnavailable }
            } else if state.hasObservedHead {
                throw PracticeSyncError.missingHead
            }
            let highest = current?.head.highestAllocatedGeneration ?? 0
            guard highest < Int.max else { throw PracticeSyncError.invalidHead }
            let zone = PracticeSyncZoneID(ownerName: zoneOwnerName)
            let target = PracticeSyncGeneration(number: highest + 1, zone: zone, baseline: source)
            let attempt = PracticeSyncHead.Attempt(id: UUID(), target: target, prior: nil)
            let staging = PracticeSyncHead(account: account, practiceID: practiceID, phase: .staging(attempt),
                                           highestAllocatedGeneration: target.number)
            try staging.verify(for: account)
            let previous = state
            state.journal = .init(stagingHead: staging, expectedPrevious: current, baseline: source, confirmedZoneCreation: false)
            try store.saveInitializationState(state, for: account, replacing: previous)
        }

        guard let journal = state.journal, journal.stagingHead.practiceID == practiceID,
              case .staging(let attempt) = journal.stagingHead.phase, attempt.prior == nil,
              attempt.target.baselineCount == journal.baseline.operations.count,
              attempt.target.baselineDigest == journal.baseline.digest,
              attempt.target.zone.ownerName == zoneOwnerName else { throw PracticeSyncError.invalidHead }
        try journal.stagingHead.verify(for: account)
        if let expected = journal.expectedPrevious {
            try expected.verify(for: account)
            guard expected.head.practiceID == practiceID, expected.head.phase == .uninitialized,
                  expected.head.highestAllocatedGeneration == attempt.target.number - 1
            else { throw PracticeSyncError.invalidHead }
        } else if attempt.target.number != 1 {
            throw PracticeSyncError.invalidHead
        }
        if let source, source != journal.baseline { throw PracticeSyncError.sourceChanged }

        let staging = journal.stagingHead
        let cutover = staging.replacingPhase(.cutover(attempt))
        let active = staging.replacingPhase(.active(attempt.target), disposition: .published(attempt.id))
        let binding = PracticeSyncBinding(account: account, practiceID: practiceID, generation: attempt.target)
        if current == journal.expectedPrevious {
            guard current != nil || !state.hasObservedHead else { throw PracticeSyncError.missingHead }
            current = try await transition(to: staging, from: current, state: &state)
        }
        guard let observed = current else { throw PracticeSyncError.missingHead }

        switch observed.head {
        case staging:
            if !journal.confirmedZoneCreation {
                try await transport.createStagingZone(binding, under: observed)
                let previous = state
                state.journal?.confirmedZoneCreation = true
                try store.saveInitializationState(state, for: account, replacing: previous)
            } else if try await transport.contents(of: binding) == nil {
                throw PracticeSyncError.missingZone
            }
            try await transport.saveBaseline(journal.baseline, in: binding, under: observed)
            try await transport.saveManifest(PracticeSyncManifest(binding: binding), under: observed)
            try await verifyBaseline(of: binding)
            let committed = try await transition(to: cutover, from: observed, state: &state)
            current = try await transition(to: active, from: committed, state: &state)
        case cutover:
            try await verifyBaseline(of: binding)
            current = try await transition(to: active, from: observed, state: &state)
        case active:
            break
        default:
            throw PracticeSyncError.headChanged
        }

        try await verifyBaseline(of: binding)
        guard try await readHead(for: account, state: &state) == current else { throw PracticeSyncError.headChanged }
        return binding
    }

    private func verifyBaseline(of binding: PracticeSyncBinding) async throws {
        guard let contents = try await transport.contents(of: binding) else { throw PracticeSyncError.missingZone }
        _ = try contents.verifiedBaseline(for: binding)
    }

    private func markObserved(_ state: inout PracticeSyncInitializationState, for account: PracticeSyncAccount) throws {
        guard !state.hasObservedHead else { return }
        let previous = state
        state.hasObservedHead = true
        try store.saveInitializationState(state, for: account, replacing: previous)
    }

    private func recordVerifiedHead(_ head: PracticeSyncHead,
                                    state: inout PracticeSyncInitializationState) throws {
        guard state.observedPracticeID == nil || state.observedPracticeID == head.practiceID
        else { throw PracticeSyncError.wrongPractice }
        guard state.highestObservedGeneration.map({ $0 <= head.highestAllocatedGeneration }) ?? true
        else { throw PracticeSyncError.invalidHead }
        guard state.observedPracticeID == nil || state.highestObservedGeneration != head.highestAllocatedGeneration else { return }
        let previous = state
        state.observedPracticeID = head.practiceID
        state.highestObservedGeneration = head.highestAllocatedGeneration
        try store.saveInitializationState(state, for: head.account, replacing: previous)
    }

    private func readHead(for account: PracticeSyncAccount,
                          state: inout PracticeSyncInitializationState) async throws -> PracticeSyncHeadRevision? {
        let revision: PracticeSyncHeadRevision?
        do {
            revision = try await transport.head(for: account)
        } catch let error as PracticeSyncError {
            if error == .invalidHead || error == .cloudDataPurged || error == .cloudEncryptionReset {
                try markObserved(&state, for: account)
            }
            throw error
        }
        if let revision {
            try markObserved(&state, for: account)
            try revision.verify(for: account)
            try recordVerifiedHead(revision.head, state: &state)
        }
        return revision
    }

    private func transition(to head: PracticeSyncHead, from previous: PracticeSyncHeadRevision?,
                            state: inout PracticeSyncInitializationState) async throws -> PracticeSyncHeadRevision {
        do {
            try await transport.saveHead(head, replacing: previous)
        } catch {
            if let syncError = error as? PracticeSyncError,
               syncError == .cloudDataPurged || syncError == .cloudEncryptionReset {
                try markObserved(&state, for: head.account)
                throw syncError
            }
            // The server may have committed just before the acknowledgment was lost.
            if let observed = try await readHead(for: head.account, state: &state), observed.head == head {
                return observed
            }
            throw error
        }
        try markObserved(&state, for: head.account)
        try recordVerifiedHead(head, state: &state)
        guard let observed = try await readHead(for: head.account, state: &state), observed.head == head else {
            throw PracticeSyncError.headChanged
        }
        return observed
    }
}
