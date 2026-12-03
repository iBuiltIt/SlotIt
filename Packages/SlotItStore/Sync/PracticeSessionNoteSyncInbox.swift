import Foundation
import GRDB

enum PracticeSessionNoteSyncInbox {
    private struct Candidate {
        let id: UUID
        let note: PracticeSessionNoteSyncWire
    }

    private struct StagedHistory {
        var materialized: [UUID: UUID] = [:]
        var heads: [UUID: UUID] = [:]
        var waiting: [UUID: [Candidate]] = [:]
        var quarantined: Set<UUID> = []

        func ready(in candidates: [Candidate]) -> [Candidate] {
            candidates.filter { $0.note.predecessorID.map { materialized[$0] != nil } != false }
        }

        func conflicts() -> Set<UUID> {
            var visits = quarantined
            for (visit, candidates) in waiting {
                let ready = ready(in: candidates)
                if ready.count > 1 || ready.contains(where: { $0.note.predecessorID != heads[visit] }) {
                    visits.insert(visit)
                }
            }
            return visits
        }
    }

    static func conflictedVisits(for binding: PracticeSyncBinding, in db: Database) throws -> Set<UUID> {
        try history(for: binding, in: db).conflicts()
    }

    static func remember(_ entries: [PracticeSyncStoredOperation], for binding: PracticeSyncBinding, in db: Database) throws {
        for entry in entries {
            try PracticeBookingSync.requireAddress(entry, for: binding)
            _ = try PracticeSessionNoteSyncWire.decode(entry)
            let id = entry.operation.id
            let variants = try PracticeBookingSync.variants(for: id, in: db)
            if variants.contains(entry) { continue }
            if let rival = variants.first {
                try PracticeBookingSync.quarantine(rival, and: entry, for: binding, in: db)
            } else if try PracticeSessionNoteResolutionRecords.storedEntry(for: id, binding: binding, in: db) != nil {
                // A portable or verified baseline can have note settlement
                // history without an exact generation-local receipt.
                throw PracticeSyncError.operationIdentityCollision
            } else if let payload = try PracticeSessionNoteResolutionRecords.evidence(for: id, in: db) {
                guard payload.utf8.elementsEqual(entry.operation.payloadJSON.utf8) else { throw PracticeSyncError.operationIdentityCollision }
                try PracticeBookingSync.remember(entry, asQuarantined: false, in: db)
            } else if let local = try PracticeSessionNoteSyncWire.stored(id, in: db)?.entry(id: id, binding: binding), local != entry {
                try PracticeBookingSync.quarantine(local, and: entry, for: binding, in: db)
            } else {
                try PracticeBookingSync.remember(entry, asQuarantined: false, in: db)
            }
        }
    }

    static func applyReady(for binding: PracticeSyncBinding, in db: Database) throws {
        var state = try history(for: binding, in: db)
        try validateAncestry(state)
        for (visit, candidates) in state.waiting where !state.quarantined.contains(visit) {
            let booked = try Bool.fetchOne(db, sql: """
                SELECT EXISTS(
                    SELECT 1 FROM appointment_op booking
                    WHERE booking.appointment_id = ? AND booking.kind = 'create'
                      AND NOT EXISTS(SELECT 1 FROM practice_sync_received WHERE op_id = booking.id AND quarantined = 1)
                )
                """, arguments: [visit])
            guard booked == true else { continue }
            var waiting = candidates
            while !waiting.isEmpty {
                let ready = state.ready(in: waiting)
                // Competing heads stay in the journal so the regular readers
                // can continue projecting the last materialized note.
                guard ready.count == 1, let next = ready.first, next.note.predecessorID == state.heads[visit] else { break }
                try db.execute(sql: "INSERT INTO session_note_op VALUES (?, ?, ?, ?)",
                               arguments: [next.id, visit, next.note.predecessorID, next.note.body])
                state.materialized[next.id] = visit
                state.heads[visit] = next.id
                waiting.removeAll { $0.id == next.id }
            }
        }
    }

