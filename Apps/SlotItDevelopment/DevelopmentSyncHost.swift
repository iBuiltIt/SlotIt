#if DEBUG && SLOTIT_DEVELOPMENT_SYNC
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

@MainActor
@Observable
final class DevelopmentSyncHost {
    private static let logger = Logger(subsystem: "dev.slotit.DevelopmentSync", category: "Trial")
    private static let updateRequiredMessage = "Update SlotIt to sync this practice. Your edits are saved here."
    private static let unreadableChangeMessage = "Couldn’t read an iCloud change. Your edits are saved here."
    private static var diagnosticURL: URL? {
        guard includesFirstSoloPrepaidAttendance,
              ProcessInfo.processInfo.arguments.contains("--capture-development-sync-failure") else { return nil }
        return URL.cachesDirectory.appending(path: "SlotItDevelopmentSyncFailure.txt", directoryHint: .notDirectory)
    }
    nonisolated static var runsDevelopmentTrial: Bool {
        #if os(macOS)
        guard Bundle.main.bundleIdentifier == "dev.slotit.KeyboardVerification" else { return false }
        #endif
        return ProcessInfo.processInfo.arguments.contains("--development-sync")
    }

    nonisolated static var includesClientProfiles: Bool {
        ProcessInfo.processInfo.arguments.contains("--sync-development-client-profiles")
    }

    nonisolated static var includesDatedBlackouts: Bool {
        runsDevelopmentTrial && ProcessInfo.processInfo.arguments.contains("--sync-development-blackouts")
    }

    nonisolated static var includesSessionNotes: Bool {
        runsDevelopmentTrial && ProcessInfo.processInfo.arguments.contains("--sync-development-notes")
    }

    nonisolated static var includesSessionAttention: Bool {
        runsDevelopmentTrial && ProcessInfo.processInfo.arguments.contains("--sync-development-attention")
    }

    nonisolated static var includesRecurringEndDateReview: Bool {
        runsDevelopmentTrial && ProcessInfo.processInfo.arguments.contains("--review-development-end-dates")
    }

    nonisolated static var includesSoloAttendanceChoices: Bool {
        runsDevelopmentTrial && ProcessInfo.processInfo.arguments.contains("--sync-development-solo-attendance")
    }

    nonisolated static var includesFirstSoloPrepaidAttendance: Bool {
        includesSoloAttendanceChoices && ProcessInfo.processInfo.arguments.contains("--sync-development-paid-attendance")
    }

    nonisolated static var includesScopedRecurringPlanRoots: Bool {
        runsDevelopmentTrial && ProcessInfo.processInfo.arguments.contains("--sync-development-recurring-guest")
    }

    nonisolated static var includesSequentialNoShowClear: Bool {
        includesSoloAttendanceChoices && ProcessInfo.processInfo.arguments.contains("--sync-development-clear-no-show")
    }

    nonisolated static var includesMovedVisitComparisons: Bool {
        includesSoloAttendanceChoices && ProcessInfo.processInfo.arguments.contains("--sync-development-compare-moved-visits")
    }

    nonisolated static var includesSessionPricing: Bool {
        runsDevelopmentTrial && ProcessInfo.processInfo.arguments.contains("--sync-development-pricing")
    }

