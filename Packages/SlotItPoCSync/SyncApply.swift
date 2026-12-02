import Foundation
import SlotItPoCDomain
import SlotItPoCStore

public enum SyncModuleMarker {
    public static let name = "SlotItPoCSync"
}

public enum SyncPhase: String, Equatable, Sendable {
    case caughtUp
    case pending
    case syncing
    case offlinePending
    case unavailable
    case off
    case pausedQuota
    case failed
    case restorePending
    case needsKeychainResetConfirmation
    case conflict
    case needsDiscardOrExport

    public var text: String {
        switch self {
        case .caughtUp:
            return "Sent from this device. The other device may still be catching up."
        case .pending:
            return "Saved on this device. Not sent yet."
        case .syncing:
            return "Sending."
        case .offlinePending:
            return "Saved on this device. Offline."
        case .unavailable:
            return "iCloud is unavailable."
        case .off:
            return "iCloud is off for this practice."
        case .pausedQuota:
            return "iCloud storage is full. Export still works on this device."
        case .failed:
            return "Sync stopped. This device did not guess."
        case .restorePending:
            return "Restore is waiting for a complete cloud copy."
        case .needsKeychainResetConfirmation:
            return "iCloud keychain reset. Nothing will upload until you confirm."
        case .conflict:
            return "A record conflict needs a look. The local copy was not merged."
        case .needsDiscardOrExport:
            return "Sign in to the same iCloud account to recover your unsent edits."
        }
    }
}

public struct ZoneNotFoundHandling: Equatable, Sendable {
    public var phase: SyncPhase
    public var saveZone: Bool
    public var dropPendingSends: Bool

    public static func decide(
        keychainReset: Bool,
        quarantineOrRestoreInProgress: Bool,
        hasSuccessfullyFetchedZone: Bool
    ) -> ZoneNotFoundHandling {
        switch zoneNotFoundAction(
            keychainReset: keychainReset,
            quarantineOrRestoreInProgress: quarantineOrRestoreInProgress,
            hasSuccessfullyFetchedZone: hasSuccessfullyFetchedZone
        ) {
        case .encryptedDataReset:
            return ZoneNotFoundHandling(phase: .needsKeychainResetConfirmation, saveZone: false, dropPendingSends: true)
        case .dropQuarantinedPendingAndWaitForGeneration:
            return ZoneNotFoundHandling(phase: .restorePending, saveZone: false, dropPendingSends: true)
        case .createZoneFirstLaunch:
            return ZoneNotFoundHandling(phase: .pending, saveZone: true, dropPendingSends: false)
        case .stopAndAsk:
            return ZoneNotFoundHandling(phase: .failed, saveZone: false, dropPendingSends: true)
        }
    }
}

public enum OutboxBatch {
    public static let limit = 250
    public static func prefix<T>(_ values: [T]) -> ArraySlice<T> { values.prefix(limit) }
}

public struct RestoreSequencer: Equatable, Sendable {
    public enum Stage: String, Equatable, Sendable {
        case idle
        case deleteZone
        case saveZone
        case sendOps
        case sendGeneration
        case done
    }

    public private(set) var stage: Stage = .idle
    public private(set) var opRecordNames: [String] = []
    private var saved: Set<String> = []

    public mutating func start(snapshot: SnapshotEnvelope) {
        opRecordNames = snapshot.appointmentOps.map(\.opId.uuidString) + snapshot.ledgerOps.map(\.opId.uuidString)
        saved = []
        stage = .deleteZone
    }

    /// Op names until every one has been saved. The generation name is absent until then.
    public func uploadableRecordNames() -> [String] {
        switch stage {
        case .sendOps:
            return opRecordNames.filter { !saved.contains($0) }
        case .sendGeneration:
            return [PoCConstants.generationRecordName]
        default:
            return []
        }
    }

    public mutating func zoneDeleteFinished() {
        if stage == .deleteZone { stage = .saveZone }
    }

    public mutating func zoneSaveFinished() {
        if stage == .saveZone { stage = opRecordNames.isEmpty ? .sendGeneration : .sendOps }
    }

