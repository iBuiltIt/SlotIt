import Foundation
import GRDB

enum PracticeBookingSyncEngineState {
    static func read(for binding: PracticeSyncBinding, in db: Database) throws -> Row? {
        try PracticeBookingSync.requireBinding(binding, in: db)
        guard let row = try Row.fetchOne(db, sql: "SELECT * FROM practice_sync_engine WHERE id = 1") else { return nil }
        guard try JSONDecoder().decode(PracticeSyncBinding.self, from: row["binding"]) == binding
        else { throw PracticeSyncError.headChanged }
        return row
    }

    static func save(checkpoint: Data?, for binding: PracticeSyncBinding, in db: Database) throws {
        _ = try read(for: binding, in: db)
        try db.execute(sql: """
            INSERT INTO practice_sync_engine (id, binding, checkpoint) VALUES (1, ?, ?)
            ON CONFLICT(id) DO UPDATE SET checkpoint = excluded.checkpoint
            """, arguments: [try JSONEncoder().encode(binding), checkpoint])
    }

    static func readFence(for binding: PracticeSyncBinding, in db: Database) throws -> PracticeSyncWriteFence? {
        guard let row = try read(for: binding, in: db) else { return nil }
        let paused: Bool = row["restore_pending"]
        guard let data = row["write_fence"] as Data? else {
            guard !paused else { throw PracticeSyncError.headChanged }
            return nil
        }
        let fence = try JSONDecoder().decode(PracticeSyncWriteFence.self, from: data)
        guard fence.binding == binding, fence.isRestorePending == paused else { throw PracticeSyncError.headChanged }
        return fence
    }

    static func observe(_ revision: PracticeSyncHeadRevision?, for binding: PracticeSyncBinding,
                        verifiedAccount: PracticeSyncAccount, in db: Database) throws -> PracticeSyncWriteFence.Observation {
        let previous = try readFence(for: binding, in: db)
        var fence = previous ?? PracticeSyncWriteFence(binding: binding)
        let observation = try fence.observe(revision, verifiedAccount: verifiedAccount)
        if previous != fence { try persist(fence: fence, for: binding, in: db) }
        return observation
    }

    static func save(fence: PracticeSyncWriteFence, for binding: PracticeSyncBinding, in db: Database) throws {
        guard fence.binding == binding else { throw PracticeSyncError.headChanged }
        let previous = try readFence(for: binding, in: db)
        guard previous != fence else { return }
        try (previous ?? PracticeSyncWriteFence(binding: binding)).requireSuccessor(fence)
        try persist(fence: fence, for: binding, in: db)
    }

    static func rebind(_ source: PracticeSyncWriteFence, to replacement: PracticeSyncBinding, in db: Database) throws {
        try PracticeBookingSync.requireBinding(replacement, in: db)
        let fence = try source.rebinding(to: replacement)
        try db.execute(sql: "DELETE FROM practice_sync_engine")
        try persist(fence: fence, for: replacement, in: db)
    }

    private static func persist(fence: PracticeSyncWriteFence, for binding: PracticeSyncBinding, in db: Database) throws {
        let encoder = JSONEncoder()
        try db.execute(sql: """
            INSERT INTO practice_sync_engine (id, binding, write_fence, restore_pending) VALUES (1, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET write_fence = excluded.write_fence, restore_pending = excluded.restore_pending
            """, arguments: [try encoder.encode(binding), try encoder.encode(fence), fence.isRestorePending])
    }
}

extension PracticeStore {
    public func bookingSyncCheckpoint(for binding: PracticeSyncBinding) throws -> Data? {
        try db.read { try PracticeBookingSyncEngineState.read(for: binding, in: $0)?["checkpoint"] }
    }

    public func saveBookingSyncCheckpoint(_ checkpoint: Data?, for binding: PracticeSyncBinding) throws {
        try db.write { try PracticeBookingSyncEngineState.save(checkpoint: checkpoint, for: binding, in: $0) }
    }

    public func bookingSyncWriteFence(for binding: PracticeSyncBinding) throws -> PracticeSyncWriteFence? {
        try db.read { try PracticeBookingSyncEngineState.readFence(for: binding, in: $0) }
    }

    public func saveBookingSyncWriteFence(_ fence: PracticeSyncWriteFence, for binding: PracticeSyncBinding) throws {
        try db.write { try PracticeBookingSyncEngineState.save(fence: fence, for: binding, in: $0) }
    }

    /// The transport must have authenticated this direct control read for the
    /// same account. Validation and persistence share the accepted binding's transaction.
    public func observeBookingSyncHead(_ revision: PracticeSyncHeadRevision?, for binding: PracticeSyncBinding,
                                       verifiedAccount: PracticeSyncAccount) throws -> PracticeSyncWriteFence.Observation {
        try db.write { try PracticeBookingSyncEngineState.observe(revision, for: binding, verifiedAccount: verifiedAccount, in: $0) }
    }
}
