import CloudKit
import Foundation
import Observation
import SlotItStore

/// Connects one development practice to the product sync engine. The host
/// selects the isolated store, persists the identity cache, and owns its UI.
@MainActor
@Observable
public final class DevelopmentPracticeSyncSession {
    public static let containerIdentifier = "iCloud.dev.slotit.SlotItDevelopment"

    public private(set) var account: PracticeSyncAccount?
    public private(set) var binding: PracticeSyncBinding?
    public private(set) var status = PracticeSyncEngineStatus.idle
    public private(set) var isBusy = false
    public private(set) var pendingCount = 0

    @ObservationIgnored private let onEvent: @MainActor (PracticeSyncEngineEvent) -> Void
    @ObservationIgnored private var observers: [PracticeIdentityObservation] = []
    @ObservationIgnored private var epoch = UUID()
    @ObservationIgnored private var access: DevelopmentPracticeSyncAccess?
    @ObservationIgnored private var deviceIdentity: NSObject?
    @ObservationIgnored private var adapter: DevelopmentPracticeSyncStore?
    @ObservationIgnored private var engine: CloudKitPracticeSyncEngine?
    @ObservationIgnored private var engineID: UUID?
    @ObservationIgnored private var engineEvents: Task<Void, Never>?
    @ObservationIgnored private var engineEventSink: AsyncStream<PracticeSyncEngineEvent>.Continuation?

