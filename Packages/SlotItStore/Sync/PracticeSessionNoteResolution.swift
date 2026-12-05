import Foundation
import GRDB
import SlotItDomain

extension PracticeStore {
    /// Settles the exact reviewed note heads by retaining one existing version.
    /// A version with nil text explicitly clears the note.
    public func resolveSessionNoteConflict(for visitID: UUID, keeping selectedHeadID: UUID,
                                           expectedHeads: Set<UUID>, binding: PracticeSyncBinding,
                                           id: UUID = UUID()) throws -> SessionNote {
        try db.write { db in
            try Self.resolveSessionNoteConflict(for: visitID, keeping: selectedHeadID, expectedHeads: expectedHeads,
                                              binding: binding, id: id, in: db)
        }
    }

    public func resolveSessionNoteConflict(for visitID: UUID, writing text: String, expectedHeads: Set<UUID>,
                                           binding: PracticeSyncBinding, id: UUID = UUID()) throws -> SessionNote {
        guard let body = SessionNote.content(text) else { throw SessionNoteError.changed }
        return try db.write { db in
            try Self.resolveSessionNoteConflict(for: visitID, keeping: nil, writing: body, expectedHeads: expectedHeads,
                                                binding: binding, id: id, in: db)
        }
    }

    static func resolveSessionNoteConflict(for visitID: UUID, keeping selectedHeadID: UUID?, writing customBody: String? = nil,
                                           expectedHeads: Set<UUID>, binding: PracticeSyncBinding,
                                           id: UUID, in db: Database) throws -> SessionNote {
        try PracticeBookingSync.requireActiveBinding(binding, in: db)
        if let retry = try PracticeSessionNoteResolutionRecords.retry(id: id, visitID: visitID,
            selectedHeadID: selectedHeadID, customBody: customBody, expectedHeads: expectedHeads, binding: binding, in: db) {
            return retry
        }
        guard expectedHeads.count > 1, selectedHeadID.map(expectedHeads.contains) ?? (customBody != nil), !expectedHeads.contains(id)
        else { throw SessionNoteError.changed }
        guard id != binding.practiceID,
              try !PracticeBookingSync.isQuarantined(id, in: db),
              try PracticeBookingSync.variants(for: id, in: db).isEmpty,
              try !Self.containsBaselineOperationID(id, in: db)
        else { throw PracticeSyncError.operationIdentityCollision }

        var sources = PracticeSessionNoteConflictReader.Sources()
        let review = try PracticeSessionNoteConflictReader(visitID: visitID, binding: binding)
            .read(in: db, sources: &sources)
        guard case .choices(let choices) = review.status,
              expectedHeads == Set(choices.map(\.revisionID))
        else { throw SessionNoteError.changed }
        let body = customBody ?? choices.first(where: { $0.revisionID == selectedHeadID })?.text

        // Missing materialized rows are complete, scoped ordinary evidence
        // from the comparison. Keep their immutable received envelopes.
        let order = try PracticeSessionNoteResolutionRecords.order(sources.staged.mapValues(\.parents))
        for branchID in order {
            guard let branch = sources.staged[branchID] else { throw SessionNoteError.changed }
            try branch.insert(id: branchID, payload: nil, in: db)
        }
        try PracticeSessionNoteReplayRevision(visitID: visitID, predecessorID: selectedHeadID, body: body,
                                              parents: expectedHeads).insert(id: id, payload: nil, in: db)
        for (sourceID, payload) in sources.payloads {
            try PracticeSessionNoteReplayRevision.retainPayload(payload, for: sourceID, in: db)
        }
        try PracticeSessionNoteResolutionRecords.enroll(id: id, visitID: visitID, selectedHeadID: selectedHeadID,
            expectedHeads: expectedHeads, body: body, binding: binding, in: db)
        return SessionNote(revisionID: id, text: body)
    }

    /// Inspects retained local intent. Ordinary note dispatch and acknowledgment
    /// do not use this queue.
    public func pendingSessionNoteConflictResolutions(for binding: PracticeSyncBinding) throws -> [PracticeSyncStoredOperation] {
        try db.read { db in
            try PracticeBookingSync.requireBinding(binding, in: db)
            let rows = try Row.fetchAll(db, sql: "SELECT op_id, envelope FROM practice_sync_note_resolution_outbox ORDER BY rowid")
            return try rows.map { try PracticeSessionNoteResolutionRecords.decode($0["envelope"], id: $0["op_id"], binding: binding) }
        }
    }
}

