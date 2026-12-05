import Foundation
import GRDB
import SlotItDomain

/// The behavior understood by this build. The original JSON belongs to the
/// received envelope and is copied into portable evidence when materialized.
struct PracticeSessionNoteReplayRevision {
    let visitID: UUID
    let predecessorID: UUID?
    let body: String?
    let parents: Set<UUID>

    static let recordTypes = [PracticeSessionNoteSyncWire.recordType, PracticeSessionNoteResolutionRecords.recordType]

    init(visitID: UUID, predecessorID: UUID?, body: String?, parents: Set<UUID>? = nil) {
        self.visitID = visitID
        self.predecessorID = predecessorID
        self.body = body
        self.parents = parents ?? Set([predecessorID].compactMap { $0 })
    }

    var isResolution: Bool { parents.count > 1 }

    static func decode(_ entry: PracticeSyncStoredOperation) throws -> Self {
        let operation = entry.operation
        return try decodePayload(operation.payloadJSON, id: operation.id, recordType: operation.recordType)
    }

    static func decodePayload(_ payload: String, id: UUID, recordType: String) throws -> Self {
        switch recordType {
        case PracticeSessionNoteSyncWire.recordType:
            let edit = try PracticeSessionNoteSyncWire.decodePayload(payload, id: id)
            return Self(visitID: edit.visitID, predecessorID: edit.predecessorID, body: edit.body)
        case PracticeSessionNoteResolutionRecords.recordType:
            let resolution = try PracticeSessionNoteResolutionRecords.Payload.decode(payload, id: id)
            return Self(visitID: resolution.visitID, predecessorID: resolution.selectedHeadID,
                        body: resolution.body, parents: Set(resolution.parentIDs))
        default:
            throw PracticeSyncImportError.unsupportedStream(recordType)
        }
    }

    static func materialized(for visitID: UUID? = nil, in db: Database) throws -> [UUID: Self] {
        let resolutions = try PracticeSessionNoteResolutionRecords.parents(for: visitID, in: db)
        let condition = visitID == nil ? "" : "WHERE visit_id = ?"
        let arguments: StatementArguments = visitID.map { [$0] } ?? []
        let rows = try Row.fetchAll(db, sql: "SELECT id, visit_id, predecessor_id, body FROM session_note_op \(condition)",
                                    arguments: arguments)
        return try Dictionary(uniqueKeysWithValues: rows.map { row in
            let id: UUID = try row.decode(forColumn: "id")
            let predecessor: UUID? = try row.decode(forColumn: "predecessor_id")
            let parents = resolutions[id]
            if let parents {
                guard parents.count > 1, predecessor.map(parents.contains) ?? (row["body"] as String? != nil)
                else { throw PracticeSyncImportError.unsupportedPayload }
            }
            return (id, Self(visitID: try row.decode(forColumn: "visit_id"), predecessorID: predecessor,
                             body: try row.decode(forColumn: "body"), parents: parents))
        })
    }

    func matches(_ other: Self) -> Bool {
        visitID == other.visitID && predecessorID == other.predecessorID && parents == other.parents &&
            Self.sameBody(body, other.body)
    }

    static func sameBody(_ left: String?, _ right: String?) -> Bool {
        left.map { Data($0.utf8) } == right.map { Data($0.utf8) }
    }

    func insert(id: UUID, payload: String?, in db: Database) throws {
        try db.execute(sql: "INSERT INTO session_note_op VALUES (?, ?, ?, ?)", arguments: [id, visitID, predecessorID, body])
        if isResolution {
            for parent in parents {
                try db.execute(sql: "INSERT INTO session_note_resolution_parent VALUES (?, ?)", arguments: [id, parent])
            }
        }
        if let payload {
            try Self.retainPayload(payload, for: id, in: db)
        }
    }

    static func retainPayload(_ payload: String, for id: UUID, in db: Database) throws {
        try db.execute(sql: "INSERT INTO session_note_resolution_evidence VALUES (?, ?) ON CONFLICT DO NOTHING",
                       arguments: [id, payload])
    }

    /// Verifies the known portion of a causal graph. Any absent IDs remain
    /// dependencies, including when the same delivery contains other notes.
    static func missingParents(in history: [UUID: Self]) throws -> Set<UUID> {
        var missing: Set<UUID> = []
        _ = try PracticeSessionNoteResolutionRecords.order(history.mapValues(\.parents))
        for note in history.values {
            for parent in note.parents {
                if let known = history[parent] {
                    guard known.visitID == note.visitID else { throw PracticeSyncImportError.unsupportedPayload }
                } else {
                    missing.insert(parent)
                }
            }
            guard note.isResolution else { continue }
            if let selected = note.predecessorID {
                guard note.parents.contains(selected) else { throw PracticeSyncImportError.unsupportedPayload }
                if let chosen = history[selected], !sameBody(chosen.body, note.body) {
                    throw PracticeSyncImportError.unsupportedPayload
                }
            } else if note.body.flatMap(SessionNote.content) == nil {
                throw PracticeSyncImportError.unsupportedPayload
            }
            // A review cannot list both a branch and an ancestor of that branch.
            var visited: Set<UUID> = []
            var pending = note.parents.flatMap { history[$0]?.parents ?? [] }
            while let ancestor = pending.popLast() {
                guard !note.parents.contains(ancestor) else { throw PracticeSyncImportError.unsupportedPayload }
                if visited.insert(ancestor).inserted, let known = history[ancestor] { pending.append(contentsOf: known.parents) }
            }
        }
        return missing
    }

    static func ancestors(of id: UUID, in history: [UUID: Self]) -> Set<UUID> {
        var ancestors: Set<UUID> = []
        var pending = Array(history[id]?.parents ?? [])
        while let parent = pending.popLast() {
            if ancestors.insert(parent).inserted, let revision = history[parent] { pending.append(contentsOf: revision.parents) }
        }
        return ancestors
    }
}
