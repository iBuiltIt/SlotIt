import Foundation
import GRDB

enum PracticeSessionNoteSyncOutbox {
    static let table = "practice_sync_note_outbox"
    static let migration = "practice-session-note-sync-outbox"

    static func migrate(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE \(table) (
                op_id TEXT PRIMARY KEY NOT NULL REFERENCES session_note_outbox(op_id) ON DELETE CASCADE,
                envelope BLOB NOT NULL
            );
            """)
    }

    static func prepareLocalEdit(visitID: UUID, in db: Database) throws -> PracticeSyncBinding? {
        guard let data = try Data.fetchOne(db, sql: "SELECT state FROM practice_sync_state WHERE id = 1"),
              let binding = try JSONDecoder().decode(PracticeSyncInitializationState.self, from: data).acceptedBinding
        else { return nil }
        try PracticeBookingSync.requireActiveBinding(binding, in: db)
        guard try !PracticeSessionNoteSyncInbox.conflictedVisits(for: binding, in: db).contains(visitID)
        else { throw SessionNoteError.changed }
        return binding
    }

    static func enroll(_ wire: PracticeSessionNoteSyncWire, id: UUID, binding: PracticeSyncBinding, in db: Database) throws {
        let entry = try wire.entry(id: id, binding: binding)
        guard try PracticeBookingSync.variants(for: id, in: db).isEmpty else { throw PracticeSyncError.operationIdentityCollision }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        try db.execute(sql: "INSERT INTO \(table) VALUES (?, ?)", arguments: [id, try encoder.encode(entry)])
        try PracticeBookingSync.remember(entry, asQuarantined: false, in: db)
    }

    private static let blockedHistory = """
        WITH RECURSIVE blocked(id) AS (
            SELECT intent.op_id FROM session_note_outbox intent
            LEFT JOIN \(table) enrolled ON enrolled.op_id = intent.op_id
            WHERE enrolled.op_id IS NULL
            UNION
            SELECT revision_id FROM session_note_resolution_parent
            UNION
            SELECT note.id FROM session_note_op note WHERE EXISTS (
                SELECT 1 FROM session_note_op resolution
                JOIN session_note_resolution_parent parent ON parent.revision_id = resolution.id
                JOIN session_note_outbox pending ON pending.op_id = resolution.id
                WHERE resolution.visit_id = note.visit_id
            )
            UNION
            SELECT op_id FROM practice_sync_received WHERE quarantined = 1
            UNION
            SELECT note.id FROM session_note_op note JOIN blocked ON note.predecessor_id = blocked.id
        )
        """

    static func pending(for binding: PracticeSyncBinding, in db: Database) throws -> [PracticeSyncStoredOperation] {
        try PracticeBookingSync.requireActiveBinding(binding, in: db)
        let conflicts = try PracticeSessionNoteSyncInbox.conflictedVisits(for: binding, in: db)
        let rows = try Row.fetchAll(db, sql: """
            \(blockedHistory)
            SELECT note.id, note.visit_id, enrolled.envelope FROM \(table) enrolled
            JOIN session_note_op note ON enrolled.op_id = note.id
            WHERE note.id NOT IN (SELECT id FROM blocked) AND EXISTS (
                SELECT 1 FROM appointment_op booking
                WHERE booking.appointment_id = note.visit_id AND booking.kind = 'create'
                  AND NOT EXISTS(SELECT 1 FROM appointment_outbox WHERE op_id = booking.id)
                  AND NOT EXISTS(SELECT 1 FROM practice_sync_received WHERE op_id = booking.id AND quarantined = 1)
            )
            ORDER BY note.rowid
            """)
        return try rows.compactMap { row in
            let visit: UUID = try row.decode(forColumn: "visit_id")
            if conflicts.contains(visit) { return nil }
            return try decode(row["envelope"], id: row["id"], for: binding)
        }
    }

    static func acknowledge(_ addresses: [PracticeSyncRecordAddress], for binding: PracticeSyncBinding, in db: Database) throws {
        try PracticeBookingSync.requireActiveBinding(binding, in: db)
        let conflicts = try PracticeSessionNoteSyncInbox.conflictedVisits(for: binding, in: db)
        let blocked = try Set(UUID.fetchAll(db, sql: "\(blockedHistory) SELECT id FROM blocked"))
        for address in addresses {
            guard let id = UUID(uuidString: address.recordName), address == binding.address(for: id)
            else { throw PracticeSyncError.headChanged }
            let row = try Row.fetchOne(db, sql: """
                SELECT note.visit_id, enrolled.envelope FROM \(table) enrolled
                JOIN session_note_op note ON enrolled.op_id = note.id WHERE enrolled.op_id = ?
                """, arguments: [id])
            guard let row else { continue }
            _ = try decode(row["envelope"], id: id, for: binding)
            let visit: UUID = try row.decode(forColumn: "visit_id")
            if !blocked.contains(id), !conflicts.contains(visit) {
                try db.execute(sql: "DELETE FROM session_note_outbox WHERE op_id = ?", arguments: [id])
            }
        }
    }

    private static func decode(_ bytes: Data, id: UUID, for binding: PracticeSyncBinding) throws -> PracticeSyncStoredOperation {
        let entry = try JSONDecoder().decode(PracticeSyncStoredOperation.self, from: bytes)
        guard entry.operation.id == id, entry.operation.recordType == PracticeSessionNoteSyncWire.recordType
        else { throw PracticeSyncImportError.unsupportedPayload }
        try PracticeBookingSync.requireAddress(entry, for: binding)
        return entry
    }
}

extension PracticeStore {
    public func pendingSessionNoteSyncOperations(for binding: PracticeSyncBinding) throws -> [PracticeSyncStoredOperation] {
        try db.read { try PracticeSessionNoteSyncOutbox.pending(for: binding, in: $0) }
    }

    public func acknowledgeSessionNoteSyncOperations(_ addresses: [PracticeSyncRecordAddress],
                                                      for binding: PracticeSyncBinding) throws {
        try db.write { try PracticeSessionNoteSyncOutbox.acknowledge(addresses, for: binding, in: $0) }
    }
}
