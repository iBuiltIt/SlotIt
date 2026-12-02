import Foundation
import SlotItPoCDomain
import SlotItPoCStore

struct PracticeHead: Codable, Equatable, Sendable {
    enum Phase: String, Codable, Sendable { case uninitialized, active, staging, cutover }
    enum Disposition: String, Codable, Sendable { case published, aborted }
    let account: String
    let practice: UUID
    var phase: Phase
    var highest: Int
    var target: PracticeZoneBinding?
    var prior: PracticeZoneBinding?
    var attempt: UUID?
    var disposition: Disposition?
    var recoveringCutover = false
}

struct PracticeHeadRevision: Equatable, Sendable {
    let head: PracticeHead
    /// Opaque server change tag of the record that was read.
    let tag: Data
}

/// A final transport check can observe a restore after the coordinator checked the active zone.
struct RotationPreflightChanged: Error {
    let revision: PracticeHeadRevision?
}

/// Identifies the account and the exact control record shown for a restore decision.
package struct RestoreTarget: Equatable, Sendable {
    fileprivate let account: String
    fileprivate let revision: PracticeHeadRevision?
    package var allowsAbort: Bool { revision?.head.phase == .staging && revision?.head.recoveringCutover == false }
    package var isStaging: Bool { revision?.head.phase == .staging }
    package var isCutover: Bool { revision?.head.phase == .cutover }
}

struct PracticeZoneContents: Sendable {
    var baseline: [SyncRecord] = []
    var later: [SyncRecord] = []
    var raw: [UUID: String] = [:]
    var manifest: SyncRecord?
}

/// Called after read-only preflight, immediately before one immutable cloud write.
typealias ReserveOrdinaryUpload = @Sendable ([UUID]) throws -> Set<UUID>

protocol PracticeRotationTransport: Sendable {
    func head() async throws -> PracticeHeadRevision?
    /// Create only on absence or change only under the expected server change tag.
    func publish(_ head: PracticeHead, replacing: PracticeHeadRevision?) async throws
    func createZone(_ binding: PracticeZoneBinding) async throws
    /// Nil means a confirmed absent zone. Other failures throw.
    func contents(_ binding: PracticeZoneBinding) async throws -> PracticeZoneContents?
    /// Create immutable missing baseline records, retaining original IDs and exact raw payloads.
    func stage(_ snapshot: SnapshotEnvelope, in binding: PracticeZoneBinding) async throws
    func writeManifest(_ binding: PracticeZoneBinding) async throws
    func retireZone(_ binding: PracticeZoneBinding) async throws
    func sendOrdinary(_ records: [SyncRecord], raw: [UUID: String], in binding: PracticeZoneBinding,
                      reserve: @escaping ReserveOrdinaryUpload) async throws -> [UUID]
}

enum RotationFailure: LocalizedError {
    case changed, missingHead, wrongPractice, invalidHead, damagedTarget, missingPrior, recoveryRequired, unavailable, staged

    var errorDescription: String? {
        switch self {
        case .changed: "Another restore changed the practice. Refresh to see its current state."
        case .missingHead: "The practice could not be found in iCloud. Local work is being kept."
        case .wrongPractice: "This cloud practice does not match the open practice."
        case .invalidHead: "The cloud restore record is incomplete."
        case .damagedTarget: "The complete, verified restore copy is unavailable."
        case .missingPrior: "The previous practice could not be verified. Restore remains paused."
        case .recoveryRequired: "Choose a verified snapshot to recover this restore."
        case .unavailable: "The requested restore action is unavailable at this stage."
        case .staged: "A restore is in progress. This device is showing the previous practice."
        }
    }
}

private struct RotationJournal: Codable {
    let claim: PracticeHead
    let expectedTag: Data?
    // Older journals did not record whether their absent-head claim had already succeeded.
    let mayCreateAbsentHead: Bool?
    let source: SnapshotEnvelope
}

private extension PracticeZoneBinding {
    var isValid: Bool {
        let prefix = "SlotItPoC-Data-"
        return generation > 0 && count >= 0 && zone.hasPrefix(prefix)
            && UUID(uuidString: String(zone.dropFirst(prefix.count))) != nil
            && digest.count == 64 && digest.allSatisfy { "0123456789abcdef".contains($0) }
    }
}

