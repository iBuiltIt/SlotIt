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
    case needsPurgeConfirmation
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
        case .needsPurgeConfirmation:
            return "Your iCloud data was erased. Your local practice is still here. Confirm before resuming sync."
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
        if truncated {
            session.noteRotationState(paused: true, detail: "Waiting for the whole cloud copy.")
            return
        }
        if hasGeneration {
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
        let manifests = records.compactMap { record -> (Int, String, Int)? in
            if case .generation(let generation, let hash, let count) = record {
                return (generation, hash, count)
            }
            return nil
        }
        guard manifests.count <= 1 else { return .stopAndAsk }
        let generation = manifests.first
        let ops = records.filter { record in
            if case .generation = record { return false }
            return true
        }
        if fetchIsFullSnapshot || sawZoneDeletion || generation != nil {
            let action = try store.adoptFetchedSnapshot(
                appointments: appointments,
                ledger: ledger,
                generation: generation?.0,
                contentHash: generation?.1,
                opCount: generation?.2,
                sawZoneDeletion: sawZoneDeletion,
                fetchIsFullSnapshot: fetchIsFullSnapshot,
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
    private var uploadHold: CloudDataLoss?
    public var needsUploadConfirmation: Bool { lock.withLock { uploadHold != nil && store.canAccessPractice } }
    private let lock = NSLock()
    private let allowCloudSends: Bool

    public init(store: LocalStore, allowCloudSends: Bool = true) {
        self.allowCloudSends = allowCloudSends
        self.store = store
        phase = (try? store.rotationState().paused) == true ? .restorePending : .pending
        do {
            uploadHold = try store.cloudUploadHold()
            if let uploadHold { phase = uploadHold == .encryptionReset ? .needsKeychainResetConfirmation : .needsPurgeConfirmation }
        } catch { phase = .failed }
        lastEvent = phase.text
        sawZoneDeletion = false
    }

    public var mayUpload: Bool {
        lock.lock()
        defer { lock.unlock() }
        guard uploadPermitted() else { return false }
        switch phase {
        case .pausedQuota, .off, .needsDiscardOrExport, .failed, .restorePending:
            return false
        default:
            return true
        }
    }

    func noteIncompleteFetch() {
        noteRotationState(paused: true, detail: "Waiting for a complete cloud copy. Nothing was sent.")
    }

    var rotationPermitted: Bool {
        lock.withLock { uploadPermitted() }
    }

    /// Called under the session lock. Each cloud request also observes holds written by another session.
    private func uploadPermitted() -> Bool {
        guard allowCloudSends, uploadHold == nil, store.canAccessPractice else { return false }
        do { return try store.cloudUploadHold() == nil } catch { return false }
    }

    func noteRotationState(paused: Bool, detail: String? = nil) {
        lock.withLock {
            guard uploadHold == nil else { return }
            if paused { phase = .restorePending }
            else if (try? store.hasImmutableConflict()) == true { phase = .conflict }
            else { phase = (try? store.outboxIds().isEmpty) == true ? .caughtUp : .pending }
            lastEvent = detail ?? (paused ? "Showing the previous practice while restore finishes." : phase.text)
        }
    }

    public func noteZoneDeletion() {
        lock.lock()
        sawZoneDeletion = true
        phase = .restorePending
        lastEvent = "The cloud zone was deleted. Waiting for a complete copy. Local edits stay here."
        lock.unlock()
    }

    func noteCloudDataLoss(_ reason: CloudDataLoss) {
        lock.withLock {
            guard store.canAccessPractice else { return }
            uploadHold = reason
            phase = reason == .encryptionReset ? .needsKeychainResetConfirmation : .needsPurgeConfirmation
            do {
                try store.setCloudUploadHold(reason)
                lastEvent = phase.text
            } catch { lastEvent = "Sync stopped. This device could not save the cloud deletion notice." }
        }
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
        defer { lock.unlock() }
        guard uploadHold == nil else { return }
        phase = .unavailable
        lastEvent = "iCloud is unavailable (\(detail))."
    }

    public func noteQuota() {
        lock.lock()
        defer { lock.unlock() }
        guard uploadHold == nil else { return }
        phase = .pausedQuota
        lastEvent = SyncPhase.pausedQuota.text
    }

    public func noteOffline() {
        lock.lock()
        defer { lock.unlock() }
        guard uploadHold == nil else { return }
        let pending = (try? store.outboxIds().isEmpty == false) ?? true
        phase = pending ? .offlinePending : .unavailable
        lastEvent = phase.text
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
        defer { lock.unlock() }
        guard uploadHold == nil else { return }
        phase = .failed
        lastEvent = detail
    }

    public func confirmCloudUpload() {
        lock.withLock {
            guard uploadHold != nil, store.canAccessPractice else { return }
            do {
                try store.setCloudUploadHold(nil)
                uploadHold = nil
                phase = .pending
                lastEvent = "Sync can check the cloud practice again."
            } catch { lastEvent = "Sync is paused. This device could not save your confirmation." }
        }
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
        let restorePending = try store.restorePending()
        let quarantined = try !store.quarantinedIds().isEmpty
        let decision = ZoneNotFoundHandling.decide(
            keychainReset: keychainReset,
            quarantineOrRestoreInProgress: restorePending || quarantined,
            hasSuccessfullyFetchedZone: try store.hasFetchedZone()
        )
        phase = decision.phase
        if decision.phase == .needsKeychainResetConfirmation {
            uploadHold = .encryptionReset
            try store.setCloudUploadHold(.encryptionReset)
        }
        lastEvent = "zoneNotFound \(decision.phase.rawValue). The local log was kept."
        return decision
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
        phase = .off
        lastEvent = "Sign in to open the practice for your iCloud account."
    }

    public func discardUnsent() throws {
        lock.lock()
        defer { lock.unlock() }
        let result = try store.discardUnsent()
        if try store.outboxIds().isEmpty, phase == .needsDiscardOrExport || phase == .pending {
            phase = .off
        }
        if result.uploading > 0 {
            lastEvent = result.discarded > 0
                ? "Unsent edits discarded. Edits that may already be in iCloud were kept."
                : "These edits may already be in iCloud. They were kept on this device."
        } else {
            lastEvent = result.discarded > 0 ? "Unsent edits discarded on this device." : "There are no unsent edits to discard."
        }
    }
}
