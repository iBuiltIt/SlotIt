#if (DEBUG && SLOTIT_DEVELOPMENT_SYNC) || SLOTIT_CUSTOMER_SYNC
import Foundation
import Observation
import OSLog
import SlotItDomain
import SlotItStore
import SlotItSync

struct RecurringAttendeeStopInventoryAccess: Sendable {
    let review: RecurringAttendeeStopReviewAccess
    let load: @MainActor @Sendable () async throws -> (
        entries: [RecurringAttendeeStopInventoryEntry], timeZone: TimeZone,
        clientNames: [UUID: String], groupNames: [UUID: String]
    )
}

struct PracticeSyncIssues: Sendable {
    struct Visit: Identifiable, Sendable {
        let id: UUID
        let name: String
        let time: AppointmentTime

        var dateLabel: String {
            time.start.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened, timeZone: time.zone))
        }
    }

    var profiles: [Client] = []
    var bookings: [Visit] = []
    var notes: [Visit] = []
    var pricing: SessionPricingConflictReview?
    var hasEndDates = false
    var hasCalendar = false
    var hasBilling = false
    var hasAssignments = false
    var hasGroupOwnership = false
    var hasPreservedWork = false

    var hasReview: Bool {
        hasPreservedWork || !profiles.isEmpty || !bookings.isEmpty || !notes.isEmpty || pricing != nil || hasEndDates
            || hasCalendar || hasBilling || hasAssignments || hasGroupOwnership
    }

    static func read(in store: PracticeStore, binding: PracticeSyncBinding) throws -> Self {
        let billing = try store.billingPolicyReviewSubjects()
        let clients = try store.clients()
        let names = Dictionary(uniqueKeysWithValues: clients.map { ($0.id, $0.name) })
        let states = try store.bookingStates()
        let bookings = states.compactMap { booking -> Visit? in
            guard booking.phase == .conflict || !booking.overlappingBookingIDs.isEmpty,
                  let time = booking.occupiedTimes.min(by: { $0.start < $1.start }) else { return nil }
            return Visit(id: booking.id, name: booking.group?.name ?? names[booking.clientID] ?? "Booked visit", time: time)
        }.sorted { $0.time.start < $1.time.start }
        let noteIDs = try store.reviewableSessionNoteConflictVisitIDs(for: binding)
        let notes = states.compactMap { booking -> Visit? in
            guard noteIDs.contains(booking.id), let time = booking.time ?? booking.heads.first?.time else { return nil }
            return Visit(id: booking.id, name: booking.group?.name ?? names[booking.clientID] ?? "Booked visit", time: time)
        }.sorted { $0.time.start < $1.time.start }
        return try Self(profiles: clients.filter(\.hasProfileConflict), bookings: bookings, notes: notes,
            pricing: store.reviewSessionPricingConflict(),
            hasEndDates: store.unresolvedRecurringAttendeeStops(binding: binding).contains {
                    $0.review.status != .waitingForDependencies
                },
            hasCalendar: ScheduleConflictButton.hasReviews(in: store),
            hasBilling: billing.practice || !billing.clients.isEmpty || !billing.visits.isEmpty,
            hasAssignments: !store.groupCreditAssignmentConflicts().isEmpty,
            hasGroupOwnership: !store.groupOwnerEligibilityConflicts().isEmpty,
            hasPreservedWork: (try? store.preservedWorkSummary(for: binding).total) != 0)
    }
}

@MainActor
@Observable
final class DevelopmentSyncHost {
    private static let logger = Logger(subsystem: "dev.slotit.DevelopmentSync", category: "Trial")
    private static let updateRequiredMessage = "Update SlotIt to sync your data. Your edits are saved here."
    private static let unreadableChangeMessage = "Couldn’t read an iCloud change. Your edits are saved here."
    private static var diagnosticURL: URL? {
        guard deployment.environment == .development,
              ProcessInfo.processInfo.arguments.contains("--capture-development-sync-failure") else { return nil }
        return URL.cachesDirectory.appending(path: "SlotItDevelopmentSyncFailure.txt", directoryHint: .notDirectory)
    }
    nonisolated static var deployment: PracticeSyncDeployment {
        #if SLOTIT_CUSTOMER_SYNC
        return .customer
        #else
        return .development
        #endif
    }

