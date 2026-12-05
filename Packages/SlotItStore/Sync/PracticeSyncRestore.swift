import Foundation

/// A transport may construct these observations only after a read scoped to
/// the exact account and zone. Timeouts and permission failures remain errors.
public enum PracticeSyncRestoreZoneEvidence: Sendable {
    case present(PracticeSyncBinding, PracticeSyncZoneContents)
    case confirmedMissing(PracticeSyncBinding)

    var binding: PracticeSyncBinding {
        switch self {
        case .present(let binding, _), .confirmedMissing(let binding): binding
        }
    }
}

public struct PracticeSyncRestoreChange: Codable, Equatable, Sendable {
    public enum Outcome: Equatable, Sendable {
        case applied(PracticeSyncHeadRevision)
        case retrySameChange
    }

    public let expected: PracticeSyncHeadRevision
    public let replacement: PracticeSyncHead

    /// After a failed or ambiguous save, use a fresh lookup. A retry keeps the
    /// same change tag, attempt ID, generation, and zone.
    public func reconcile(with revision: PracticeSyncHeadRevision?, verifiedAccount: PracticeSyncAccount) throws -> Outcome {
        guard verifiedAccount == expected.head.account else { throw PracticeSyncError.wrongAccount }
        guard let revision else { throw PracticeSyncError.missingHead }
        try expected.verify(for: verifiedAccount)
        try replacement.verify(for: verifiedAccount)
        try revision.verify(for: verifiedAccount)
        guard revision.head.practiceID == expected.head.practiceID, replacement.practiceID == expected.head.practiceID
        else { throw PracticeSyncError.wrongPractice }
        if revision == expected { return .retrySameChange }
        if revision.head == replacement, revision.changeTag != expected.changeTag { return .applied(revision) }
        throw PracticeSyncError.headChanged
    }
}

public struct PracticeSyncRestoreRetirement: Equatable, Sendable {
    public let binding: PracticeSyncBinding
    public let confirmedCutover: PracticeSyncHeadRevision

    /// Recheck immediately before deletion. The instruction addresses only the
    /// prior zone of this exact, still-confirmed Cutover.
    public func verify(against revision: PracticeSyncHeadRevision?, verifiedAccount: PracticeSyncAccount) throws {
        guard verifiedAccount == binding.account else { throw PracticeSyncError.wrongAccount }
        guard let revision else { throw PracticeSyncError.missingHead }
        try revision.verify(for: verifiedAccount)
        guard revision == confirmedCutover, revision.head.practiceID == binding.practiceID,
              case .cutover(let attempt) = revision.head.phase, attempt.prior == binding.generation
        else { throw PracticeSyncError.headChanged }
    }
}

public enum PracticeSyncRestoreStagingStep: Sendable {
    case writeManifest(PracticeSyncManifest, under: PracticeSyncHeadRevision)
    case cutover(PracticeSyncRestoreChange)
}

public enum PracticeSyncRestoreForwardStep: Sendable {
    case retire(PracticeSyncRestoreRetirement)
    case publish(PracticeSyncRestoreChange)
}

/// Pure decisions for owner-approved Mac Replace and same-account recovery.
/// The caller supplies verified evidence, persists the journal, and performs
/// conditional CloudKit operations. These decisions never perform I/O.
public enum PracticeSyncRestore {
    public static func claim(_ source: PracticeSyncBaseline, replacing binding: PracticeSyncBinding,
                             using evidence: PracticeSyncRestoreEvidence, discardUnsent: Bool = false, attemptID: UUID = UUID(),
                             zoneID: UUID = UUID()) throws -> PracticeSyncRestoreChange {
        guard evidence.account == binding.account else { throw PracticeSyncError.wrongAccount }
        guard evidence.practiceID == binding.practiceID else { throw PracticeSyncError.wrongPractice }
        guard let current = evidence.latest else { throw PracticeSyncError.missingHead }
        guard current.head.phase == .active(binding.generation) else { throw PracticeSyncError.headChanged }
        guard evidence.highestObservedGeneration < Int.max else { throw PracticeSyncRestoreError.generationExhausted }
        let zone = PracticeSyncZoneID(ownerName: binding.account.userRecordName, id: zoneID)
        guard !evidence.hasAllocated(zone) else { throw PracticeSyncRestoreError.zoneAlreadyAllocated }
        let cutoff = discardUnsent ? binding.generation.number : binding.generation.discardUnsentThroughGeneration
        let target = PracticeSyncGeneration(number: evidence.highestObservedGeneration + 1, zone: zone, baseline: source,
                                            discardUnsentThroughGeneration: cutoff)
        let attempt = PracticeSyncHead.Attempt(id: attemptID, target: target, prior: binding.generation)
        let head = PracticeSyncHead(account: binding.account, practiceID: binding.practiceID,
                                    phase: .staging(attempt), highestAllocatedGeneration: target.number)
        return PracticeSyncRestoreChange(expected: current, replacement: head)
    }

