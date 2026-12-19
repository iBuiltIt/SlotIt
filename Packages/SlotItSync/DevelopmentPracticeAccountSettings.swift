import Foundation
import SlotItStore

/// One verified owner and one selected copy per iPhone installation.
/// The offline identity is evidence for reopening, never permission to change owners.
public struct DevelopmentPracticeAccountSettings {
    public struct Selection: Codable {
        public let binding: PracticeSyncBinding
        public let location: Data?

        public init(binding: PracticeSyncBinding, location: Data? = nil) {
            self.binding = binding
            self.location = location
        }
    }

    private struct Settings: Codable {
        var owner: PracticeSyncAccount?
        var identity: Data?
        var binding: PracticeSyncBinding?
        var location: Data?
    }

    private let directory: URL
    private let files = FileManager.default

    public init(directory: URL) {
        self.directory = directory
    }

    public func cachedIdentity() throws -> Data? {
        try read(Settings.self, from: settingsURL)?.identity
    }

    public func binding(for verifiedAccount: PracticeSyncAccount) throws -> PracticeSyncBinding? {
        try selection(for: verifiedAccount)?.binding
    }

    public func selection(for verifiedAccount: PracticeSyncAccount) throws -> Selection? {
        let saved = try checkedSettings(for: verifiedAccount)
        guard let binding = saved.binding else { return nil }
        return Selection(binding: binding, location: saved.location)
    }

    public func save(verifiedAccount: PracticeSyncAccount, identity: Data?, binding: PracticeSyncBinding?, location: Data? = nil) throws {
        guard binding == nil || binding?.account == verifiedAccount else { throw PracticeSyncError.wrongAccount }
        var saved = try checkedSettings(for: verifiedAccount)
        saved.owner = verifiedAccount
        saved.identity = identity
        if let binding {
            let retained = saved.binding?.practiceID == binding.practiceID ? saved.location : nil
            saved.binding = binding
            saved.location = location ?? retained
        }
        try write(saved, to: settingsURL)
    }

    private var settingsURL: URL { directory.appending(path: "SyncSettings.json", directoryHint: .notDirectory) }

    private func checkedSettings(for account: PracticeSyncAccount) throws -> Settings {
        var saved = try read(Settings.self, from: settingsURL) ?? Settings()
        if let owner = saved.owner {
            guard owner == account else { throw PracticeSyncError.wrongAccount }
        } else {
            // Build 6 kept the binding separately, even when Drive supplied no token.
            // Never let the account currently signed in choose among multiple copies.
            if let previous = try previousSelection() {
                guard saved.binding == nil || saved.binding?.account == previous.binding.account else {
                    throw PracticeSyncError.wrongAccount
                }
                saved.binding = previous.binding
                saved.location = previous.location
            } else if saved.binding == nil, let identity = saved.identity {
                let cached = try JSONDecoder().decode(DevelopmentPracticeSyncIdentity.self, from: identity)
                guard cached.account == account else { throw PracticeSyncError.wrongAccount }
            }
        }
        if let binding = saved.binding, binding.account != account { throw PracticeSyncError.wrongAccount }
        return saved
    }

    private func previousSelection() throws -> Selection? {
        let accounts = directory.appending(path: "Accounts", directoryHint: .isDirectory)
        let urls: [URL]
        do {
            urls = try files.contentsOfDirectory(at: accounts, includingPropertiesForKeys: nil)
                .filter { $0.pathExtension == "json" }
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
        guard let url = urls.first else { return nil }
        guard urls.count == 1 else { throw PracticeSyncError.wrongAccount }
        return try JSONDecoder().decode(Selection.self, from: Data(contentsOf: url))
    }

    private func read<Value: Decodable>(_ type: Value.Type, from url: URL) throws -> Value? {
        let data: Data
        do { data = try Data(contentsOf: url) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
        return try JSONDecoder().decode(type, from: data)
    }

    private func write(_ value: some Encodable, to url: URL) throws {
        var attributes: [FileAttributeKey: Any] = [.posixPermissions: 0o700]
        var options: Data.WritingOptions = [.atomic]
        #if os(iOS)
        attributes[.protectionKey] = FileProtectionType.completeUntilFirstUserAuthentication
        options.insert(.completeFileProtectionUntilFirstUserAuthentication)
        #endif
        try files.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: attributes)
        try JSONEncoder().encode(value).write(to: url, options: options)
    }
}
