import Foundation

/// Store this with the accepted projection so positive restore evidence survives a restart.
public struct PracticeSyncWriteFence: Codable, Equatable, Sendable {
    public enum Observation: Equatable, Sendable {
        case active
        case restoring
        case adoptionRequired(PracticeSyncBinding)
    }

    public let binding: PracticeSyncBinding
    public private(set) var highestObservedGeneration: Int
    public private(set) var isRestorePending: Bool
    private var stagingAttempt: UUID?
    private var needsReplacement: Bool

    public init(binding: PracticeSyncBinding) {
        self.binding = binding
        self.highestObservedGeneration = binding.generation.number
        self.isRestorePending = false
        self.needsReplacement = false
    }

    /// A failed or offline lookup must leave the previously persisted observation in place.
    /// Callers persist this result before allowing edits or sends based on it.
    public mutating func observe(_ revision: PracticeSyncHeadRevision?,
                                 verifiedAccount account: PracticeSyncAccount) throws -> Observation {
        guard binding.account == account else { throw PracticeSyncError.wrongAccount }
        guard let revision else { throw PracticeSyncError.missingHead }
        try revision.verify(for: account)
        let head = revision.head
        guard head.practiceID == binding.practiceID else { throw PracticeSyncError.wrongPractice }
        guard head.highestAllocatedGeneration >= highestObservedGeneration else { throw PracticeSyncError.invalidHead }

        let observation: Observation
        switch head.phase {
        case .uninitialized:
            throw PracticeSyncError.invalidHead
        case .staging(let attempt), .cutover(let attempt):
            guard attempt.target.number > binding.generation.number, attempt.target.zone != binding.generation.zone
            else { throw PracticeSyncError.invalidHead }
            if case .cutover = head.phase { needsReplacement = true }
            stagingAttempt = attempt.id
            observation = .restoring
        case .active(let generation):
            if generation == binding.generation {
                if isRestorePending {
                    guard !needsReplacement, case .aborted(let attempt) = head.latestDisposition,
                          highestObservedGeneration < head.highestAllocatedGeneration || attempt == stagingAttempt
                    else { throw PracticeSyncError.invalidHead }
                }
                stagingAttempt = nil
                observation = .active
            } else {
                guard generation.number > binding.generation.number, generation.zone != binding.generation.zone
                else { throw PracticeSyncError.invalidHead }
                needsReplacement = true
                observation = .adoptionRequired(PracticeSyncBinding(account: account, practiceID: head.practiceID,
                                                                     generation: generation))
            }
        }
        highestObservedGeneration = head.highestAllocatedGeneration
        isRestorePending = observation != .active
        return observation
    }

    /// Use the fresh, account-verified head immediately before sending. An offline outbox
    /// entry keeps its original address, even if another generation becomes active.
    public mutating func maySend(_ address: PracticeSyncRecordAddress, under revision: PracticeSyncHeadRevision?,
                                 verifiedAccount account: PracticeSyncAccount) throws -> Bool {
        guard try observe(revision, verifiedAccount: account) == .active,
              let operationID = UUID(uuidString: address.recordName) else { return false }
        return address == binding.address(for: operationID)
    }
}