extension PracticeZoneContents {
    func checkedBaseline(_ target: PracticeZoneBinding, requireManifest: Bool) throws -> SnapshotEnvelope {
        let ids = Set(baseline.compactMap(\.opId))
        let laterIDs = Set(later.compactMap(\.opId))
        guard ids.count == baseline.count, laterIDs.count == later.count, ids.isDisjoint(with: laterIDs),
              baseline.count == target.count, later.allSatisfy({ $0.authoredGeneration == target.generation })
        else { throw RotationFailure.damagedTarget }
        if manifest != nil || requireManifest {
            guard manifest == .generation(generation: target.generation, contentHash: target.digest, opCount: target.count)
            else { throw RotationFailure.damagedTarget }
        }
        let appointments = baseline.compactMap { if case .appointment(let op) = $0 { op } else { nil as AppointmentOp? } }
        let ledger = baseline.compactMap { if case .ledger(let op) = $0 { op } else { nil as LedgerOp? } }
        let snapshot = SnapshotEnvelope(zoneName: target.zone, generation: target.generation,
                                        appointmentOps: appointments, ledgerOps: ledger,
                                        rawPayloads: raw.filter { ids.contains($0.key) }, contentHash: target.digest)
        try snapshot.verified()
        return snapshot
    }
}

final class PracticeRotation: @unchecked Sendable {
    let store: LocalStore
    private let account: String
    private let cloud: any PracticeRotationTransport

    init(store: LocalStore, account: String, cloud: any PracticeRotationTransport) {
        self.store = store
        self.account = account
        self.cloud = cloud
    }

    private func localBinding() throws -> LocalPracticeBinding? {
        try store.rotationState().binding.map { try JSONDecoder().decode(LocalPracticeBinding.self, from: $0) }
    }

    private func journal() throws -> RotationJournal? {
        try store.rotationState().journal.map { try JSONDecoder().decode(RotationJournal.self, from: $0) }
    }

    private func saveJournal(for claim: PracticeHead, tag: Data?, source: SnapshotEnvelope,
                             mayCreateAbsentHead: Bool = false) throws {
        let journal = RotationJournal(claim: claim, expectedTag: tag, mayCreateAbsentHead: mayCreateAbsentHead,
                                      source: source)
        try store.setRotationJournal(JSONEncoder().encode(journal), paused: true)
    }

    /// Observing any control record ends the right to retry a create-on-absence.
    /// A successful publication also ends it, even if the following read fails.
    private func closeAbsentClaim(_ data: Data?) throws {
        guard let data else { return }
        let pending = try JSONDecoder().decode(RotationJournal.self, from: data)
        if pending.mayCreateAbsentHead == true {
            try saveJournal(for: pending.claim, tag: pending.expectedTag, source: pending.source)
        }
    }

    private func revision(retryingAbsentClaim attempt: UUID? = nil) async throws -> PracticeHeadRevision? {
        guard store.accountID == account, store.canAccessPractice else { throw AccountStoreError.differentOwner }
        let result: PracticeHeadRevision?
        do { result = try await cloud.head() }
        catch RotationFailure.invalidHead {
            try closeAbsentClaim(store.rotationState().journal)
            try store.setRotationPaused(true)
            throw RotationFailure.invalidHead
        }
        return try observe(result, retryingAbsentClaim: attempt)
    }

