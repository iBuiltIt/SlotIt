import CloudKit
import CryptoKit
import Foundation
import Observation
import SlotItStore

public enum DevelopmentPracticeCloudHead: Equatable, Sendable {
    case absent
    case uninitialized(practiceID: UUID)
    case staging(PracticeSyncHeadRevision)
    case cutover(PracticeSyncHeadRevision)
    case active(PracticeSyncBinding)

    init(_ revision: PracticeSyncHeadRevision?, for account: PracticeSyncAccount) throws {
        guard let revision else { self = .absent; return }
        try revision.verify(for: account)
        let head = revision.head
        switch head.phase {
        case .uninitialized:
            self = .uninitialized(practiceID: head.practiceID)
        case .staging(let attempt), .cutover(let attempt):
            guard attempt.target.zone.ownerName == account.userRecordName,
                  attempt.prior.map({ $0.zone.ownerName == account.userRecordName }) ?? true
            else { throw PracticeSyncError.wrongAccount }
            if case .staging = head.phase { self = .staging(revision) }
            else { self = .cutover(revision) }
        case .active(let generation):
            guard generation.zone.ownerName == account.userRecordName else { throw PracticeSyncError.wrongAccount }
            self = .active(PracticeSyncBinding(account: account, practiceID: head.practiceID, generation: generation))
        }
    }
}

public struct DevelopmentPracticeReplacementReview: Sendable {
    public let attemptID: UUID
    public let canCancel: Bool
}

/// Connects one development practice to the product sync engine. The host
/// selects the isolated store, persists the identity cache, and owns its UI.
@MainActor
@Observable
public final class DevelopmentPracticeSyncSession {
    public static let containerIdentifier = PracticeSyncDeployment.development.containerIdentifier

    public private(set) var account: PracticeSyncAccount?
    public private(set) var binding: PracticeSyncBinding?
    public private(set) var status = PracticeSyncEngineStatus.idle
    public private(set) var isBusy = false
    public private(set) var pendingCount = 0
    private var heldAttendanceMoveCount = 0
    private var profilesAwaitingPricing = false
    public private(set) var editsPaused = false
    public private(set) var replacementRequired: PracticeSyncBinding?
    public private(set) var initiatingReplacement = false
    public private(set) var initiatingStartOver = false

    @ObservationIgnored private let onEvent: @MainActor (PracticeSyncEngineEvent) -> Void
    private let deployment: PracticeSyncDeployment
    private let developmentScope: UUID?
    @ObservationIgnored private var observers: [PracticeIdentityObservation] = []
    @ObservationIgnored private var epoch = UUID()
    @ObservationIgnored private var access: DevelopmentPracticeSyncAccess?
    @ObservationIgnored private var deviceIdentity: NSObject?
    @ObservationIgnored private var adapter: DevelopmentPracticeSyncStore?
    @ObservationIgnored private var engine: CloudKitPracticeSyncEngine?
    @ObservationIgnored private var engineID: UUID?
    @ObservationIgnored private var engineEvents: Task<Void, Never>?
    @ObservationIgnored private var engineEventSink: AsyncStream<PracticeSyncEngineEvent>.Continuation?