    public mutating func recordsSaved(_ names: [String]) {
        saved.formUnion(names)
        if stage == .sendOps, opRecordNames.allSatisfy({ saved.contains($0) }) {
            stage = .sendGeneration
        }
        if stage == .sendGeneration, names.contains(PoCConstants.generationRecordName) {
            stage = .done
        }
    }
}

/// A launch reads the whole zone. A generation record in that read is the restored snapshot, even when this process never saw the zone deletion.
public enum DirectZoneRead {
    public static func apply(
        records: [SyncRecord],
        rawPayloads: [UUID: String] = [:],
        knownOpIds: Set<UUID>,
        truncated: Bool,
        to session: SyncSession
    ) throws {
        let hasGeneration = records.contains { record in
            if case .generation = record { return true }
            return false
        }
        if hasGeneration, !truncated {
            _ = try session.applyFetched(records: records, rawPayloads: rawPayloads, fetchIsFullSnapshot: true)
            return
        }
        let missing = records.filter { record in
            guard let opId = record.opId else { return false }
            return !knownOpIds.contains(opId)
        }
        if !missing.isEmpty {
            try session.store.importRemote(missing, rawPayloads: rawPayloads)
        }
    }
}

public enum SyncApply {
    public static func applyFetch(
        records: [SyncRecord],
        sawZoneDeletion: Bool,
        fetchIsFullSnapshot: Bool,
        rawPayloads: [UUID: String] = [:],
        to store: LocalStore
    ) throws -> AdoptionAction {
        let appointments = records.compactMap { record -> AppointmentOp? in
            if case .appointment(let op) = record { return op }
            return nil
        }
        let ledger = records.compactMap { record -> LedgerOp? in
            if case .ledger(let op) = record { return op }
            return nil
        }
        let generation = records.compactMap { record -> (Int, String, Int)? in
            if case .generation(let generation, let hash, let count) = record {
                return (generation, hash, count)
            }
            return nil
        }.last
        let ops = records.filter { record in
            if case .generation = record { return false }
            return true
        }
        // A zone deletion means this fetch is the new zone. An incomplete copy waits and sends nothing.
        let full = fetchIsFullSnapshot || sawZoneDeletion
        if full {
            let action = try store.adoptFetchedSnapshot(
                appointments: appointments,
                ledger: ledger,
                generation: generation?.0,
                contentHash: generation?.1,
                opCount: generation?.2,
                sawZoneDeletion: sawZoneDeletion,
                fetchIsFullSnapshot: full,
                rawPayloads: rawPayloads
            )
            switch action {
            case .adoptRemoteAndQuarantine, .waitForCompleteGeneration, .stopAndAsk:
                return action
            case .sendUnsent, .firstLaunchSend:
                try store.importRemote(ops, rawPayloads: rawPayloads)
                return action
            }
        }
        try store.importRemote(ops, rawPayloads: rawPayloads)
        return .sendUnsent
    }
}

/// In-process stand-in for two devices. This is not a CloudKit result.
public enum TwoStoreSimulation {
    public static func exchange(_ left: LocalStore, _ right: LocalStore) throws {
        let fromLeft = try left.unsentRecords()
        let fromRight = try right.unsentRecords()
        try right.importRemote(fromLeft)
        try left.importRemote(fromRight)
        try left.acknowledge(fromLeft.compactMap(\.opId))
        try right.acknowledge(fromRight.compactMap(\.opId))
    }
}

public final class SyncSession: @unchecked Sendable {
    public let store: LocalStore
    public private(set) var phase: SyncPhase
    public private(set) var lastEvent: String
    public private(set) var sawZoneDeletion: Bool
    public private(set) var sequencer: RestoreSequencer
    public private(set) var pendingGeneration: Int?
    public private(set) var allowUploadAfterKeychainReset: Bool
    private let lock = NSLock()
    private let allowCloudSends: Bool

    public init(store: LocalStore, allowCloudSends: Bool = true) {
        self.allowCloudSends = allowCloudSends
        self.store = store
        phase = .pending
        lastEvent = SyncPhase.pending.text
        sawZoneDeletion = false
        sequencer = RestoreSequencer()
        pendingGeneration = nil
        allowUploadAfterKeychainReset = true
    }

