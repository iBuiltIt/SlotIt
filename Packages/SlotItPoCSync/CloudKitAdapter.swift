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

/// `CKSyncEngine` state is JSON around a keyed archive. A fetch of `_defaultZone_` does not put the custom zone in that archive.
enum EngineZoneKnowledge {
    static func containsZone(_ name: String, inEngineStateJSON json: Data?) -> Bool {
        guard let json, !name.isEmpty, let archive = keyedArchive(in: json) else { return false }
        return archive.range(of: Data(name.utf8)) != nil
    }

    private static func keyedArchive(in json: Data) -> Data? {
        guard let object = try? JSONSerialization.jsonObject(with: json) as? [String: Any],
              let encoded = object["data"] as? String else { return nil }
        return Data(base64Encoded: encoded)
    }
}

/// Development container only. This type compiles against CKSyncEngine. It is not proof that a device sync worked.
public final class CloudKitAdapter: NSObject, CKSyncEngineDelegate, @unchecked Sendable {
    public let session: SyncSession
    public var onChange: (@Sendable () -> Void)?
    public var onAccountChange: (@Sendable () -> Void)?
    public let zoneID: CKRecordZone.ID
    private let container: CKContainer
    private var engine: CKSyncEngine?
    private var fetched: [SyncRecord] = []
    private var fetchedPayloads: [UUID: String] = [:]
    private var fetchLooksComplete = false
    /// Restore queues the next zone or record change inside an event. Send that on a later turn.
    private var sendRestoreAfterEvent = false
    /// A zone deletion can arrive before the new zone's records. Fetch again instead of uploading.
    private var fetchAgainAfterEvent = false
    private var fetchAgainCount = 0
    private var engineTurn: Task<Void, Never>?
    private let turnLock = NSLock()