enum PracticeSessionNoteResolutionRecords {
    static let migration = "session-note-all-head-resolution"
    static let parentsTable = "session_note_resolution_parent"
    static let evidenceTable = "session_note_resolution_evidence"
    static let outboxTable = "practice_sync_note_resolution_outbox"
    static let recordType = "session-note-resolution-v1"

    struct Payload: Codable {
        let visitID: UUID
        let parentIDs: [UUID]
        let selectedHeadID: UUID?
        let body: String?

        enum CodingKeys: String, CodingKey { case visitID, parentIDs, selectedHeadID, body }

        init(visitID: UUID, parentIDs: [UUID], selectedHeadID: UUID?, body: String?) {
            self.visitID = visitID
            self.parentIDs = parentIDs
            self.selectedHeadID = selectedHeadID
            self.body = body
        }

        init(from decoder: any Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            guard fields.contains(.body), fields.contains(.selectedHeadID) else { throw PracticeSyncImportError.unsupportedPayload }
            visitID = try fields.decode(UUID.self, forKey: .visitID)
            parentIDs = try fields.decode([UUID].self, forKey: .parentIDs)
            selectedHeadID = try fields.decodeIfPresent(UUID.self, forKey: .selectedHeadID)
            body = try fields.decodeIfPresent(String.self, forKey: .body)
        }

        static func decode(_ payload: String, id: UUID) throws -> Self {
            guard let value = try? JSONDecoder().decode(Self.self, from: Data(payload.utf8)),
                  value.parentIDs.count > 1, Set(value.parentIDs).count == value.parentIDs.count,
                  !value.parentIDs.contains(id), value.selectedHeadID.map(value.parentIDs.contains) ?? (value.body != nil),
                  value.body.map({ SessionNote.content($0) != nil }) ?? true
            else { throw PracticeSyncImportError.unsupportedPayload }
            return value
        }

        func encode(to encoder: any Encoder) throws {
            var fields = encoder.container(keyedBy: CodingKeys.self)
            try fields.encode(visitID, forKey: .visitID)
            try fields.encode(parentIDs, forKey: .parentIDs)
            try fields.encode(selectedHeadID, forKey: .selectedHeadID)
            try fields.encode(body, forKey: .body)
        }
    }

