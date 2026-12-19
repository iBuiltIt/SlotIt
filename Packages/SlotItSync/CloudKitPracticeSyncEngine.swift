import CloudKit
import Foundation
import OSLog
import SlotItStore

/// An engine instance belongs to one accepted practice generation. Replace it
/// when the app adopts another generation or opens another account's store.
public actor CloudKitPracticeSyncEngine: CKSyncEngineDelegate {
    private static let logger = Logger(subsystem: "dev.slotit.DevelopmentSync", category: "Transport")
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
    private var replay = PracticeSyncEngineReplayGate()
    private var requiresCompatibleFetch = false
    private var mustVerifyZone = false
    private var cloudLoss: PracticeSyncError?
    private var hasOperationCollision = false
    private var submitted: [CKRecord.ID: PracticeSyncStoredOperation] = [:]
    private var fetch: Fetch?
    private var lastFetch: Date?
    private(set) var status = PracticeSyncEngineStatus.idle

    private struct Fetch {
        var operations: [PracticeSyncStoredOperation] = []
        var checkpoint: CKSyncEngine.State.Serialization?
        var issue: (any Error)?
        var completedDataZone: CKRecordZone.ID?
        var changedControlZone = false
    }

    private enum SessionError: Error {
        case inactive, restoring
    }

    /// Use only after the app has checked its development-container entitlement.
    public init(binding: PracticeSyncBinding, store: any PracticeSyncEngineStore,
                onEvent: @escaping @Sendable (PracticeSyncEngineEvent) -> Void = { _ in }) throws {
        let account = binding.account
        guard !account.containerIdentifier.isEmpty,
              account.environment == .development || account.developmentScope == nil,
              binding.generation.zone.ownerName == account.userRecordName,
              !account.userRecordName.isEmpty, account.userRecordName != CKCurrentUserDefaultName
        else { throw PracticeSyncError.wrongAccount }
        self.binding = binding
        self.store = store
        self.onEvent = onEvent
        let containerIdentifier = account.containerIdentifier
        self.transport = CloudKitPracticeSyncTransport(containerIdentifier: containerIdentifier, environment: account.environment,
                                                       developmentScope: account.developmentScope)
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
        let blocked = try await store.replayBlockReason(for: binding)
        guard !closed else { return }
        requiresCompatibleFetch = blocked != nil
        if let blocked { showReplayBlock(blocked) }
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

    /// Ask CloudKit for deltas only. A quiet database normally returns no
    /// zone callbacks, so don't run Sync Now's full replay or send path.
    func checkForRemoteChanges() async {
        guard let engine, canCheckForRemoteChanges else { return }
        do {
            try await requireAccount(on: engine)
            guard canCheckForRemoteChanges else { return }
            try await fetchBoundChanges(on: engine)
        } catch {
            guard self.engine === engine else { return }
            report(error, step: "foreground-fetch")
        }
    }

    private var canCheckForRemoteChanges: Bool {
        !closed && !manualSync && fetch == nil && status.canCheckForRemoteChanges
            && cloudLoss == nil && !requiresCompatibleFetch && replay.canPersistCheckpoint
    }

    private func fetchBoundChanges(on engine: CKSyncEngine) async throws {
        let zones = PracticeSyncEngineScope.fetchZones(in: .all, allowed: [controlZone, dataZone])
        try await engine.fetchChanges(.init(scope: .zoneIDs(zones)))
        try requireCurrent(engine)
    }

    public func syncNow() async throws {
        guard !manualSync, !closed else { return }
        manualSync = true
        defer { manualSync = false }
        var step = "start"
        do {
            if let cloudLoss { throw cloudLoss }
            if replay.needsReplay {
                if !requiresCompatibleFetch { try await store.saveEngineCheckpoint(nil, for: binding) }
                await cancelCurrentEngine()
                replay = PracticeSyncEngineReplayGate()
            }
            try await start()
            guard let engine else { return }
            step = "check-head"
            try await requireActiveHead(on: engine)
            show(.syncing)
            let previousFetch = lastFetch
            step = "fetch-changes"
            try await fetchBoundChanges(on: engine)
            guard replay.canPersistCheckpoint else { return }
            step = "fetch-tail"
            if lastFetch == previousFetch { try await applyVerifiedTail(on: engine) }
            guard replay.canSend, !requiresCompatibleFetch else { return }
            step = "read-outbox"
            try await enqueuePending(on: engine)
            guard replay.canSend, !requiresCompatibleFetch else { return }
            let sendZone = PracticeSyncEngineScope.sendZone(for: dataZone, tracking: engine.state.pendingRecordZoneChanges)
            step = "send-changes"
            try await engine.sendChanges(.init(scope: .zoneIDs([sendZone])))
            try requireCurrent(engine)
            step = "verify-receipts"
            try await finishSend(on: engine)
        } catch {
            report(error, step: step)
            throw error
        }
    }

    public func disconnect() async {
        closed = true
        await cancelCurrentEngine()
    }

    /// A scoped SDK fetch can finish without visiting the data zone. Recover
    /// through the verified active zone without moving the SDK checkpoint.
    private func applyVerifiedTail(on engine: CKSyncEngine) async throws {
        let download = try await PracticeSyncDownloader(transport: transport).download(
            account: binding.account, expectedPracticeID: binding.practiceID)
        try await requireActiveHead(on: engine)
        guard download.binding == binding else { throw PracticeSyncError.headChanged }
        try await applyOrdinaryOperations(download.laterOperations, on: engine)
        let blocked = try await store.replayBlockReason(for: binding)
        try requireCurrent(engine)
        if let blocked {
            showReplayBlock(blocked)
        } else if replay.canPersistCheckpoint {
            requiresCompatibleFetch = false
            lastFetch = Date()
            try await showPendingOrCaughtUp(on: engine)
        }
    }

    private func applyOrdinaryOperations(_ operations: [PracticeSyncStoredOperation], on engine: CKSyncEngine) async throws {
        guard !operations.isEmpty else { return }
        try requireCurrent(engine)
        let attempt = replay.beginOrdinaryApply()
        do {
            try await store.applyReceivedOperations(operations, for: binding)
        } catch {
            replay.finishOrdinaryApply(attempt, failed: true)
            // Set the version fence before releasing this actor, so a send or
            // checkpoint cannot slip in while the caller reports the error.
            if self.engine === engine {
                if case PracticeSyncImportError.unsupportedStream = error { requiresCompatibleFetch = true }
                if case PracticeSyncImportError.unsupportedPayload = error { requiresCompatibleFetch = true }
            }
            throw error
        }
        replay.finishOrdinaryApply(attempt, failed: false)
        try requireCurrent(engine)
        onEvent(.received(operations.count))
    }

    public func nextFetchChangesOptions(_ context: CKSyncEngine.FetchChangesContext,
                                        syncEngine: CKSyncEngine) async -> CKSyncEngine.FetchChangesOptions {
        var options = context.options
        var allowed: [CKRecordZone.ID] = []
        if engine === syncEngine, cloudLoss == nil {
            do {
                let paused = try await store.writeFence(for: binding)?.isRestorePending == true
                try requireCurrent(syncEngine)
                allowed = replay.needsReplay || paused ? [controlZone] : [controlZone, dataZone]
            } catch {
                report(error, step: "fetch-scope")
            }
        }
        let requested = PracticeSyncEngineScope.fetchZones(in: options.scope, allowed: allowed)
        options.scope = .zoneIDs(requested)
        let priorities = options.prioritizedZoneIDs
        options.prioritizedZoneIDs = requested.filter { zone in
            allowed.contains { bound in
                CloudKitPracticeRecordCodec.receivedZone(zone, matches: bound) &&
                    priorities.contains { CloudKitPracticeRecordCodec.receivedZone($0, matches: bound) }
            }
        }
        return options
    }

    public func nextRecordZoneChangeBatch(_ context: CKSyncEngine.SendChangesContext,
                                          syncEngine: CKSyncEngine) async -> CKSyncEngine.RecordZoneChangeBatch? {
        guard engine === syncEngine, replay.canSend, !requiresCompatibleFetch, cloudLoss == nil else { return nil }
        do {
            let pending = try await ordinaryPending(on: syncEngine)
            let selection = PracticeSyncEngineScope.selectSaves(syncEngine.state.pendingRecordZoneChanges,
                in: context.options.scope, boundZone: dataZone, pending: Set(pending.keys))
            syncEngine.state.remove(pendingRecordZoneChanges: selection.stale)
            guard !selection.ids.isEmpty else { return nil }
            try await requireActiveHead(on: syncEngine)
            let blocked = try await store.replayBlockReason(for: binding)
            try requireCurrent(syncEngine)
            if let blocked {
                showReplayBlock(blocked)
                return nil
            }
            let records = try selection.ids.prefix(250).map { id in
                guard let entry = pending[id] else { throw PracticeSyncError.invalidBaseline }
                return try CloudKitPracticeRecordCodec.operationRecord(entry)
            }
            try requireCurrent(syncEngine)
            guard replay.canSend, !requiresCompatibleFetch, cloudLoss == nil else { return nil }
            for record in records { submitted[record.recordID] = pending[record.recordID] }
            // The SDK queue may contain only alias IDs. Supply the already-bound
            // records directly so no queue-ID lookup can replace their owners.
            return CKSyncEngine.RecordZoneChangeBatch(recordsToSave: records, recordIDsToDelete: [], atomicByZone: false)
        } catch {
            report(error, step: "make-send-batch")
            return nil
        }
    }

    public func handleEvent(_ event: CKSyncEngine.Event, syncEngine: CKSyncEngine) async {
        guard engine === syncEngine else { return }
        var step = "sync-event"
        do {
            switch event {
            case .stateUpdate(let update):
                if fetch != nil {
                    fetch?.checkpoint = update.stateSerialization
                } else if replay.canPersistCheckpoint, !requiresCompatibleFetch, cloudLoss == nil {
                    try await requireAccount(on: syncEngine)
                    guard fetch == nil else { return }
                    try await persist(update.stateSerialization, on: syncEngine)
                }
            case .accountChange(let change):
                if case .signIn(let user) = change.changeType, user.recordName == binding.account.userRecordName { return }
                retireAccount()
            case .willFetchChanges:
                fetch = Fetch()
                replay.beginFetch()
                if replay.canSend, !requiresCompatibleFetch, cloudLoss == nil { show(.syncing) }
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
                    fetch?.completedDataZone = result.zoneID
                }
            case .didFetchChanges:
                let hasUnappliedRecords = fetch?.operations.isEmpty == false
                do { try await finishFetch(on: syncEngine, atStep: { step = $0 }) }
                catch {
                    if engine === syncEngine { replay.failFetch(needsReplay: hasUnappliedRecords) }
                    throw error
                }
            case .willSendChanges:
                if replay.canSend, !requiresCompatibleFetch, cloudLoss == nil { show(.syncing) }
            case .sentRecordZoneChanges(let result):
                try await acceptSendResults(result, on: syncEngine)
            case .didSendChanges:
                submitted.removeAll()
                // A manual command also covers sends with no delegate callbacks.
                if !manualSync { try await finishSend(on: syncEngine) }
            case .willFetchRecordZoneChanges, .sentDatabaseChanges:
                break
            @unknown default:
                break
            }
        } catch {
            guard engine === syncEngine else { return }
            switch event {
            case .fetchedRecordZoneChanges:
                replay.failFetch(needsReplay: true)
            default: break
            }
            switch event {
            case .stateUpdate: step = "save-checkpoint"
            case .fetchedRecordZoneChanges: step = "decode-records"
            case .sentRecordZoneChanges: step = "accept-send-results"
            case .didSendChanges: step = "finish-send"
            default: break
            }
            report(error, step: step)
        }
    }

    private func buffer(_ changes: CKSyncEngine.Event.FetchedRecordZoneChanges) throws {
        guard let fetch else { return }
        let hasControlHint = changes.modifications.contains {
            CloudKitPracticeRecordCodec.receivedZone($0.record.recordID.zoneID, matches: controlZone)
        } || changes.deletions.contains {
            CloudKitPracticeRecordCodec.receivedZone($0.recordID.zoneID, matches: controlZone)
        }
        if hasControlHint { self.fetch?.changedControlZone = true }
        guard !replay.needsReplay, fetch.issue == nil else { return }
        for deletion in changes.deletions {
            if isPracticeZone(deletion.recordID.zoneID) { throw PracticeSyncError.invalidBaseline }
        }
        for modification in changes.modifications {
            let record = modification.record
            if CloudKitPracticeRecordCodec.receivedZone(record.recordID.zoneID, matches: dataZone),
               case .operation(let entry) = try CloudKitPracticeRecordCodec.readEntry(record, for: binding), !entry.isBaseline {
                self.fetch?.operations.append(entry)
            }
        }
    }

    private func finishFetch(on engine: CKSyncEngine, atStep: (String) -> Void) async throws {
        guard let completed = fetch else { return }
        defer { if self.engine === engine { fetch = nil } }
        if completed.changedControlZone { try await requireActiveHead(on: engine, atStep: atStep) }
        if let issue = completed.issue {
            if let loss = Self.dataLoss(issue) { throw loss }
            if (issue as? CKError)?.code == .zoneNotFound { mustVerifyZone = true }
            if mustVerifyZone, !completed.changedControlZone { try await requireActiveHead(on: engine, atStep: atStep) }
            atStep("fetch-zone-result")
            throw issue
        }
        guard !replay.needsReplay else { return }
        if !completed.changedControlZone, completed.completedDataZone != nil || !completed.operations.isEmpty {
            try await requireActiveHead(on: engine, atStep: atStep)
        }
        atStep("apply-fetched-operations")
        try await applyOrdinaryOperations(completed.operations, on: engine)
        let wasBlocked = requiresCompatibleFetch
        let blocked = try await store.replayBlockReason(for: binding)
        try requireCurrent(engine)
        if let blocked {
            showReplayBlock(blocked)
            return
        }
        guard replay.canPersistCheckpoint else { return }
        requiresCompatibleFetch = false
        atStep("save-fetch-checkpoint")
        if let checkpoint = completed.checkpoint { try await persist(checkpoint, on: engine) }
        guard replay.canPersistCheckpoint else { return }
        if let date = PracticeSyncEngineScope.completedFetchDate(for: dataZone, completed: completed.completedDataZone, at: Date()) {
            lastFetch = date
        }
        atStep("read-outbox-after-fetch")
        if wasBlocked {
            try await enqueuePending(on: engine)
            try await showPendingOrCaughtUp(on: engine)
        } else if status == .syncing {
            try await showPendingOrCaughtUp(on: engine)
        }
    }

    private func acceptSendResults(_ result: CKSyncEngine.Event.SentRecordZoneChanges, on engine: CKSyncEngine) async throws {
        let confirmed = result.savedRecords.filter { submitted[canonicalReceiptID($0.recordID)] != nil }
        let failed = result.failedRecordSaves.filter { submitted[canonicalReceiptID($0.record.recordID)] != nil }
        guard !confirmed.isEmpty || !failed.isEmpty else { return }
        if let loss = failed.lazy.compactMap({ Self.dataLoss($0.error) }).first { throw loss }
        if failed.contains(where: { $0.error.code == .zoneNotFound }) { mustVerifyZone = true }
        try await requireActiveHead(on: engine)

        var acknowledgments: [PracticeSyncStoredOperation] = []
        for record in confirmed {
            guard let pending = submitted[canonicalReceiptID(record.recordID)] else { continue }
            let remote = try ordinaryEntry(from: record)
            if try await resolveReceipt(local: pending, remote: remote, on: engine) {
                acknowledgments.append(pending)
            }
        }
        for failure in failed {
            let id = canonicalReceiptID(failure.record.recordID)
            guard let pending = submitted[id] else { continue }
            guard failure.error.code == .serverRecordChanged else {
                report(failure.error, step: "save-record")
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
                acknowledgments.append(pending)
            }
        }
        try await acknowledge(acknowledgments, on: engine)
    }

    private func resolveReceipt(local: PracticeSyncStoredOperation, remote: PracticeSyncStoredOperation,
                                on engine: CKSyncEngine) async throws -> Bool {
        if try PracticeSyncEngineRecords.receiptMatches(local, remote) { return true }
        try await store.quarantineCollision(local: local, remote: remote, for: binding)
        try requireCurrent(engine)
        removeTrackedSaves(for: [local.address], on: engine)
        hasOperationCollision = true
        show(.operationCollision)
        return false
    }

    private func finishSend(on engine: CKSyncEngine) async throws {
        // CloudKit can resume a send on its own after a disconnect. Check
        // outstanding immutable records even if a save callback was lost.
        guard replay.canSend, !requiresCompatibleFetch, cloudLoss == nil else { return }
        switch status {
        case .syncing, .pending: break
        default: return
        }
        try await reconcilePendingReceipts(on: engine)
        switch status {
        case .syncing, .pending: try await showPendingOrCaughtUp(on: engine)
        default: break
        }
    }

    private func reconcilePendingReceipts(on engine: CKSyncEngine) async throws {
        let pending = try await ordinaryPending(on: engine)
        let ids = Array(pending.keys.prefix(250))
        guard !ids.isEmpty else { return }
        let results = try await database.records(for: ids)
        try await requireActiveHead(on: engine)
        var acknowledgments: [PracticeSyncStoredOperation] = []
        for (reportedID, result) in results {
            let id = canonicalReceiptID(reportedID)
            guard let local = pending[id] else { continue }
            switch result {
            case .success(let record):
                guard CloudKitPracticeRecordCodec.receivedRecord(record.recordID, matches: id) else {
                    throw PracticeSyncError.invalidBaseline
                }
                if try await resolveReceipt(local: local, remote: ordinaryEntry(from: record), on: engine) {
                    acknowledgments.append(local)
                }
            case .failure(let error):
                guard (error as? CKError)?.code == .unknownItem else { throw error }
            }
        }
        try await acknowledge(acknowledgments, on: engine)
    }

    private func acknowledge(_ acknowledgments: [PracticeSyncStoredOperation], on engine: CKSyncEngine) async throws {
        guard !acknowledgments.isEmpty else { return }
        try await store.acknowledgeOperations(acknowledgments, for: binding)
        try requireCurrent(engine)
        removeTrackedSaves(for: acknowledgments.map(\.address), on: engine)
        // Acknowledging an outcome can release a waiting choice for dispatch.
        try await enqueuePending(on: engine)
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
        guard replay.canSend, !requiresCompatibleFetch else { return }
        let pending = try await ordinaryPending(on: engine)
        guard replay.canSend, !requiresCompatibleFetch else { return }
        let tracked = Set(engine.state.pendingRecordZoneChanges.compactMap { change in
            if case .saveRecord(let id) = change { return PracticeSyncEngineScope.canonicalRecordID(id, in: dataZone) }
            return nil
        })
        let newChanges = pending.keys.filter { !tracked.contains($0) }.map { CKSyncEngine.PendingRecordZoneChange.saveRecord($0) }
        if !newChanges.isEmpty { engine.state.add(pendingRecordZoneChanges: newChanges) }
        if !pending.isEmpty {
            switch status {
            case .idle, .pending, .caughtUp: show(.pending(pending.count))
            default: break
            }
        }
    }

    private func removeTrackedSaves(for addresses: [PracticeSyncRecordAddress], on engine: CKSyncEngine) {
        let ids = Set(addresses.map(CloudKitPracticeRecordCodec.recordID))
        let tracked = engine.state.pendingRecordZoneChanges.filter { change in
            guard case .saveRecord(let id) = change, let canonical = PracticeSyncEngineScope.canonicalRecordID(id, in: dataZone)
            else { return false }
            return ids.contains(canonical)
        }
        engine.state.remove(pendingRecordZoneChanges: tracked)
    }

    private func showPendingOrCaughtUp(on engine: CKSyncEngine) async throws {
        let pending = try await ordinaryPending(on: engine)
        if hasOperationCollision { show(.operationCollision) }
        else if !pending.isEmpty { show(.pending(pending.count)) }
        else if let lastFetch { show(.caughtUp(lastFetch)) }
        else { show(.idle) }
    }

    private func requireActiveHead(on engine: CKSyncEngine, atStep: (String) -> Void = { _ in }) async throws {
        try requireCurrent(engine)
        if let cloudLoss { throw cloudLoss }
        atStep("read-cloud-head")
        let head = try await transport.head(for: binding.account)
        try requireCurrent(engine)
        atStep("verify-local-head-fence")
        let observation = try await store.observeHead(head, for: binding, verifiedAccount: binding.account)
        try requireCurrent(engine)
        guard observation == .active else { throw SessionError.restoring }
        atStep("verify-cloud-zone-and-account")
        if mustVerifyZone {
            let zone = try await database.recordZone(for: dataZone)
            guard CloudKitPracticeRecordCodec.receivedZone(zone.zoneID, matches: dataZone)
            else { throw PracticeSyncError.wrongAccount }
        }
        try await requireAccount(on: engine)
        mustVerifyZone = false
    }

    private func requireAccount(on engine: CKSyncEngine) async throws {
        guard try await transport.verifiedAccount() == binding.account else { throw PracticeSyncError.wrongAccount }
        try requireCurrent(engine)
    }

    private func persist(_ serialization: CKSyncEngine.State.Serialization, on engine: CKSyncEngine) async throws {
        guard replay.canPersistCheckpoint, !requiresCompatibleFetch, cloudLoss == nil else { return }
        try requireCurrent(engine)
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
        PracticeSyncEngineScope.canonicalRecordID(id, in: dataZone) ?? id
    }

    private func show(_ next: PracticeSyncEngineStatus) {
        guard next != status else { return }
        status = next
        onEvent(.status(next))
    }

    private func showReplayBlock(_ reason: PracticeSyncReplayBlockReason) {
        requiresCompatibleFetch = true
        switch reason {
        case .unsupportedStream: show(.updateRequired)
        case .malformedPayload: show(.unreadableChange)
        }
    }

    private func report(_ error: any Error, step: String) {
        if error is CancellationError { return }
        if let error = error as? SessionError {
            if case .restoring = error { show(.restoring) }
            return
        }
        if let loss = Self.dataLoss(error) {
            cloudLoss = loss
            show(.recoveryRequired(loss))
            return
        }
        if DevelopmentPracticeSyncConnectivity.isOffline(error) {
            show(DevelopmentPracticeSyncConnectivity.statusAfterFailure(status))
            return
        }
        if case PracticeSyncImportError.unsupportedStream(let stream) = error {
            // Keep the last accepted checkpoint and leave the outbox intact.
            // The newer build can read the rejected batch again.
            replay.requireReplay()
            showReplayBlock(.unsupportedStream(stream))
        } else if case PracticeSyncImportError.unsupportedPayload = error {
            replay.requireReplay()
            showReplayBlock(.malformedPayload)
        } else if let error = error as? CloudKitPracticeSyncError, case .accountUnavailable(let accountStatus) = error {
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
                showFailure(error, step: step)
            }
        } else if let cloud = error as? CKError {
            switch cloud.code {
            case .notAuthenticated, .accountTemporarilyUnavailable: show(.accountUnavailable)
            case .quotaExceeded: show(.storageFull)
            case .zoneNotFound:
                mustVerifyZone = true
                show(.recoveryRequired(.missingZone))
            default: showFailure(error, step: step, code: cloud.errorCode)
            }
        } else {
            showFailure(error, step: step)
        }
    }

    private func showFailure(_ error: any Error, step: String, code: Int? = nil) {
        let diagnostic = "\(step) \(DevelopmentPracticeSyncConnectivity.diagnosticCodes(error))"
        Self.logger.error("Ordinary sync error: \(diagnostic, privacy: .public)")
        onEvent(.failureDiagnostic(diagnostic))
        show(.failed(code: code))
    }

    private static func dataLoss(_ error: any Error) -> PracticeSyncError? {
        guard let cloud = error as? CKError else { return nil }
        if cloud.code == .userDeletedZone { return .cloudDataPurged }
        if cloud.userInfo[CKErrorUserDidResetEncryptedDataKey] != nil { return .cloudEncryptionReset }
        return cloud.partialErrorsByItemID?.values.lazy.compactMap { dataLoss($0) }.first
    }
}