    private enum TestWorkspaceError: Error { case invalidID }

    nonisolated static let testWorkspace: Result<UUID?, any Error> = Result {
        let arguments = ProcessInfo.processInfo.arguments
        guard deployment.environment == .development,
              let option = arguments.firstIndex(of: "--test-workspace") else { return nil }
        let value = arguments.index(after: option)
        guard arguments.indices.contains(value), let id = UUID(uuidString: arguments[value]),
              id != sharedTestScope else {
            throw TestWorkspaceError.invalidID
        }
        return id
    }

    private nonisolated static let sharedTestScope = UUID(uuid: (
        0xa8, 0x9d, 0x35, 0xeb, 0xd8, 0xb6, 0x4b, 0xd9, 0x98, 0x28, 0xf0, 0x77, 0x9c, 0x79, 0x3d, 0x52
    ))

    private nonisolated static var developmentScope: UUID? {
        guard deployment.environment == .development else { return nil }
        return (try? testWorkspace.get()) ?? sharedTestScope
    }

    nonisolated static var directory: URL {
        if deployment.environment == .production {
            return URL.applicationSupportDirectory.appending(path: "SlotIt/Cloud", directoryHint: .isDirectory)
        }
        if let workspace = try? testWorkspace.get() {
            return URL.applicationSupportDirectory
                .appending(path: "SlotIt/Verification/Connected", directoryHint: .isDirectory)
                .appending(path: workspace.uuidString, directoryHint: .isDirectory)
        }
        return URL.applicationSupportDirectory.appending(path: "SlotIt/OwnerPractice", directoryHint: .isDirectory)
    }

    nonisolated static var macPracticeDirectory: URL {
        if deployment.environment == .production {
            return URL.applicationSupportDirectory.appending(path: "SlotIt", directoryHint: .isDirectory)
        }
        return directory
    }

    #if os(macOS)
    private struct Settings: Codable {
        var identity: Data?
        var binding: PracticeSyncBinding?
        var location: Data?
    }
    #endif

    private(set) var access: DevelopmentPracticeSyncAccess?
    private(set) var cachedBinding: PracticeSyncBinding?
    private(set) var cachedLocation: Data?
    private(set) var revision = 0
    private(set) var failure: String?
    private let settingsDirectory: URL
    @ObservationIgnored private lazy var connectedSession = DevelopmentPracticeSyncSession(deployment: Self.deployment,
        developmentScope: Self.developmentScope) { [weak self] event in
        guard let self else { return }
        switch event {
        case .received: self.revision += 1
        case .failureDiagnostic(let diagnostic):
            if let url = Self.diagnosticURL {
                try? Data(diagnostic.utf8).write(to: url, options: .atomic)
            }
        case .status(.offline):
            if self.access != nil && self.cachedBinding != nil { self.failure = nil }
        case .status(.accountChanged):
            self.access = nil
            self.cachedBinding = nil
            self.cachedLocation = nil
        default: break
        }
    }

    init(settingsDirectory: URL? = nil) {
        self.settingsDirectory = settingsDirectory ?? Self.directory
        if let url = Self.diagnosticURL {
            // Leave the cache empty until this opted-in launch observes a failure.
            try? FileManager.default.removeItem(at: url)
        }
    }

    var session: DevelopmentPracticeSyncSession { connectedSession }

    var needsSyncAttention: Bool {
        switch session.status {
        case .accountUnavailable, .accountChanged, .storageFull, .recoveryRequired, .updateRequired,
             .unreadableChange, .operationCollision, .failed:
            return true
        case .offline:
            return false
        default:
            return failure != nil
        }
    }