    public init(session: SyncSession) {
        self.session = session
        container = CKContainer(identifier: PoCConstants.containerIdentifier)
        zoneID = CKRecordZone.ID(zoneName: PoCConstants.zoneName, ownerName: CKCurrentUserDefaultName)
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

    public func retire() {
        if session.store.canAccessPractice { session.lockAccount() }
        guard let engine else { return }
        engine.state.remove(pendingRecordZoneChanges: engine.state.pendingRecordZoneChanges)
        engine.state.remove(pendingDatabaseChanges: engine.state.pendingDatabaseChanges)
        Task { await engine.cancelOperations() }
    }

    public func start() async {
        guard await verifyBinding() else { return }
        let stored = try? session.store.loadEngineState()
        let knowsZone = EngineZoneKnowledge.containsZone(PoCConstants.zoneName, inEngineStateJSON: stored)
        let serialization = stored.flatMap { try? JSONDecoder().decode(CKSyncEngine.State.Serialization.self, from: $0) }
        var configuration = CKSyncEngine.Configuration(
            database: container.privateCloudDatabase,
            stateSerialization: serialization,
            delegate: self
        )
        // An automatic sync starts inside `CKSyncEngine` init and can drop a zone save added a moment later.
        // Hold that off until this device has `SlotItPoC` in its engine state.
        configuration.automaticallySync = knowsZone
        // Read the zone before the engine exists. A direct read while the engine is fetching never returned on a fresh install.
        await wipeDevelopmentZoneIfAsked()
        await importRecordsTheEngineMissed()
        guard session.store.canAccessPractice else { return }
        engine = CKSyncEngine(configuration)
        session.noteStarted()
        trace("engine knowsZone=\(knowsZone)")
        await registerCustomZoneIfNeeded()
        await fetchEngineChanges(label: "fetch")
        if session.phase == .restorePending {
            trace("fetch again after wait")
            await fetchEngineChanges(label: "fetch-again")
        }
        await enqueueUnsent()
        onChange?()
    }

    private func fetchEngineChanges(label: String) async {
        await performEngineTurn { [weak self] in
            guard let self, await self.verifyBinding() else { return }
            do {
                try await self.engine?.fetchChanges()
                let count = (try? self.session.store.appointmentOps().count) ?? -1
                self.trace("\(label) done ops=\(count) phase=\(self.session.phase.rawValue)")
            } catch {
                self.trace("\(label) \(error.localizedDescription)")
                self.session.noteFailed(error.localizedDescription)
            }
        }
    }

    /// One engine send or fetch at a time. `sendChanges` from inside `handleEvent`, or overlapping a fetch, traps.
    private func performEngineTurn(_ body: @escaping @Sendable () async -> Void) async {
        let turn: Task<Void, Never> = turnLock.withLock {
            let previous = engineTurn
            let next = Task {
                await previous?.value
                await body()
            }
            engineTurn = next
            return next
        }
        await turn.value
    }

    /// Launch argument for the Phase A reset only. Deletes `SlotItPoC` in the development container.
    private func wipeDevelopmentZoneIfAsked() async {
        guard CommandLine.arguments.contains("--wipe-development-zone"), await verifyBinding() else { return }
        trace("wipe begin")
        do {
            _ = try await container.privateCloudDatabase.modifyRecordZones(saving: [], deleting: [zoneID])
            trace("wipe deleted")
        } catch {
            trace("wipe \(error.localizedDescription)")
        }
    }

    /// Read `SlotItPoC` from the start of the zone and insert ops this device does not have yet.
    private func importRecordsTheEngineMissed() async {
        guard session.mayUpload, !session.isRestoring else {
            trace("direct skip session")
            return
        }
        if (try? session.store.restorePending()) == true {
            trace("direct skip restore")
            return
        }
        trace("direct begin")
        do {
            let known = Set((try? session.store.appointmentOps().map(\.opId)) ?? [])
                .union((try? session.store.ledgerOps().map(\.opId)) ?? [])
            var token: CKServerChangeToken?
            var decodedRecords: [SyncRecord] = []
            var payloads: [UUID: String] = [:]
            var truncated = true
            for _ in 0..<40 {
                let page = try await container.privateCloudDatabase.recordZoneChanges(inZoneWith: zoneID, since: token)
                guard await verifyBinding() else { return }
                trace("direct page \(page.modificationResultsByID.count)")
                for (_, result) in page.modificationResultsByID {
                    guard case .success(let modification) = result,
                          let decoded = RecordCodec.decode(modification.record)
                    else { continue }
                    decodedRecords.append(decoded.record)
                    if let opId = decoded.record.opId, let raw = decoded.rawPayload {
                        payloads[opId] = raw
                    }
                    let data = RecordCodec.systemFieldData(modification.record)
                    try? session.store.saveSystemFields(recordName: modification.record.recordID.recordName, data: data)
                }
                token = page.changeToken
                if !page.moreComing {
                    truncated = false
                    break
                }
            }
            if truncated { trace("direct truncated") }
            let missing = decodedRecords.compactMap(\.opId).filter { !known.contains($0) }
            guard await verifyBinding() else { return }
            trace("direct missing \(missing)")
            try DirectZoneRead.apply(
                records: decodedRecords,
                rawPayloads: payloads,
                knownOpIds: known,
                truncated: truncated,
                to: session
            )
            trace("direct applied phase=\(session.phase.rawValue)")
        } catch {
            trace("direct \(error.localizedDescription)")
        }
    }

    private func trace(_ line: String) {
        guard let path = session.store.filePath else { return }
        let url = URL(fileURLWithPath: path).deletingLastPathComponent().appendingPathComponent("boot-log.txt")
        let text = line + "\n"
        guard let data = text.data(using: .utf8) else { return }
        if FileManager.default.fileExists(atPath: url.path), let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        } else {
            try? data.write(to: url)
        }
    }

    /// Saving an existing zone is idempotent. Skip this when a restore is waiting, and when this device already tracks the zone, so a deleted zone is not recreated on launch.
    private func registerCustomZoneIfNeeded() async {
        guard engine != nil, session.mayUpload, !session.isRestoring else { return }
        if (try? session.store.restorePending()) == true { return }
        let stored = try? session.store.loadEngineState()
        if EngineZoneKnowledge.containsZone(PoCConstants.zoneName, inEngineStateJSON: stored) { return }
        let zone = CKRecordZone(zoneID: zoneID)
        await performEngineTurn { [weak self] in
            guard let self, let engine = self.engine, await self.verifyBinding() else { return }
            engine.state.add(pendingDatabaseChanges: [.saveZone(zone)])
            do {
                try await engine.sendChanges()
            } catch {
                self.session.noteFailed(error.localizedDescription)
            }
        }
    }

