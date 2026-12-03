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

    public var replacementBinding: PracticeSyncBinding? {
        guard isRestorePending, case .active(let generation) = evidence?.latest?.head.phase,
              generation.number > binding.generation.number else { return nil }
        return PracticeSyncBinding(account: binding.account, practiceID: binding.practiceID, generation: generation)
    }
    private var stagingAttempt: UUID?
    private var needsReplacement: Bool
    // Absent in fences written before exact control evidence was persisted.
    private var evidence: PracticeSyncRestoreEvidence?

    public init(binding: PracticeSyncBinding) {
        self.binding = binding
        self.highestObservedGeneration = binding.generation.number
        self.isRestorePending = false
        self.needsReplacement = false
        self.evidence = PracticeSyncRestoreEvidence(accepted: binding)
    }

    /// A failed or offline lookup must leave the previously persisted observation in place.
    /// Callers persist this result before allowing edits or sends based on it.
    public mutating func observe(_ revision: PracticeSyncHeadRevision?,
                                 verifiedAccount account: PracticeSyncAccount) throws -> Observation {
        guard binding.account == account, binding.generation.zone.ownerName == account.userRecordName
        else { throw PracticeSyncError.wrongAccount }
        guard let revision else { throw PracticeSyncError.missingHead }
        let head = revision.head
        guard head.highestAllocatedGeneration >= highestObservedGeneration,
              evidence.map({ $0.practiceID == binding.practiceID && $0.highestObservedGeneration == highestObservedGeneration }) ?? true
        else { throw PracticeSyncError.invalidHead }
        var verified = evidence ?? PracticeSyncRestoreEvidence(accepted: binding)
        do {
            try verified.observe(revision, verifiedAccount: account)
        } catch PracticeSyncRestoreError.evidenceRegressed, PracticeSyncRestoreError.zoneAlreadyAllocated {
            throw PracticeSyncError.invalidHead
        }
        if evidence == nil { try validateLegacyObservation(head) }

        let observation: Observation
        switch head.phase {
        case .uninitialized:
            throw PracticeSyncError.invalidHead
        case .staging(let attempt), .cutover(let attempt):
            guard attempt.target.number > binding.generation.number, attempt.target.zone != binding.generation.zone
            else { throw PracticeSyncError.invalidHead }
            if case .cutover = head.phase { needsReplacement = true }
            if attempt.prior != binding.generation { needsReplacement = true }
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
        evidence = verified
        return observation
    }

    func requireSuccessor(_ candidate: Self) throws {
        if self == candidate { return }
        guard let revision = candidate.evidence?.latest else { throw PracticeSyncError.headChanged }
        var current = self
        do { _ = try current.observe(revision, verifiedAccount: binding.account) }
        catch { throw PracticeSyncError.headChanged }
        guard current == candidate else { throw PracticeSyncError.headChanged }
    }

    func rebinding(to replacement: PracticeSyncBinding) throws -> Self {
        guard isRestorePending, binding.account == replacement.account, binding.practiceID == replacement.practiceID,
              replacement.generation.number > binding.generation.number,
              evidence?.latest?.head.phase == .active(replacement.generation) else { throw PracticeSyncError.headChanged }
        var next = Self(binding: replacement)
        next.evidence = evidence
        next.highestObservedGeneration = highestObservedGeneration
        return next
    }

    private func validateLegacyObservation(_ head: PracticeSyncHead) throws {
        // Legacy evidence cannot distinguish an already published target from
        // a confirmed cutover. Keep its irreversible boundary until the head
        // proves an active generation at or beyond the saved allocation.
        if needsReplacement {
            switch head.phase {
            case .staging(let attempt), .cutover(let attempt):
                guard head.highestAllocatedGeneration > highestObservedGeneration,
                      let prior = attempt.prior, prior.number >= highestObservedGeneration
                else { throw PracticeSyncError.invalidHead }
            case .active(let generation):
                guard generation.number >= highestObservedGeneration else { throw PracticeSyncError.invalidHead }
            case .uninitialized:
                throw PracticeSyncError.invalidHead
            }
        }

        guard head.highestAllocatedGeneration == highestObservedGeneration,
              highestObservedGeneration > binding.generation.number else { return }
        // Older fences retained the attempt ID but did not retain its zone.
        switch head.phase {
        case .staging(let attempt), .cutover(let attempt):
            guard isRestorePending, attempt.id == stagingAttempt else { throw PracticeSyncError.invalidHead }
        case .active(let generation):
            if !isRestorePending, generation != binding.generation { throw PracticeSyncError.invalidHead }
            if isRestorePending, generation != binding.generation, let stagingAttempt,
               head.latestDisposition != .published(stagingAttempt) { throw PracticeSyncError.invalidHead }
        case .uninitialized:
            throw PracticeSyncError.invalidHead
        }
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