    public var mayUpload: Bool {
        lock.lock()
        defer { lock.unlock() }
        guard allowCloudSends, store.canAccessPractice else { return false }
        switch sequencer.stage {
        case .idle, .done:
            break
        default:
            return true
        }
        if phase == .needsKeychainResetConfirmation && !allowUploadAfterKeychainReset { return false }
        switch phase {
        case .pausedQuota, .off, .needsDiscardOrExport, .failed, .restorePending:
            return false
        default:
            return true
        }
    }

    public var isRestoring: Bool {
        lock.lock()
        defer { lock.unlock() }
        switch sequencer.stage {
        case .idle, .done: return false
        default: return true
        }
    }

    public func currentSequencer() -> RestoreSequencer {
        lock.lock()
        defer { lock.unlock() }
        return sequencer
    }

    public func generationBeingUploaded() -> Int? {
        lock.lock()
        defer { lock.unlock() }
        return pendingGeneration
    }

    public func noteZoneDeletion() {
        lock.lock()
        sawZoneDeletion = true
        phase = .restorePending
        lastEvent = "The cloud zone was deleted. Waiting for a complete copy. Local edits stay here."
        lock.unlock()
    }

    public func noteEncryptedDataReset() {
        lock.lock()
        allowUploadAfterKeychainReset = false
        phase = .needsKeychainResetConfirmation
        lastEvent = phase.text
        lock.unlock()
    }

    public func noteStarted() {
        lock.lock()
        lastEvent = "CloudKit engine started for \(PoCConstants.containerIdentifier)."
        lock.unlock()
    }

    public func noteNoAccount() {
        lock.lock()
        phase = .off
        lastEvent = SyncPhase.off.text
        lock.unlock()
    }

    public func noteAccountUnavailable(_ detail: String) {
        lock.lock()
        phase = .unavailable
        lastEvent = "iCloud is unavailable (\(detail))."
        lock.unlock()
    }

    public func noteQuota() {
        lock.lock()
        phase = .pausedQuota
        lastEvent = SyncPhase.pausedQuota.text
        lock.unlock()
    }

    public func noteOffline() {
        lock.lock()
        let pending = (try? store.outboxIds().isEmpty == false) ?? true
        phase = pending ? .offlinePending : .unavailable
        lastEvent = phase.text
        lock.unlock()
    }

    public func noteSending() {
        lock.lock()
        phase = .syncing
        lastEvent = SyncPhase.syncing.text
        lock.unlock()
    }

    /// `willSendChanges` leaves the phase on Sending. A finished send with no new failure has to leave that phase.
    public func noteSendFinished() {
        lock.lock()
        defer { lock.unlock() }
        guard phase == .syncing else { return }
        switch sequencer.stage {
        case .idle, .done:
            break
        default:
            return
        }
        if (try? store.outboxIds().isEmpty) == false {
            phase = .pending
            lastEvent = SyncPhase.pending.text
        } else {
            phase = .caughtUp
            lastEvent = SyncPhase.caughtUp.text
        }
    }

    public func noteFailed(_ detail: String) {
        lock.lock()
        phase = .failed
        lastEvent = detail
        lock.unlock()
    }

    public func confirmKeychainReset() {
        lock.lock()
        allowUploadAfterKeychainReset = true
        phase = .pending
        lastEvent = "Keychain reset confirmed. The local log can upload."
        lock.unlock()
    }

    @discardableResult
    public func applyFetched(
        records: [SyncRecord],
        rawPayloads: [UUID: String] = [:],
        fetchIsFullSnapshot: Bool
    ) throws -> AdoptionAction {
        lock.lock()
        defer { lock.unlock() }
        let action = try SyncApply.applyFetch(
            records: records,
            sawZoneDeletion: sawZoneDeletion,
            fetchIsFullSnapshot: fetchIsFullSnapshot,
            rawPayloads: rawPayloads,
            to: store
        )
        sawZoneDeletion = false
        try store.setHasFetchedZone(true)
        switch action {
        case .waitForCompleteGeneration:
            phase = .restorePending
            lastEvent = "Waiting for a complete cloud copy. Nothing was sent."
        case .adoptRemoteAndQuarantine:
            phase = .caughtUp
            lastEvent = "Adopted the cloud copy. Obsolete unsent edits are in quarantine and were not sent."
        case .stopAndAsk:
            phase = .failed
            lastEvent = "The cloud generation is older than this device. Stopped."
        case .firstLaunchSend, .sendUnsent:
            if phase != .failed {
                lastEvent = "Fetched records."
            }
        }
        return action
    }