    private static func history(for binding: PracticeSyncBinding, in db: Database) throws -> StagedHistory {
        let rows = try Row.fetchAll(db, sql: """
            SELECT envelope, quarantined FROM practice_sync_received received
            WHERE json_extract(CAST(envelope AS TEXT), '$.operation.recordType') = ?
              AND (quarantined OR NOT EXISTS(SELECT 1 FROM session_note_op note WHERE note.id = received.op_id))
            """, arguments: [PracticeSessionNoteSyncWire.recordType])
        var history = StagedHistory()
        history.quarantined = try Set(UUID.fetchAll(db, sql: """
            SELECT DISTINCT note.visit_id FROM session_note_op note
            JOIN practice_sync_received received ON received.op_id = note.id WHERE received.quarantined
            """))
        for row in rows {
            let bytes: Data = try row.decode(forColumn: "envelope")
            let entry = try JSONDecoder().decode(PracticeSyncStoredOperation.self, from: bytes)
            let quarantined: Bool = try row.decode(forColumn: "quarantined")
            try PracticeBookingSync.requireAddress(entry, for: binding, allowBaseline: quarantined)
            if quarantined {
                if let note = try? PracticeSessionNoteSyncWire.decode(entry) { history.quarantined.insert(note.visitID) }
            } else {
                let note = try PracticeSessionNoteSyncWire.decode(entry)
                history.waiting[note.visitID, default: []].append(Candidate(id: entry.operation.id, note: note))
            }
        }
        guard !history.waiting.isEmpty else { return history }
        let stored = try Row.fetchAll(db, sql: "SELECT id, visit_id, predecessor_id FROM session_note_op")
        var priorIDs = try Set(UUID.fetchAll(db, sql: "SELECT parent_id FROM session_note_resolution_parent"))
        for row in stored {
            let id: UUID = try row.decode(forColumn: "id")
            let visit: UUID = try row.decode(forColumn: "visit_id")
            history.materialized[id] = visit
            if let parent: UUID = try row.decode(forColumn: "predecessor_id") { priorIDs.insert(parent) }
        }
        for (id, visit) in history.materialized where !priorIDs.contains(id) {
            guard history.heads.updateValue(id, forKey: visit) == nil else { throw SessionNoteError.changed }
        }
        return history
    }

    private static func validateAncestry(_ history: StagedHistory) throws {
        var candidates: [UUID: Candidate] = [:]
        for entry in history.waiting.values.joined() {
            guard candidates.updateValue(entry, forKey: entry.id) == nil else { throw PracticeSyncError.operationIdentityCollision }
        }
        var checked: Set<UUID> = []
        for candidate in candidates.values {
            var seen: Set<UUID> = []
            var current: Candidate? = candidate
            while let node = current, !checked.contains(node.id) {
                guard seen.insert(node.id).inserted else { throw PracticeSyncImportError.unsupportedPayload }
                guard let parent = node.note.predecessorID else { break }
                let owner = history.materialized[parent] ?? candidates[parent]?.note.visitID
                guard owner.map({ $0 == candidate.note.visitID }) != false else { throw PracticeSyncImportError.unsupportedPayload }
                current = candidates[parent]
            }
            checked.formUnion(seen)
        }
    }
}

extension PracticeStore {
    public func applyReceivedSessionNoteSyncOperations(_ operations: [PracticeSyncStoredOperation],
                                                        for binding: PracticeSyncBinding) throws {
        try db.write { db in
            try PracticeBookingSync.requireActiveBinding(binding, in: db)
            try PracticeSessionNoteSyncInbox.remember(operations, for: binding, in: db)
            try PracticeSessionNoteSyncInbox.applyReady(for: binding, in: db)
        }
    }

    public func sessionNoteSyncConflictVisitIDs(for binding: PracticeSyncBinding) throws -> Set<UUID> {
        try db.read { db in
            try PracticeBookingSync.requireBinding(binding, in: db)
            return try PracticeSessionNoteSyncInbox.conflictedVisits(for: binding, in: db)
        }
    }

    public func quarantineSessionNoteSyncCollision(local: PracticeSyncStoredOperation, remote: PracticeSyncStoredOperation,
                                                   for binding: PracticeSyncBinding) throws {
        try db.write { db in
            try PracticeBookingSync.requireActiveBinding(binding, in: db)
            guard local.operation.recordType == PracticeSessionNoteSyncWire.recordType, local.address == remote.address,
                  try PracticeBookingSync.variants(for: local.operation.id, in: db).contains(local)
            else { throw PracticeSyncError.headChanged }
            try PracticeBookingSync.quarantine(local, and: remote, for: binding, in: db)
        }
    }
}
