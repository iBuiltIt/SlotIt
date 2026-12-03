import CryptoKit
import Darwin
import Foundation
import GRDB
import SQLite3

/// Automatic, device-local recovery files for a single database path.
struct MigrationBackups {
    private let database: URL
    private let labels: Set<String>
    private let files = FileManager.default
    private var directory: URL { database.deletingLastPathComponent() }
    private var prefix: String { database.lastPathComponent + ".before-" }
    private var staging: URL {
        directory.appendingPathComponent("." + database.lastPathComponent + ".migration-backup.tmp")
    }
    private static let retentionLimit = 3
    private static let companions = ["-shm", "-wal", "-journal"]

    init(database: URL, migrations: [String]) {
        self.database = database
        labels = Set(migrations + ["client-profiles-and-hours"])
    }

    // Hold across inspection, publication, pruning, and migration. The kernel
    // releases the directory lock if a process dies, including during staging.
    static func lockDirectory(for database: URL) throws -> () -> Void {
        let fd = open(database.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { throw posixError() }
        while flock(fd, LOCK_EX) != 0 {
            if errno != EINTR {
                let error = posixError()
                close(fd)
                throw error
            }
        }
        return { close(fd) }
    }

    private static func posixError() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }

    private struct Copy {
        let url: URL
        let label: String
        let recordedHash: String?
        let date: Date
    }

    func prepare(_ source: DatabaseQueue, before migration: String?) throws {
        try removeFamily(staging) // An interrupted unpublished copy is disposable.
        let copies = try existingCopies()
        // Published hash names allow an ordinary open to skip reading backup
        // databases. Old UUID copies are verified and adopted once.
        let recordedStates = Set(copies.compactMap(\.recordedHash))
        if migration == nil, copies.count <= Self.retentionLimit, copies.count == recordedStates.count { return }
        var verified: [(copy: Copy, hash: String)] = []
        for copy in copies {
            if let hash = try verifiedHash(of: copy.url), copy.recordedHash == nil || copy.recordedHash == hash {
                verified.append((copy, hash))
            }
        }

        var keep: Set<String> = []
        var states: Set<String> = []
        if let migration {
            let label = migration == PracticeDataRecords.migration ? "client-profiles-and-hours" : migration
            try source.read { db in
                let hash = try Self.stateHash(db)
                let current: URL
                if let match = verified.first(where: { $0.hash == hash }) {
                    current = match.copy.url
                    // If a prior state recurs, it is the newest recovery point.
                    if current.lastPathComponent != copies.first?.url.lastPathComponent {
                        try files.setAttributes([.modificationDate: Date()], ofItemAtPath: current.path)
                    }
                } else {
                    current = backupURL(label: label, hash: hash)
                    let replacing = copies.contains { $0.url.lastPathComponent == current.lastPathComponent }
                    try publish(db, hash: hash, to: current, replacing: replacing)
                }
                keep.insert(current.lastPathComponent)
                states.insert(hash)
            }
        }
        for (copy, hash) in verified where states.count < Self.retentionLimit {
            if states.insert(hash).inserted { keep.insert(copy.url.lastPathComponent) }
        }
        // In particular, do not discard the last potential recovery file on
        // a maintenance-only open when none of the copies could be verified.
        guard !keep.isEmpty else { return }
        for copy in copies where !keep.contains(copy.url.lastPathComponent) { try removeFamily(copy.url) }
        for (copy, hash) in verified where keep.contains(copy.url.lastPathComponent) {
            try removeCompanions(copy.url)
            if copy.recordedHash == nil {
                try files.moveItem(at: copy.url, to: backupURL(label: copy.label, hash: hash))
            }
        }
    }