    var statusMessage: String {
        if session.replacementRequired != nil {
            return failure ?? "Opening the restored data. Edits are paused."
        }
        if editsPaused { return "Restoring your data. Edits are paused." }
        if let failure { return failure }
        let held = heldChangesMessage
        switch session.status {
        case .idle:
            if let held { return held }
            if session.pendingCount > 0 { return "Saved here. \(pendingChanges(session.pendingCount))" }
            if access == nil { return "Verify your Apple Account." }
            return "Apple Account verified."
        case .pending:
            let pending = pendingChanges(session.pendingCount)
            if let held { return "\(pending) \(held)" }
            return "Saved here. \(pending)"
        case .syncing:
            if let held { return "Syncing… \(held)" }
            return "Syncing…"
        case .caughtUp(let date):
            if let held { return held }
            if session.pendingCount > 0 { return "Saved here. \(pendingChanges(session.pendingCount))" }
            return "Last synced at \(date.formatted(date: .omitted, time: .shortened))."
        case .offline:
            let count = session.pendingCount
            if let held {
                return count == 0 ? "Offline. \(held)" : "Offline. \(pendingChanges(count)) \(held)"
            }
            return count == 0 ? "Offline. Changes stay on this device." : "Offline. \(pendingChanges(count))"
        case .accountUnavailable, .accountChanged: return "Verify your Apple Account."
        case .storageFull: return "iCloud storage is full."
        case .restoring: return "Restoring your data. Edits are paused."
        case .recoveryRequired: return "Your SlotIt data in iCloud needs review."
        case .updateRequired: return Self.updateRequiredMessage
        case .unreadableChange: return Self.unreadableChangeMessage
        case .operationCollision: return "Conflicting sync records need review."
        case .failed:
            let count = session.pendingCount
            let retry = "Couldn’t sync. Try again."
            if let held {
                return count == 0 ? "\(held) \(retry)" : "\(pendingChanges(count)) \(held) \(retry)"
            }
            return count == 0 ? retry : "Saved here. \(pendingChanges(count)) \(retry)"
        }
    }

    private var heldChangesMessage: String? {
        guard let access, let binding = cachedBinding else { return nil }
        let count = session.localHeldAttendanceMoveCount(for: binding, access: access)
        var messages: [String] = []
        if count == 1 { messages.append("1 move saved here. SlotIt needs to sync its recorded attendance first.") }
        if count > 1 { messages.append("\(count) moves saved here. SlotIt needs to sync their recorded attendance first.") }
        if session.hasProfilesAwaitingPricing(for: binding, access: access) {
            messages.append("Client profile updates are waiting for pricing settings.")
        }
        return messages.isEmpty ? nil : messages.joined(separator: " ")
    }

    private func pendingChanges(_ count: Int) -> String {
        "\(count) change\(count == 1 ? "" : "s") waiting to sync."
    }

    var editsPaused: Bool { session.editsPaused }

    func attendanceMoveTrialAccess(in store: PracticeStore,
                                   foreground: @escaping @MainActor @Sendable () -> Bool) -> AttendanceMoveTrialAccess? {
        guard let access, let binding = cachedBinding else { return nil }
        let isAvailable: @MainActor @Sendable () -> Bool = { [weak self, weak store] in
            guard let self, let store, foreground(), self.cachedBinding == binding else { return false }
            return self.session.canPresentLocalReview(in: store, binding: binding, access: access)
        }
        return AttendanceMoveTrialAccess(isAvailable: isAvailable, includesScopedReview: true,
            keepOutcome: { [weak self, weak store] review, id in
            guard let self, let store, isAvailable() else { throw PracticeSyncError.headChanged }
            if try store.canSettleAttendanceAfterMove(review) {
                try self.session.verifyLocalAccess(access)
                try store.settleAttendanceAfterMove(review, keepingAttendance: true, id: id)
                self.localEditCommitted()
            } else {
                try self.session.verifyLocalAccess(access)
                try store.keepConnectedRecordedAttendanceAfterMove(review, for: binding, id: id)
                self.localEditCommitted()
            }
        }, clearOutcome: { [weak self, weak store] review, id in
            guard let self, let store, isAvailable() else { throw PracticeSyncError.headChanged }
            try self.session.verifyLocalAccess(access)
            try store.settleAttendanceAfterMove(review, keepingAttendance: false, note: "Reviewed the moved visit", id: id)
            self.localEditCommitted()
        }, settleGroupOutcome: { [weak self, weak store] review, keeping, id in
            guard let self, let store, isAvailable() else { throw PracticeSyncError.headChanged }
            try self.session.verifyLocalAccess(access)
            try store.settleGroupAttendanceAfterMove(review, keepingAttendance: keeping, id: id)
            self.localEditCommitted()
        }, settleTerminalClear: { [weak self, weak store] review, id in
            guard let self, let store, isAvailable() else { throw PracticeSyncError.headChanged }
            try self.session.verifyLocalAccess(access)
            try store.settleTerminalAttendanceClear(review, id: id)
            self.localEditCommitted()
        })
    }

