import CloudKit
import Foundation
import SlotItStore

/// An engine instance belongs to one accepted practice generation. Replace it
/// when the app adopts another generation or opens another account's store.
public actor CloudKitPracticeSyncEngine: CKSyncEngineDelegate {
    public let binding: PracticeSyncBinding
    private let transport: CloudKitPracticeSyncTransport
    private let database: CKDatabase
    private let store: any PracticeSyncEngineStore
    private let onEvent: @Sendable (PracticeSyncEngineEvent) -> Void
    private let dataZone: CKRecordZone.ID
    private let controlZone: CKRecordZone.ID

    private var engine: CKSyncEngine?
    private var starting = false
    private var closed = false
    private var manualSync = false
    private var needsReplay = false
    private var mustVerifyZone = false
    private var cloudLoss: PracticeSyncError?
    private var hasOperationCollision = false
    private var submitted: [CKRecord.ID: PracticeSyncStoredOperation] = [:]
    private var fetch: Fetch?
    private var latestFetchFailed = false
    private var lastFetch: Date?
    private var status = PracticeSyncEngineStatus.idle

    private struct Fetch {
        var operations: [PracticeSyncStoredOperation] = []
        var checkpoint: CKSyncEngine.State.Serialization?
        var issue: (any Error)?
        var loadedDataZone = false
        var changedControlZone = false
    }

    private enum SessionError: Error {
        case inactive, restoring
    }

    /// Use only after the app has checked its development-container entitlement.
    public init(binding: PracticeSyncBinding, store: any PracticeSyncEngineStore,
                onEvent: @escaping @Sendable (PracticeSyncEngineEvent) -> Void = { _ in }) throws {
        let account = binding.account
        guard account.environment == .development, !account.containerIdentifier.isEmpty,
              binding.generation.zone.ownerName == account.userRecordName,
              !account.userRecordName.isEmpty, account.userRecordName != CKCurrentUserDefaultName
        else { throw PracticeSyncError.wrongAccount }
        self.binding = binding
        self.store = store
        self.onEvent = onEvent
        let containerIdentifier = account.containerIdentifier
        self.transport = CloudKitPracticeSyncTransport(developmentContainerIdentifier: containerIdentifier)
        self.database = CKContainer(identifier: containerIdentifier).privateCloudDatabase
        self.dataZone = CloudKitPracticeRecordCodec.zoneID(binding.generation.zone)
        self.controlZone = CloudKitPracticeRecordCodec.headID(for: account).zoneID
    }

    public func start() async throws {
        guard !closed, !starting else { return }
        if let engine {
            try await enqueuePending(on: engine)
            return
        }
        starting = true
        defer { starting = false }
        let stored = try await store.engineCheckpoint(for: binding)
        guard !closed else { return }
        let serialization = stored.flatMap { PracticeSyncEngineCheckpoint.decode($0, for: binding) }
        let configuration = CKSyncEngine.Configuration(database: database, stateSerialization: serialization, delegate: self)
        let current = CKSyncEngine(configuration)
        engine = current
        // Restore tokens only for this binding. The SQLite outbox is authoritative
        // for any pending record saves. This engine never enqueues zone mutations.
        current.state.remove(pendingDatabaseChanges: current.state.pendingDatabaseChanges)
        current.state.remove(pendingRecordZoneChanges: current.state.pendingRecordZoneChanges)
        try await enqueuePending(on: current)
    }

    public func localChangesCommitted() async throws {
        if let engine { try await enqueuePending(on: engine) }
    }

    public func syncNow() async throws {
        guard !manualSync, !closed else { return }
        manualSync = true
        defer { manualSync = false }
        do {
            if let cloudLoss { throw cloudLoss }
            if needsReplay {
                try await store.saveEngineCheckpoint(nil, for: binding)
                await cancelCurrentEngine()
                needsReplay = false
            }
            try await start()
            guard let engine else { return }
            try await requireActiveHead(on: engine)
            show(.syncing)
            try await engine.fetchChanges(.init(scope: .zoneIDs([controlZone, dataZone])))
            try requireCurrent(engine)
            guard !needsReplay, !latestFetchFailed else { return }
            lastFetch = Date()
            try await enqueuePending(on: engine)
            try await engine.sendChanges(.init(scope: .zoneIDs([dataZone])))
            try requireCurrent(engine)
            if !needsReplay, status == .syncing { try await showPendingOrCaughtUp(on: engine) }
        } catch {
            report(error)
            throw error
        }
    }

    public func disconnect() async {
        closed = true
        await cancelCurrentEngine()
    }

    public func nextFetchChangesOptions(_ context: CKSyncEngine.FetchChangesContext,
                                        syncEngine: CKSyncEngine) async -> CKSyncEngine.FetchChangesOptions {
        var options = context.options
        let eligible = [controlZone, dataZone].filter { options.scope.contains($0) }
        options.scope = .zoneIDs(engine === syncEngine && !needsReplay && cloudLoss == nil ? eligible : [])
        return options
    }

    public func nextRecordZoneChangeBatch(_ context: CKSyncEngine.SendChangesContext,
                                          syncEngine: CKSyncEngine) async -> CKSyncEngine.RecordZoneChangeBatch? {
        guard engine === syncEngine, !needsReplay, cloudLoss == nil else { return nil }
        do {
            let pending = try await ordinaryPending(on: syncEngine)
            let scope = context.options.scope
            let changes = syncEngine.state.pendingRecordZoneChanges.filter { scope.contains($0) }
            let ready = changes.filter { change in
                guard case .saveRecord(let id) = change else { return false }
                return pending[id] != nil
            }
            let valid = Set(ready)
            let unwanted = changes.filter { !valid.contains($0) }
            syncEngine.state.remove(pendingRecordZoneChanges: unwanted)
            guard !ready.isEmpty else { return nil }
            try await requireActiveHead(on: syncEngine)
            let inputs = Array(ready.prefix(250))
            var records: [CKRecord.ID: CKRecord] = [:]
            for change in inputs {
                guard case .saveRecord(let id) = change, let entry = pending[id] else { throw PracticeSyncError.invalidBaseline }
                records[id] = try CloudKitPracticeRecordCodec.operationRecord(entry)
            }
            let batch = await CKSyncEngine.RecordZoneChangeBatch(pendingChanges: inputs) { [records] in records[$0] }
            try requireCurrent(syncEngine)
            guard !needsReplay, cloudLoss == nil else { return nil }
            for record in batch?.recordsToSave ?? [] { submitted[record.recordID] = pending[record.recordID] }
            return batch
        } catch {
            report(error)
            return nil
        }
    }

    public func handleEvent(_ event: CKSyncEngine.Event, syncEngine: CKSyncEngine) async {
        guard engine === syncEngine else { return }
        do {
            switch event {
            case .stateUpdate(let update):
                if fetch != nil {
                    fetch?.checkpoint = update.stateSerialization
                } else if !needsReplay, cloudLoss == nil {
                    try await requireAccount(on: syncEngine)
                    try await persist(update.stateSerialization, on: syncEngine)
                }
            case .accountChange(let change):
                if case .signIn(let user) = change.changeType, user.recordName == binding.account.userRecordName { return }
                retireAccount()
            case .willFetchChanges:
                fetch = Fetch()
                latestFetchFailed = false
                if !needsReplay, cloudLoss == nil { show(.syncing) }
            case .fetchedDatabaseChanges(let changes):
                for deletion in changes.deletions where isPracticeZone(deletion.zoneID) {
                    switch deletion.reason {
                    case .purged: cloudLoss = .cloudDataPurged
                    case .encryptedDataReset: cloudLoss = .cloudEncryptionReset
                    case .deleted: mustVerifyZone = true
                    @unknown default: mustVerifyZone = true
                    }
                    if let cloudLoss { fetch?.issue = cloudLoss }
                    fetch?.changedControlZone = true
                }
            case .fetchedRecordZoneChanges(let changes):
                try buffer(changes)
            case .didFetchRecordZoneChanges(let result):
                if isPracticeZone(result.zoneID), let error = result.error { fetch?.issue = error }
                if CloudKitPracticeRecordCodec.receivedZone(result.zoneID, matches: dataZone), result.error == nil {
                    fetch?.loadedDataZone = true
                }
            case .didFetchChanges:
                let hasUnappliedRecords = fetch?.operations.isEmpty == false
                do { try await finishFetch(on: syncEngine) }
                catch {
                    latestFetchFailed = true
                    if hasUnappliedRecords { needsReplay = true }
                    throw error
                }
            case .willSendChanges:
                if !needsReplay, cloudLoss == nil { show(.syncing) }
            case .sentRecordZoneChanges(let result):
                try await acceptSendResults(result, on: syncEngine)
            case .didSendChanges:
                submitted.removeAll()
                if status == .syncing { try await showPendingOrCaughtUp(on: syncEngine) }
            case .willFetchRecordZoneChanges, .sentDatabaseChanges:
                break
            @unknown default:
                break
            }
        } catch {
            switch event {
            case .fetchedRecordZoneChanges:
                latestFetchFailed = true
                needsReplay = true
            default: break
            }
            report(error)
        }
    }

    private func buffer(_ changes: CKSyncEngine.Event.FetchedRecordZoneChanges) throws {
        guard !needsReplay, let fetch, fetch.issue == nil else { return }
        for deletion in changes.deletions {
            if isPracticeZone(deletion.recordID.zoneID) { throw PracticeSyncError.invalidBaseline }
        }
        for modification in changes.modifications {
            let record = modification.record
            if CloudKitPracticeRecordCodec.receivedZone(record.recordID.zoneID, matches: controlZone) {
                self.fetch?.changedControlZone = true
            }
            if CloudKitPracticeRecordCodec.receivedZone(record.recordID.zoneID, matches: dataZone),
               case .operation(let entry) = try CloudKitPracticeRecordCodec.readEntry(record, for: binding), !entry.isBaseline {
                self.fetch?.operations.append(entry)
            }
        }
    }

    private func finishFetch(on engine: CKSyncEngine) async throws {
        guard let completed = fetch else { return }
        defer { fetch = nil }
        if let issue = completed.issue {
            if let loss = Self.dataLoss(issue) { throw loss }
            if (issue as? CKError)?.code == .zoneNotFound { mustVerifyZone = true }
            if mustVerifyZone { try await requireActiveHead(on: engine) }
            throw issue
        }
        guard !needsReplay else { return }
        if completed.loadedDataZone || completed.changedControlZone || !completed.operations.isEmpty {
            try await requireActiveHead(on: engine)
        }
        if !completed.operations.isEmpty {
            try await store.applyReceivedOperations(completed.operations, for: binding)
            try requireCurrent(engine)
            onEvent(.received(completed.operations.count))
        }
        if let checkpoint = completed.checkpoint { try await persist(checkpoint, on: engine) }
        if completed.loadedDataZone { lastFetch = Date() }
        if status == .syncing { try await showPendingOrCaughtUp(on: engine) }
    }

    private func acceptSendResults(_ result: CKSyncEngine.Event.SentRecordZoneChanges, on engine: CKSyncEngine) async throws {
        let confirmed = result.savedRecords.filter { submitted[canonicalReceiptID($0.recordID)] != nil }
        let failed = result.failedRecordSaves.filter { submitted[canonicalReceiptID($0.record.recordID)] != nil }
        guard !confirmed.isEmpty || !failed.isEmpty else { return }
        if let loss = failed.lazy.compactMap({ Self.dataLoss($0.error) }).first { throw loss }
        if failed.contains(where: { $0.error.code == .zoneNotFound }) { mustVerifyZone = true }
        try await requireActiveHead(on: engine)

        var acknowledgments: [PracticeSyncRecordAddress] = []
        for record in confirmed {
            guard let pending = submitted[canonicalReceiptID(record.recordID)] else { continue }
            let remote = try ordinaryEntry(from: record)
            if try await resolveReceipt(local: pending, remote: remote, on: engine) {
                acknowledgments.append(pending.address)
            }
        }
        for failure in failed {
            let id = canonicalReceiptID(failure.record.recordID)
            guard let pending = submitted[id] else { continue }
            guard failure.error.code == .serverRecordChanged else {
                report(failure.error)
                continue
            }
            let remote: PracticeSyncStoredOperation
            if let server = failure.error.serverRecord, CloudKitPracticeRecordCodec.receivedRecord(server.recordID, matches: id),
               let decoded = try? ordinaryEntry(from: server) {
                remote = decoded
            } else {
                let server = try await database.record(for: id)
                guard CloudKitPracticeRecordCodec.receivedRecord(server.recordID, matches: id) else {
                    throw PracticeSyncError.invalidBaseline
                }
                try await requireActiveHead(on: engine)
                remote = try ordinaryEntry(from: server)
            }
            if try await resolveReceipt(local: pending, remote: remote, on: engine) {
                acknowledgments.append(pending.address)
            }
        }
        if !acknowledgments.isEmpty {
            try await store.acknowledgeOperations(acknowledgments, for: binding)
            try requireCurrent(engine)
            engine.state.remove(pendingRecordZoneChanges: acknowledgments.map {
                .saveRecord(CloudKitPracticeRecordCodec.recordID($0))
            })
        }
    }

    private func resolveReceipt(local: PracticeSyncStoredOperation, remote: PracticeSyncStoredOperation,
                                on engine: CKSyncEngine) async throws -> Bool {
        if try PracticeSyncEngineRecords.receiptMatches(local, remote) { return true }
        try await store.quarantineCollision(local: local, remote: remote, for: binding)
        try requireCurrent(engine)
        engine.state.remove(pendingRecordZoneChanges: [.saveRecord(CloudKitPracticeRecordCodec.recordID(local.address))])
        hasOperationCollision = true
        show(.operationCollision)
        return false
    }

    private func ordinaryEntry(from record: CKRecord) throws -> PracticeSyncStoredOperation {
        guard case .operation(let entry) = try CloudKitPracticeRecordCodec.readEntry(record, for: binding)
        else { throw PracticeSyncError.invalidBaseline }
        return entry
    }

    private func ordinaryPending(on engine: CKSyncEngine) async throws -> [CKRecord.ID: PracticeSyncStoredOperation] {
        let entries = try await store.pendingOperations(for: binding)
        try requireCurrent(engine)
        return try PracticeSyncEngineRecords.pending(entries, for: binding)
    }

    private func enqueuePending(on engine: CKSyncEngine) async throws {
        let pending = try await ordinaryPending(on: engine)
        let tracked = Set(engine.state.pendingRecordZoneChanges)
        let newChanges = pending.keys.map { CKSyncEngine.PendingRecordZoneChange.saveRecord($0) }.filter { !tracked.contains($0) }
        if !newChanges.isEmpty { engine.state.add(pendingRecordZoneChanges: newChanges) }
        if !pending.isEmpty {
            switch status {
            case .idle, .pending, .caughtUp: show(.pending(pending.count))
            default: break
            }
        }
    }

    private func showPendingOrCaughtUp(on engine: CKSyncEngine) async throws {
        let pending = try await ordinaryPending(on: engine)
        if hasOperationCollision { show(.operationCollision) }
        else if !pending.isEmpty { show(.pending(pending.count)) }
        else if let lastFetch { show(.caughtUp(lastFetch)) }
        else { show(.idle) }
    }

    private func requireActiveHead(on engine: CKSyncEngine) async throws {
        try requireCurrent(engine)
        if let cloudLoss { throw cloudLoss }
        let head = try await transport.head(for: binding.account)
        try requireCurrent(engine)
        var fence = try await store.writeFence(for: binding) ?? PracticeSyncWriteFence(binding: binding)
        try requireCurrent(engine)
        guard fence.binding == binding else { throw PracticeSyncError.wrongPractice }
        let observation = try fence.observe(head, verifiedAccount: binding.account)
        try await store.saveWriteFence(fence, for: binding)
        try requireCurrent(engine)
        guard observation == .active else { throw SessionError.restoring }
        if mustVerifyZone {
            let zone = try await database.recordZone(for: dataZone)
            guard zone.zoneID == dataZone else { throw PracticeSyncError.wrongAccount }
        }
        try await requireAccount(on: engine)
        mustVerifyZone = false
    }

    private func requireAccount(on engine: CKSyncEngine) async throws {
        guard try await transport.verifiedAccount() == binding.account else { throw PracticeSyncError.wrongAccount }
        try requireCurrent(engine)
    }

    private func persist(_ serialization: CKSyncEngine.State.Serialization, on engine: CKSyncEngine) async throws {
        let checkpoint = try PracticeSyncEngineCheckpoint.encode(serialization, for: binding)
        try await store.saveEngineCheckpoint(checkpoint, for: binding)
        try requireCurrent(engine)
    }

    private func requireCurrent(_ engine: CKSyncEngine) throws {
        guard self.engine === engine, !closed else { throw SessionError.inactive }
    }

    private func cancelCurrentEngine() async {
        let current = engine
        engine = nil
        fetch = nil
        submitted.removeAll()
        await current?.cancelOperations()
    }

    private func retireAccount() {
        closed = true
        let current = engine
        engine = nil
        fetch = nil
        submitted.removeAll()
        show(.accountChanged)
        // Leave delegate callbacks before asking CloudKit to cancel operations.
        Task { await current?.cancelOperations() }
    }

    private func isPracticeZone(_ zone: CKRecordZone.ID) -> Bool {
        CloudKitPracticeRecordCodec.receivedZone(zone, matches: dataZone) ||
            CloudKitPracticeRecordCodec.receivedZone(zone, matches: controlZone)
    }

    private func canonicalReceiptID(_ id: CKRecord.ID) -> CKRecord.ID {
        guard CloudKitPracticeRecordCodec.receivedZone(id.zoneID, matches: dataZone) else { return id }
        return CKRecord.ID(recordName: id.recordName, zoneID: dataZone)
    }

    private func show(_ next: PracticeSyncEngineStatus) {
        guard next != status else { return }
        status = next
        onEvent(.status(next))
    }

    private func report(_ error: any Error) {
        if error is CancellationError { return }
        if let error = error as? SessionError {
            if case .restoring = error { show(.restoring) }
            return
        }
        if let error = error as? CloudKitPracticeSyncError, case .accountUnavailable(let accountStatus) = error {
            if accountStatus == .noAccount { retireAccount() }
            else { show(.accountUnavailable) }
        } else if let error = error as? PracticeSyncError {
            switch error {
            case .cloudDataPurged, .cloudEncryptionReset:
                cloudLoss = error
                show(.recoveryRequired(error))
            case .missingHead, .missingZone:
                show(.recoveryRequired(error))
            case .wrongAccount:
                retireAccount()
            case .operationIdentityCollision:
                hasOperationCollision = true
                show(.operationCollision)
            default:
                show(.failed(code: nil))
            }
        } else if let cloud = error as? CKError {
            if let loss = Self.dataLoss(cloud) {
                cloudLoss = loss
                show(.recoveryRequired(loss))
                return
            }
            switch cloud.code {
            case .networkUnavailable, .networkFailure, .serviceUnavailable: show(.offline)
            case .notAuthenticated, .accountTemporarilyUnavailable: show(.accountUnavailable)
            case .quotaExceeded: show(.storageFull)
            case .zoneNotFound:
                mustVerifyZone = true
                show(.recoveryRequired(.missingZone))
            default: show(.failed(code: cloud.errorCode))
            }
        } else {
            show(.failed(code: nil))
        }
    }

    private static func dataLoss(_ error: any Error) -> PracticeSyncError? {
        guard let cloud = error as? CKError else { return nil }
        if cloud.code == .userDeletedZone { return .cloudDataPurged }
        if cloud.userInfo[CKErrorUserDidResetEncryptedDataKey] != nil { return .cloudEncryptionReset }
        return cloud.partialErrorsByItemID?.values.lazy.compactMap { dataLoss($0) }.first
    }
}