    private func observe(_ result: PracticeHeadRevision?, retryingAbsentClaim attempt: UUID? = nil) throws -> PracticeHeadRevision? {
        let state = try store.rotationState()
        let binding = try state.binding.map { try JSONDecoder().decode(LocalPracticeBinding.self, from: $0) }
        guard let result else {
            if try binding == nil && store.acceptedGeneration() == nil && !store.hasObservedControlHead() {
                if state.journal == nil && !state.paused { return nil }
                if let attempt, let data = state.journal {
                    let pending = try JSONDecoder().decode(RotationJournal.self, from: data)
                    if pending.mayCreateAbsentHead == true, pending.expectedTag == nil,
                       pending.claim.attempt == attempt { return nil }
                }
            }
            try store.setRotationPaused(true)
            throw RotationFailure.missingHead
        }
        try closeAbsentClaim(state.journal)
        let head = result.head
        guard head.account == account, binding == nil || binding?.practice == head.practice else {
            try store.setRotationPaused(true)
            throw RotationFailure.wrongPractice
        }
        let phaseIsValid = switch head.phase {
        case .uninitialized: head.target == nil && head.prior == nil && binding == nil
        case .active: head.target != nil && head.prior == nil
        case .staging, .cutover: head.attempt != nil && head.target?.generation == head.highest
        }
        guard phaseIsValid, head.highest >= 0,
              head.target.map({ $0.isValid && $0.generation <= head.highest }) ?? true,
              head.prior.map({ $0.isValid && $0.generation < (head.target?.generation ?? 0) && $0.zone != head.target?.zone }) ?? true
        else {
            try store.setRotationPaused(true)
            throw RotationFailure.invalidHead
        }
        let mustPause = switch head.phase {
        case .staging, .cutover: true
        case .active: binding?.zone != head.target
        case .uninitialized: false
        }
        guard try store.observeControlHead(practice: head.practice, highest: head.highest, pauseEdits: mustPause)
        else { throw RotationFailure.invalidHead }
        return result
    }

    func reviewTarget() async throws -> RestoreTarget {
        try await RestoreTarget(account: account, revision: revision())
    }

    private func revision(matching target: RestoreTarget?) async throws -> PracticeHeadRevision? {
        let observed = try await reviewTarget()
        guard target == nil || target == observed else { throw RotationFailure.changed }
        return observed.revision
    }

    func mayInitialize() async throws -> Bool {
        guard try store.rotationState().journal == nil, try localBinding() == nil else { return false }
        let phase = try await revision()?.head.phase
        return phase == nil || phase == .uninitialized
    }

    private func transition(_ next: PracticeHead, replacing old: PracticeHeadRevision?) async throws -> PracticeHeadRevision {
        do { try await cloud.publish(next, replacing: old) }
        catch {
            if CloudKitAdapter.cloudDataLoss(error) != nil { throw error }
            // A timeout or conflict can be an acknowledged-on-server transition.
            if let observed = try await revision(), observed.head == next { return observed }
            throw error
        }
        if old == nil { try closeAbsentClaim(store.rotationState().journal) }
        guard let observed = try await revision(), observed.head == next else { throw RotationFailure.changed }
        return observed
    }

    /// Called only after the Mac has confirmed the exact source. A new recovery attempt after
    /// an irreversible cutover also requires a fresh, explicit replacement confirmation.
    func begin(_ source: SnapshotEnvelope, recovering: Bool = false, reviewed: RestoreTarget? = nil) async throws {
        try source.verified()
        let old = try await revision(matching: reviewed)
        let prior = old?.head
        if recovering {
            guard let prior, prior.phase == .cutover, let damaged = prior.target else { throw RotationFailure.unavailable }
            // Only confirmed absence or failed content verification justifies abandoning the
            // irreversible attempt. Connectivity or permission errors leave the attempt intact.
            do {
                if let contents = try await cloud.contents(damaged),
                   (try? contents.checkedBaseline(damaged, requireManifest: true)) != nil { throw RotationFailure.unavailable }
            } catch RotationFailure.damagedTarget {
                // The transport reached this zone and found a malformed or deleted immutable record.
            }
        } else {
            guard prior == nil || prior?.phase == .active || prior?.phase == .uninitialized
            else { throw RotationFailure.unavailable }
        }
        if let prior, prior.phase == .active {
            guard try localBinding() == LocalPracticeBinding(practice: prior.practice, zone: prior.target!)
            else { throw RotationFailure.changed }
        }
        let highest = prior?.highest ?? 0
        guard highest < Int.max else { throw RotationFailure.invalidHead }
        let attempt = UUID()
        let target = PracticeZoneBinding(generation: highest + 1, zone: "SlotItPoC-Data-" + UUID().uuidString,
                                         count: source.opCount, digest: source.contentHash)
        let claim = PracticeHead(account: account, practice: prior?.practice ?? UUID(), phase: .staging,
                                 highest: target.generation, target: target,
                                 prior: recovering ? prior?.prior : prior?.target,
                                 attempt: attempt, disposition: nil, recoveringCutover: recovering)
        try saveJournal(for: claim, tag: old?.tag, source: source, mayCreateAbsentHead: old == nil)
        let staged = try await transition(claim, replacing: old)
        try saveJournal(for: claim, tag: staged.tag, source: source)
        try await resume()
    }