    public init(deployment: PracticeSyncDeployment = .development, developmentScope: UUID? = nil,
                onEvent: @escaping @MainActor (PracticeSyncEngineEvent) -> Void = { _ in }) {
        self.deployment = deployment
        self.developmentScope = deployment.environment == .development ? developmentScope : nil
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
            verified = try await verifiedAccount(using: transport)
        } catch {
            try checkAccountLookup(requested, before: before)
            let cache = cachedIdentity ?? access?.cachedIdentity
            do {
                guard let cached = try await DevelopmentPracticeSyncIdentity.offlineAccount(
                    after: error, from: cache, matching: before, currentUser: transport.currentUserAccount
                ) else { throw error }
                try Task.checkCancellation()
                try checkAccountLookup(requested, before: before)
                let result = try remember(cached, identity: before, canSync: false, cache: cache)
                show(.offline)
                return result
            } catch {
                try checkAccountLookup(requested, before: before)
                report(error)
                throw error
            }
        }
        try checkAccountLookup(requested, before: before)
        let cache = DevelopmentPracticeSyncIdentity.cache(verified, identity: before)
        return try remember(verified, identity: before, canSync: true, cache: cache)
    }

    public func verifyLocalAccess(_ request: DevelopmentPracticeSyncAccess) throws {
        _ = try verify(request)
    }

    /// Archived work can contain private notes from an earlier generation.
    public func verifyPreservedWorkAccess(in store: PracticeStore, binding: PracticeSyncBinding,
                                          access request: DevelopmentPracticeSyncAccess) async throws {
        try beginCommand()
        defer { isBusy = false }
        do {
            guard canPresentLocalReview(in: store, binding: binding, access: request) else { throw PracticeSyncError.headChanged }
            try await verifyOnline(request, using: developmentTransport())
            try Task.checkCancellation()
            guard canPresentLocalReview(in: store, binding: binding, access: request) else { throw PracticeSyncError.headChanged }
        } catch {
            report(error)
            throw error
        }
    }

    /// Check a read-only presentation without changing the session from a view update.
    public func canPresentLocalReview(in store: PracticeStore, binding: PracticeSyncBinding,
                                      access request: DevelopmentPracticeSyncAccess) -> Bool {
        account == request.account && request.account == binding.account && self.binding == binding
            && !editsPaused && replacementRequired == nil && mayUseStore(for: request.id)
            && adapter?.owns(store, binding: binding) == true
    }

    public func localHeldAttendanceMoveCount(for binding: PracticeSyncBinding, access request: DevelopmentPracticeSyncAccess) -> Int {
        guard self.binding == binding, request.account == binding.account, mayUseStore(for: request.id),
              !editsPaused, replacementRequired == nil else { return 0 }
        return heldAttendanceMoveCount
    }

    public func hasProfilesAwaitingPricing(for binding: PracticeSyncBinding, access request: DevelopmentPracticeSyncAccess) -> Bool {
        self.binding == binding && request.account == binding.account && mayUseStore(for: request.id)
            && !editsPaused && replacementRequired == nil && profilesAwaitingPricing
    }

    /// The store must already contain the exact accepted binding. An offline
    /// access value opens the local copy without starting CloudKit operations.
    public func start(store: PracticeStore, binding: PracticeSyncBinding,
                      access request: DevelopmentPracticeSyncAccess) async throws {
        try beginCommand()
        defer { isBusy = false }
        let current = try verify(request)
        guard binding.account == current.account else { throw PracticeSyncError.wrongAccount }
        guard try store.syncInitializationStore.initializationState(for: current.account).acceptedBinding == binding
        else { throw PracticeSyncError.headChanged }
        if let previous = detachEngine() { await previous.disconnect() }
        _ = try verify(request)

        let adapter = DevelopmentPracticeSyncStore(store: store, binding: binding,
            observedWriteAccess: { [weak self] observation in self?.recordWriteAccess(observation) },
            projectedAfterAcknowledgment: { [weak self] count in
                guard let self, let engineID = self.engineID else { return }
                self.receive(.received(count), from: engineID)
            }) { [weak self] in
            self?.mayUseStore(for: request.id) == true
        }
        let pending = try adapter.localPendingCount(for: binding)
        _ = try verify(request)
        self.binding = binding
        self.adapter = adapter
        pendingCount = pending
        let fence = try store.bookingSyncWriteFence(for: binding)
        let hold = try store.initiatingReplacementHold(for: binding)
        let journal = try restoreJournal(for: binding, create: false)?
            .restoreState(for: binding.account, practiceID: binding.practiceID)
        initiatingReplacement = hold != nil || journal?.attempt != nil
        initiatingStartOver = journal?.startOverTarget != nil
        editsPaused = fence?.isRestorePending == true || initiatingReplacement
        replacementRequired = fence?.replacementBinding
        refreshHeldChanges()
        if editsPaused { show(.restoring) }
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

    /// Verify replacement again after retiring the old engine. The caller
    /// reopens the committed SQLite workspace before reconnecting a writer.
    public func adoptRequiredReplacement(in store: PracticeStore, access request: DevelopmentPracticeSyncAccess)
        async throws -> PracticeSyncBinding {
        try beginCommand()
        defer { isBusy = false }
        let current = try verify(request)
        guard let source = binding, let target = replacementRequired, source.account == current.account
        else { throw PracticeSyncError.headChanged }
        let transport = try developmentTransport()
        let download = try await PracticeSyncDownloader(transport: transport)
            .download(account: current.account, expectedPracticeID: source.practiceID)
        guard download.binding == target else { throw PracticeSyncError.headChanged }
        _ = try verify(request)
        if let previous = detachEngine(keepingRestoreState: true) { await previous.disconnect() }
        _ = try verify(request)
        guard let head = try await transport.head(for: current.account) else { throw PracticeSyncError.missingHead }
        _ = try verify(request)
        defer {
            if let fence = try? store.bookingSyncWriteFence(for: source) {
                editsPaused = fence.isRestorePending
                replacementRequired = fence.replacementBinding
            }
        }
        try store.installSyncedPracticeReplacement(download, from: source, authenticatedHead: head)
        return download.binding
    }

    public func reviewReplacementAttempt(in store: PracticeStore, access request: DevelopmentPracticeSyncAccess)
        async throws -> DevelopmentPracticeReplacementReview {
        try beginCommand()
        defer { isBusy = false }
        let current = try verify(request)
        guard let source = binding, source.account == current.account, editsPaused
        else { throw PracticeSyncRestoreError.actionUnavailable }
        let transport = try developmentTransport()
        try await verifyOnline(request, using: transport)
        guard let revision = try await transport.head(for: source.account) else { throw PracticeSyncError.missingHead }
        _ = try verify(request)
        try revision.verify(for: source.account)
        guard revision.head.practiceID == source.practiceID else { throw PracticeSyncError.wrongPractice }
        let saved = try restoreJournal(for: source, create: false)?
            .restoreState(for: source.account, practiceID: source.practiceID).attempt
        let hold = try store.initiatingReplacementHold(for: source)
        if case .staging(let attempt) = hold?.claim.replacement.phase ?? saved?.claim.replacement.phase {
            let canCancel = revision.head.phase == .staging(attempt)
                || (saved?.canCancelBeforeSubmission == true && saved?.claim.expected == revision)
                || (revision.head.phase == .active(source.generation) && revision.head.latestDisposition == .aborted(attempt.id))
            return DevelopmentPracticeReplacementReview(attemptID: attempt.id, canCancel: canCancel)
        }
        switch revision.head.phase {
        case .staging(let attempt), .cutover(let attempt):
            guard attempt.prior == source.generation else { throw PracticeSyncError.headChanged }
            return DevelopmentPracticeReplacementReview(attemptID: attempt.id, canCancel: revision.head.phase == .staging(attempt))
        default: throw PracticeSyncRestoreError.actionUnavailable
        }
    }

    /// A retry uses the originally journaled baseline and hold for this generation.
    public func replacePractice(in store: PracticeStore, preparation: PracticeReplacementPreparation?,
                                discardUnsent: Bool? = nil, expectedAttemptID: UUID? = nil,
                                access request: DevelopmentPracticeSyncAccess) async throws {
        try beginCommand()
        defer { isBusy = false }
        let current = try verify(request)
        guard let source = binding, source.account == current.account,
              preparation.map({ $0.binding == source }) ?? (editsPaused && expectedAttemptID != nil)
        else { throw PracticeSyncError.headChanged }
        let transport = try developmentTransport()
        try await verifyOnline(request, using: transport)
        let (executor, _, _) = try restoreCoordinator(store: store, source: source, request: request, transport: transport)
        if let previous = detachEngine(keepingRestoreState: true) { await previous.disconnect() }
        _ = try verify(request)
        if preparation != nil || initiatingReplacement {
            _ = try await executor.replace(source, source: preparation?.baseline, discardUnsent: discardUnsent,
                                           expectedAttemptID: expectedAttemptID, isStartOver: preparation?.isStartOver == true)
        } else {
            _ = try await executor.recover(account: source.account, practiceID: source.practiceID, expectedAttemptID: expectedAttemptID)
        }
    }

    public func startedOverLocally(from source: PracticeSyncBinding, to target: PracticeSyncBinding) -> Bool {
        guard source.account == account,
              let journal = try? restoreJournal(for: source, create: false),
              let state = try? journal.restoreState(for: source.account, practiceID: source.practiceID)
        else { return false }
        return state.startOverTarget == target
    }

    public func abortPracticeReplacement(in store: PracticeStore, attemptID: UUID,
                                         access request: DevelopmentPracticeSyncAccess) async throws {
        try beginCommand()
        defer { isBusy = false }
        let current = try verify(request)
        guard let source = binding, source.account == current.account, editsPaused
        else { throw PracticeSyncRestoreError.actionUnavailable }
        let transport = try developmentTransport()
        try await verifyOnline(request, using: transport)
        let hold = try store.initiatingReplacementHold(for: source)
        let (executor, observer, journal) = try restoreCoordinator(store: store, source: source, request: request, transport: transport)
        let pending = try journal.restoreState(for: source.account, practiceID: source.practiceID).attempt
        if let pending, pending.canCancelBeforeSubmission,
           case .staging(let attempt) = pending.claim.replacement.phase, attempt.id == attemptID {
            if let previous = detachEngine(keepingRestoreState: true) { await previous.disconnect() }
            _ = try verify(request)
            _ = try await executor.cancelUnsubmittedClaim(source, attemptID: attempt.id, releaseHold: { claim in
                try await observer.releaseUnsubmittedRestoreClaim(claim, for: source)
            })
            return
        }
        if let previous = detachEngine(keepingRestoreState: true) { await previous.disconnect() }
        _ = try verify(request)
        let confirmed = try await executor.abort(source, attemptID: attemptID)
        _ = try verify(request)
        if let hold { try store.releaseInitiatingReplacementHold(for: source, claim: hold.claim, authenticatedHead: confirmed) }
    }

    public func reviewRecovery(_ revision: PracticeSyncHeadRevision, access: DevelopmentPracticeSyncAccess)
        async throws -> PracticeSyncRecoveryReview {
        try await withRecoveryExecutor(for: revision, access: access) { try await $0.reviewRecovery(revision) }
    }

    public func resolveRecovery(_ review: PracticeSyncRecoveryReview, action: PracticeSyncRecoveryReview.Action,
                                access: DevelopmentPracticeSyncAccess) async throws -> PracticeSyncBinding {
        try await withRecoveryExecutor(for: review.revision, access: access) {
            try await $0.resolveRecovery(review, action: action)
        }
    }

    private func withRecoveryExecutor<Result: Sendable>(for revision: PracticeSyncHeadRevision,
        access request: DevelopmentPracticeSyncAccess,
        perform: (PracticeSyncRestoreExecutor) async throws -> Result) async throws -> Result {
        try beginCommand()
        defer { isBusy = false }
        do {
            guard binding == nil, try verify(request).canSync else { throw PracticeSyncRestoreError.actionUnavailable }
            _ = try DevelopmentPracticeCloudHead(revision, for: request.account)
            let attempt: PracticeSyncHead.Attempt
            switch revision.head.phase {
            case .staging(let value), .cutover(let value): attempt = value
            default: throw PracticeSyncError.headChanged
            }
            guard let prior = attempt.prior else { throw PracticeSyncError.initializationInProgress }
            let transport = try developmentTransport()
            try await verifyOnline(request, using: transport)
            let source = PracticeSyncBinding(account: request.account, practiceID: revision.head.practiceID, generation: prior)
            // Never take ownership of another device's source or reuse a local claim.
            guard let journal = try restoreJournal(for: source, create: true, recovery: attempt.id)
            else { throw PracticeSyncRestoreError.recoveryRequired }
            let executor = PracticeSyncRestoreExecutor(transport: transport, store: journal,
                observeAuthenticatedHead: { [weak self] _ in
                    guard let self else { throw CancellationError() }
                    try Task.checkCancellation()
                    try await self.verifyLocalAccess(request)
                })
            let result = try await perform(executor)
            _ = try verify(request)
            return result
        } catch {
            report(error)
            throw error
        }
    }

    private func restoreJournal(for source: PracticeSyncBinding, create: Bool,
                                recovery: UUID? = nil) throws -> PracticeSyncRestoreLocalJournal? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let scope = try SHA256.hash(data: encoder.encode(source)).map { String(format: "%02x", $0) }.joined()
        let path = deployment.environment == .production ? "SlotIt/Cloud/RestoreJournal" : "SlotIt/Verification/DevelopmentSync/RestoreJournal"
        let directory = URL.applicationSupportDirectory.appending(path: path, directoryHint: .isDirectory)
        let suffix = recovery.map { "-recovery-" + $0.uuidString } ?? ""
        let url = directory.appending(path: scope + suffix + ".sqlite", directoryHint: .notDirectory)
        if create {
            var attributes: [FileAttributeKey: Any] = [.posixPermissions: 0o700]
            #if os(iOS)
            attributes[.protectionKey] = FileProtectionType.completeUntilFirstUserAuthentication
            #endif
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: attributes)
        } else if !FileManager.default.fileExists(atPath: url.path) {
            return nil
        }
        return try PracticeSyncRestoreLocalJournal(url: url)
    }

    private func restoreCoordinator(store: PracticeStore, source: PracticeSyncBinding, request: DevelopmentPracticeSyncAccess,
                                    transport: CloudKitPracticeSyncTransport) throws
        -> (PracticeSyncRestoreExecutor, DevelopmentPracticeSyncStore, PracticeSyncRestoreLocalJournal) {
        guard let journal = try restoreJournal(for: source, create: true) else { throw PracticeSyncRestoreError.recoveryRequired }
        let observer = DevelopmentPracticeSyncStore(store: store, binding: source, observedWriteAccess: { [weak self] observation in
            self?.recordWriteAccess(observation)
        }, hasAccess: { [weak self] in self?.mayUseStore(for: request.id) == true })
        let executor = PracticeSyncRestoreExecutor(transport: transport, store: journal, observeAuthenticatedHead: { head in
            _ = try await observer.observeHead(head, for: source, verifiedAccount: source.account)
        }, prepareClaim: { claim in
            try await observer.prepareRestoreClaim(claim, for: source)
        }, authorizeClaim: { claim in
            try await observer.authorizeRestoreClaim(claim, for: source)
        })
        return (executor, observer, journal)
    }

    /// The caller owns the foreground lifetime. Recheck the session after
    /// the wait so an old timer cannot fetch into a replacement practice.
    public func checkForRemoteChanges(for expected: PracticeSyncBinding) async {
        guard binding == expected, !isBusy, !editsPaused, replacementRequired == nil,
              status.canCheckForRemoteChanges, let access, access.canSync,
              let engine, (try? verify(access)) != nil else { return }
        isBusy = true
        defer { isBusy = false }
        await engine.checkForRemoteChanges()
    }

    /// Use on foreground activation and for the explicit Sync Now action.
    public func syncNow() async throws {
        try beginCommand()
        defer { isBusy = false }
        guard let access, let binding else { throw DevelopmentPracticeSyncSessionError.verifiedAccountRequired }
        do {
            _ = try verify(access)
            if engine == nil {
                try await verifyOnline(access, using: developmentTransport())
                try await startEngine()
            }
        } catch {
            if DevelopmentPracticeSyncConnectivity.isOffline(error), finishOfflineSync(for: access, binding: binding) {
                throw DevelopmentPracticeSyncSessionError.syncOffline
            }
            report(error)
            throw error
        }
        guard let engine else { return }
        do { try await engine.syncNow() }
        catch {
            if DevelopmentPracticeSyncConnectivity.isOffline(error) {
                // Apply this failure before yielding back to the host. The SDK
                // callback stream can deliver its status after the command returns.
                let reported = await engine.status
                if self.engine === engine, finishOfflineSync(for: access, binding: binding, engineStatus: reported) {
                    throw DevelopmentPracticeSyncSessionError.syncOffline
                }
            }
            throw error
        }
    }

    private func finishOfflineSync(for access: DevelopmentPracticeSyncAccess, binding: PracticeSyncBinding,
                                   engineStatus: PracticeSyncEngineStatus? = nil) -> Bool {
        guard self.binding == binding, adapter != nil, mayUseStore(for: access.id),
              !editsPaused, replacementRequired == nil else { return false }
        show(DevelopmentPracticeSyncConnectivity.statusAfterFailure(status, engine: engineStatus))
        return true
    }

    public func localChangesCommitted() async throws {
        guard let access, let binding, let adapter else { return }
        _ = try verify(access)
        refreshHeldChanges()
        let pending = try adapter.localPendingCount(for: binding)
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

    /// A read-only look at the current control record. An Active head still
    /// needs baseline verification before adopting it into a local store.
    public func inspectHead(access request: DevelopmentPracticeSyncAccess) async throws -> DevelopmentPracticeCloudHead {
        try beginCommand()
        defer { isBusy = false }
        do {
            guard try verify(request).canSync else { throw DevelopmentPracticeSyncSessionError.verifiedAccountRequired }
            let transport = try developmentTransport()
            try await verifyOnline(request, using: transport)
            let revision = try await transport.head(for: request.account)
            _ = try verify(request)
            try Task.checkCancellation()
            return try DevelopmentPracticeCloudHead(revision, for: request.account)
        } catch {
            report(error)
            throw error
        }
    }

    #if os(macOS)
    /// Call only from the explicit first-publication action on a fake Mac practice.
    public func publishFirstPractice(_ store: PracticeStore, access request: DevelopmentPracticeSyncAccess) async throws -> PracticeSyncBinding {
        try await publishFirstPractice(from: store, access: request)
    }
    #endif

    #if os(iOS)
    /// Call only after explicit confirmation in the fake development workspace.
    /// The source type only opens a managed verification database.
    public func publishFirstPractice(_ source: PhoneFirstPracticeSource, access request: DevelopmentPracticeSyncAccess) async throws -> PracticeSyncBinding {
        guard source.account == request.account else { throw PracticeSyncError.wrongAccount }
        guard try verify(request).canSync else { throw DevelopmentPracticeSyncSessionError.verifiedAccountRequired }
        guard binding == nil else { throw PracticeSyncError.initializationUnavailable }
        return try await publishFirstPractice(from: source.store, access: request)
    }
    #endif

    private func publishFirstPractice(from store: PracticeStore, access request: DevelopmentPracticeSyncAccess) async throws -> PracticeSyncBinding {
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
            try Task.checkCancellation()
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
                  revision.head.phase == .active(download.binding.generation), revision == download.activeHead
            else { throw PracticeSyncError.headChanged }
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
            if let binding, let count = try? adapter?.localPendingCount(for: binding) {
                pendingCount = count
            }
            refreshHeldChanges()
            show(status)
        case .received:
            refreshHeldChanges()
            onEvent(event)
        case .failureDiagnostic:
            onEvent(event)
        }
    }

    private func refreshHeldChanges() {
        guard let access, let binding, let adapter, mayUseStore(for: access.id),
              !editsPaused, replacementRequired == nil else {
            heldAttendanceMoveCount = 0
            profilesAwaitingPricing = false
            return
        }
        heldAttendanceMoveCount = (try? adapter.localHeldAttendanceMoveCount(for: binding)) ?? 0
        profilesAwaitingPricing = (try? adapter.hasProfilesAwaitingPricing(for: binding)) ?? false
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
        guard try await verifiedAccount(using: transport) == request.account else {
            lockAccount()
            throw PracticeSyncError.wrongAccount
        }
        _ = try verify(request)
    }

    private func verifiedAccount(using transport: CloudKitPracticeSyncTransport) async throws -> PracticeSyncAccount {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--simulate-development-sync-offline") {
            throw CKError(.networkUnavailable)
        }
        #endif
        return try await transport.verifiedAccount()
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
        guard matchesDeployment(account), access == nil || access?.account == account else {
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

    private func matchesDeployment(_ account: PracticeSyncAccount) -> Bool {
        deployment.matches(account)
            && account.developmentScope == developmentScope
            && !account.userRecordName.isEmpty && account.userRecordName != CKCurrentUserDefaultName
    }

    private func developmentTransport() throws -> CloudKitPracticeSyncTransport {
        guard DevelopmentPracticeSyncIdentity.canUseContainer(deployment) else {
            show(.accountUnavailable)
            throw DevelopmentPracticeSyncSessionError.entitlementUnavailable
        }
        return CloudKitPracticeSyncTransport(containerIdentifier: deployment.containerIdentifier,
                                             environment: deployment.environment, developmentScope: developmentScope)
    }

    private func detachEngine(keepingRestoreState: Bool = false) -> CloudKitPracticeSyncEngine? {
        adapter?.retire()
        adapter = nil
        binding = nil
        pendingCount = 0
        heldAttendanceMoveCount = 0
        profilesAwaitingPricing = false
        if !keepingRestoreState {
            editsPaused = false
            replacementRequired = nil
            initiatingReplacement = false
            initiatingStartOver = false
        }
        let previous = engine
        engine = nil
        engineID = nil
        engineEventSink?.finish()
        engineEventSink = nil
        engineEvents?.cancel()
        engineEvents = nil
        return previous
    }

    private func recordWriteAccess(_ observation: PracticeSyncWriteFence.Observation) {
        editsPaused = observation != .active || initiatingReplacement
        if case .adoptionRequired(let binding) = observation { replacementRequired = binding }
        else { replacementRequired = nil }
        refreshHeldChanges()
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
            default: showFailure(error)
            }
        } else if let issue = error as? CKError {
            switch issue.code {
            case .notAuthenticated: lockAccount()
            case .quotaExceeded: show(.storageFull)
            default: showFailure(error, code: issue.errorCode)
            }
        } else if !(error is DevelopmentPracticeSyncSessionError) { showFailure(error) }
    }

    private func showFailure(_ error: any Error, code: Int? = nil) {
        onEvent(.failureDiagnostic("prepare-session \(DevelopmentPracticeSyncConnectivity.diagnosticCodes(error))"))
        show(.failed(code: code))
    }
}