enum PracticeSyncEngineRecords {
    static func receiptMatches(_ local: PracticeSyncStoredOperation, _ remote: PracticeSyncStoredOperation) throws -> Bool {
        guard local.address.matchesAcknowledgment(remote.address) else { throw PracticeSyncError.invalidBaseline }
        // A verified baseline may already contain this exact immutable operation.
        return local.operation == remote.operation
    }

    static func pending(_ entries: [PracticeSyncStoredOperation], for binding: PracticeSyncBinding)
        throws -> [CKRecord.ID: PracticeSyncStoredOperation] {
        var pending: [CKRecord.ID: PracticeSyncStoredOperation] = [:]
        for entry in entries {
            guard !entry.isBaseline, entry.address == binding.address(for: entry.operation.id)
            else { throw PracticeSyncError.invalidBaseline }
            let id = CloudKitPracticeRecordCodec.recordID(entry.address)
            guard pending.updateValue(entry, forKey: id) == nil else { throw PracticeSyncError.operationIdentityCollision }
        }
        return pending
    }
}

private struct PracticeSyncEngineCheckpoint: Codable {
    let format: Int
    let binding: PracticeSyncBinding
    let serialization: CKSyncEngine.State.Serialization

    static func encode(_ serialization: CKSyncEngine.State.Serialization, for binding: PracticeSyncBinding) throws -> Data {
        try JSONEncoder().encode(Self(format: 1, binding: binding, serialization: serialization))
    }

    static func decode(_ data: Data, for binding: PracticeSyncBinding) -> CKSyncEngine.State.Serialization? {
        guard let saved = try? JSONDecoder().decode(Self.self, from: data), saved.format == 1, saved.binding == binding
        else { return nil }
        return saved.serialization
    }
}
