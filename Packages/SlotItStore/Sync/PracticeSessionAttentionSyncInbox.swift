import Foundation
import GRDB
import SlotItDomain

enum PracticeSessionAttentionSyncInbox {
    private struct Marker {
        let id: UUID
        let key: SessionAttention.Key
        let wire: PracticeSessionAttentionSyncWire
    }

    private struct History {
        var projected: [UUID: Marker] = [:]
        var heads: [SessionAttention.Key: UUID] = [:]
        var waiting: [SessionAttention.Key: [Marker]] = [:]
        var quarantined: Set<SessionAttention.Key> = []

        func ready(_ candidates: [Marker]) -> [Marker] {
            candidates.filter { $0.wire.predecessorID.map { projected[$0] != nil } != false }
        }

        func conflicts() -> Set<SessionAttention.Key> {
            var result = quarantined
            for (key, candidates) in waiting {
                let ready = ready(candidates)
                if ready.count > 1 || ready.contains(where: { $0.wire.predecessorID != heads[key] }) {
                    result.insert(key)
                }
            }
            return result
        }
    }

    static func conflictedKeys(for binding: PracticeSyncBinding, zone: TimeZone, in db: Database) throws -> Set<SessionAttention.Key> {
        try history(for: binding, zone: zone, in: db).conflicts()
    }

    static func remember(_ entries: [PracticeSyncStoredOperation], for binding: PracticeSyncBinding,
                         zone: TimeZone, in db: Database) throws {
        for entry in entries {
            try PracticeBookingSync.requireAddress(entry, for: binding)
            let wire = try PracticeSessionAttentionSyncWire.decode(entry, zone: zone)
            _ = try PracticeSessionAttentionSyncDependencies(wire.key, zone: zone)
            let id = entry.operation.id
            guard id != binding.practiceID else { throw PracticeSyncError.operationIdentityCollision }
            let variants = try PracticeBookingSync.variants(for: id, in: db)
            if variants.contains(entry) { continue }
            if let rival = variants.first {
                try PracticeBookingSync.quarantine(rival, and: entry, for: binding, in: db)
                continue
            }
            if let local = try PracticeSessionAttentionSyncWire.stored(id, in: db)?.entry(id: id, binding: binding) {
                if local != entry {
                    try PracticeBookingSync.quarantine(local, and: entry, for: binding, in: db)
                    continue
                }
            } else if try PracticeStore.containsBaselineOperationID(id, in: db) {
                throw PracticeSyncError.operationIdentityCollision
            }
            try PracticeBookingSync.remember(entry, asQuarantined: false, in: db)
        }
    }

    static func applyReady(for binding: PracticeSyncBinding, in store: PracticeStore, db: Database) throws {
        var state = try history(for: binding, zone: store.timeZone, in: db)
        try validateAncestry(state, in: db)
        for (key, candidates) in state.waiting where !state.quarantined.contains(key) {
            let dependencies = try PracticeSessionAttentionSyncDependencies(key, zone: store.timeZone)
            guard try dependencies.isReady(in: store, forSend: false, db: db) else { continue }
            var waiting = candidates
            while !waiting.isEmpty {
                let ready = state.ready(waiting)
                // Keep the preceding projection readable while competing
                // markers wait for review in the journal.
                guard ready.count == 1, let next = ready.first, next.wire.predecessorID == state.heads[key] else { break }
                try db.execute(sql: "INSERT INTO session_attention_op VALUES (?, ?, ?, ?, ?, ?, ?)",
                               arguments: [next.id, key.visitID, key.kind.rawValue, key.subject, key.context,
                                           next.wire.predecessorID, next.wire.wakeDate])
                state.projected[next.id] = next
                state.heads[key] = next.id
                waiting.removeAll { $0.id == next.id }
            }
        }
    }