#if os(iOS)
/// A disposable practice opened through the normal iPhone setup steps.
/// The UUID always resolves inside the dedicated verification directory.
public struct PhoneSetupDevelopmentWorkspace: Equatable, Sendable {
    public let id: UUID

    public init(id: UUID) { self.id = id }

    public var directory: URL {
        URL.applicationSupportDirectory
            .appending(path: "SlotIt/Verification/DevelopmentSetup", directoryHint: .isDirectory)
            .appending(path: id.uuidString, directoryHint: .isDirectory)
    }

    public var practiceDirectory: URL { directory.appending(path: "Local", directoryHint: .isDirectory) }
}

extension DevelopmentPracticeSyncSession {
    /// A publication source can only open an isolated development database.
    /// One file holds both the unpublished journal and the accepted binding.
    @MainActor
    public final class PhoneFirstPracticeSource {
        public let store: PracticeStore
        public let reader: PracticeReader
        fileprivate let account: PracticeSyncAccount

        fileprivate init(url: URL, account: PracticeSyncAccount) throws {
            self.account = account
            store = try PracticeStore(url: url)
            reader = try PracticeReader(url: url)
        }

        public func initializationState() throws -> PracticeSyncInitializationState {
            try store.syncInitializationStore.initializationState(for: account)
        }
    }

