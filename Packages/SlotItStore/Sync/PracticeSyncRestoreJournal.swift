import Foundation

public struct PracticeSyncRestoreJournalState: Codable, Equatable, Sendable {
    public struct Attempt: Codable, Equatable, Sendable {
        enum Submission: String, Codable, Sendable { case unsubmitted, started, cancelled }

        public let claim: PracticeSyncRestoreChange
        public let source: PracticeSyncBaseline
        public internal(set) var confirmedTarget: Bool
        // Older journals omit this field. Their claims may have been submitted.
        var submission: Submission?
        // Local intent. Older journals and backups do not identify a Start Over.
        let isStartOver: Bool?

        /// Whether the executor can check the original Active head and release
        /// this claim's local hold without an authenticated server abort.
        public var canCancelBeforeSubmission: Bool { submission == .unsubmitted || submission == .cancelled }

        func validate(for account: PracticeSyncAccount, practiceID: UUID) throws {
            try claim.expected.verify(for: account)
            try claim.replacement.verify(for: account)
            guard claim.expected.head.practiceID == practiceID, claim.replacement.practiceID == practiceID,
                  case .active(let prior) = claim.expected.head.phase,
                  case .staging(let staged) = claim.replacement.phase, staged.prior == prior,
                  claim.expected.head.highestAllocatedGeneration < Int.max,
                  staged.target.number == claim.expected.head.highestAllocatedGeneration + 1,
                  staged.target.baselineCount == source.operations.count, staged.target.baselineDigest == source.digest,
                  !confirmedTarget || submission == nil || submission == .started
            else { throw PracticeSyncError.invalidHead }
        }
    }

    public internal(set) var evidence: PracticeSyncRestoreEvidence
    public internal(set) var attempt: Attempt?
    public internal(set) var observedAttempt: PracticeSyncHead.Attempt?
    public internal(set) var abortIntent: PracticeSyncRestoreChange?

    public var startOverTarget: PracticeSyncBinding? {
        guard let attempt, attempt.isStartOver == true,
              case .staging(let staged) = attempt.claim.replacement.phase else { return nil }
        return evidence.binding(for: staged.target)
    }

    public init(account: PracticeSyncAccount, practiceID: UUID) {
        evidence = PracticeSyncRestoreEvidence(account: account, practiceID: practiceID)
    }

    func validate(for account: PracticeSyncAccount, practiceID: UUID) throws {
        guard evidence.account == account else { throw PracticeSyncError.wrongAccount }
        guard evidence.practiceID == practiceID else { throw PracticeSyncError.wrongPractice }
        try attempt?.validate(for: account, practiceID: practiceID)
        if let abortIntent {
            try abortIntent.expected.verify(for: account)
            try abortIntent.replacement.verify(for: account)
            guard abortIntent.expected.head.practiceID == practiceID,
                  abortIntent.expected.head.abortReplacement == abortIntent.replacement,
                  attempt.map({ $0.claim.replacement == abortIntent.expected.head }) != false
            else { throw PracticeSyncError.invalidHead }
        }
    }
}

extension PracticeSyncHead {
    var abortReplacement: PracticeSyncHead? {
        guard case .staging(let attempt) = phase, let prior = attempt.prior else { return nil }
        return replacingPhase(.active(prior), disposition: .aborted(attempt.id))
    }
}

extension PracticeSyncRestoreChange {
    func lostAbort(to revision: PracticeSyncHeadRevision) -> Bool {
        guard case .staging(let attempt) = expected.head.phase, revision.changeTag != expected.changeTag else { return false }
        return revision.head == expected.head.replacingPhase(.cutover(attempt)) ||
            revision.head == expected.head.replacingPhase(.active(attempt.target), disposition: .published(attempt.id))
    }
}

public protocol PracticeSyncRestoreJournalStore: Sendable {
    func restoreState(for account: PracticeSyncAccount, practiceID: UUID) throws -> PracticeSyncRestoreJournalState

    /// Persist exact attempt and source data independently of remote success.
    /// Compare against the previously read state in the same transaction.
    func saveRestoreState(_ state: PracticeSyncRestoreJournalState, replacing previous: PracticeSyncRestoreJournalState) throws
}