    public func enqueueUnsent() async {
        await performEngineTurn { [weak self] in
            await self?.sendUnsentNow()
        }
    }

    private func sendUnsentNow() async {
        guard let engine, session.mayUpload, !session.isRestoring, await verifyBinding() else { return }
        let records = (try? session.store.unsentRecords()) ?? []
        let changes = records.compactMap { record -> CKSyncEngine.PendingRecordZoneChange? in
            guard let opId = record.opId else { return nil }
            if (try? session.store.quarantineReason(opId: opId)) != nil { return nil }
            return .saveRecord(CKRecord.ID(recordName: opId.uuidString, zoneID: zoneID))
        }
        let needsZone = (try? session.store.hasFetchedZone()) == false
        if changes.isEmpty && !needsZone { return }
        engine.state.add(pendingRecordZoneChanges: Array(OutboxBatch.prefix(changes)))
        if needsZone {
            engine.state.add(pendingDatabaseChanges: [.saveZone(CKRecordZone(zoneID: zoneID))])
        }
        session.noteSending()
        try? await engine.sendChanges()
        onChange?()
    }

    public func beginRestore(snapshot: SnapshotEnvelope) async {
        guard await verifyBinding() else { return }
        do {
            try session.startRestore(snapshot: snapshot)
        } catch {
            session.noteFailed(error.localizedDescription)
            onChange?()
            return
        }
        engine?.state.add(pendingDatabaseChanges: [.deleteZone(zoneID)])
        trace("restore delete queued")
        followSequencer()
        await sendEngineChanges(label: "restore")
        onChange?()
    }