    private static func history(for binding: PracticeSyncBinding, zone: TimeZone, in db: Database) throws -> History {
        var result = History()
        let pending = try Row.fetchAll(db, sql: """
            SELECT envelope, quarantined FROM practice_sync_received received
            WHERE json_extract(CAST(envelope AS TEXT), '$.operation.recordType') = ?
              AND (quarantined OR NOT EXISTS(SELECT 1 FROM session_attention_op attention WHERE attention.id = received.op_id))
            """, arguments: [PracticeSessionAttentionSyncWire.recordType])
        for row in pending {
            let bytes: Data = try row.decode(forColumn: "envelope")
            let entry = try JSONDecoder().decode(PracticeSyncStoredOperation.self, from: bytes)
            let quarantined: Bool = try row.decode(forColumn: "quarantined")
            try PracticeBookingSync.requireAddress(entry, for: binding, allowBaseline: quarantined)
            if quarantined {
                if let wire = try? PracticeSessionAttentionSyncWire.decode(entry, zone: zone) {
                    result.quarantined.insert(try wire.key)
                }
            } else {
                let wire = try PracticeSessionAttentionSyncWire.decode(entry, zone: zone)
                let key = try wire.key
                result.waiting[key, default: []].append(Marker(id: entry.operation.id, key: key, wire: wire))
            }
        }
        guard !result.waiting.isEmpty else { return result }
        var predecessors: Set<UUID> = []
        for row in try Row.fetchAll(db, sql: "SELECT * FROM session_attention_op") {
            let id: UUID = try row.decode(forColumn: "id")
            let wire = try PracticeSessionAttentionSyncWire(row: row)
            guard let key = try? wire.key else { continue }
            result.projected[id] = Marker(id: id, key: key, wire: wire)
            if let predecessor = wire.predecessorID { predecessors.insert(predecessor) }
        }
        for marker in result.projected.values where !predecessors.contains(marker.id) {
            guard result.heads.updateValue(marker.id, forKey: marker.key) == nil
            else { throw SessionAttentionError.issueChanged }
        }
        return result
    }

    private static func validateAncestry(_ history: History, in db: Database) throws {
        var staged: [UUID: Marker] = [:]
        for marker in history.waiting.values.joined() {
            guard staged.updateValue(marker, forKey: marker.id) == nil else { throw PracticeSyncError.operationIdentityCollision }
        }
        var checked: Set<UUID> = []
        for marker in staged.values {
            var walked: Set<UUID> = []
            var current: Marker? = marker
            while let node = current, !checked.contains(node.id) {
                guard walked.insert(node.id).inserted else { throw PracticeSyncImportError.unsupportedPayload }
                guard let previous = node.wire.predecessorID else { break }
                if let parent = history.projected[previous] ?? staged[previous] {
                    guard parent.key == marker.key else { throw PracticeSyncImportError.unsupportedPayload }
                    try validateChange(from: parent.wire.wakeDate, to: node.wire.wakeDate)
                } else if try !PracticeBookingSync.isQuarantined(previous, in: db) {
                    guard try PracticeBookingSync.variants(for: previous, in: db).isEmpty,
                          try !PracticeStore.containsBaselineOperationID(previous, in: db)
                    else { throw PracticeSyncImportError.unsupportedPayload }
                }
                current = staged[previous]
            }
            checked.formUnion(walked)
        }
    }

    private static func validateChange(from previous: String?, to next: String?) throws {
        if let previous {
            // Another snooze is allowed after the earlier day has elapsed.
            if let next, next <= previous { throw PracticeSyncImportError.unsupportedPayload }
        } else if next == nil {
            throw PracticeSyncImportError.unsupportedPayload
        }
    }
}

extension PracticeStore {
    public func applyReceivedSessionAttentionSyncOperations(_ operations: [PracticeSyncStoredOperation],
                                                             for binding: PracticeSyncBinding) throws {
        try db.write { db in
            try PracticeBookingSync.requireActiveBinding(binding, in: db)
            try PracticeSessionAttentionSyncInbox.remember(operations, for: binding, zone: timeZone, in: db)
            try PracticeSessionAttentionSyncInbox.applyReady(for: binding, in: self, db: db)
        }
    }

    public func sessionAttentionSyncConflictVisitIDs(for binding: PracticeSyncBinding) throws -> Set<UUID> {
        try db.read { db in
            try PracticeBookingSync.requireBinding(binding, in: db)
            return try Set(PracticeSessionAttentionSyncInbox.conflictedKeys(for: binding, zone: timeZone, in: db).map(\.visitID))
        }
    }
}