    func noteComparisonAccess(in store: PracticeStore, reader: PracticeReader,
                              foreground: @escaping @MainActor @Sendable () -> Bool) -> SessionNoteComparisonAccess? {
        guard let access, let binding = cachedBinding else { return nil }
        let isAvailable: @MainActor @Sendable () -> Bool = { [weak self, weak store] in
            guard let self, let store, foreground(), self.access != nil, self.cachedBinding == binding else { return false }
            return self.session.canPresentLocalReview(in: store, binding: binding, access: access)
        }
        guard isAvailable() else { return nil }
        return SessionNoteComparisonAccess(allowsEdits: true, isAvailable: isAvailable, load: { [weak self, weak store] visitID in
            guard let self, let store else { throw PracticeSyncError.headChanged }
            try self.session.verifyLocalAccess(access)
            guard isAvailable() else { throw PracticeSyncError.headChanged }
            let snapshot = try await reader.read { store in
                guard try store.bookingSyncWriteFence(for: binding)?.isRestorePending != true,
                      try store.initiatingReplacementHold(for: binding) == nil else { throw PracticeSyncError.headChanged }
                return try store.reviewSessionNoteConflict(for: visitID, binding: binding)
            }
            try Task.checkCancellation()
            try self.session.verifyLocalAccess(access)
            guard isAvailable(), try store.bookingSyncWriteFence(for: binding)?.isRestorePending != true,
                  try store.initiatingReplacementHold(for: binding) == nil else { throw PracticeSyncError.headChanged }
            return snapshot
        }, resolve: { [weak self, weak store] resolution in
            guard let self, let store else { throw PracticeSyncError.headChanged }
            try self.session.verifyLocalAccess(access)
            guard isAvailable(), try store.bookingSyncWriteFence(for: binding)?.isRestorePending != true,
                  try store.initiatingReplacementHold(for: binding) == nil else { throw PracticeSyncError.headChanged }
            if let selectedHead = resolution.selectedHead {
                _ = try store.resolveSessionNoteConflict(for: resolution.visitID, keeping: selectedHead,
                    expectedHeads: resolution.expectedHeads, binding: binding, id: resolution.attemptID)
            } else if let text = resolution.customText {
                _ = try store.resolveSessionNoteConflict(for: resolution.visitID, writing: text,
                    expectedHeads: resolution.expectedHeads, binding: binding, id: resolution.attemptID)
            } else {
                throw SessionNoteError.changed
            }
            if isAvailable() {
                self.revision += 1
                self.localEditCommitted()
            }
        }, saveEdit: { [weak self, weak store] edit in
            guard let self, let store, isAvailable() else { throw PracticeSyncError.headChanged }
            try self.session.verifyLocalAccess(access)
            switch edit.target {
            case .booking(let id):
                try store.saveSessionNote(edit.text, for: id, expectedRevisionID: edit.expectedRevisionID,
                                          completingDraft: edit.draftID, inBoundPractice: binding)
            case .proposal(let visit):
                _ = try store.bookStandingVisit(visit, withSessionNote: edit.text, expectedRevisionID: edit.expectedRevisionID,
                                                completingDraft: edit.draftID, inBoundPractice: binding)
            }
            self.revision += 1
            self.localEditCommitted()
        })
    }

