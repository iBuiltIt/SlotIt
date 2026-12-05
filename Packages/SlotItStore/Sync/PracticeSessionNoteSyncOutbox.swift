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
        if try PracticePortableVisitReviews.holdsNote(for: visitID, in: db) { throw SessionNoteError.changed }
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

    static func pendingIncludingResolutions(for binding: PracticeSyncBinding, in db: Database) throws -> [PracticeSyncStoredOperation] {
        try PracticeBookingSync.requireActiveBinding(binding, in: db)
        let state = try PracticeBookingSyncEngineState.read(for: binding, in: db)
        guard (state?["replay_block"] as Data?) == nil else { return [] }
        let enrolled = try Dictionary(grouping: deliveryEntries(for: binding, in: db), by: \.visitID)
        let conflicts = try PracticeSessionNoteSyncInbox.conflictedVisits(for: binding, in: db)
        var operations: [PracticeSyncStoredOperation] = []
        for visitID in enrolled.keys.sorted(by: { $0.uuidString < $1.uuidString }) {
            guard let visitEntries = enrolled[visitID], try hasAcknowledgedVisit(visitID, in: db)
            else { continue }
            let history = try PracticeSessionNoteReplayRevision.materialized(for: visitID, in: db)
            let comparableBranch: Set<UUID>?
            if conflicts.contains(visitID) {
                let branch = try comparableOrdinaryBranch(for: visitID, history: history, binding: binding, in: db)
                guard !branch.isEmpty else { continue }
                comparableBranch = branch
            } else {
                comparableBranch = nil
            }
            guard try PracticeSessionNoteReplayRevision.missingParents(in: history).isEmpty
            else { throw PracticeSyncImportError.unsupportedPayload }
            let queued = Dictionary(uniqueKeysWithValues: visitEntries.map { ($0.entry.operation.id, $0.entry) })
            let unavailable = try Set(UUID.fetchAll(db, sql: """
                SELECT note.id FROM session_note_op note WHERE note.visit_id = ? AND (
                    EXISTS(SELECT 1 FROM session_note_outbox WHERE op_id = note.id)
                    OR EXISTS(SELECT 1 FROM practice_sync_received WHERE op_id = note.id AND quarantined)
                )
                """, arguments: [visitID]))
            var available = Set<UUID>()
            for id in try PracticeSessionNoteResolutionRecords.order(history.mapValues(\.parents)) {
                guard let revision = history[id], revision.parents.isSubset(of: available) else { continue }
                if let entry = queued[id] {
                    if let comparableBranch, !comparableBranch.contains(id) { continue }
                    guard try !PracticeBookingSync.isQuarantined(id, in: db) else { continue }
                    operations.append(entry)
                } else if unavailable.contains(id) {
                    continue
                }
                available.insert(id)
            }
        }
        return operations
    }

    private static func comparableOrdinaryBranch(for visitID: UUID, history: [UUID: PracticeSessionNoteReplayRevision],
                                                 binding: PracticeSyncBinding, in db: Database) throws -> Set<UUID> {
        var sources = PracticeSessionNoteConflictReader.Sources()
        let review = try PracticeSessionNoteConflictReader(visitID: visitID, binding: binding).read(in: db, sources: &sources)
        guard case .choices(let choices) = review.status, let visible = review.visibleNote,
              choices.contains(visible),
              choices.contains(where: { sources.staged[$0.revisionID] != nil })
        else { return [] }

        // Publish already-saved alternatives so the other device can review them.
        // The send loop requires each parent to be available, including any earlier choice.
        var branch = Set<UUID>()
        var next: UUID? = visible.revisionID
        while let id = next, let revision = history[id], !revision.isResolution {
            branch.insert(id)
            next = revision.predecessorID
        }
        return branch
    }

    static func acknowledgeExact(_ receipts: [PracticeSyncStoredOperation], for binding: PracticeSyncBinding, in db: Database) throws {
        try PracticeBookingSync.requireActiveBinding(binding, in: db)
        let enrolled = try deliveryEntries(for: binding, in: db)
        let queued = Dictionary(uniqueKeysWithValues: enrolled.map { ($0.entry.operation.id, $0.entry) })
        for receipt in receipts {
            try PracticeBookingSync.requireAddress(receipt, for: binding)
            let id = receipt.operation.id
            guard let entry = queued[id] else { continue }
            guard entry == receipt else { throw PracticeSyncError.operationIdentityCollision }
            if try !PracticeBookingSync.isQuarantined(id, in: db) {
                try db.execute(sql: "DELETE FROM session_note_outbox WHERE op_id = ?", arguments: [id])
            }
        }
    }

    private static func hasAcknowledgedVisit(_ visitID: UUID, in db: Database) throws -> Bool {
        try Bool.fetchOne(db, sql: """
            SELECT EXISTS(
                SELECT 1 FROM appointment_op booking
                JOIN client_revision profile ON profile.client_id = booking.client_id
                WHERE booking.appointment_id = ? AND booking.kind = 'create'
                  AND NOT EXISTS(SELECT 1 FROM appointment_outbox WHERE op_id = booking.id)
                  AND NOT EXISTS(SELECT 1 FROM practice_data_outbox WHERE client_op_id = profile.id)
                  AND NOT EXISTS(SELECT 1 FROM practice_sync_received WHERE op_id IN (booking.id, profile.id) AND quarantined)
            )
            """, arguments: [visitID]) == true
    }

    private static func deliveryEntries(for binding: PracticeSyncBinding, in db: Database) throws
        -> [(visitID: UUID, entry: PracticeSyncStoredOperation)] {
        let rows = try Row.fetchAll(db, sql: """
            SELECT note.id, note.visit_id, edits.envelope AS edit, choices.envelope AS choice
            FROM session_note_outbox intent JOIN session_note_op note ON note.id = intent.op_id
            LEFT JOIN \(table) edits ON edits.op_id = note.id
            LEFT JOIN \(PracticeSessionNoteResolutionRecords.outboxTable) choices ON choices.op_id = note.id
            WHERE edits.op_id IS NOT NULL OR choices.op_id IS NOT NULL
            """)
        return try rows.map { row in
            let id: UUID = try row.decode(forColumn: "id")
            let visitID: UUID = try row.decode(forColumn: "visit_id")
            let edit: Data? = try row.decode(forColumn: "edit")
            let choice: Data? = try row.decode(forColumn: "choice")
            let entry: PracticeSyncStoredOperation
            switch (edit, choice) {
            case (let bytes?, nil): entry = try decode(bytes, id: id, for: binding)
            case (nil, let bytes?): entry = try PracticeSessionNoteResolutionRecords.decode(bytes, id: id, binding: binding)
            default: throw PracticeSyncError.operationIdentityCollision
            }
            let local = try PracticeSessionNoteResolutionRecords.storedEntry(for: id, binding: binding, in: db) ??
                PracticeSessionNoteSyncWire.stored(id, in: db)?.entry(id: id, binding: binding)
            let variants = try PracticeBookingSync.variants(for: id, in: db)
            guard local == entry, variants.contains(entry)
            else { throw PracticeSyncImportError.unsupportedPayload }
            return (visitID, entry)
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

    public func pendingSessionNoteSyncOperationsIncludingResolutions(for binding: PracticeSyncBinding) throws -> [PracticeSyncStoredOperation] {
        try db.read { try PracticeSessionNoteSyncOutbox.pendingIncludingResolutions(for: binding, in: $0) }
    }

    public func acknowledgeExactSessionNoteSyncOperations(_ receipts: [PracticeSyncStoredOperation],
                                                          for binding: PracticeSyncBinding) throws {
        try db.write { try PracticeSessionNoteSyncOutbox.acknowledgeExact(receipts, for: binding, in: $0) }
    }
}
