#if DEBUG && SLOTIT_DEVELOPMENT_SYNC
import CryptoKit
import Foundation
import SlotItStore
import SlotItSync

/// Opening a phone-published sample is an explicit choice in the Mac development trial.
@MainActor
struct MacDevelopmentPracticeAdoption {
    struct Opened {
        let binding: PracticeSyncBinding
        let store: PracticeStore
        let reader: PracticeReader
    }

    enum StorageError: Error, Equatable {
        case unexpectedFile
        case incompleteCopy
    }

    let session: DevelopmentPracticeSyncSession

    private var storage: Storage {
        Storage(root: DevelopmentSyncHost.directory.appending(path: "AdoptedPractices", directoryHint: .isDirectory))
    }

    /// Treat an existing legacy workspace or interrupted write as local work.
    /// The check runs before the normal trial calendar can seed that workspace.
    func hasSeparateMacWorkspace() throws -> Bool {
        try requireDevelopmentTrial()
        let directory = DevelopmentSyncHost.directory
        for name in ["Practice.sqlite", "Practice.sqlite-wal", "Practice.sqlite-shm", "Practice.sqlite-journal", "SampleReady"] {
            if try Self.attributes(at: directory.appending(path: name)) != nil { return true }
        }
        return false
    }

    /// Downloads and rechecks the exact selected binding before changing disk.
    /// The helper leaves connecting the engine and persisting the choice to the host.
    func adopt(selected: PracticeSyncBinding, access: DevelopmentPracticeSyncAccess) async throws -> Opened {
        try requireAccess(access, for: selected)
        guard access.canSync else { throw DevelopmentPracticeSyncSessionError.verifiedAccountRequired }
        let download = try await session.downloadPractice(access: access, expectedPracticeID: selected.practiceID)
        guard download.binding == selected else { throw PracticeSyncError.headChanged }
        try await session.verifyDownloadForAdoption(download, access: access)
        try Task.checkCancellation()
        try requireAccess(access, for: selected)
        return try storage.installVerifiedDownload(download)
    }

    /// Reopen an exact accepted copy after account verification, including a
    /// verified offline identity. An absent copy is the only fallback signal.
    func reopen(selected: PracticeSyncBinding, access: DevelopmentPracticeSyncAccess) throws -> Opened? {
        try requireAccess(access, for: selected)
        return try storage.reopen(selected)
    }

    private func requireDevelopmentTrial() throws {
        guard DevelopmentSyncHost.runsDevelopmentTrial else {
            throw DevelopmentPracticeSyncSessionError.entitlementUnavailable
        }
        if let existing = try Self.attributes(at: DevelopmentSyncHost.directory),
           existing[.type] as? FileAttributeType != .typeDirectory {
            throw StorageError.unexpectedFile
        }
    }

    private func requireAccess(_ access: DevelopmentPracticeSyncAccess, for binding: PracticeSyncBinding) throws {
        try requireDevelopmentTrial()
        guard session.account == access.account, binding.account == access.account else {
            throw PracticeSyncError.wrongAccount
        }
    }

    @MainActor
    struct Storage {
        let root: URL
        private let files = FileManager.default

        func installVerifiedDownload(_ download: PracticeSyncDownload) throws -> Opened {
            let binding = download.binding
            guard let url = try database(for: binding, create: true) else { throw StorageError.incompleteCopy }
            let store = try PracticeStore(url: url)
            try protectDatabase(at: url)
            let state = try store.syncInitializationStore.initializationState(for: binding.account)
            if let accepted = state.acceptedBinding {
                guard accepted == binding else { throw PracticeSyncError.headChanged }
            } else {
                try store.importInitialSyncDownload(download)
            }
            return Opened(binding: binding, store: store, reader: try PracticeReader(url: url))
        }

        func reopen(_ binding: PracticeSyncBinding) throws -> Opened? {
            guard let url = try database(for: binding, create: false) else { return nil }
            let store = try PracticeStore(url: url)
            try protectDatabase(at: url)
            guard let accepted = try store.syncInitializationStore.initializationState(for: binding.account).acceptedBinding
            else { throw StorageError.incompleteCopy }
            guard accepted == binding else { throw PracticeSyncError.headChanged }
            return Opened(binding: binding, store: store, reader: try PracticeReader(url: url))
        }

        private func database(for binding: PracticeSyncBinding, create: Bool) throws -> URL? {
            let account = binding.account
            let zone = binding.generation.zone
            guard account.environment == .development,
                  account.containerIdentifier == DevelopmentPracticeSyncSession.containerIdentifier,
                  !account.userRecordName.isEmpty, zone.ownerName == account.userRecordName
            else { throw PracticeSyncError.wrongAccount }
            let prefix = "SlotIt-Data-"
            guard binding.generation.number > 0, zone.zoneName.hasPrefix(prefix),
                  let zoneID = UUID(uuidString: String(zone.zoneName.dropFirst(prefix.count))),
                  zone.zoneName == prefix + zoneID.uuidString.lowercased()
            else { throw PracticeSyncError.invalidHead }

            let accountKey = SHA256.hash(data: Data(account.userRecordName.utf8))
                .map { String(format: "%02x", $0) }.joined()
            let accountDirectory = root.appending(path: accountKey, directoryHint: .isDirectory)
            let directory = accountDirectory.appending(path: zone.zoneName, directoryHint: .isDirectory)
            for path in [root, accountDirectory, directory] {
                if try MacDevelopmentPracticeAdoption.attributes(at: path) == nil {
                    guard create else { return nil }
                    try files.createDirectory(at: path, withIntermediateDirectories: path == root,
                                              attributes: [.posixPermissions: 0o700])
                }
                guard try MacDevelopmentPracticeAdoption.attributes(at: path)?[.type] as? FileAttributeType == .typeDirectory
                else { throw StorageError.unexpectedFile }
                try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path.path)
            }

            let url = directory.appending(path: "Practice.sqlite", directoryHint: .notDirectory)
            let exists = try protectDatabase(at: url)
            return exists || create ? url : nil
        }

        @discardableResult
        private func protectDatabase(at url: URL) throws -> Bool {
            let exists = try MacDevelopmentPracticeAdoption.attributes(at: url) != nil
            for suffix in ["", "-wal", "-shm", "-journal"] {
                let path = URL(fileURLWithPath: url.path + suffix)
                guard let attributes = try MacDevelopmentPracticeAdoption.attributes(at: path) else { continue }
                guard attributes[.type] as? FileAttributeType == .typeRegular else { throw StorageError.unexpectedFile }
                guard exists else { throw StorageError.incompleteCopy }
                try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path.path)
            }
            return exists
        }
    }

    private static func attributes(at url: URL) throws -> [FileAttributeKey: Any]? {
        do { return try FileManager.default.attributesOfItem(atPath: url.path) }
        catch let error as CocoaError where [.fileNoSuchFile, .fileReadNoSuchFile].contains(error.code) { return nil }
    }
}
#endif