    nonisolated static var directory: URL {
        URL.applicationSupportDirectory.appending(path: "SlotIt/Verification/DevelopmentSync", directoryHint: .isDirectory)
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
    @ObservationIgnored private lazy var connectedSession = DevelopmentPracticeSyncSession { [weak self] event in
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

    var statusMessage: String {
        if session.replacementRequired != nil {
            return failure ?? "Opening the restored practice. Edits are paused."
        }
        if editsPaused { return "Restoring the practice. Edits are paused." }
        if let failure { return failure }
        let held = heldChangesMessage
        switch session.status {
        case .idle:
            return held ?? (access == nil ? "Verify your iCloud account." : "Development practice")
        case .pending(let count):
            if let held { return "\(pendingChanges(count)) \(held)" }
            return "Saved here. \(pendingChanges(count))"
        case .syncing:
            if let held { return "Syncing… \(held)" }
            return "Syncing…"
        case .caughtUp(let date):
            return held ?? "Last synced at \(date.formatted(date: .omitted, time: .shortened))."
        case .offline:
            let count = session.pendingCount
            if let held {
                return count == 0 ? "Offline. \(held)" : "Offline. \(pendingChanges(count)) \(held)"
            }
            return count == 0 ? "Offline. Changes stay on this device." : "Offline. \(pendingChanges(count))"
        case .accountUnavailable, .accountChanged: return "iCloud account needs verification."
        case .storageFull: return "iCloud storage is full."
        case .restoring: return "Restoring the practice. Edits are paused."
        case .recoveryRequired: return "The iCloud practice needs review."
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
        let comparesSyncedMoves = Self.includesMovedVisitComparisons
        guard comparesSyncedMoves || ProcessInfo.processInfo.arguments.contains("--review-development-moved-visits"),
              let access, let binding = cachedBinding else { return nil }
        let isAvailable: @MainActor @Sendable () -> Bool = { [weak self, weak store] in
            guard let self, let store, foreground(), self.cachedBinding == binding else { return false }
            return self.session.canPresentLocalReview(in: store, binding: binding, access: access)
        }
        return AttendanceMoveTrialAccess(isAvailable: isAvailable, keepOutcome: { [weak self, weak store] review, id in
            guard let self, let store, isAvailable() else { throw PracticeSyncError.headChanged }
            if comparesSyncedMoves {
                try self.session.verifyLocalAccess(access)
                try store.keepConnectedRecordedAttendanceAfterMove(review, for: binding, id: id)
                self.localEditCommitted()
            } else {
                try store.keepRecordedAttendanceAfterMove(review, id: id)
            }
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
        let saveEdit: (@MainActor @Sendable (SessionNoteComparisonAccess.Edit) throws -> Void)?
        if Self.includesSessionNotes {
            saveEdit = { [weak self, weak store] edit in
                guard let self, let store, isAvailable() else { throw PracticeSyncError.headChanged }
                try self.session.verifyLocalAccess(access)
                try store.saveSessionNote(edit.text, for: edit.visitID, expectedRevisionID: edit.expectedRevisionID,
                                          completingDraft: edit.draftID, inBoundPractice: binding)
                self.revision += 1
                self.localEditCommitted()
            }
        } else {
            saveEdit = nil
        }
        return SessionNoteComparisonAccess(allowsEdits: saveEdit != nil, isAvailable: isAvailable, load: { [weak self, weak store] visitID in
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
            _ = try store.resolveSessionNoteConflict(for: resolution.visitID, keeping: resolution.selectedHead,
                                                     expectedHeads: resolution.expectedHeads, binding: binding, id: resolution.attemptID)
            if isAvailable() {
                self.revision += 1
                if Self.includesSessionNotes { self.localEditCommitted() }
            }
        }, saveEdit: saveEdit)
    }

    func recurringAttendeeStopInventoryAccess(in store: PracticeStore,
                                              foreground: @escaping @MainActor @Sendable () -> Bool) -> RecurringAttendeeStopInventoryAccess? {
        guard Self.runsDevelopmentTrial, let access, let binding = cachedBinding else { return nil }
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
                if Self.includesRecurringEndDateReview { self.localEditCommitted() }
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
        #if os(iOS)
        let settings = DevelopmentPracticeAccountSettings(directory: settingsDirectory)
        let verified = try await session.resolveAccount(cachedIdentity: settings.cachedIdentity())
        let selection = try settings.selection(for: verified.account)
        try settings.save(verifiedAccount: verified.account, identity: verified.cachedIdentity,
                          binding: selection?.binding, location: selection?.location)
        cachedBinding = selection?.binding
        cachedLocation = selection?.location
        #else
        let settings = try loadSettings()
        if ProcessInfo.processInfo.arguments.contains("--simulate-development-sync-offline") {
            let identity = FileManager.default.ubiquityIdentityToken
            Self.logger.info("Offline fixture proof: saved \(settings.identity != nil, privacy: .public), local \(identity != nil, privacy: .public), secure coding \(identity is NSSecureCoding, privacy: .public).")
        }
        let verified = try await session.resolveAccount(cachedIdentity: settings.identity)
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
        try await session.start(store: store, binding: binding, access: access, includesClientProfiles: Self.includesClientProfiles,
                                includesDatedBlackouts: Self.includesDatedBlackouts,
                                includesSessionNotes: Self.includesSessionNotes, includesSessionAttention: Self.includesSessionAttention,
                                includesRecurringStopChoices: Self.includesRecurringEndDateReview,
                                includesSoloAttendanceChoices: Self.includesSoloAttendanceChoices,
                                includesFirstSoloPrepaidAttendance: Self.includesFirstSoloPrepaidAttendance,
                                includesMovedVisitComparisons: Self.includesMovedVisitComparisons,
                                includesSequentialNoShowClear: Self.includesSequentialNoShowClear,
                                includesScopedRecurringPlanRoots: Self.includesScopedRecurringPlanRoots,
                                includesSessionPricing: Self.includesSessionPricing)
    }

    func syncNow() async {
        failure = nil
        do { try await session.syncNow() }
        catch DevelopmentPracticeSyncSessionError.syncOffline {
            // The accepted workspace's sync status is already available.
        } catch {
            if !session.editsPaused { display(error, whileSyncing: true) }
        }
    }

    #if os(macOS)
    func reviewPendingSessionPricing(in store: PracticeStore) -> PracticeSyncOperation? {
        guard Self.includesSessionPricing, let access, let binding = cachedBinding,
              session.canPresentLocalReview(in: store, binding: binding, access: access),
              let revisionID = try? store.sessionPricing().revisionID else { return nil }
        return try? store.previewPendingSessionPricingRevision(revisionID, for: binding)
    }

    func shareSessionPricing(_ reviewed: PracticeSyncOperation, in store: PracticeStore) async {
        guard Self.includesSessionPricing, let access else { return }
        failure = nil
        do {
            try await session.sharePendingSessionPricing(reviewed, in: store, access: access)
            try await session.localChangesCommitted()
            await syncNow()
        } catch {
            display(error)
        }
    }
    #endif

    func adoptRequiredReplacement(in store: PracticeStore) async throws -> PracticeSyncBinding {
        guard let access, let binding = cachedBinding else { throw PracticeSyncError.wrongAccount }
        failure = nil
        do {
            return try await session.adoptRequiredReplacement(in: store, access: access,
                includesFirstSoloPrepaidAttendance: Self.includesFirstSoloPrepaidAttendance,
                includesMovedVisitComparisons: Self.includesMovedVisitComparisons,
                includesSequentialNoShowClear: Self.includesSequentialNoShowClear,
                includesScopedRecurringPlanRoots: Self.includesScopedRecurringPlanRoots,
                includesSessionPricing: Self.includesSessionPricing)
        } catch {
            if session.binding == nil, self.access?.account == access.account,
               (try? store.syncInitializationStore.initializationState(for: access.account).acceptedBinding) == binding {
                try? await session.start(store: store, binding: binding, access: access,
                                         includesClientProfiles: Self.includesClientProfiles,
                                         includesDatedBlackouts: Self.includesDatedBlackouts,
                                         includesSessionNotes: Self.includesSessionNotes,
                                         includesSessionAttention: Self.includesSessionAttention,
                                         includesRecurringStopChoices: Self.includesRecurringEndDateReview,
                                         includesSoloAttendanceChoices: Self.includesSoloAttendanceChoices,
                                         includesFirstSoloPrepaidAttendance: Self.includesFirstSoloPrepaidAttendance,
                                         includesMovedVisitComparisons: Self.includesMovedVisitComparisons,
                                         includesSequentialNoShowClear: Self.includesSequentialNoShowClear,
                                         includesScopedRecurringPlanRoots: Self.includesScopedRecurringPlanRoots,
                                         includesSessionPricing: Self.includesSessionPricing)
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
        case PracticeSyncError.wrongAccount:
            access = nil
            failure = "Verify the same iCloud account used for this practice."
        case PracticeSyncError.missingHead, PracticeSyncError.initializationUnavailable:
            failure = "There’s no sample practice in iCloud."
        case PracticeSyncError.wrongPractice:
            failure = "A different sample practice is already in iCloud."
        case PracticeSyncError.initializationInProgress:
            failure = "iCloud is setting up or restoring the sample practice."
        case PracticeSyncError.invalidBaseline:
            failure = "Couldn’t verify the iCloud copy. Try publishing again."
        case PracticeSyncError.sourceChanged:
            failure = "Choose the backup originally selected for this replacement."
        case PracticeSyncRestoreError.actionUnavailable:
            failure = "That replacement action is unavailable. Check the current iCloud practice."
        case PracticeSyncRestoreError.stagedBaselineUnavailable:
            failure = "SlotIt needs the complete verified backup to continue replacement."
        case PracticeSyncImportError.unsupportedStream:
            failure = Self.updateRequiredMessage
        case PracticeSyncImportError.unsupportedPayload where session.binding != nil:
            failure = Self.unreadableChangeMessage
        case is PracticeSyncImportError:
            failure = "This build can’t open one of the practice records."
        case DevelopmentPracticeSyncSessionError.entitlementUnavailable:
            failure = "Install the signed development build to use iCloud."
        case DevelopmentPracticeSyncSessionError.busy, is CancellationError:
            break
        default:
            if !whileSyncing || access == nil || cachedBinding == nil {
                failure = "Couldn’t open or sync the sample practice. Try again."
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