    /// A replacement Mac can supply the matching backup, or finish from the acknowledged staged bytes.
    func resume(source supplied: SnapshotEnvelope? = nil, reviewed: RestoreTarget? = nil) async throws {
        let local = try journal()
        var remote: PracticeHeadRevision?
        if reviewed == nil, let local, local.mayCreateAbsentHead == true {
            remote = try await revision(retryingAbsentClaim: local.claim.attempt)
        } else {
            remote = try await revision(matching: reviewed)
        }
        if reviewed == nil, let local, local.expectedTag == remote?.tag, remote?.head != local.claim,
           remote != nil || local.mayCreateAbsentHead == true {
            remote = try await transition(local.claim, replacing: remote)
        }
        guard var revision = remote else { throw RotationFailure.missingHead }
        if revision.head.phase == .active || revision.head.phase == .uninitialized {
            _ = try await synchronize()
            return
        }
        let claim = revision.head
        guard let target = claim.target else { throw RotationFailure.invalidHead }
        if claim.phase == .staging {
            let source = supplied ?? (local?.claim == claim ? local?.source : nil)
            if let source {
                try source.verified()
                guard source.contentHash == target.digest, source.opCount == target.count else { throw RotationFailure.damagedTarget }
                if supplied != nil || local?.expectedTag != revision.tag {
                    try saveJournal(for: claim, tag: revision.tag, source: source)
                }
                try await cloud.createZone(target)
                try await cloud.stage(source, in: target)
            }
            guard let staged = try await cloud.contents(target), staged.later.isEmpty else { throw RotationFailure.damagedTarget }
            _ = try staged.checkedBaseline(target, requireManifest: false)
            if staged.manifest == nil { try await cloud.writeManifest(target) }
            _ = try await verifiedZone(target)
            var cutting = claim
            cutting.phase = .cutover
            revision = try await transition(cutting, replacing: revision)
        }
        guard revision.head.phase == .cutover else { throw RotationFailure.unavailable }
        _ = try await verifiedZone(target)
        guard try await self.revision() == revision else { throw RotationFailure.changed }
        if let prior = revision.head.prior {
            try await cloud.retireZone(prior)
            guard try await cloud.contents(prior) == nil else { throw RotationFailure.changed }
        }
        var active = revision.head
        active.phase = .active
        active.prior = nil
        active.disposition = .published
        active.recoveringCutover = false
        _ = try await transition(active, replacing: revision)
        _ = try await synchronize()
    }

    func abort(reviewed: RestoreTarget) async throws {
        guard let old = try await revision(matching: reviewed), old.head.phase == .staging, !old.head.recoveringCutover
        else { throw RotationFailure.unavailable }
        if let prior = old.head.prior {
            do { _ = try await verifiedZone(prior) }
            catch {
                if CloudKitAdapter.cloudDataLoss(error) != nil { throw error }
                throw RotationFailure.missingPrior
            }
        }
        var next = old.head
        next.phase = next.prior == nil ? .uninitialized : .active
        next.target = next.prior
        next.prior = nil
        next.disposition = .aborted
        _ = try await transition(next, replacing: old)
        _ = try await synchronize()
    }

    private func verifiedZone(_ binding: PracticeZoneBinding) async throws -> (SnapshotEnvelope, PracticeZoneContents) {
        guard let contents = try await cloud.contents(binding) else { throw RotationFailure.damagedTarget }
        return try (contents.checkedBaseline(binding, requireManifest: true), contents)
    }

