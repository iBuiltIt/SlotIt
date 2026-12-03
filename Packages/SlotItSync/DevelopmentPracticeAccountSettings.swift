import CryptoKit
import Foundation
import SlotItStore

/// Stores the iPhone trial's selected copy per verified account. The common
/// file retains only the device identity cache used for offline verification.
public struct DevelopmentPracticeAccountSettings {
    public struct Selection: Codable {
        public let binding: PracticeSyncBinding
        public let location: Data?

        public init(binding: PracticeSyncBinding, location: Data? = nil) {
            self.binding = binding
            self.location = location
        }
    }

    private struct LegacySelection: Codable {
        var identity: Data?
        var binding: PracticeSyncBinding?
    }

    private let directory: URL
    private let files = FileManager.default

    public init(directory: URL) {
        self.directory = directory
    }

    public func cachedIdentity() throws -> Data? {
        try legacySelection().identity
    }

    public func binding(for verifiedAccount: PracticeSyncAccount) throws -> PracticeSyncBinding? {
        try selection(for: verifiedAccount)?.binding
    }

    public func selection(for verifiedAccount: PracticeSyncAccount) throws -> Selection? {
        if let saved = try storedSelection(for: verifiedAccount) { return saved }
        let legacy = try legacySelection().binding
        guard let legacy, legacy.account == verifiedAccount else { return nil }
        return Selection(binding: legacy)
    }

    /// Preserve any old selection before updating the common identity cache.
    /// Interruption between the writes leaves both accounts' choices recoverable.
    public func save(verifiedAccount: PracticeSyncAccount, identity: Data?, binding: PracticeSyncBinding?, location: Data? = nil) throws {
        guard binding == nil || binding?.account == verifiedAccount else { throw PracticeSyncError.wrongAccount }
        let previous = try legacySelection()
        if let old = previous.binding, try storedSelection(for: old.account) == nil {
            try write(Selection(binding: old), to: accountURL(for: old.account))
        }
        if let binding {
            let saved = try storedSelection(for: verifiedAccount)
            let retained = saved?.binding.practiceID == binding.practiceID ? saved?.location : nil
            try write(Selection(binding: binding, location: location ?? retained), to: accountURL(for: verifiedAccount))
        }
        try write(LegacySelection(identity: identity, binding: nil), to: identityURL)
    }

    private var identityURL: URL { directory.appending(path: "SyncSettings.json", directoryHint: .notDirectory) }

    private func accountURL(for account: PracticeSyncAccount) throws -> URL {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let key = try SHA256.hash(data: encoder.encode(account)).map { String(format: "%02x", $0) }.joined()
        return directory.appending(path: "Accounts", directoryHint: .isDirectory)
            .appending(path: key + ".json", directoryHint: .notDirectory)
    }

    private func legacySelection() throws -> LegacySelection {
        try read(LegacySelection.self, from: identityURL) ?? LegacySelection()
    }

    private func storedSelection(for account: PracticeSyncAccount) throws -> Selection? {
        guard let selection = try read(Selection.self, from: accountURL(for: account)) else { return nil }
        guard selection.binding.account == account else { throw PracticeSyncError.wrongAccount }
        return selection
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
