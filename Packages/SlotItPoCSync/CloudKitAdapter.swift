import CloudKit
import Foundation
import SlotItPoCDomain
import SlotItPoCStore
#if os(macOS)
import Security
#endif

public enum CloudKitEntitlement {
    /// Creating `CKContainer` without this entitlement traps the process. Call this first.
    public static func containerIsEntitled() -> Bool {
        #if os(macOS)
        guard let task = SecTaskCreateFromSelf(nil) else { return false }
        let value = SecTaskCopyValueForEntitlement(
            task,
            "com.apple.developer.icloud-container-identifiers" as CFString,
            nil
        )
        guard let identifiers = value as? [String] else { return false }
        return identifiers.contains(PoCConstants.containerIdentifier)
        #else
        return true
        #endif
    }
}

/// Coordinator turns are serialized. Delegate callbacks may arrive while the first fetch is in flight.
actor InitialZoneFetch {
    private enum State { case waiting, fetching, ready }
    private var state = State.waiting
    var canWakeCoordinator: Bool { state != .fetching }

    func require(_ fetch: @Sendable () async throws -> Void) async throws {
        if state == .ready { return }
        state = .fetching
        do {
            try await fetch()
            state = .ready
        } catch {
            state = .waiting
            throw error
        }
    }
}

/// Development container only. This type compiles against CKSyncEngine. It is not proof that a device sync worked.
public final class CloudKitAdapter: NSObject, CKSyncEngineDelegate, @unchecked Sendable {
    public let session: SyncSession
    public var onChange: (@Sendable () -> Void)?
    public var onAccountChange: (@Sendable () -> Void)?
    private let container: CKContainer
    private var engine: CKSyncEngine?
    private let initialZoneFetch = InitialZoneFetch()
    private var needsInitialRefresh = true // Accessed only in serialized coordinator turns.
    private var engineTurn: Task<Void, Never>?
    private let turnLock = NSLock()

    public init(session: SyncSession) {
        self.session = session
        self.container = CKContainer(identifier: PoCConstants.containerIdentifier)
        super.init()
    }

    public static func verifiedAccountName() async throws -> String? {
        let container = CKContainer(identifier: PoCConstants.containerIdentifier)
        switch try await container.accountStatus() {
        case .available: return try await container.userRecordID().recordName
        case .noAccount: return nil
        case .temporarilyUnavailable, .couldNotDetermine: throw CKError(.accountTemporarilyUnavailable)
        case .restricted: throw CKError(.permissionFailure)
        @unknown default: throw CKError(.internalError)
        }
    }

    public static func mayOpenOffline(after error: Error) -> Bool {
        guard let error = error as? CKError else { return false }
        return [.networkFailure, .networkUnavailable, .accountTemporarilyUnavailable, .serviceUnavailable].contains(error.code)
    }

    static func cloudDataLoss(_ error: Error) -> CloudDataLoss? {
        guard let error = error as? CKError else { return nil }
        if error.code == .userDeletedZone { return .userPurge }
        if error.code == .zoneNotFound, RecordCodec.cloudKitKeychainReset(error.userInfo) { return .encryptionReset }
        return error.partialErrorsByItemID?.values.compactMap { cloudDataLoss($0) }.first
    }

    private func verifyBinding() async -> Bool {
        guard session.store.canAccessPractice, let expected = session.store.accountID else { return false }
        do {
            guard try await Self.verifiedAccountName() == expected else {
                session.lockAccount()
                onAccountChange?()
                return false
            }
            return session.store.canAccessPractice
        } catch {
            if !Self.mayOpenOffline(after: error) {
                session.lockAccount()
                onAccountChange?()
            }
            session.noteAccountUnavailable(error.localizedDescription)
            onChange?()
            return false
        }
    }

    private func performEngineTurn<Value: Sendable>(_ body: @escaping @Sendable () async -> Value) async -> Value {
        let turn = turnLock.withLock {
            let previous = engineTurn
            let next = Task {
                await previous?.value
                return await body()
            }
            engineTurn = Task { _ = await next.value }
            return next
        }
        return await turn.value
    }

    public func retire() {
        session.lockAccount()
        if let engine { Task { await engine.cancelOperations() } }
    }

    /// The engine only wakes the coordinator when CloudKit changes. All writes take the
    /// immutable zone address from a verified head. Never restore a serialized pending
    /// zone creation or record write made by an older build.
    public func start() async {
        guard await verifyBinding() else { return }
        // Only the rotating-zone observer has written these tokens. Legacy pending zone
        // creations and record writes never enter the new engine.
        let data = try? session.store.rotationWakeState()
        let observed = data.flatMap { try? JSONDecoder().decode(CKSyncEngine.State.Serialization.self, from: $0) }
        let configuration = CKSyncEngine.Configuration(database: container.privateCloudDatabase,
                                                        stateSerialization: observed, delegate: self)
        engine = CKSyncEngine(configuration)
        await refresh()
    }