    func recurringAttendeeStopInventoryAccess(in store: PracticeStore,
                                              foreground: @escaping @MainActor @Sendable () -> Bool) -> RecurringAttendeeStopInventoryAccess? {
        guard let access, let binding = cachedBinding else { return nil }
        let isAvailable: @MainActor @Sendable () -> Bool = { [weak self, weak store] in
            guard let self, let store, foreground(), self.access != nil, self.cachedBinding == binding else { return false }
            return self.session.canPresentLocalReview(in: store, binding: binding, access: access)
        }
        guard isAvailable() else { return nil }

        let verifiedStore: @MainActor @Sendable () throws -> PracticeStore = { [weak self, weak store] in
            guard let self, let store else { throw PracticeSyncError.headChanged }
            try self.session.verifyLocalAccess(access)
            guard isAvailable(),
                  try store.syncInitializationStore.initializationState(for: access.account).acceptedBinding == binding,
                  try store.bookingSyncWriteFence(for: binding)?.isRestorePending != true,
                  try store.initiatingReplacementHold(for: binding) == nil else { throw PracticeSyncError.headChanged }
            return store
        }

        let review = RecurringAttendeeStopReviewAccess(isAvailable: isAvailable, load: { planID in
            try Task.checkCancellation()
            let value = try verifiedStore().reviewRecurringAttendeeStops(for: planID, binding: binding)
            try Task.checkCancellation()
            _ = try verifiedStore()
            return value
        }, resolve: { [weak self] resolution in
            let store = try verifiedStore()
            _ = try store.resolveRecurringAttendeeStop(for: resolution.planID, keeping: resolution.selectedHead,
                expectedHeads: resolution.expectedHeads, binding: binding, id: resolution.attemptID)
            if isAvailable(), let self {
                self.revision += 1
                self.localEditCommitted()
            }
        })

        return RecurringAttendeeStopInventoryAccess(review: review, load: {
            try Task.checkCancellation()
            let store = try verifiedStore()
            let entries = try store.unresolvedRecurringAttendeeStops(binding: binding)
            let plans = entries.compactMap(\.plan)
            let clientIDs = Set(plans.compactMap { plan -> UUID? in
                if case .client(let id) = plan.person { return id }
                return nil
            }).union(plans.compactMap(\.soloHostID))
            let groupIDs = Set(plans.filter { $0.soloHostID == nil }.map(\.groupID))
            var clientNames: [UUID: String] = [:]
            if !clientIDs.isEmpty {
                for client in try store.clients() where clientIDs.contains(client.id) && !client.hasProfileConflict {
                    clientNames[client.id] = client.nickname ?? client.name
                }
            }
            var groupNames: [UUID: String] = [:]
            if !groupIDs.isEmpty {
                let groups = try store.clientGroups() + store.disbandedClientGroups()
                groupNames = Dictionary(grouping: groups.filter { groupIDs.contains($0.id) }, by: \.id).compactMapValues { matches in
                    guard matches.count == 1, let group = matches.first else { return nil }
                    return group.roster.name
                }
            }
            try Task.checkCancellation()
            _ = try verifiedStore()
            return (entries, store.timeZone, clientNames, groupNames)
        })
    }