    /// The normal setup route must already have deliberately created this disposable practice.
    public func openPhoneSetupDevelopmentWorkspace(_ workspace: PhoneSetupDevelopmentWorkspace,
                                                   access request: DevelopmentPracticeSyncAccess) throws -> PhoneFirstPracticeSource {
        let current = try verify(request)
        guard current.account.environment == .development else { throw PracticeSyncError.wrongAccount }
        let files = FileManager.default
        let directory = workspace.practiceDirectory
        guard directory.resolvingSymlinksInPath().path == workspace.directory.deletingLastPathComponent()
            .resolvingSymlinksInPath().appending(path: workspace.id.uuidString).appending(path: "Local").path else {
            throw PracticeSyncError.initializationUnavailable
        }
        let url = directory.appending(path: "practice.sqlite", directoryHint: .notDirectory)
        let protection: [FileAttributeKey: Any] = [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
        guard try files.attributesOfItem(atPath: directory.path)[.type] as? FileAttributeType == .typeDirectory,
              try files.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType == .typeRegular else {
            throw PracticeSyncError.initializationUnavailable
        }
        try files.setAttributes(protection, ofItemAtPath: directory.path)
        for suffix in ["", "-wal", "-shm", "-journal"] {
            let path = url.path + suffix
            do {
                guard try files.attributesOfItem(atPath: path)[.type] as? FileAttributeType == .typeRegular else {
                    throw PracticeSyncError.initializationUnavailable
                }
                try files.setAttributes(protection, ofItemAtPath: path)
            } catch let error as CocoaError where !suffix.isEmpty && (error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile) {
                continue
            }
        }
        let source = try PhoneFirstPracticeSource(url: url, account: current.account)
        guard try source.store.wasCreatedForPhoneDevelopmentSetup() else { throw PracticeSyncError.initializationUnavailable }
        _ = try source.initializationState()
        _ = try verify(request)
        return source
    }

    /// Ask for an existing sample on relaunch. Only the explicit local-sample
    /// creation action should pass `createIfMissing: true`.
    public func openPhoneFirstSample(access request: DevelopmentPracticeSyncAccess,
                                     createIfMissing: Bool = false) throws -> PhoneFirstPracticeSource? {
        let current = try verify(request)
        let files = FileManager.default
        let accountIdentity = current.account.developmentScope.map { "\($0.uuidString)/\(current.account.userRecordName)" }
            ?? current.account.userRecordName
        let accountKey = SHA256.hash(data: Data(accountIdentity.utf8))
            .map { String(format: "%02x", $0) }.joined()
        let root = current.account.environment == .production ? "SlotIt/Cloud/FirstPractice" : "SlotIt/Verification/PhoneFirstDevelopmentSync"
        let directory = URL.applicationSupportDirectory.appending(path: root, directoryHint: .isDirectory)
            .appending(path: accountKey, directoryHint: .isDirectory)
        let url = directory.appending(path: "practice.sqlite", directoryHint: .notDirectory)
        let exists = files.fileExists(atPath: url.path)
        guard exists || createIfMissing else { return nil }
        guard exists || current.canSync else { throw DevelopmentPracticeSyncSessionError.verifiedAccountRequired }
        let protection: [FileAttributeKey: Any] = [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
        try files.createDirectory(at: directory, withIntermediateDirectories: true, attributes: protection)
        try files.setAttributes(protection, ofItemAtPath: directory.path)
        for suffix in ["", "-wal", "-shm", "-journal"] where files.fileExists(atPath: url.path + suffix) {
            try files.setAttributes(protection, ofItemAtPath: url.path + suffix)
        }
        let source = try PhoneFirstPracticeSource(url: url, account: current.account)
        _ = try source.initializationState()
        return source
    }
}
#endif

private final class PracticeIdentityObservation {
    let center: NotificationCenter
    let observer: any NSObjectProtocol

    init(center: NotificationCenter, name: Notification.Name, callback: @escaping @Sendable () -> Void) {
        self.center = center
        self.observer = center.addObserver(forName: name, object: nil, queue: nil) { _ in callback() }
    }

    deinit { center.removeObserver(observer) }
}
