import Foundation
import GRDB

/// An unfinished editor on this device. A draft has no shared operations or
/// pending delivery until its editor commits the requested practice change.
public struct LocalPracticeDraft: Identifiable, Equatable, Sendable {
    public enum Kind: String, Sendable { case clientProfile, sessionNote }

    public let id: UUID
    public let kind: Kind
    public let payload: Data

    public init(id: UUID, kind: Kind, payload: Data) {
        self.id = id
        self.kind = kind
        self.payload = payload
    }
}

public enum LocalPracticeDraftError: Error, Equatable, Sendable {
    case changed
    case unreadable
}

enum LocalPracticeDrafts {
    static let migration = "local-editor-draft"

    static func migrate(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE local_practice_draft (
                slot INTEGER PRIMARY KEY CHECK (slot = 1),
                draft_id TEXT NOT NULL,
                kind TEXT NOT NULL,
                payload BLOB NOT NULL
            );
            """)
    }

    static func finish(_ id: UUID?, kind: LocalPracticeDraft.Kind, in db: Database) throws {
        guard let id else { return }
        try db.execute(sql: "DELETE FROM local_practice_draft WHERE draft_id = ? AND kind = ?", arguments: [id, kind.rawValue])
        guard db.changesCount == 1 else { throw LocalPracticeDraftError.changed }
    }
}

extension PracticeStore {
    public func localDraft() throws -> LocalPracticeDraft? {
        try db.read { db in
            guard let row = try Row.fetchOne(db, sql: "SELECT draft_id, kind, payload FROM local_practice_draft WHERE slot = 1")
            else { return nil }
            guard let kind = LocalPracticeDraft.Kind(rawValue: row["kind"]) else { throw LocalPracticeDraftError.unreadable }
            return LocalPracticeDraft(id: row["draft_id"], kind: kind, payload: row["payload"])
        }
    }

    public func saveLocalDraft(_ draft: LocalPracticeDraft) throws {
        try db.write { db in
            try db.execute(sql: """
                INSERT INTO local_practice_draft VALUES (1, ?, ?, ?)
                ON CONFLICT (slot) DO UPDATE SET payload = excluded.payload
                WHERE draft_id = excluded.draft_id AND kind = excluded.kind
                """, arguments: [draft.id, draft.kind.rawValue, draft.payload])
            guard db.changesCount == 1 else { throw LocalPracticeDraftError.changed }
        }
    }

    public func discardLocalDraft(id: UUID) throws {
        try db.write { db in
            try db.execute(sql: "DELETE FROM local_practice_draft WHERE draft_id = ?", arguments: [id])
        }
    }
}