    public init(onEvent: @escaping @MainActor (PracticeSyncEngineEvent) -> Void = { _ in }) {
        self.onEvent = onEvent
        observers = [.NSUbiquityIdentityDidChange, .CKAccountChanged].map { name in
            PracticeIdentityObservation(center: .default, name: name) { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, self.access != nil || self.isBusy else { return }
                    self.lockAccount()
                }
            }
        }
    }

    deinit {
        engineEventSink?.finish()
        engineEvents?.cancel()
        if let engine { Task { await engine.disconnect() } }
    }

    /// Call before opening an account's store. A cache can unlock local edits on
    /// a networking failure only while the device still identifies the same user.
    public func resolveAccount(cachedIdentity: Data? = nil) async throws -> DevelopmentPracticeSyncAccess {
        try beginCommand()
        defer { isBusy = false }
        let transport = try developmentTransport()
        let requested = epoch
        let before = DevelopmentPracticeSyncIdentity.current
        let verified: PracticeSyncAccount
        do {
            verified = try await transport.verifiedAccount()
        } catch {
            try checkAccountLookup(requested, before: before)
            if DevelopmentPracticeSyncIdentity.permitsOfflineAccess(after: error),
               let cached = DevelopmentPracticeSyncIdentity.cachedAccount(from: cachedIdentity ?? access?.cachedIdentity,
                                                                          matching: before),
               isDevelopment(cached) {
                let result = try remember(cached, identity: before, canSync: false, cache: cachedIdentity ?? access?.cachedIdentity)
                show(.offline)
                return result
            }
            report(error)
            throw error
        }
        try checkAccountLookup(requested, before: before)
        let cache = DevelopmentPracticeSyncIdentity.cache(verified, identity: before)
        return try remember(verified, identity: before, canSync: true, cache: cache)
    }

    /// The store must already contain the exact accepted binding. An offline
    /// access value opens the local copy without starting CloudKit operations.
    public func start(store: PracticeStore, binding: PracticeSyncBinding, access request: DevelopmentPracticeSyncAccess) async throws {
        try beginCommand()
        defer { isBusy = false }
        let current = try verify(request)
        guard binding.account == current.account else { throw PracticeSyncError.wrongAccount }
        guard try store.syncInitializationStore.initializationState(for: current.account).acceptedBinding == binding
        else { throw PracticeSyncError.headChanged }
        if let previous = detachEngine() { await previous.disconnect() }
        _ = try verify(request)

        self.binding = binding
        adapter = DevelopmentPracticeSyncStore(store: store, binding: binding) { [weak self] in
            self?.mayUseStore(for: request.id) == true
        }
        pendingCount = try store.pendingBookingSyncOperations(for: binding).count
        if try store.bookingSyncWriteFence(for: binding)?.isRestorePending == true { show(.restoring) }
        else if try store.bookingSyncCollisionCount(for: binding) > 0 { show(.operationCollision) }
        else { show(current.canSync ? .idle : .offline) }
        if current.canSync {
            do { try await startEngine() }
            catch {
                report(error)
                throw error
            }
        }
    }

    /// Use on foreground activation and for the explicit Sync Now action.
    public func syncNow() async throws {
        try beginCommand()
        defer { isBusy = false }
        guard let access, binding != nil else { throw DevelopmentPracticeSyncSessionError.verifiedAccountRequired }
        do {
            _ = try verify(access)
            if engine == nil {
                try await verifyOnline(access, using: developmentTransport())
                try await startEngine()
            }
        } catch {
            report(error)
            throw error
        }
        // The engine reports the sync outcome from its own callback stream.
        try await engine?.syncNow()
    }

    public func localChangesCommitted() async throws {
        guard let access, let binding, let adapter else { return }
        _ = try verify(access)
        let pending = try await adapter.pendingOperations(for: binding).count
        _ = try verify(access)
        pendingCount = pending
        try await engine?.localChangesCommitted()
    }

    public func stop() async {
        clearAccess()
        let previous = detachEngine()
        show(.idle)
        await previous?.disconnect()
    }

    #if os(macOS)
    /// Call only from the explicit first-publication action on a fake Mac practice.
    public func publishFirstPractice(_ store: PracticeStore, access request: DevelopmentPracticeSyncAccess) async throws -> PracticeSyncBinding {
        try beginCommand()
        defer { isBusy = false }
        do {
            let transport = try developmentTransport()
            try await verifyOnline(request, using: transport)
            let journalStore = store.syncInitializationStore
            let state = try journalStore.initializationState(for: request.account)
            guard state.acceptedBinding == nil else { throw PracticeSyncError.initializationUnavailable }
            let source = try state.journal == nil ? store.captureInitialSyncSource() : nil
            guard let practiceID = state.journal?.stagingHead.practiceID ?? source?.practiceID
            else { throw PracticeSyncError.wrongPractice }
            show(.syncing)
            let initializer = PracticeSyncInitializer(transport: transport, store: journalStore)
            let published = try await initializer.publish(account: request.account, practiceID: practiceID,
                                                          zoneOwnerName: request.account.userRecordName, source: source?.baseline)
            _ = try verify(request)
            guard let activeHead = try await transport.head(for: request.account) else { throw PracticeSyncError.missingHead }
            _ = try verify(request)
            try journalStore.finalizeInitialization(published, activeHead: activeHead)
            show(.idle)
            return published
        } catch {
            report(error)
            throw error
        }
    }
    #endif

    /// Reads a verified baseline and any later operations without creating a
    /// cloud practice or installing the result into the local destination.
    public func downloadPractice(access request: DevelopmentPracticeSyncAccess,
                                 expectedPracticeID: UUID? = nil) async throws -> PracticeSyncDownload {
        try beginCommand()
        defer { isBusy = false }
        do {
            _ = try verify(request)
            let transport = try developmentTransport()
            show(.syncing)
            let downloader = PracticeSyncDownloader(transport: transport)
            let download = try await downloader.download(account: request.account, expectedPracticeID: expectedPracticeID)
            _ = try verify(request)
            show(.idle)
            return download
        } catch {
            report(error)
            throw error
        }
    }

    /// Recheck selection before adoption if the host paused for user review or
    /// prepared a temporary local destination after the original download.
    public func verifyDownloadForAdoption(_ download: PracticeSyncDownload, access request: DevelopmentPracticeSyncAccess) async throws {
        try beginCommand()
        defer { isBusy = false }
        do {
            _ = try verify(request)
            guard download.binding.account == request.account else { throw PracticeSyncError.wrongAccount }
            let transport = try developmentTransport()
            guard let revision = try await transport.head(for: request.account) else { throw PracticeSyncError.missingHead }
            _ = try verify(request)
            guard revision.head.practiceID == download.binding.practiceID,
                  revision.head.phase == .active(download.binding.generation) else { throw PracticeSyncError.headChanged }
        } catch {
            report(error)
            throw error
        }
    }

    private func beginCommand() throws {
        guard !isBusy else { throw DevelopmentPracticeSyncSessionError.busy }
        isBusy = true
    }

    private func startEngine() async throws {
        guard let adapter, let binding, let access else { throw DevelopmentPracticeSyncSessionError.verifiedAccountRequired }
        _ = try verify(access)
        _ = try developmentTransport()
        let id = UUID()
        let (events, continuation) = AsyncStream<PracticeSyncEngineEvent>.makeStream()
        let next = try CloudKitPracticeSyncEngine(binding: binding, store: adapter) { event in
            continuation.yield(event)
        }
        engineEventSink = continuation
        engineEvents = Task { [weak self] in
            for await event in events {
                guard let self else { return }
                self.receive(event, from: id)
            }
        }
        engine = next
        engineID = id
        try await next.start()
        guard engineID == id else { throw PracticeSyncError.wrongAccount }
    }

    private func receive(_ event: PracticeSyncEngineEvent, from id: UUID) {
        guard engineID == id, let access else { return }
        guard mayUseStore(for: access.id) else { lockAccount(); return }
        switch event {
        case .status(.accountChanged): lockAccount()
        case .status(let status):
            switch status {
            case .pending(let count): pendingCount = count
            case .caughtUp, .idle: pendingCount = 0
            default: break
            }
            show(status)
        case .received: onEvent(event)
        }
    }

    private func mayUseStore(for accessID: UUID) -> Bool {
        access?.id == accessID && DevelopmentPracticeSyncIdentity.unchanged(deviceIdentity, DevelopmentPracticeSyncIdentity.current)
    }

    private func verify(_ request: DevelopmentPracticeSyncAccess) throws -> DevelopmentPracticeSyncAccess {
        guard let access, access.id == request.id, access.account == request.account else { throw PracticeSyncError.wrongAccount }
        guard mayUseStore(for: request.id) else {
            lockAccount()
            throw PracticeSyncError.wrongAccount
        }
        return access
    }

    private func verifyOnline(_ request: DevelopmentPracticeSyncAccess, using transport: CloudKitPracticeSyncTransport) async throws {
        _ = try verify(request)
        guard try await transport.verifiedAccount() == request.account else {
            lockAccount()
            throw PracticeSyncError.wrongAccount
        }
        _ = try verify(request)
    }

    private func checkAccountLookup(_ requested: UUID, before: NSObject?) throws {
        guard epoch == requested else { throw PracticeSyncError.wrongAccount }
        guard DevelopmentPracticeSyncIdentity.unchanged(before, DevelopmentPracticeSyncIdentity.current) else {
            lockAccount()
            throw PracticeSyncError.wrongAccount
        }
    }

    private func remember(_ account: PracticeSyncAccount, identity: NSObject?, canSync: Bool,
                          cache: Data?) throws -> DevelopmentPracticeSyncAccess {
        guard isDevelopment(account), access == nil || access?.account == account else {
            lockAccount()
            throw PracticeSyncError.wrongAccount
        }
        let result = DevelopmentPracticeSyncAccess(account: account, canSync: canSync, cachedIdentity: cache, id: access?.id ?? UUID())
        access = result
        self.account = account
        deviceIdentity = identity
        if status == .accountChanged || (canSync && binding == nil) { show(canSync ? .idle : .offline) }
        return result
    }

    private func isDevelopment(_ account: PracticeSyncAccount) -> Bool {
        account.environment == .development && account.containerIdentifier == Self.containerIdentifier
            && !account.userRecordName.isEmpty && account.userRecordName != CKCurrentUserDefaultName
    }

    private func developmentTransport() throws -> CloudKitPracticeSyncTransport {
        guard DevelopmentPracticeSyncIdentity.canUseDevelopmentContainer(Self.containerIdentifier) else {
            show(.accountUnavailable)
            throw DevelopmentPracticeSyncSessionError.entitlementUnavailable
        }
        return CloudKitPracticeSyncTransport(developmentContainerIdentifier: Self.containerIdentifier)
    }

    private func detachEngine() -> CloudKitPracticeSyncEngine? {
        adapter?.retire()
        adapter = nil
        binding = nil
        pendingCount = 0
        let previous = engine
        engine = nil
        engineID = nil
        engineEventSink?.finish()
        engineEventSink = nil
        engineEvents?.cancel()
        engineEvents = nil
        return previous
    }

    private func clearAccess() {
        epoch = UUID()
        access = nil
        account = nil
        deviceIdentity = nil
    }

    private func lockAccount() {
        clearAccess()
        let previous = detachEngine()
        show(.accountChanged)
        Task { await previous?.disconnect() }
    }

    private func show(_ status: PracticeSyncEngineStatus) {
        guard self.status != status else { return }
        self.status = status
        onEvent(.status(status))
    }

    private func report(_ error: any Error) {
        if error is CancellationError { return }
        if DevelopmentPracticeSyncIdentity.permitsOfflineAccess(after: error) { show(.offline); return }
        if let issue = error as? CloudKitPracticeSyncError, case .accountUnavailable(let accountStatus) = issue {
            if accountStatus == .noAccount || accountStatus == .restricted { lockAccount() }
            else { show(.accountUnavailable) }
            return
        }
        if let issue = error as? PracticeSyncError {
            switch issue {
            case .wrongAccount: lockAccount()
            case .initializationInProgress: show(.restoring)
            case .missingHead, .missingZone, .cloudDataPurged, .cloudEncryptionReset: show(.recoveryRequired(issue))
            default: show(.failed(code: nil))
            }
        } else if let issue = error as? CKError {
            switch issue.code {
            case .notAuthenticated: lockAccount()
            case .quotaExceeded: show(.storageFull)
            default: show(.failed(code: issue.errorCode))
            }
        } else if !(error is DevelopmentPracticeSyncSessionError) { show(.failed(code: nil)) }
    }
}

private final class PracticeIdentityObservation {
    let center: NotificationCenter
    let observer: any NSObjectProtocol

    init(center: NotificationCenter, name: Notification.Name, callback: @escaping @Sendable () -> Void) {
        self.center = center
        self.observer = center.addObserver(forName: name, object: nil, queue: nil) { _ in callback() }
    }

    deinit { center.removeObserver(observer) }
}