    func verifyAccount() async throws {
        failure = nil
        _ = try Self.testWorkspace.get()
        #if os(iOS)
        let settings = DevelopmentPracticeAccountSettings(directory: settingsDirectory)
        let verified = try await session.resolveAccount(cachedIdentity: settings.cachedIdentity())
        do {
            let selection = try settings.selection(for: verified.account)
            guard verified.canSync || selection != nil else {
                throw DevelopmentPracticeSyncSessionError.verifiedAccountRequired
            }
            try settings.save(verifiedAccount: verified.account, identity: verified.cachedIdentity,
                              binding: selection?.binding, location: selection?.location)
            cachedBinding = selection?.binding
            cachedLocation = selection?.location
        } catch {
            access = nil
            cachedBinding = nil
            cachedLocation = nil
            await session.stop()
            throw error
        }
        #else
        let settings = try loadSettings()
        if Self.deployment.environment == .development, ProcessInfo.processInfo.arguments.contains("--simulate-development-sync-offline") {
            let identity = FileManager.default.ubiquityIdentityToken
            Self.logger.info("Offline fixture proof: saved \(settings.identity != nil, privacy: .public), local \(identity != nil, privacy: .public), secure coding \(identity is NSSecureCoding, privacy: .public).")
        }
        let verified = try await session.resolveAccount(cachedIdentity: settings.identity)
        guard verified.canSync || settings.binding != nil else {
            await session.stop()
            throw DevelopmentPracticeSyncSessionError.verifiedAccountRequired
        }
        if let binding = settings.binding, binding.account != verified.account {
            await session.stop()
            throw PracticeSyncError.wrongAccount
        }
        cachedBinding = settings.binding
        cachedLocation = settings.location
        try saveSettings(Settings(identity: verified.cachedIdentity, binding: cachedBinding, location: cachedLocation))
        #endif
        access = verified
    }

    func connect(_ store: PracticeStore, binding: PracticeSyncBinding, location: Data? = nil) async throws {
        guard let access, access.account == binding.account else { throw PracticeSyncError.wrongAccount }
        let locator = location ?? (cachedBinding?.practiceID == binding.practiceID ? cachedLocation : nil)
        #if os(iOS)
        let settings = DevelopmentPracticeAccountSettings(directory: settingsDirectory)
        try settings.save(verifiedAccount: access.account, identity: access.cachedIdentity, binding: binding, location: locator)
        #else
        try saveSettings(Settings(identity: access.cachedIdentity, binding: binding, location: locator))
        #endif
        cachedBinding = binding
        cachedLocation = locator
        Self.logger.info("Opening development generation \(binding.generation.number, privacy: .public).")
        try await session.start(store: store, binding: binding, access: access)
    }

    var canRetrySync: Bool {
        access != nil && cachedBinding != nil && cachedBinding == session.binding && !session.isBusy
    }

    var retryBinding: PracticeSyncBinding? {
        guard access != nil, cachedBinding == session.binding, !session.editsPaused,
              session.replacementRequired == nil,
              session.status == .syncing || session.status.automaticRetryDelay != nil else { return nil }
        return cachedBinding
    }

    /// A booking receipt can release a second change after CloudKit has
    /// finished its send. Keep the backoff across intermediate syncing events.
    func retryWhileNeeded() async {
        guard let binding = retryBinding else { return }
        var backoff = Duration.zero
        var previous: PracticeSyncEngineStatus?
        while !Task.isCancelled, retryBinding == binding {
            let waiting = session.status
            if waiting != .syncing, waiting != previous { backoff = .zero }
            let delay = max(backoff, waiting.automaticRetryDelay ?? .seconds(5))
            do { try await Task.sleep(for: delay) } catch { return }
            guard !Task.isCancelled, retryBinding == binding else { return }
            guard waiting.automaticRetryDelay != nil, session.status == waiting, canRetrySync else { continue }
            // Let an in-flight command finish under the session's own checks
            // even if the view task ends as soon as the outbox clears.
            await Task {
                if retryBinding == binding, session.status == waiting, canRetrySync { await syncNow() }
            }.value
            previous = waiting
            backoff = min(delay * 2, .seconds(60))
        }
    }

    func syncNow() async {
        failure = nil
        do {
            if let access, !access.canSync {
                let verified = try await session.resolveAccount(cachedIdentity: access.cachedIdentity)
                self.access = verified
                guard verified.canSync else { return }
            }
            try await session.syncNow()
        } catch DevelopmentPracticeSyncSessionError.syncOffline {
            // The accepted workspace's sync status is already available.
        } catch {
            if !session.editsPaused { display(error, whileSyncing: true) }
        }
    }