    public func handleZoneNotFound(keychainReset: Bool) throws -> ZoneNotFoundHandling {
        lock.lock()
        defer { lock.unlock() }
        if sequencer.stage == .deleteZone {
            sequencer.zoneDeleteFinished()
            phase = .restorePending
            lastEvent = "Restore delete: the zone is already gone. Next step saves the zone."
            return ZoneNotFoundHandling(phase: .restorePending, saveZone: true, dropPendingSends: false)
        }
        let restorePending = try store.restorePending()
        let quarantined = try !store.quarantinedIds().isEmpty
        let decision = ZoneNotFoundHandling.decide(
            keychainReset: keychainReset,
            quarantineOrRestoreInProgress: restorePending || quarantined,
            hasSuccessfullyFetchedZone: try store.hasFetchedZone()
        )
        phase = decision.phase
        if decision.phase == .needsKeychainResetConfirmation {
            allowUploadAfterKeychainReset = false
        }
        lastEvent = "zoneNotFound \(decision.phase.rawValue). The local log was kept."
        return decision
    }

    public func startRestore(snapshot: SnapshotEnvelope) throws {
        lock.lock()
        defer { lock.unlock() }
        try store.replaceWithSnapshot(snapshot)
        sequencer.start(snapshot: snapshot)
        pendingGeneration = snapshot.generation
        phase = .restorePending
        lastEvent = "Restore snapshot is on this device. The generation record waits until the ops are sent."
    }

    public func zoneDeleteFinished() {
        lock.lock()
        sequencer.zoneDeleteFinished()
        lock.unlock()
    }

    public func zoneSaveFinished() {
        lock.lock()
        sequencer.zoneSaveFinished()
        lock.unlock()
    }

    public func recordsSaved(_ names: [String]) throws {
        lock.lock()
        defer { lock.unlock() }
        sequencer.recordsSaved(names)
        try store.acknowledge(names.compactMap(UUID.init(uuidString:)))
        if sequencer.stage == .done, let pendingGeneration {
            try store.markGenerationUploaded(pendingGeneration)
            self.pendingGeneration = nil
            phase = .caughtUp
            lastEvent = "Restore generation uploaded."
            return
        }
        let restoring: Bool
        switch sequencer.stage {
        case .idle, .done: restoring = false
        default: restoring = true
        }
        if try store.outboxIds().isEmpty, !restoring {
            phase = .caughtUp
            lastEvent = SyncPhase.caughtUp.text
        } else if !restoring {
            phase = .pending
            lastEvent = SyncPhase.pending.text
        }
    }

    public func noteServerRecordChanged(opId: UUID, recordType: String, payload: String) throws {
        lock.lock()
        defer { lock.unlock() }
        try store.quarantine(opId: opId, recordType: recordType, reason: "serverRecordChanged", payload: payload)
        phase = .conflict
        lastEvent = "The server has a different copy of one record. The local copy was kept and was not merged."
    }

    public func signOut() throws {
        lock.lock()
        defer { lock.unlock() }
        switch try store.signOutRequested() {
        case .hidPractice:
            phase = .off
            lastEvent = "Signed out. The practice is hidden on this device."
        case .needsDiscardOrExport:
            phase = .needsDiscardOrExport
            lastEvent = SyncPhase.needsDiscardOrExport.text
        }
    }

    public func lockAccount() {
        lock.lock()
        defer { lock.unlock() }
        store.revokeAccount()
        sequencer = RestoreSequencer()
        pendingGeneration = nil
        phase = .off
        lastEvent = "Sign in to open the practice for your iCloud account."
    }

    public func discardUnsent() throws {
        lock.lock()
        defer { lock.unlock() }
        try store.discardUnsent()
        if try store.outboxIds().isEmpty, phase == .needsDiscardOrExport || phase == .pending {
            phase = .off
        }
        lastEvent = "Unsent edits discarded on this device."
    }
}
