#if DEBUG && SLOTIT_DEVELOPMENT_SYNC
import Foundation
import Observation
import OSLog
import SlotItStore
import SlotItSync

@MainActor
@Observable
final class DevelopmentSyncHost {
    private static let logger = Logger(subsystem: "dev.slotit.DevelopmentSync", category: "Trial")
    nonisolated static var runsDevelopmentTrial: Bool {
        #if os(macOS)
        guard Bundle.main.bundleIdentifier == "dev.slotit.KeyboardVerification" else { return false }
        #endif
        return ProcessInfo.processInfo.arguments.contains("--development-sync")
    }

    nonisolated static var includesClientProfiles: Bool {
        ProcessInfo.processInfo.arguments.contains("--sync-development-client-profiles")
    }

    nonisolated static var directory: URL {
        URL.applicationSupportDirectory.appending(path: "SlotIt/Verification/DevelopmentSync", directoryHint: .isDirectory)
    }

    private struct Settings: Codable {
        var identity: Data?
        var binding: PracticeSyncBinding?
    }

    private(set) var access: DevelopmentPracticeSyncAccess?
    private(set) var cachedBinding: PracticeSyncBinding?
    private(set) var revision = 0
    private(set) var failure: String?
    @ObservationIgnored private lazy var connectedSession = DevelopmentPracticeSyncSession { [weak self] event in
        guard let self else { return }
        switch event {
        case .received: self.revision += 1
        case .status(.accountChanged): self.access = nil
        default: break
        }
    }

    var session: DevelopmentPracticeSyncSession { connectedSession }

    var statusMessage: String {
        if editsPaused { return "Restoring the practice. Edits are paused." }
        if let failure { return failure }
        switch session.status {
        case .idle: return access == nil ? "Verify your iCloud account." : "Development practice"
        case .pending(let count): return "Saved here. \(count) change\(count == 1 ? "" : "s") waiting to sync."
        case .syncing: return "Syncing…"
        case .caughtUp(let date): return "Last synced at \(date.formatted(date: .omitted, time: .shortened))."
        case .offline: return "Offline. Changes stay on this device."
        case .accountUnavailable, .accountChanged: return "iCloud account needs verification."
        case .storageFull: return "iCloud storage is full."
        case .restoring: return "Restoring the practice. Edits are paused."
        case .recoveryRequired: return "The iCloud practice needs review."
        case .operationCollision: return "Conflicting sync records need review."
        case .failed: return "Couldn’t sync. Try again."
        }
    }

    var editsPaused: Bool { session.editsPaused }

    func verifyAccount() async throws {
        failure = nil
        let settings = try loadSettings()
        let verified = try await session.resolveAccount(cachedIdentity: settings.identity)
        if let binding = settings.binding, binding.account != verified.account {
            await session.stop()
            throw PracticeSyncError.wrongAccount
        }
        cachedBinding = settings.binding
        try saveSettings(Settings(identity: verified.cachedIdentity, binding: cachedBinding))
        access = verified
    }

    func connect(_ store: PracticeStore, binding: PracticeSyncBinding) async throws {
        guard let access, access.account == binding.account else { throw PracticeSyncError.wrongAccount }
        try saveSettings(Settings(identity: access.cachedIdentity, binding: binding))
        cachedBinding = binding
        Self.logger.info("Opening development generation \(binding.generation.number, privacy: .public).")
        try await session.start(store: store, binding: binding, access: access, includesClientProfiles: Self.includesClientProfiles)
    }

    func syncNow() async {
        failure = nil
        do { try await session.syncNow() }
        catch { display(error) }
    }

    func localEditCommitted() {
        guard access != nil else { return }
        Task {
            do { try await session.localChangesCommitted() }
            catch { display(error) }
        }
    }

    func display(_ error: any Error) {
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
        case is PracticeSyncImportError:
            failure = "This build can’t open one of the practice records."
        case DevelopmentPracticeSyncSessionError.entitlementUnavailable:
            failure = "Install the signed development build to use iCloud."
        case DevelopmentPracticeSyncSessionError.busy, is CancellationError:
            break
        default:
            failure = "Couldn’t open or sync the sample practice. Try again."
        }
    }

    private var settingsURL: URL {
        Self.directory.appending(path: "SyncSettings.json", directoryHint: .notDirectory)
    }

    private func loadSettings() throws -> Settings {
        guard FileManager.default.fileExists(atPath: settingsURL.path) else { return Settings() }
        return try JSONDecoder().decode(Settings.self, from: Data(contentsOf: settingsURL))
    }

    private func saveSettings(_ settings: Settings) throws {
        #if os(iOS)
        let attributes: [FileAttributeKey: Any] = [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
        try FileManager.default.createDirectory(at: Self.directory, withIntermediateDirectories: true, attributes: attributes)
        let options: Data.WritingOptions = [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
        #else
        try FileManager.default.createDirectory(at: Self.directory, withIntermediateDirectories: true)
        let options: Data.WritingOptions = [.atomic]
        #endif
        try JSONEncoder().encode(settings).write(to: settingsURL, options: options)
    }
}
#endif