    private func existingCopies() throws -> [Copy] {
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .isRegularFileKey, .isSymbolicLinkKey]
        let urls = try files.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys))
        return try urls.compactMap { url -> Copy? in
            let name = url.lastPathComponent
            guard name.hasPrefix(prefix), name.hasSuffix(".sqlite") else { return nil }
            let parts = name.dropFirst(prefix.count).dropLast(".sqlite".count).split(separator: ".", omittingEmptySubsequences: false)
            guard parts.count == 2, labels.contains(String(parts[0])) else { return nil }
            let token = String(parts[1])
            let isHash = token.utf8.count == 64 && token.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
            guard isHash || UUID(uuidString: token) != nil else { return nil }
            let values = try url.resourceValues(forKeys: keys)
            guard values.isRegularFile == true, values.isSymbolicLink != true else { return nil }
            return Copy(url: url, label: String(parts[0]), recordedHash: isHash ? token : nil, date: values.contentModificationDate ?? .distantPast)
        }.sorted { ($0.date, $0.url.lastPathComponent) > ($1.date, $1.url.lastPathComponent) }
    }

    private func backupURL(label: String, hash: String) -> URL {
        directory.appendingPathComponent(prefix + label + "." + hash + ".sqlite")
    }

    // SQLite serializes the committed page image visible to this transaction,
    // including WAL pages. Its backup API can rewrite these header fields:
    // journal mode, change counter, schema cookie, version-valid-for and writer
    // version. All schema and data pages, plus the other header fields, count.
    private static func stateHash(_ db: Database) throws -> String {
        var size: Int64 = 0
        guard let bytes = sqlite3_serialize(db.sqliteConnection, "main", &size, 0) else {
            throw CocoaError(.fileReadUnknown)
        }
        defer { sqlite3_free(bytes) }
        guard size >= 100, let count = Int(exactly: size) else { throw CocoaError(.fileReadCorruptFile) }
        for range in [18..<20, 24..<28, 40..<44, 92..<100] {
            memset(bytes.advanced(by: range.lowerBound), 0, range.count)
        }
        let image = UnsafeRawBufferPointer(start: bytes, count: count)
        var digest = SHA256()
        digest.update(bufferPointer: image)
        return digest.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private func verifiedHash(of url: URL) throws -> String? {
        var config = Configuration()
        config.readonly = true
        do {
            let queue = try DatabaseQueue(path: url.path, configuration: config)
            return try queue.read { db in
                guard try String.fetchOne(db, sql: "PRAGMA journal_mode") == "delete",
                      try String.fetchAll(db, sql: "PRAGMA integrity_check") == ["ok"],
                      try db.tableExists("practice"), try db.tableExists("grdb_migrations")
                else { return nil }
                return try Self.stateHash(db)
            }
        } catch let error as DatabaseError where error.resultCode == .SQLITE_CORRUPT || error.resultCode == .SQLITE_NOTADB {
            return nil
        }
    }

    private func publish(_ source: Database, hash: String, to target: URL, replacing: Bool) throws {
        var attributes: [FileAttributeKey: Any] = [.posixPermissions: 0o600]
        #if os(iOS)
        attributes[.protectionKey] = FileProtectionType.completeUntilFirstUserAuthentication
        #endif
        guard files.createFile(atPath: staging.path, contents: nil, attributes: attributes) else {
            throw CocoaError(.fileWriteUnknown)
        }
        defer { try? removeFamily(staging) }
        let destination = try DatabaseQueue(path: staging.path)
        try destination.writeWithoutTransaction { db in
            try source.backup(to: db)
            guard try String.fetchOne(db, sql: "PRAGMA journal_mode = DELETE") == "delete" else {
                throw CocoaError(.fileWriteUnknown)
            }
        }
        try destination.close()
        guard try verifiedHash(of: staging) == hash else { throw CocoaError(.fileReadCorruptFile) }
        if replacing {
            try removeCompanions(target)
            guard rename(staging.path, target.path) == 0 else { throw Self.posixError() }
        } else {
            try files.moveItem(at: staging, to: target)
        }
    }

    private func removeCompanions(_ url: URL) throws {
        for suffix in Self.companions { try removeFile(at: url.path + suffix) }
    }

    private func removeFamily(_ url: URL) throws {
        try removeCompanions(url)
        try removeFile(at: url.path)
    }

    private func removeFile(at path: String) throws {
        // unlink never recurses into directories. Limit cleanup to exact,
        // recognized files, including when a prior run stopped during cleanup.
        if unlink(path) != 0 && errno != ENOENT { throw Self.posixError() }
    }
}