struct PracticeSyncEngineReplayGate {
    private(set) var needsReplay = false
    private var latestFetchFailed = false
    private var ordinaryApplies: Set<UUID> = []

    var canSend: Bool { !needsReplay && ordinaryApplies.isEmpty }
    var canPersistCheckpoint: Bool { canSend && !latestFetchFailed }

    mutating func beginFetch() { latestFetchFailed = false }

    mutating func failFetch(needsReplay: Bool) {
        latestFetchFailed = true
        if needsReplay { requireReplay() }
    }

    mutating func requireReplay() { needsReplay = true }

    mutating func beginOrdinaryApply() -> UUID {
        let attempt = UUID()
        ordinaryApplies.insert(attempt)
        return attempt
    }

    mutating func finishOrdinaryApply(_ attempt: UUID, failed: Bool) {
        guard ordinaryApplies.remove(attempt) != nil else { return }
        if failed { failFetch(needsReplay: true) }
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

enum PracticeSyncEngineScope {
    static func fetchZones(in scope: CKSyncEngine.FetchChangesOptions.Scope,
                           allowed: [CKRecordZone.ID]) -> [CKRecordZone.ID] {
        switch scope {
        case .all:
            return allowed.map(currentOwnerZone)
        case .allExcluding(let excluded):
            return allowed.filter { zone in
                !excluded.contains { CloudKitPracticeRecordCodec.receivedZone($0, matches: zone) }
            }.map(currentOwnerZone)
        case .zoneIDs(let requested):
            return allowed.compactMap { zone in
                requested.first { CloudKitPracticeRecordCodec.receivedZone($0, matches: zone) }
            }
        @unknown default:
            return []
        }
    }

    static func completedFetchDate(for dataZone: CKRecordZone.ID, completed: CKRecordZone.ID?, at date: Date) -> Date? {
        guard let completed, CloudKitPracticeRecordCodec.receivedZone(completed, matches: dataZone) else { return nil }
        return date
    }

    // The SDK may use the alias for its queue. The scope follows that spelling,
    // while every record in the batch keeps its explicitly bound owner.
    static func sendZone(for boundZone: CKRecordZone.ID, tracking changes: [CKSyncEngine.PendingRecordZoneChange]) -> CKRecordZone.ID {
        let alias = currentOwnerZone(boundZone)
        for change in changes {
            if case .saveRecord(let id) = change, id.zoneID == alias { return alias }
        }
        return boundZone
    }

    static func selectSaves(_ changes: [CKSyncEngine.PendingRecordZoneChange], in scope: CKSyncEngine.SendChangesOptions.Scope,
                            boundZone: CKRecordZone.ID, pending: Set<CKRecord.ID>) -> (ids: [CKRecord.ID], stale: [CKSyncEngine.PendingRecordZoneChange]) {
        var ids: [CKRecord.ID] = []
        var seen: Set<CKRecord.ID> = []
        var stale: [CKSyncEngine.PendingRecordZoneChange] = []
        for change in changes {
            let raw: CKRecord.ID
            switch change {
            case .saveRecord(let id), .deleteRecord(let id): raw = id
            @unknown default: continue
            }
            let canonical = canonicalRecordID(raw, in: boundZone)
            guard includes(raw, normalized: canonical, in: scope) else { continue }
            guard case .saveRecord = change, let canonical, pending.contains(canonical) else {
                stale.append(change)
                continue
            }
            if seen.insert(canonical).inserted { ids.append(canonical) }
        }
        return (ids, stale)
    }

    static func canonicalRecordID(_ id: CKRecord.ID, in boundZone: CKRecordZone.ID) -> CKRecord.ID? {
        guard CloudKitPracticeRecordCodec.receivedZone(id.zoneID, matches: boundZone) else { return nil }
        return CKRecord.ID(recordName: id.recordName, zoneID: boundZone)
    }

    private static func includes(_ raw: CKRecord.ID, normalized: CKRecord.ID?, in scope: CKSyncEngine.SendChangesOptions.Scope) -> Bool {
        guard let normalized else { return scope.contains(raw) }
        switch scope {
        case .all: return true
        case .allExcluding(let zones):
            return !zones.contains { CloudKitPracticeRecordCodec.receivedZone($0, matches: normalized.zoneID) }
        case .zoneIDs(let zones):
            return zones.contains { CloudKitPracticeRecordCodec.receivedZone($0, matches: normalized.zoneID) }
        case .recordIDs(let ids):
            return ids.contains { CloudKitPracticeRecordCodec.receivedRecord($0, matches: normalized) }
        @unknown default: return false
        }
    }

    private static func currentOwnerZone(_ zone: CKRecordZone.ID) -> CKRecordZone.ID {
        CKRecordZone.ID(zoneName: zone.zoneName, ownerName: CKCurrentUserDefaultName)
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
