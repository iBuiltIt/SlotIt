import Foundation
import GRDB
import SlotItDomain

public struct SessionAttentionConflict: Equatable, Identifiable, Sendable {
    public struct Option: Equatable, Identifiable, Sendable {
        public let id: UUID
        public let wakeDate: String?
    }

    public let id: UUID
    public let visitID: UUID
    public let kind: SessionAttention.Kind
    public let civilDate: String?
    public let options: [Option]
}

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
            candidates.filter { $0.wire.parents.isSubset(of: projected.keys) }
        }

        func conflicts() -> Set<SessionAttention.Key> {
            var result = quarantined
            for (key, candidates) in waiting {
                let ready = ready(candidates)
                if candidates.contains(where: { $0.wire.isChoice }) || ready.count > 1 ||
                    ready.contains(where: { $0.wire.predecessorID != heads[key] }) {
                    result.insert(key)
                }
            }
            return result
        }

        func reviewHeads(for key: SessionAttention.Key) -> [Marker] {
            guard !quarantined.contains(key), let waiting = waiting[key] else { return [] }
            let markers = projected.values.filter { $0.key == key } + waiting
            let known = Set(markers.map(\.id))
            let parents = Set(markers.flatMap(\.wire.parents))
            guard parents.isSubset(of: known) else { return [] }
            return markers.filter { !parents.contains($0.id) }.sorted { $0.id.uuidString < $1.id.uuidString }
        }
    }

    static func conflictedKeys(for binding: PracticeSyncBinding, zone: TimeZone, in db: Database) throws -> Set<SessionAttention.Key> {
        try history(for: binding, zone: zone, in: db).conflicts()
    }

    static func reviewableKeys(for binding: PracticeSyncBinding, zone: TimeZone, in db: Database) throws -> Set<SessionAttention.Key> {
        let state = try history(for: binding, zone: zone, in: db)
        return Set(state.waiting.keys.filter { state.reviewHeads(for: $0).count > 1 })
    }

    static func reviews(for binding: PracticeSyncBinding, in store: PracticeStore, db: Database) throws -> [SessionAttentionConflict] {
        let state = try history(for: binding, zone: store.timeZone, in: db)
        return try state.waiting.keys.compactMap { key in
            let heads = state.reviewHeads(for: key)
            guard heads.count > 1, try PracticeSessionAttentionSyncDependencies(key, zone: store.timeZone)
                .isReady(in: store, forSend: false, db: db) else { return nil }
            return try review(key, heads: heads, in: db)
        }.sorted { $0.id.uuidString < $1.id.uuidString }
    }

    @discardableResult
    static func resolve(_ expected: SessionAttentionConflict, keeping choice: UUID, for binding: PracticeSyncBinding,
                        in store: PracticeStore, db: Database, id: UUID = UUID()) throws -> UUID {
        let state = try history(for: binding, zone: store.timeZone, in: db)
        guard let key = state.waiting.keys.first(where: { $0.visitID == expected.visitID && identifier($0) == expected.id }),
              try PracticeSessionAttentionSyncDependencies(key, zone: store.timeZone).isReady(in: store, forSend: false, db: db)
        else { throw SessionAttentionError.issueChanged }
        let heads = state.reviewHeads(for: key)
        guard heads.count > 1, try review(key, heads: heads, in: db) == expected,
              let selected = heads.first(where: { $0.id == choice })
        else { throw SessionAttentionError.issueChanged }
        guard id != binding.practiceID, try PracticeBookingSync.variants(for: id, in: db).isEmpty,
              try !PracticeStore.containsBaselineOperationID(id, in: db) else { throw PracticeSyncError.operationIdentityCollision }
        let wire = PracticeSessionAttentionSyncWire(key, predecessorID: choice, wakeDate: selected.wire.wakeDate,
                                                    otherParents: heads.map(\.id).filter { $0 != choice })
        try PracticeBookingSync.requireActiveBinding(binding, in: db)
        try validateAncestry(state, in: db)
        try materialize(state.waiting[key, default: []], in: db)
        try SessionAttentionRecords.insert(wire, id: id, in: db)
        try db.execute(sql: "INSERT INTO session_attention_outbox VALUES (?)", arguments: [id])
        try PracticeSessionAttentionSyncOutbox.enroll(wire, id: id, binding: binding, in: db)
        return id
    }

    private static func review(_ key: SessionAttention.Key, heads: [Marker], in db: Database) throws -> SessionAttentionConflict {
        let primary = key.context.split(separator: "|").first?.split(separator: ":") ?? []
        let date = primary.count == 3 ? String(primary[0]) : try String.fetchOne(db, sql: """
            SELECT civil_date FROM appointment_op WHERE appointment_id = ? AND kind = 'create' ORDER BY id LIMIT 1
            """, arguments: [key.visitID])
        return .init(id: identifier(key), visitID: key.visitID, kind: key.kind, civilDate: date,
                     options: heads.map { .init(id: $0.id, wakeDate: $0.wire.wakeDate) })
    }

    private static func identifier(_ key: SessionAttention.Key) -> UUID {
        ScheduleIdentity.version5(namespace: key.visitID, name: "attention:\(key.kind.rawValue):\(key.subject):\(key.context)")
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
                let available = state.projected.merging(Dictionary(uniqueKeysWithValues: waiting.map { ($0.id, $0) })) { old, _ in old }
                let readyChoice = waiting.first { candidate in
                    guard candidate.wire.isChoice else { return false }
                    let ancestors = Self.ancestors(of: candidate.id, in: available)
                    guard ancestors.isSubset(of: available.keys), state.heads[key].map(ancestors.contains) != false else { return false }
                    return waiting.allSatisfy { other in
                        other.id == candidate.id || ancestors.contains(other.id) || Self.ancestors(of: other.id, in: available).contains(candidate.id)
                    }
                }
                if let choice = readyChoice {
                    let selected = Self.ancestors(of: choice.id, in: available).union([choice.id])
                    let versions = waiting.filter { selected.contains($0.id) }
                    try materialize(versions, in: db)
                    for version in versions { state.projected[version.id] = version }
                    state.heads[key] = choice.id
                    waiting.removeAll { selected.contains($0.id) }
                    continue
                }
                let ready = state.ready(waiting)
                // Keep the preceding projection readable while competing
                // markers wait for review in the journal.
                guard ready.count == 1, let next = ready.first, !next.wire.isChoice,
                      next.wire.predecessorID == state.heads[key] else { break }
                try SessionAttentionRecords.insert(next.wire, id: next.id, in: db)
                state.projected[next.id] = next
                state.heads[key] = next.id
                waiting.removeAll { $0.id == next.id }
            }
            state.waiting[key] = waiting
            let remaining = state.reviewHeads(for: key)
            if remaining.count > 1, let first = remaining.first,
               remaining.allSatisfy({ $0.wire.wakeDate == first.wire.wakeDate }) {
                let merge = ScheduleIdentity.version5(namespace: identifier(key),
                    name: "equal-reminder-heads:" + remaining.map { $0.id.uuidString }.joined(separator: ":"))
                try resolve(review(key, heads: remaining, in: db), keeping: first.id, for: binding, in: store, db: db, id: merge)
            }
        }
    }

    private static func materialize(_ versions: [Marker], in db: Database) throws {
        let markers = Dictionary(uniqueKeysWithValues: versions.map { ($0.id, $0) })
        for id in try PracticeSessionNoteResolutionRecords.order(markers.mapValues(\.wire.parents)) {
            guard let marker = markers[id] else { throw PracticeSyncImportError.unsupportedPayload }
            try SessionAttentionRecords.insert(marker.wire, id: id, in: db)
        }
    }

    private static func ancestors(of id: UUID, in history: [UUID: Marker]) -> Set<UUID> {
        var visited: Set<UUID> = []
        var pending = Array(history[id]?.wire.parents ?? [])
        while let previous = pending.popLast() {
            guard visited.insert(previous).inserted, let node = history[previous] else { continue }
            pending.append(contentsOf: node.wire.parents)
        }
        return visited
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
            let wire = try PracticeSessionAttentionSyncWire(row: row, in: db)
            guard let key = try? wire.key else { continue }
            result.projected[id] = Marker(id: id, key: key, wire: wire)
            predecessors.formUnion(wire.parents)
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
        let available = history.projected.merging(staged) { projected, _ in projected }
        _ = try PracticeSessionNoteResolutionRecords.order(staged.mapValues(\.wire.parents))
        for marker in staged.values {
            if marker.wire.isChoice {
                for parent in marker.wire.parents where !ancestors(of: parent, in: available).isDisjoint(with: marker.wire.parents) {
                    throw PracticeSyncImportError.unsupportedPayload
                }
            }
            for previous in marker.wire.parents {
                if let parent = available[previous] {
                    guard parent.key == marker.key else { throw PracticeSyncImportError.unsupportedPayload }
                    if !marker.wire.isChoice { try validateChange(from: parent.wire.wakeDate, to: marker.wire.wakeDate) }
                    if marker.wire.predecessorID == previous, marker.wire.isChoice, marker.wire.wakeDate != parent.wire.wakeDate {
                        throw PracticeSyncImportError.unsupportedPayload
                    }
                } else if try !PracticeBookingSync.isQuarantined(previous, in: db) {
                    guard try PracticeBookingSync.variants(for: previous, in: db).isEmpty,
                          try !PracticeStore.containsBaselineOperationID(previous, in: db)
                    else { throw PracticeSyncImportError.unsupportedPayload }
                }
            }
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
    public func sessionAttentionConflicts() throws -> [SessionAttentionConflict] {
        try db.read { db in
            guard let binding = try Self.sessionAttentionBinding(in: db) else { return [] }
            return try PracticeSessionAttentionSyncInbox.reviews(for: binding, in: self, db: db)
        }
    }

    @discardableResult
    public func resolveSessionAttentionConflict(_ review: SessionAttentionConflict, keeping choice: UUID) throws -> UUID {
        try db.write { db in
            guard let binding = try Self.sessionAttentionBinding(in: db) else { throw SessionAttentionError.issueChanged }
            return try PracticeSessionAttentionSyncInbox.resolve(review, keeping: choice, for: binding, in: self, db: db)
        }
    }

    private static func sessionAttentionBinding(in db: Database) throws -> PracticeSyncBinding? {
        guard let data = try Data.fetchOne(db, sql: "SELECT state FROM practice_sync_state WHERE id = 1") else { return nil }
        return try JSONDecoder().decode(PracticeSyncInitializationState.self, from: data).acceptedBinding
    }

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