    public func handleEvent(_ event: CKSyncEngine.Event, syncEngine: CKSyncEngine) async {
        guard session.store.canAccessPractice else { return }
        switch event {
        case .stateUpdate(let update):
            if let data = try? JSONEncoder().encode(update.stateSerialization) {
                try? session.store.saveEngineState(data)
            }
        case .accountChange(let change):
            await handleAccount(change.changeType, syncEngine: syncEngine)
        case .fetchedDatabaseChanges(let changes):
            for deletion in changes.deletions where deletion.zoneID == zoneID {
                switch deletion.reason {
                case .encryptedDataReset:
                    session.noteEncryptedDataReset()
                case .deleted, .purged:
                    session.noteZoneDeletion()
                    fetchLooksComplete = true
                @unknown default:
                    session.noteZoneDeletion()
                    fetchLooksComplete = true
                }
            }
        case .fetchedRecordZoneChanges(let changes):
            trace("engine zone records \(changes.modifications.map { $0.record.recordID.recordName })")
            for modification in changes.modifications where modification.record.recordID.zoneID == zoneID {
                guard let decoded = RecordCodec.decode(modification.record) else {
                    trace("engine decode failed \(modification.record.recordType) \(modification.record.recordID.recordName)")
                    continue
                }
                fetched.append(decoded.record)
                if let opId = decoded.record.opId, let raw = decoded.rawPayload {
                    fetchedPayloads[opId] = raw
                }
                let data = RecordCodec.systemFieldData(modification.record)
                try? session.store.saveSystemFields(recordName: modification.record.recordID.recordName, data: data)
            }
        case .willFetchChanges:
            fetched = []
            fetchedPayloads = [:]
            fetchLooksComplete = (try? session.store.hasFetchedZone()) != true || session.sawZoneDeletion
        case .didFetchChanges:
            let full = fetchLooksComplete || session.sawZoneDeletion
            do {
                let action = try session.applyFetched(records: fetched, rawPayloads: fetchedPayloads, fetchIsFullSnapshot: full)
                trace("fetch action \(String(describing: action))")
                if case .waitForCompleteGeneration = action, fetchAgainCount < 2 {
                    fetchAgainCount += 1
                    fetchAgainAfterEvent = true
                }
            } catch {
                session.noteFailed(error.localizedDescription)
            }
            let quarantined = (try? session.store.quarantinedIds()) ?? []
            let drops = quarantined.map { CKSyncEngine.PendingRecordZoneChange.saveRecord(CKRecord.ID(recordName: $0.uuidString, zoneID: zoneID)) }
            if !drops.isEmpty {
                syncEngine.state.remove(pendingRecordZoneChanges: drops)
            }
            fetched = []
            fetchedPayloads = [:]
        case .sentRecordZoneChanges(let changes):
            for record in changes.savedRecords {
                let data = RecordCodec.systemFieldData(record)
                try? session.store.saveSystemFields(recordName: record.recordID.recordName, data: data)
            }
            try? session.recordsSaved(changes.savedRecords.map(\.recordID.recordName))
            for failure in changes.failedRecordSaves {
                handleFailedSave(failure, syncEngine: syncEngine)
            }
            followSequencer()
        case .sentDatabaseChanges(let changes):
            trace("restore db deleted=\(changes.deletedZoneIDs.map(\.zoneName)) saved=\(changes.savedZones.map(\.zoneID.zoneName))")
            if changes.deletedZoneIDs.contains(zoneID) {
                session.zoneDeleteFinished()
            }
            if changes.savedZones.contains(where: { $0.zoneID == zoneID }) {
                session.zoneSaveFinished()
            }
            for failure in changes.failedZoneSaves where failure.zone.zoneID == zoneID {
                handleFailedZoneSave(failure.error, syncEngine: syncEngine)
            }
            followSequencer()
        case .willSendChanges:
            session.noteSending()
        case .didFetchRecordZoneChanges(let fetchedZone):
            if let error = fetchedZone.error, error.code == .zoneNotFound {
                handleFailedZoneSave(error, syncEngine: syncEngine)
            }
        case .didSendChanges:
            session.noteSendFinished()
        case .willFetchRecordZoneChanges:
            break
        @unknown default:
            session.noteFailed("Unknown CloudKit event.")
        }
        if sendRestoreAfterEvent {
            sendRestoreAfterEvent = false
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                Task { await self.sendEngineChanges(label: "restore-next") }
            }
        }
        if fetchAgainAfterEvent {
            fetchAgainAfterEvent = false
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                Task { await self.fetchEngineChanges(label: "fetch-again") }
            }
        }
        onChange?()
    }

    private func sendEngineChanges(label: String) async {
        await performEngineTurn { [weak self] in
            guard let self, await self.verifyBinding() else { return }
            do {
                try await self.engine?.sendChanges()
                self.trace("\(label) send returned \(self.session.currentSequencer().stage)")
            } catch {
                self.trace("\(label) send \(error.localizedDescription)")
            }
        }
    }

    public func nextRecordZoneChangeBatch(
        _ context: CKSyncEngine.SendChangesContext,
        syncEngine: CKSyncEngine
    ) async -> CKSyncEngine.RecordZoneChangeBatch? {
        guard session.mayUpload, await verifyBinding() else { return nil }
        let pending = syncEngine.state.pendingRecordZoneChanges.filter { context.options.scope.contains($0) }
        let allowed = Set(session.currentSequencer().uploadableRecordNames())
        let restoring = session.isRestoring
        let chosen = pending.filter { change in
            guard case .saveRecord(let id) = change else { return false }
            if restoring && !allowed.contains(id.recordName) { return false }
            return true
        }
        let batch = Array(OutboxBatch.prefix(chosen))
        guard !batch.isEmpty else { return nil }
        return await CKSyncEngine.RecordZoneChangeBatch(pendingChanges: batch) { recordID in
            self.makeRecord(recordID)
        }
    }

    private func makeRecord(_ recordID: CKRecord.ID) -> CKRecord? {
        guard session.mayUpload, recordID.zoneID == zoneID else { return nil }
        let system = try? session.store.systemFields(recordName: recordID.recordName)
        if recordID.recordName == PoCConstants.generationRecordName {
            guard let generation = session.generationBeingUploaded() else { return nil }
            let appointments = (try? session.store.appointmentOps()) ?? []
            let ledger = (try? session.store.ledgerOps()) ?? []
            return RecordCodec.generationRecord(
                generation: generation,
                opIds: appointments.map(\.opId) + ledger.map(\.opId),
                zoneID: zoneID,
                systemFields: system
            )
        }
        guard let opId = UUID(uuidString: recordID.recordName) else { return nil }
        if (try? session.store.quarantineReason(opId: opId)) != nil { return nil }
        if let op = try? session.store.appointmentOps().first(where: { $0.opId == opId }) {
            guard let payload = try? session.store.operationPayload(opId: opId) else { return nil }
            return RecordCodec.appointmentRecord(op, zoneID: zoneID, systemFields: system, rawPayload: payload)
        }
        if let op = try? session.store.ledgerOps().first(where: { $0.opId == opId }) {
            guard let payload = try? session.store.operationPayload(opId: opId) else { return nil }
            return RecordCodec.ledgerRecord(op, zoneID: zoneID, systemFields: system, rawPayload: payload)
        }
        return nil
    }

    private func handleAccount(_ change: CKSyncEngine.Event.AccountChange.ChangeType, syncEngine: CKSyncEngine) async {
        if case .signIn(let current) = change, current.recordName == session.store.accountID { return }
        session.lockAccount()
        syncEngine.state.remove(pendingRecordZoneChanges: syncEngine.state.pendingRecordZoneChanges)
        syncEngine.state.remove(pendingDatabaseChanges: syncEngine.state.pendingDatabaseChanges)
        fetched.removeAll()
        fetchedPayloads.removeAll()
        onAccountChange?()
    }

    private func handleFailedSave(
        _ failure: CKSyncEngine.Event.SentRecordZoneChanges.FailedRecordSave,
        syncEngine: CKSyncEngine
    ) {
        let error = failure.error
        if error.code == .serverRecordChanged {
            let name = failure.record.recordID.recordName
            let opId = UUID(uuidString: name) ?? UUID()
            let payload = (try? session.store.operationPayload(opId: opId)) ?? ""
            let recordType = failure.record.recordType
            try? session.noteServerRecordChanged(opId: opId, recordType: recordType, payload: payload)
            syncEngine.state.remove(pendingRecordZoneChanges: [.saveRecord(failure.record.recordID)])
            return
        }
        if error.code == .quotaExceeded {
            session.noteQuota()
            return
        }
        if error.code == .networkUnavailable || error.code == .networkFailure {
            session.noteOffline()
        }
    }

    private func handleFailedZoneSave(_ error: CKError, syncEngine: CKSyncEngine) {
        guard error.code == .zoneNotFound else {
            session.noteFailed(error.localizedDescription)
            return
        }
        let handling = (try? session.handleZoneNotFound(keychainReset: RecordCodec.cloudKitKeychainReset(error.userInfo)))
            ?? ZoneNotFoundHandling(phase: .failed, saveZone: false, dropPendingSends: true)
        if handling.dropPendingSends {
            syncEngine.state.remove(pendingRecordZoneChanges: syncEngine.state.pendingRecordZoneChanges)
        }
        if handling.saveZone {
            syncEngine.state.add(pendingDatabaseChanges: [.saveZone(CKRecordZone(zoneID: zoneID))])
        }
    }

    private func followSequencer() {
        guard let engine else { return }
        let sequencer = session.currentSequencer()
        trace("restore stage \(sequencer.stage)")
        switch sequencer.stage {
        case .saveZone:
            engine.state.add(pendingDatabaseChanges: [.saveZone(CKRecordZone(zoneID: zoneID))])
            sendRestoreAfterEvent = true
        case .sendOps:
            let changes = sequencer.opRecordNames.map {
                CKSyncEngine.PendingRecordZoneChange.saveRecord(CKRecord.ID(recordName: $0, zoneID: zoneID))
            }
            engine.state.add(pendingRecordZoneChanges: Array(OutboxBatch.prefix(changes)))
            sendRestoreAfterEvent = true
        case .sendGeneration:
            let change = CKSyncEngine.PendingRecordZoneChange.saveRecord(
                CKRecord.ID(recordName: PoCConstants.generationRecordName, zoneID: zoneID)
            )
            engine.state.add(pendingRecordZoneChanges: [change])
            sendRestoreAfterEvent = true
        default:
            break
        }
    }
}