    func adoptRequiredReplacement(in store: PracticeStore) async throws -> PracticeSyncBinding {
        guard let access, let binding = cachedBinding else { throw PracticeSyncError.wrongAccount }
        failure = nil
        do {
            return try await session.adoptRequiredReplacement(in: store, access: access)
        } catch {
            if session.binding == nil, self.access?.account == access.account,
               (try? store.syncInitializationStore.initializationState(for: access.account).acceptedBinding) == binding {
                try? await session.start(store: store, binding: binding, access: access)
            }
            throw error
        }
    }

    func localEditCommitted() {
        guard access != nil else { return }
        Task {
            do { try await session.localChangesCommitted() }
            catch { display(error) }
        }
    }

    func display(_ error: any Error, whileSyncing: Bool = false) {
        let details = error as NSError
        Self.logger.error("Trial error \(details.domain, privacy: .public) code \(details.code, privacy: .public).")
        if let syncError = error as? PracticeSyncError {
            Self.logger.error("Sync error: \(String(describing: syncError), privacy: .public).")
        }
        switch error {
        case TestWorkspaceError.invalidID:
            failure = "Launch SlotIt Test with a valid workspace ID."
        case PracticeSyncError.wrongAccount:
            access = nil
            failure = "Verify the Apple Account you used to sync your SlotIt data."
        case PracticeSyncError.missingHead, PracticeSyncError.initializationUnavailable:
            failure = "There’s no SlotIt data in iCloud."
        case PracticeSyncError.wrongPractice:
            failure = "iCloud already has a different set of SlotIt data."
        case PracticeSyncError.initializationInProgress:
            failure = "SlotIt is setting up or restoring your data in iCloud."
        case PracticeSyncError.headChanged where cachedBinding == nil:
            failure = "Your SlotIt data changed in iCloud. Check again before continuing."
        case PracticeSyncRestoreError.recoveryRequired where cachedBinding == nil:
            failure = "SlotIt couldn’t verify a copy to open. Check iCloud again and keep your backups."
        case PracticeSyncError.invalidBaseline:
            failure = "Couldn’t verify the iCloud copy. Try publishing again."
        case PracticeSyncError.sourceChanged:
            failure = "Choose the backup originally selected for this replacement."
        case PracticeSyncRestoreError.actionUnavailable:
            failure = "That replacement action is unavailable. Check your SlotIt data in iCloud."
        case PracticeSyncRestoreError.stagedBaselineUnavailable:
            failure = "SlotIt needs the complete verified backup to continue replacement."
        case PracticeSyncImportError.unsupportedStream:
            failure = Self.updateRequiredMessage
        case PracticeSyncImportError.unsupportedPayload where session.binding != nil:
            failure = Self.unreadableChangeMessage
        case is PracticeSyncImportError:
            failure = "This version of SlotIt can’t open one of the saved records."
        case DevelopmentPracticeSyncSessionError.entitlementUnavailable:
            failure = "This build can’t use iCloud. Check that SlotIt is signed for iCloud."
        case DevelopmentPracticeSyncSessionError.verifiedAccountRequired:
            failure = "Connect to the internet to verify your Apple Account and open SlotIt."
        case _ where access == nil && session.status == .offline:
            failure = "SlotIt couldn’t verify your Apple Account offline. Reconnect and try again."
        case DevelopmentPracticeSyncSessionError.busy, is CancellationError:
            break
        default:
            if !whileSyncing || access == nil || cachedBinding == nil {
                failure = "Couldn’t open or sync your data. Try again."
            }
        }
    }

    #if os(macOS)
    private var settingsURL: URL {
        settingsDirectory.appending(path: "SyncSettings.json", directoryHint: .notDirectory)
    }

    private func loadSettings() throws -> Settings {
        guard FileManager.default.fileExists(atPath: settingsURL.path) else { return Settings() }
        return try JSONDecoder().decode(Settings.self, from: Data(contentsOf: settingsURL))
    }

    private func saveSettings(_ settings: Settings) throws {
        try FileManager.default.createDirectory(at: Self.directory, withIntermediateDirectories: true)
        try JSONEncoder().encode(settings).write(to: settingsURL, options: .atomic)
    }
    #endif
}
#endif
