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
        let location: Location
    }

    enum StorageError: Error, Equatable {
        case unexpectedFile
        case incompleteCopy
        case ambiguousCopy
    }

    enum Location: Codable, Equatable, Sendable {
        case legacy
        case adopted(String)
    }

    let session: DevelopmentPracticeSyncSession

    private var storage: Storage {
        let directory = DevelopmentSyncHost.directory
        return Storage(root: directory.appending(path: "AdoptedPractices", directoryHint: .isDirectory), legacyDirectory: directory)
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

    /// The selected zone can be older than the accepted binding stored in its
    /// file when the app stopped before it could update its selection.
    func reopen(selected: PracticeSyncBinding, access: DevelopmentPracticeSyncAccess,
                location: Location? = nil) async throws -> Opened? {
        try requireAccess(access, for: selected)
        let located: Storage.Located?
        if let location { located = try await storage.locate(selected, at: location) }
        else { located = try await storage.locate(selected) }
        guard let located else { return nil }
        try Task.checkCancellation()
        try requireAccess(access, for: located.binding)
        return try storage.open(located)
    }

    /// An in-place replacement retires both old connections. The file stays
    /// in its original directory, even after accepting a new zone.
    func reopenAfterReplacement(_ previous: Opened, to binding: PracticeSyncBinding,
                                access: DevelopmentPracticeSyncAccess) async throws -> Opened {
        try requireAccess(access, for: previous.binding)
        try requireAccess(access, for: binding)
        guard binding.practiceID == previous.binding.practiceID else { throw PracticeSyncError.wrongPractice }
        guard binding.generation.number > previous.binding.generation.number,
              binding.generation.zone != previous.binding.generation.zone else { throw PracticeSyncError.headChanged }
        let located = try await storage.locate(binding, at: previous.location)
        guard located?.binding == binding, let located else { throw PracticeSyncError.headChanged }
        try Task.checkCancellation()
        try requireAccess(access, for: binding)
        return try storage.open(located)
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
        try session.verifyLocalAccess(access)
        guard binding.account == access.account else { throw PracticeSyncError.wrongAccount }
    }

    @MainActor
    struct Storage {
        let root: URL
        let legacyDirectory: URL
        private let files = FileManager.default

        struct Located {
            let binding: PracticeSyncBinding
            fileprivate let location: Location
        }

        func installVerifiedDownload(_ download: PracticeSyncDownload) throws -> Opened {
            let binding = download.binding
            try validate(binding)
            let location = Location.adopted(binding.generation.zone.zoneName)
            guard let url = try database(at: location, account: binding.account, create: true) else { throw StorageError.incompleteCopy }
            let store = try PracticeStore(url: url)
            try checkDatabase(at: url, protect: true)
            let state = try store.syncInitializationStore.initializationState(for: binding.account)
            if let accepted = state.acceptedBinding {
                guard accepted == binding else { throw PracticeSyncError.headChanged }
            } else {
                try store.importInitialSyncDownload(download, includesSoloAttendanceChoices: true,
                    includesFirstSoloPrepaidAttendance: DevelopmentSyncHost.includesFirstSoloPrepaidAttendance,
                    allowsNoShowOnConcurrentStandaloneMove: DevelopmentSyncHost.includesMovedVisitComparisons,
                    includesSequentialNoShowClear: DevelopmentSyncHost.includesSequentialNoShowClear,
                    includesScopedRecurringPlanRoots: DevelopmentSyncHost.includesScopedRecurringPlanRoots,
                    includesSessionPricing: DevelopmentSyncHost.includesSessionPricing)
            }
            return Opened(binding: binding, store: store, reader: try PracticeReader(url: url), location: location)
        }

        func locate(_ selected: PracticeSyncBinding) async throws -> Located? {
            try validate(selected)
            let original = Location.adopted(selected.generation.zone.zoneName)
            if let designated = try await locate(selected, at: original) { return designated }

            // A saved successor binding may name a zone that has no local
            // directory. Search only this verified account and the legacy path.
            var candidates = try adoptedLocations(for: selected.account)
            candidates.removeAll { $0 == original }
            candidates.append(.legacy)
            var match: Located?
            for candidate in candidates {
                let found: Located?
                do { found = try await locate(selected, at: candidate, allowsUnrelated: true) }
                catch PracticeSyncError.wrongAccount { continue }
                guard let found else { continue }
                guard match == nil else { throw StorageError.ambiguousCopy }
                match = found
            }
            return match
        }

        fileprivate func locate(_ selected: PracticeSyncBinding, at location: Location,
                                allowsUnrelated: Bool = false) async throws -> Located? {
            try validate(selected)
            guard let url = try database(at: location, account: selected.account, create: false) else { return nil }
            let reader = try PracticeReader(url: url)
            let accepted = try await reader.read {
                try $0.syncInitializationStore.initializationState(for: selected.account).acceptedBinding
            }
            guard let accepted else {
                if allowsUnrelated { return nil }
                throw StorageError.incompleteCopy
            }
            try validate(accepted)
            guard accepted.account == selected.account else { throw PracticeSyncError.wrongAccount }
            guard accepted.practiceID == selected.practiceID else {
                if allowsUnrelated { return nil }
                throw PracticeSyncError.wrongPractice
            }
            guard accepted == selected || (accepted.generation.number > selected.generation.number
                && accepted.generation.zone != selected.generation.zone) else {
                if allowsUnrelated { return nil }
                throw PracticeSyncError.headChanged
            }
            return Located(binding: accepted, location: location)
        }

        func open(_ located: Located) throws -> Opened {
            let binding = located.binding
            guard let url = try database(at: located.location, account: binding.account, create: false, protect: true)
            else { throw StorageError.incompleteCopy }
            let store = try PracticeStore(url: url)
            try checkDatabase(at: url, protect: true)
            guard let accepted = try store.syncInitializationStore.initializationState(for: binding.account).acceptedBinding
            else { throw StorageError.incompleteCopy }
            guard accepted == binding else { throw PracticeSyncError.headChanged }
            return Opened(binding: binding, store: store, reader: try PracticeReader(url: url), location: located.location)
        }

        private func validate(_ binding: PracticeSyncBinding) throws {
            let account = binding.account
            let zone = binding.generation.zone
            guard account.environment == .development,
                  account.containerIdentifier == DevelopmentPracticeSyncSession.containerIdentifier,
                  !account.userRecordName.isEmpty, zone.ownerName == account.userRecordName
            else { throw PracticeSyncError.wrongAccount }
            guard binding.generation.number > 0, validZoneName(zone.zoneName) else { throw PracticeSyncError.invalidHead }
        }

        private func validZoneName(_ name: String) -> Bool {
            let prefix = "SlotIt-Data-"
            guard name.hasPrefix(prefix), let zoneID = UUID(uuidString: String(name.dropFirst(prefix.count))) else { return false }
            return name == prefix + zoneID.uuidString.lowercased()
        }

        private func accountDirectory(for account: PracticeSyncAccount) -> URL {
            let accountKey = SHA256.hash(data: Data(account.userRecordName.utf8))
                .map { String(format: "%02x", $0) }.joined()
            return root.appending(path: accountKey, directoryHint: .isDirectory)
        }

        private func adoptedLocations(for account: PracticeSyncAccount) throws -> [Location] {
            let directory = accountDirectory(for: account)
            guard try checkDirectories([root, directory], create: false) else { return [] }
            return try files.contentsOfDirectory(atPath: directory.path).filter(validZoneName).sorted().map(Location.adopted)
        }

        private func database(at location: Location, account: PracticeSyncAccount, create: Bool, protect: Bool = false) throws -> URL? {
            let protect = protect || create
            let directory: URL
            switch location {
            case .legacy:
                directory = legacyDirectory
                guard try checkDirectories([directory], create: false, protect: protect) else { return nil }
            case .adopted(let name):
                guard validZoneName(name) else { throw PracticeSyncError.invalidHead }
                let account = accountDirectory(for: account)
                directory = account.appending(path: name, directoryHint: .isDirectory)
                guard try checkDirectories([root, account, directory], create: create, protect: protect) else { return nil }
            }

            let url = directory.appending(path: "Practice.sqlite", directoryHint: .notDirectory)
            let exists = try checkDatabase(at: url, protect: protect)
            return exists || create ? url : nil
        }

        private func checkDirectories(_ directories: [URL], create: Bool, protect: Bool = false) throws -> Bool {
            for (index, path) in directories.enumerated() {
                if try MacDevelopmentPracticeAdoption.attributes(at: path) == nil {
                    guard create else { return false }
                    try files.createDirectory(at: path, withIntermediateDirectories: index == 0,
                                              attributes: [.posixPermissions: 0o700])
                }
                guard try MacDevelopmentPracticeAdoption.attributes(at: path)?[.type] as? FileAttributeType == .typeDirectory
                else { throw StorageError.unexpectedFile }
                if protect { try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path.path) }
            }
            return true
        }

        @discardableResult
        private func checkDatabase(at url: URL, protect: Bool) throws -> Bool {
            let exists = try MacDevelopmentPracticeAdoption.attributes(at: url) != nil
            for suffix in ["", "-wal", "-shm", "-journal"] {
                let path = URL(fileURLWithPath: url.path + suffix)
                guard let attributes = try MacDevelopmentPracticeAdoption.attributes(at: path) else { continue }
                guard attributes[.type] as? FileAttributeType == .typeRegular else { throw StorageError.unexpectedFile }
                guard exists else { throw StorageError.incompleteCopy }
                if protect { try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path.path) }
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