    /// A Mac with the original backup may resume Staging with these same bytes.
    /// The durable journal controls whether a target zone may still be created.
    public static func verifyStagingSource(_ source: PracticeSyncBaseline, using evidence: PracticeSyncRestoreEvidence)
        throws -> PracticeSyncBinding {
        guard let revision = evidence.latest, case .staging(let attempt) = revision.head.phase
        else { throw PracticeSyncRestoreError.actionUnavailable }
        guard source.operations.count == attempt.target.baselineCount, source.digest == attempt.target.baselineDigest
        else { throw PracticeSyncRestoreError.stagedBaselineUnavailable }
        return evidence.binding(for: attempt.target)
    }

    public static func abort(using evidence: PracticeSyncRestoreEvidence, prior: PracticeSyncRestoreZoneEvidence?)
        throws -> PracticeSyncRestoreChange {
        guard let current = evidence.latest, case .staging(let attempt) = current.head.phase
        else { throw PracticeSyncRestoreError.actionUnavailable }
        let phase: PracticeSyncHead.Phase
        if let generation = attempt.prior {
            let binding = evidence.binding(for: generation)
            if let prior, prior.binding != binding { throw PracticeSyncRestoreError.wrongZoneEvidence }
            guard case .present(_, let contents) = prior,
                  (try? contents.verifiedBaseline(for: binding)) != nil else { throw PracticeSyncRestoreError.priorZoneUnverified }
            phase = .active(generation)
        } else {
            guard prior == nil else { throw PracticeSyncRestoreError.wrongZoneEvidence }
            phase = .uninitialized
        }
        return PracticeSyncRestoreChange(expected: current,
                                         replacement: current.head.replacingPhase(phase, disposition: .aborted(attempt.id)))
    }

    public static func advanceStaging(using evidence: PracticeSyncRestoreEvidence, target targetEvidence: PracticeSyncRestoreZoneEvidence)
        throws -> PracticeSyncRestoreStagingStep {
        guard let revision = evidence.latest, case .staging(let attempt) = revision.head.phase
        else { throw PracticeSyncRestoreError.actionUnavailable }
        let binding = evidence.binding(for: attempt.target)
        guard targetEvidence.binding == binding else { throw PracticeSyncRestoreError.wrongZoneEvidence }
        guard case .present(_, let contents) = targetEvidence, contents.operations.allSatisfy(\.isBaseline)
        else { throw PracticeSyncRestoreError.stagedBaselineUnavailable }

        // An intact staged baseline lets a second Mac fill a missing manifest.
        // Cutover still requires an observed server copy of the manifest.
        if contents.manifest == nil {
            let manifest = PracticeSyncManifest(binding: binding)
            let candidate = PracticeSyncZoneContents(manifest: manifest, operations: contents.operations)
            guard (try? candidate.verifiedBaseline(for: binding)) != nil else { throw PracticeSyncRestoreError.stagedBaselineUnavailable }
            return .writeManifest(manifest, under: revision)
        }
        guard (try? contents.verifiedBaseline(for: binding)) != nil else { throw PracticeSyncRestoreError.stagedBaselineUnavailable }
        return .cutover(PracticeSyncRestoreChange(expected: revision, replacement: revision.head.replacingPhase(.cutover(attempt))))
    }

    /// A new attempt for a damaged Cutover needs a durable supersession marker
    /// carrying the irreversible decision and exact prior binding. Until that
    /// head format exists, the confirmed Cutover remains in recoveryRequired.
    public static func advanceCutover(using evidence: PracticeSyncRestoreEvidence, target targetEvidence: PracticeSyncRestoreZoneEvidence,
                                      prior priorEvidence: PracticeSyncRestoreZoneEvidence? = nil) throws -> PracticeSyncRestoreForwardStep {
        guard let revision = evidence.latest, case .cutover(let attempt) = revision.head.phase
        else { throw PracticeSyncRestoreError.actionUnavailable }
        let target = evidence.binding(for: attempt.target)
        guard targetEvidence.binding == target else { throw PracticeSyncRestoreError.wrongZoneEvidence }
        guard case .present(_, let contents) = targetEvidence, contents.operations.allSatisfy(\.isBaseline),
              (try? contents.verifiedBaseline(for: target)) != nil else { throw PracticeSyncRestoreError.recoveryRequired }

        if let generation = attempt.prior {
            let prior = evidence.binding(for: generation)
            if let priorEvidence, priorEvidence.binding != prior { throw PracticeSyncRestoreError.wrongZoneEvidence }
            // An exact absence check also permits resuming after a lost retirement acknowledgment.
            guard case .confirmedMissing = priorEvidence else {
                return .retire(PracticeSyncRestoreRetirement(binding: prior, confirmedCutover: revision))
            }
        } else if priorEvidence != nil {
            throw PracticeSyncRestoreError.wrongZoneEvidence
        }
        let head = revision.head.replacingPhase(.active(attempt.target), disposition: .published(attempt.id))
        return .publish(PracticeSyncRestoreChange(expected: revision, replacement: head))
    }
}