    /// Reconnect, refresh or an ordinary outbox send always looks up the stable head.
    /// A fetch timeout alone does not make an accepted offline practice read-only.
    @discardableResult func synchronize() async throws -> PracticeZoneBinding? {
        do { return try await synchronizeVerifiedHead() }
        catch let error as SnapshotIntegrityError {
            try store.setRotationPaused(true)
            throw error
        } catch RotationFailure.damagedTarget {
            try store.setRotationPaused(true)
            throw RotationFailure.damagedTarget
        }
    }

    private func synchronizeVerifiedHead() async throws -> PracticeZoneBinding? {
        let state = try store.rotationState()
        let old = try state.binding.map { try JSONDecoder().decode(LocalPracticeBinding.self, from: $0) }
        guard let remote = try await revision() else { return nil }
        let head = remote.head
        switch head.phase {
        case .staging, .cutover:
            throw RotationFailure.staged
        case .uninitialized:
            try store.setRotationJournal(nil, paused: false)
            return nil
        case .active: break
        }
        guard let target = head.target else { throw RotationFailure.invalidHead }
        let binding = LocalPracticeBinding(practice: head.practice, zone: target)
        let (snapshot, contents) = try await verifiedZone(target)
        guard try await revision() == remote else { throw RotationFailure.changed }
        let laterIDs = Set(contents.later.compactMap(\.opId))
        let laterRaw = contents.raw.filter { laterIDs.contains($0.key) }
        if old != binding {
            if let old, old.zone.generation >= target.generation { throw RotationFailure.invalidHead }
            let action = try store.adoptFetchedSnapshot(appointments: snapshot.appointmentOps, ledger: snapshot.ledgerOps,
                generation: target.generation, contentHash: target.digest, opCount: target.count,
                sawZoneDeletion: false, fetchIsFullSnapshot: true, rawPayloads: snapshot.rawPayloads,
                rotationBinding: JSONEncoder().encode(binding), laterRecords: contents.later, laterPayloads: laterRaw)
            guard case .adoptRemoteAndQuarantine = action else { throw RotationFailure.changed }
        } else if let storedBinding = state.binding {
            try store.refreshActiveGeneration(target.generation, binding: storedBinding, journal: state.journal,
                                              baselineIDs: Set(contents.baseline.compactMap(\.opId)),
                                              later: contents.later, rawPayloads: laterRaw)
        }
        return target
    }

    func sendPending() async throws {
        do { try await sendPendingToActiveZone() }
        catch let change as RotationPreflightChanged {
            _ = try observe(change.revision)
            throw RotationFailure.changed
        } catch RotationFailure.invalidHead {
            try store.setRotationPaused(true)
            throw RotationFailure.invalidHead
        }
    }

    private func sendPendingToActiveZone() async throws {
        guard let binding = try await synchronize() else { return }
        guard let address = try store.rotationState().binding,
              try JSONDecoder().decode(LocalPracticeBinding.self, from: address).zone == binding else { throw RotationFailure.changed }
        while true {
            let pending = try store.unsentRecords(boundTo: address).filter { record in
                switch record {
                case .appointment(let op): return op.authoredGeneration == binding.generation
                case .ledger(let op): return op.authoredGeneration == binding.generation
                case .generation: return false
                }
            }
            let batch = Array(OutboxBatch.prefix(pending))
            guard !batch.isEmpty else { return }
            guard let current = try await revision(), current.head.phase == .active, current.head.target == binding
            else { try store.setRotationPaused(true); throw RotationFailure.changed }
            var raw: [UUID: String] = [:]
            for record in batch { if let id = record.opId { raw[id] = try store.operationPayload(opId: id) } }
            let saved = try await cloud.sendOrdinary(batch, raw: raw, in: binding) { [self] ids in
                try store.reserveUpload(ids, boundTo: address)
            }
            guard try localBinding()?.zone == binding else { throw RotationFailure.changed }
            let expected = Set(batch.compactMap(\.opId))
            // Discard can remove the entire batch during the transport's preflight.
            if saved.isEmpty, try !store.outboxIds().isDisjoint(with: expected) { throw RotationFailure.changed }
            guard Set(saved).isSubset(of: expected) else { throw RotationFailure.changed }
            try store.acknowledge(saved, boundTo: address)
        }
    }
}
