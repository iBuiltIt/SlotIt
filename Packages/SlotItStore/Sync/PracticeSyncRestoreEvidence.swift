import Foundation

public enum PracticeSyncRestoreError: Error, Equatable, Sendable {
    case actionUnavailable, evidenceRegressed, generationExhausted, zoneAlreadyAllocated
    case wrongZoneEvidence, priorZoneUnverified, stagedBaselineUnavailable, recoveryRequired
}

/// Persist this evidence after reading a fresh, account-verified control head.
/// In particular, a newer allocation or a confirmed irreversible cutover
/// must remain known even if the control zone later becomes unavailable.
public struct PracticeSyncRestoreEvidence: Codable, Equatable, Sendable {
    public let account: PracticeSyncAccount
    public let practiceID: UUID
    public private(set) var latest: PracticeSyncHeadRevision?
    public private(set) var highestObservedGeneration: Int

    private var minimumActive: PracticeSyncGeneration?
    private var allocations: [Int: PracticeSyncGeneration]
    private var abandoned: Set<Int>

    public init(account: PracticeSyncAccount, practiceID: UUID) {
        self.account = account
        self.practiceID = practiceID
        self.highestObservedGeneration = 0
        self.allocations = [:]
        self.abandoned = []
    }

    public init(accepted binding: PracticeSyncBinding) {
        self.init(account: binding.account, practiceID: binding.practiceID)
        highestObservedGeneration = binding.generation.number
        minimumActive = binding.generation
        allocations[binding.generation.number] = binding.generation
    }

    public mutating func observe(_ revision: PracticeSyncHeadRevision?, verifiedAccount: PracticeSyncAccount) throws {
        guard verifiedAccount == account else { throw PracticeSyncError.wrongAccount }
        guard let revision else { throw PracticeSyncError.missingHead }
        try revision.verify(for: account)
        let next = revision.head
        guard next.practiceID == practiceID else { throw PracticeSyncError.wrongPractice }
        guard next.highestAllocatedGeneration >= highestObservedGeneration else { throw PracticeSyncRestoreError.evidenceRegressed }
        if next.highestAllocatedGeneration == highestObservedGeneration, let previous = latest?.head,
           !Self.canFollow(previous, with: next) {
            throw PracticeSyncRestoreError.evidenceRegressed
        }

        var recorded = allocations
        var nextMinimum = minimumActive
        switch next.phase {
        case .uninitialized:
            guard minimumActive == nil else { throw PracticeSyncRestoreError.evidenceRegressed }
        case .staging(let attempt):
            try validatePrior(attempt.prior)
            try record(attempt.target, in: &recorded)
            if let prior = attempt.prior {
                try record(prior, in: &recorded)
                nextMinimum = prior
            }
        case .cutover(let attempt):
            // The same confirmed Cutover continues to name its older, retired binding.
            if attempt.target == minimumActive {
                guard latest?.head.phase == .cutover(attempt) else { throw PracticeSyncRestoreError.evidenceRegressed }
            } else {
                try validatePrior(attempt.prior)
            }
            try record(attempt.target, in: &recorded)
            if let prior = attempt.prior { try record(prior, in: &recorded) }
            nextMinimum = attempt.target
        case .active(let active):
            try validatePrior(active)
            try record(active, in: &recorded)
            nextMinimum = active
        }

        latest = revision
        highestObservedGeneration = next.highestAllocatedGeneration
        minimumActive = nextMinimum
        allocations = recorded
        if case .aborted = next.latestDisposition { abandoned.insert(next.highestAllocatedGeneration) }
    }

    func hasAllocated(_ zone: PracticeSyncZoneID) -> Bool { allocations.values.contains { $0.zone == zone } }

    func binding(for generation: PracticeSyncGeneration) -> PracticeSyncBinding {
        PracticeSyncBinding(account: account, practiceID: practiceID, generation: generation)
    }

    private func validatePrior(_ generation: PracticeSyncGeneration?) throws {
        guard let minimumActive else { return }
        guard let generation,
              generation == minimumActive || generation.number > minimumActive.number else {
            throw PracticeSyncRestoreError.evidenceRegressed
        }
    }

    private func record(_ generation: PracticeSyncGeneration, in allocations: inout [Int: PracticeSyncGeneration]) throws {
        guard generation.zone.ownerName == account.userRecordName else { throw PracticeSyncError.wrongAccount }
        guard !abandoned.contains(generation.number) else { throw PracticeSyncRestoreError.evidenceRegressed }
        if let seen = allocations[generation.number] {
            guard seen == generation else { throw PracticeSyncRestoreError.evidenceRegressed }
        } else if allocations.values.contains(where: { $0.zone == generation.zone }) {
            throw PracticeSyncRestoreError.zoneAlreadyAllocated
        }
        allocations[generation.number] = generation
    }

    private static func canFollow(_ previous: PracticeSyncHead, with next: PracticeSyncHead) -> Bool {
        if previous == next { return true }
        switch previous.phase {
        case .staging(let attempt):
            if next.phase == .cutover(attempt) { return true }
            let abortPhase = attempt.prior.map(PracticeSyncHead.Phase.active) ?? .uninitialized
            if next.phase == abortPhase, next.latestDisposition == .aborted(attempt.id) { return true }
            return next.phase == .active(attempt.target) && next.latestDisposition == .published(attempt.id)
        case .cutover(let attempt):
            return next.phase == .active(attempt.target) && next.latestDisposition == .published(attempt.id)
        case .uninitialized, .active:
            return false
        }
    }
}
