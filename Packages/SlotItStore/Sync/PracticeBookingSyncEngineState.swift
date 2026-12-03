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

    static func save(fence: PracticeSyncWriteFence, for binding: PracticeSyncBinding, in db: Database) throws {
        guard fence.binding == binding else { throw PracticeSyncError.headChanged }
        if let row = try read(for: binding, in: db), let data = row["write_fence"] as Data? {
            let previous = try JSONDecoder().decode(PracticeSyncWriteFence.self, from: data)
            guard previous.binding == binding, previous.highestObservedGeneration <= fence.highestObservedGeneration
            else { throw PracticeSyncError.headChanged }
            if previous == fence { return }
        }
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
        try db.read { db in
            guard let row = try PracticeBookingSyncEngineState.read(for: binding, in: db),
                  let data = row["write_fence"] as Data? else { return nil }
            let fence = try JSONDecoder().decode(PracticeSyncWriteFence.self, from: data)
            guard fence.binding == binding, fence.isRestorePending == (row["restore_pending"] as Bool)
            else { throw PracticeSyncError.headChanged }
            return fence
        }
    }

    public func saveBookingSyncWriteFence(_ fence: PracticeSyncWriteFence, for binding: PracticeSyncBinding) throws {
        try db.write { try PracticeBookingSyncEngineState.save(fence: fence, for: binding, in: $0) }
    }
}
