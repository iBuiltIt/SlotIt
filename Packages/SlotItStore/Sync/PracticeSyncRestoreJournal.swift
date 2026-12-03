import Foundation

public struct PracticeSyncRestoreJournalState: Codable, Equatable, Sendable {
    public struct Attempt: Codable, Equatable, Sendable {
        public let claim: PracticeSyncRestoreChange
        public let source: PracticeSyncBaseline
        public internal(set) var confirmedTarget: Bool

        func validate(for account: PracticeSyncAccount, practiceID: UUID) throws {
            try claim.expected.verify(for: account)
            try claim.replacement.verify(for: account)
            guard claim.expected.head.practiceID == practiceID, claim.replacement.practiceID == practiceID,
                  case .active(let prior) = claim.expected.head.phase,
                  case .staging(let staged) = claim.replacement.phase, staged.prior == prior,
                  claim.expected.head.highestAllocatedGeneration < Int.max,
                  staged.target.number == claim.expected.head.highestAllocatedGeneration + 1,
                  staged.target.baselineCount == source.operations.count, staged.target.baselineDigest == source.digest
            else { throw PracticeSyncError.invalidHead }
        }
    }

    public internal(set) var evidence: PracticeSyncRestoreEvidence
    public internal(set) var attempt: Attempt?
    public internal(set) var observedAttempt: PracticeSyncHead.Attempt?

    public init(account: PracticeSyncAccount, practiceID: UUID) {
        evidence = PracticeSyncRestoreEvidence(account: account, practiceID: practiceID)
    }

    func validate(for account: PracticeSyncAccount, practiceID: UUID) throws {
        guard evidence.account == account else { throw PracticeSyncError.wrongAccount }
        guard evidence.practiceID == practiceID else { throw PracticeSyncError.wrongPractice }
        try attempt?.validate(for: account, practiceID: practiceID)
    }
}

public protocol PracticeSyncRestoreJournalStore: Sendable {
    func restoreState(for account: PracticeSyncAccount, practiceID: UUID) throws -> PracticeSyncRestoreJournalState

    /// Persist exact attempt and source data independently of remote success.
    /// Compare against the previously read state in the same transaction.
    func saveRestoreState(_ state: PracticeSyncRestoreJournalState, replacing previous: PracticeSyncRestoreJournalState) throws
}