    private func boundRotation() async throws -> PracticeRotation {
        guard await verifyBinding(), let account = session.store.accountID, session.rotationPermitted
        else { throw AccountStoreError.verificationRequired }
        let cloud = CloudKitRotationTransport(database: container.privateCloudDatabase) { [weak self] in
            guard let self, await self.verifyBinding(), self.session.rotationPermitted else {
                throw AccountStoreError.verificationRequired
            }
        }
        return PracticeRotation(store: session.store, account: account, cloud: cloud)
    }

    package func reviewRestoreTarget() async throws -> RestoreTarget {
        let result: Result<RestoreTarget, Error> = await performEngineTurn { [self] in
            do {
                let target = try await boundRotation().reviewTarget()
                if try session.store.rotationState().paused {
                    session.noteRotationState(paused: true)
                    onChange?()
                }
                return .success(target)
            } catch {
                if let reason = Self.cloudDataLoss(error) {
                    session.noteCloudDataLoss(reason)
                } else if (try? session.store.rotationState().paused) == true {
                    session.noteRotationState(paused: true, detail: error.localizedDescription)
                }
                onChange?()
                return .failure(error)
            }
        }
        return try result.get()
    }

    private func turn(_ body: @escaping @Sendable (PracticeRotation) async throws -> Void) async {
        await performEngineTurn { [weak self] in
            guard let self, let engine = self.engine, let rotation = try? await self.boundRotation() else { return }
            do {
                // Process database deletion reasons before a missing head can start a new practice.
                try await self.initialZoneFetch.require { try await engine.fetchChanges() }
                guard self.session.rotationPermitted else { return }
                try await body(rotation)
                self.session.noteRotationState(paused: try self.session.store.rotationState().paused)

            } catch let error as CKError where Self.mayOpenOffline(after: error) {
                self.session.noteOffline()
            } catch let error as CKError where error.code == .quotaExceeded {
                self.session.noteQuota()
            } catch {
                if let reason = Self.cloudDataLoss(error) {
                    self.session.noteCloudDataLoss(reason)
                } else if (try? self.session.store.rotationState().paused) == true {
                    self.session.noteRotationState(paused: true, detail: error.localizedDescription)
                } else {
                    self.session.noteFailed(error.localizedDescription)
                }
            }
            self.onChange?()
        }
    }

    private func refresh() async {
        await turn { [self] rotation in
            #if os(macOS)
            if needsInitialRefresh {
                if try await rotation.mayInitialize() {
                    try await rotation.begin(rotation.store.exportSnapshot())
                    needsInitialRefresh = false
                    return
                }
                needsInitialRefresh = false
            }
            if try rotation.store.rotationState().journal != nil {
                try await rotation.resume()
            }
            #endif
            try await rotation.sendPending()
        }
    }

    public func enqueueUnsent() async { await refresh() }

    package func beginRestore(snapshot: SnapshotEnvelope, reviewed: RestoreTarget, recovering: Bool = false) async {
        #if os(macOS)
        await turn { try await $0.begin(snapshot, recovering: recovering, reviewed: reviewed) }
        #endif
    }

    package func resumeRestore(snapshot: SnapshotEnvelope? = nil, reviewed: RestoreTarget? = nil) async {
        #if os(macOS)
        await turn { try await $0.resume(source: snapshot, reviewed: reviewed) }
        #endif
    }

    package func abortRestore(reviewed: RestoreTarget) async {
        #if os(macOS)
        await turn { try await $0.abort(reviewed: reviewed) }
        #endif
    }

    public func handleEvent(_ event: CKSyncEngine.Event, syncEngine: CKSyncEngine) async {
        guard session.store.canAccessPractice else { return }
        switch event {
        case .stateUpdate(let update):
            if let data = try? JSONEncoder().encode(update.stateSerialization) {
                try? session.store.saveRotationWakeState(data)
            }
        case .accountChange(let change):
            if case .signIn(let record) = change.changeType, record.recordName == session.store.accountID { return }
            retire()
            onAccountChange?()
        case .fetchedDatabaseChanges(let changes):
            for deletion in changes.deletions where Self.isPracticeZone(deletion.zoneID) {
                switch deletion.reason {
                case .encryptedDataReset: session.noteCloudDataLoss(.encryptionReset)
                case .purged: session.noteCloudDataLoss(.userPurge)
                default: continue
                }
                onChange?()
            }
        case .didFetchRecordZoneChanges(let result):
            if Self.isPracticeZone(result.zoneID), let error = result.error, let reason = Self.cloudDataLoss(error) {
                session.noteCloudDataLoss(reason)
                onChange?()
            }
        case .didFetchChanges:
            guard await initialZoneFetch.canWakeCoordinator else { return }
            // Leave the callback before the direct read of the control and selected data zones.
            Task { await self.refresh() }
        default: break
        }
    }

    private static func isPracticeZone(_ zone: CKRecordZone.ID) -> Bool {
        zone.zoneName == "SlotItPoC-Control" || zone.zoneName == PoCConstants.zoneName || zone.zoneName.hasPrefix("SlotItPoC-Data-")
    }

    public func nextRecordZoneChangeBatch(_ context: CKSyncEngine.SendChangesContext,
                                          syncEngine: CKSyncEngine) async -> CKSyncEngine.RecordZoneChangeBatch? {
        nil
    }
}