    static func migrate(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE session_note_resolution_parent (
                revision_id TEXT NOT NULL REFERENCES session_note_op(id),
                parent_id TEXT NOT NULL REFERENCES session_note_op(id),
                CHECK (revision_id <> parent_id),
                PRIMARY KEY (revision_id, parent_id)
            );
            CREATE INDEX session_note_resolution_parent_target ON session_note_resolution_parent(parent_id);
            CREATE TABLE session_note_resolution_evidence (
                revision_id TEXT PRIMARY KEY NOT NULL REFERENCES session_note_op(id),
                payload_json TEXT NOT NULL
            );
            CREATE TABLE practice_sync_note_resolution_outbox (
                op_id TEXT PRIMARY KEY NOT NULL REFERENCES session_note_outbox(op_id) ON DELETE CASCADE,
                envelope BLOB NOT NULL
            );
            """)
    }

    static func evidence(for id: UUID, in db: Database) throws -> String? {
        try String.fetchOne(db, sql: "SELECT payload_json FROM session_note_resolution_evidence WHERE revision_id = ?", arguments: [id])
    }

    static func parents(for visitID: UUID? = nil, in db: Database) throws -> [UUID: Set<UUID>] {
        let condition = visitID == nil ? "" : "WHERE note.visit_id = ?"
        let arguments: StatementArguments = visitID.map { [$0] } ?? []
        let rows = try Row.fetchAll(db, sql: """
            SELECT parent.revision_id, parent.parent_id FROM session_note_resolution_parent parent
            JOIN session_note_op note ON note.id = parent.revision_id \(condition)
            """, arguments: arguments)
        var parents: [UUID: Set<UUID>] = [:]
        for row in rows {
            let id: UUID = try row.decode(forColumn: "revision_id")
            parents[id, default: []].insert(try row.decode(forColumn: "parent_id"))
        }
        return parents
    }

    /// Returns parent-first order for this subset. Callers separately verify
    /// any parents they expect to be present outside the subset.
    static func order(_ parents: [UUID: Set<UUID>]) throws -> [UUID] {
        var remaining: [UUID: Int] = [:]
        var children: [UUID: [UUID]] = [:]
        var ready: [UUID] = []
        for (id, links) in parents {
            let known = links.filter { parents[$0] != nil }
            remaining[id] = known.count
            for parent in known { children[parent, default: []].append(id) }
            if known.isEmpty { ready.append(id) }
        }
        var result: [UUID] = []
        while let id = ready.popLast() {
            result.append(id)
            for child in children[id, default: []] {
                let count = remaining[child, default: 0] - 1
                remaining[child] = count
                if count == 0 { ready.append(child) }
            }
        }
        guard result.count == parents.count else { throw PracticeSyncImportError.unsupportedPayload }
        return result
    }

    private static func entry(id: UUID, visitID: UUID, selectedHeadID: UUID?, expectedHeads: Set<UUID>, body: String?,
                              binding: PracticeSyncBinding) throws -> PracticeSyncStoredOperation {
        let payload = Payload(visitID: visitID, parentIDs: expectedHeads.sorted { $0.uuidString < $1.uuidString },
                              selectedHeadID: selectedHeadID, body: body)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let operation = PracticeSyncOperation(id: id, recordType: recordType,
                                              payloadJSON: String(decoding: try encoder.encode(payload), as: UTF8.self))
        return PracticeSyncStoredOperation(operation: operation, address: binding.address(for: id), isBaseline: false)
    }

    static func decode(_ bytes: Data, id: UUID, binding: PracticeSyncBinding) throws -> PracticeSyncStoredOperation {
        let entry = try JSONDecoder().decode(PracticeSyncStoredOperation.self, from: bytes)
        guard entry.operation.id == id, entry.operation.recordType == recordType
        else { throw PracticeSyncImportError.unsupportedPayload }
        try PracticeBookingSync.requireAddress(entry, for: binding)
        return entry
    }

    static func enroll(id: UUID, visitID: UUID, selectedHeadID: UUID?, expectedHeads: Set<UUID>, body: String?,
                       binding: PracticeSyncBinding, in db: Database) throws {
        let entry = try entry(id: id, visitID: visitID, selectedHeadID: selectedHeadID,
                              expectedHeads: expectedHeads, body: body, binding: binding)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        try db.execute(sql: "INSERT INTO session_note_outbox VALUES (?)", arguments: [id])
        try db.execute(sql: "INSERT INTO practice_sync_note_resolution_outbox VALUES (?, ?)", arguments: [id, try encoder.encode(entry)])
        try PracticeBookingSync.remember(entry, asQuarantined: false, in: db)
    }

    static func storedEntry(for id: UUID, binding: PracticeSyncBinding, in db: Database) throws -> PracticeSyncStoredOperation? {
        let parents = try Set(UUID.fetchAll(db, sql: "SELECT parent_id FROM session_note_resolution_parent WHERE revision_id = ?",
                                            arguments: [id]))
        guard !parents.isEmpty else { return nil }
        guard let row = try Row.fetchOne(db, sql: "SELECT visit_id, predecessor_id, body FROM session_note_op WHERE id = ?",
                                         arguments: [id]), parents.count > 1
        else { throw PracticeSyncImportError.unsupportedPayload }
        let selectedHeadID: UUID? = try row.decode(forColumn: "predecessor_id")
        let body: String? = try row.decode(forColumn: "body")
        guard selectedHeadID.map(parents.contains) ?? (body != nil) else { throw PracticeSyncImportError.unsupportedPayload }
        return try entry(id: id, visitID: row["visit_id"], selectedHeadID: selectedHeadID, expectedHeads: parents,
                         body: body, binding: binding)
    }

    static func retry(id: UUID, visitID: UUID, selectedHeadID: UUID?, customBody: String?, expectedHeads: Set<UUID>, binding: PracticeSyncBinding,
                      in db: Database) throws -> SessionNote? {
        guard let stored = try storedEntry(for: id, binding: binding, in: db) else { return nil }
        let body = try Payload.decode(stored.operation.payloadJSON, id: id).body
        let requested = try entry(id: id, visitID: visitID, selectedHeadID: selectedHeadID, expectedHeads: expectedHeads,
                                  body: selectedHeadID == nil ? customBody : body, binding: binding)
        guard requested == stored, try PracticeBookingSync.variants(for: id, in: db).contains(stored)
        else { throw PracticeSyncError.operationIdentityCollision }
        let pending = try Data.fetchOne(db, sql: "SELECT envelope FROM \(outboxTable) WHERE op_id = ?", arguments: [id])
        if let pending, try decode(pending, id: id, binding: binding) != stored { throw PracticeSyncError.operationIdentityCollision }
        guard try !PracticeBookingSync.isQuarantined(id, in: db) else { throw SessionNoteError.changed }
        return SessionNote(revisionID: id, text: body)
    }
}
