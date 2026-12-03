import Foundation
import GRDB
import SlotItDomain

enum PracticeBookingSync {
    static let migration = "practice-booking-sync"

    static func migrate(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE practice_sync_booking_outbox (
                op_id TEXT PRIMARY KEY NOT NULL REFERENCES appointment_outbox(op_id) ON DELETE CASCADE,
                envelope BLOB NOT NULL
            );
            CREATE TABLE practice_sync_received (
                op_id TEXT NOT NULL,
                envelope BLOB NOT NULL,
                quarantined INTEGER NOT NULL CHECK(quarantined IN (0, 1)),
                PRIMARY KEY (op_id, envelope)
            );
            CREATE TABLE practice_sync_engine (
                id INTEGER PRIMARY KEY CHECK(id = 1),
                binding BLOB NOT NULL,
                checkpoint BLOB,
                write_fence BLOB,
                restore_pending INTEGER NOT NULL DEFAULT 0 CHECK(restore_pending IN (0, 1))
            );
            """)
        let outboxes = try String.fetchAll(db, sql: """
            SELECT name FROM sqlite_master WHERE type = 'table' AND name GLOB '*_outbox' AND name NOT GLOB 'practice_sync_*'
            """)
        for table in outboxes {
            let quotedTable = table.replacingOccurrences(of: "\"", with: "\"\"")
            try db.execute(sql: """
                CREATE TRIGGER "sync_restore_pause_\(quotedTable)" BEFORE INSERT ON "\(quotedTable)"
                WHEN (SELECT restore_pending FROM practice_sync_engine WHERE id = 1) = 1
                BEGIN
                    SELECT RAISE(ABORT, 'SlotIt is waiting for the restored practice.');
                END;
                """)
        }
    }

    static func requireBinding(_ binding: PracticeSyncBinding, in db: Database) throws {
        guard try PracticeSyncLocalStore.acceptedBinding(for: binding.account, in: db) == binding
        else { throw PracticeSyncError.headChanged }
    }

    static func requireActiveBinding(_ binding: PracticeSyncBinding, in db: Database) throws {
        try requireBinding(binding, in: db)
        guard try !areWritesPaused(in: db) else { throw PracticeSyncError.headChanged }
    }

    static func areWritesPaused(in db: Database) throws -> Bool {
        try PracticeInitiatingReplacementHoldRecords.isHeld(in: db)
            || Bool.fetchOne(db, sql: "SELECT restore_pending FROM practice_sync_engine WHERE id = 1") == true
    }

    static func enqueue(_ operation: BookingOperation, in db: Database) throws {
        guard operation.group == nil,
              let data = try Data.fetchOne(db, sql: "SELECT state FROM practice_sync_state WHERE id = 1"),
              let binding = try JSONDecoder().decode(PracticeSyncInitializationState.self, from: data).acceptedBinding
        else { return }
        try requireBinding(binding, in: db)
        let entry = try PracticeBookingSyncWire.entry(for: operation, binding: binding)
        let dataToSend = try encode(entry)
        try db.execute(sql: "INSERT INTO practice_sync_booking_outbox VALUES (?, ?)", arguments: [operation.id, dataToSend])
        try remember(entry, asQuarantined: false, in: db)
    }

    // A witnessed move and its pending descendants stay in the ordinary
    // outbox until their recorded attendance can reach this generation.
    private static let heldAttendanceWitnessBranches = """
        attendance_witness_moves(id) AS (
            SELECT context.booking_op_id FROM \(AttendanceMoveRecords.contextTable) context
            JOIN appointment_outbox pending_move ON pending_move.op_id = context.booking_op_id
            WHERE json_array_length(CAST(context.outcome_heads AS TEXT)) > 0
        ),
        attendance_witness_branch(id) AS (
            SELECT id FROM attendance_witness_moves
            UNION
            SELECT relation.child_id FROM appointment_parent relation
            JOIN attendance_witness_branch parent ON relation.parent_id = parent.id
        )
        """

    static func localHeldAttendanceMoveCount(for binding: PracticeSyncBinding, in db: Database) throws -> Int {
        let state = try PracticeBookingSyncEngineState.read(for: binding, in: db)
        guard (state?["replay_block"] as Data?) == nil, try !areWritesPaused(in: db) else { return 0 }
        let envelopes = try Data.fetchAll(db, sql: """
            WITH RECURSIVE \(heldAttendanceWitnessBranches)
            SELECT pending.envelope FROM practice_sync_booking_outbox pending
            JOIN attendance_witness_moves move ON pending.op_id = move.id
            """)
        for bytes in envelopes { try requireAddress(decode(bytes), for: binding) }
        return envelopes.count
    }

    static func pending(for binding: PracticeSyncBinding, in db: Database) throws -> [PracticeSyncStoredOperation] {
        try requireBinding(binding, in: db)
        guard try !PracticeInitiatingReplacementHoldRecords.isHeld(in: db) else { return [] }
        let data = try Data.fetchAll(db, sql: """
            WITH RECURSIVE \(heldAttendanceWitnessBranches), quarantined(id) AS (
                SELECT op_id FROM practice_sync_received WHERE quarantined
                UNION
                SELECT relation.child_id FROM appointment_parent relation JOIN quarantined ON relation.parent_id = quarantined.id
            )
            SELECT pending.envelope
            FROM practice_sync_booking_outbox pending JOIN appointment_op visit ON pending.op_id = visit.id
            WHERE pending.op_id NOT IN (SELECT id FROM quarantined)
              AND pending.op_id NOT IN (SELECT id FROM attendance_witness_branch) AND NOT EXISTS (
                SELECT 1 FROM appointment_parent relation
                JOIN appointment_outbox unsent_parent ON unsent_parent.op_id = relation.parent_id
                LEFT JOIN practice_sync_booking_outbox available ON available.op_id = relation.parent_id
                WHERE relation.child_id = visit.id AND available.op_id IS NULL
            ) AND NOT EXISTS (
                SELECT 1 FROM client_profile_op profile JOIN practice_data_outbox pending_profile ON pending_profile.client_op_id = profile.id
                WHERE profile.client_id = visit.client_id AND profile.predecessor_id IS NULL
            ) AND NOT EXISTS (
                SELECT 1 FROM personal_standing_slot_outbox pending_slot WHERE pending_slot.standing_id = visit.standing_id
            )
            ORDER BY visit.created_at, visit.id
            """)
        return try data.map { data in
            let entry = try decode(data)
            try requireAddress(entry, for: binding)
            return entry
        }
    }

    static func acknowledge(_ addresses: [PracticeSyncRecordAddress], for binding: PracticeSyncBinding, in db: Database) throws {
        try requireActiveBinding(binding, in: db)
        for address in addresses {
            guard let id = UUID(uuidString: address.recordName), binding.address(for: id) == address
            else { throw PracticeSyncError.headChanged }
            guard let stored = try pendingEntry(id, in: db)
            else { continue }
            guard stored.address == address else { throw PracticeSyncError.headChanged }
            if try !isQuarantined(id, in: db) {
                try db.execute(sql: "DELETE FROM appointment_outbox WHERE op_id = ?", arguments: [id])
            }
        }
    }

    static func pendingEntry(_ id: UUID, in db: Database) throws -> PracticeSyncStoredOperation? {
        try Data.fetchOne(db, sql: "SELECT envelope FROM practice_sync_booking_outbox WHERE op_id = ?", arguments: [id])
            .map(decode)
    }

    static func variants(for id: UUID, in db: Database) throws -> [PracticeSyncStoredOperation] {
        try Data.fetchAll(db, sql: "SELECT envelope FROM practice_sync_received WHERE op_id = ?", arguments: [id]).map(decode)
    }

    static func quarantine(_ local: PracticeSyncStoredOperation, and remote: PracticeSyncStoredOperation,
                           for binding: PracticeSyncBinding, in db: Database) throws {
        try requireAddress(local, for: binding)
        try requireAddress(remote, for: binding, allowBaseline: true)
        guard local.address == remote.address else { throw PracticeSyncError.headChanged }
        guard local.operation != remote.operation else { return }
        try remember(local, asQuarantined: true, in: db)
        try remember(remote, asQuarantined: true, in: db)
        try db.execute(sql: "UPDATE practice_sync_received SET quarantined = 1 WHERE op_id = ?", arguments: [local.operation.id])
    }

    static func requireAddress(_ entry: PracticeSyncStoredOperation, for binding: PracticeSyncBinding,
                               allowBaseline: Bool = false) throws {
        guard (allowBaseline || !entry.isBaseline), entry.address == binding.address(for: entry.operation.id)
        else { throw PracticeSyncError.headChanged }
    }

    static func remember(_ entry: PracticeSyncStoredOperation, asQuarantined: Bool, in db: Database) throws {
        try db.execute(sql: """
            INSERT INTO practice_sync_received VALUES (?, ?, ?) ON CONFLICT (op_id, envelope) DO NOTHING
            """, arguments: [entry.operation.id, try encode(entry), asQuarantined])
    }

    static func isQuarantined(_ id: UUID, in db: Database) throws -> Bool {
        try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM practice_sync_received WHERE op_id = ? AND quarantined)",
                          arguments: [id]) ?? false
    }

    static func hasReadyBooking(for visit: UUID, in db: Database) throws -> Bool {
        try Bool.fetchOne(db, sql: """
            SELECT EXISTS(
                SELECT 1 FROM appointment_op booking
                JOIN client_revision profile ON profile.client_id = booking.client_id
                WHERE booking.appointment_id = ? AND booking.kind = 'create'
                  AND NOT EXISTS(SELECT 1 FROM practice_sync_received WHERE op_id IN (booking.id, profile.id) AND quarantined = 1)
            )
            """, arguments: [visit]) == true
    }

    static func heldOperations(in db: Database) throws -> [BookingOperation] {
        let data = try Data.fetchAll(db, sql: "SELECT envelope FROM practice_sync_received WHERE quarantined")
        return try data.map(decode).compactMap { try? PracticeBookingSyncWire.booking($0) }
    }

    static func stagedOperations(for binding: PracticeSyncBinding, in db: Database) throws -> [BookingOperation] {
        let envelopes = try Data.fetchAll(db, sql: """
            SELECT envelope FROM practice_sync_received received
            WHERE quarantined = 0
              AND json_extract(CAST(envelope AS TEXT), '$.operation.recordType') = ?
              AND NOT EXISTS(SELECT 1 FROM appointment_op visit WHERE visit.id = received.op_id)
            ORDER BY op_id
            """, arguments: [PracticeBookingSyncWire.recordType])
        return try envelopes.map { data in
            let entry = try decode(data)
            try requireAddress(entry, for: binding)
            return try PracticeBookingSyncWire.booking(entry)
        }
    }

    static func readyOperations(_ candidates: [BookingOperation], after materialized: [BookingOperation],
                                in db: Database) throws -> [BookingOperation] {
        var remaining = try candidates.filter { try hasAttendanceWitnesses(for: $0, in: db) }
        guard !remaining.isEmpty else { return [] }
        // A descendant can arrive before the blocked move itself. Keep
        // missing booking ancestors in the journal as well, rather than
        // writing a dangling relation into the portable history.
        var available = Set(materialized.map(\.id))
        var result: [BookingOperation] = []
        while !remaining.isEmpty {
            let ready = remaining.filter { $0.predecessors.isSubset(of: available) }
            guard !ready.isEmpty else { break }
            let ids = Set(ready.map(\.id))
            result.append(contentsOf: ready)
            available.formUnion(ids)
            remaining.removeAll { ids.contains($0.id) }
        }
        return result
    }

    private static func hasAttendanceWitnesses(for operation: BookingOperation, in db: Database) throws -> Bool {
        guard let heads = operation.observedOutcomeHeads else { return true }
        return try heads.allSatisfy { id in
            guard try !isQuarantined(id, in: db), let entry = try PracticeLedgerSyncWire.stored(id, in: db)?.entry,
                  entry.clientID == operation.clientID, case .outcome(let outcome) = entry.fact else { return false }
            return outcome.appointmentID == operation.appointmentID
        }
    }

    private static func encode(_ entry: PracticeSyncStoredOperation) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(entry)
    }

    private static func decode(_ data: Data) throws -> PracticeSyncStoredOperation {
        try JSONDecoder().decode(PracticeSyncStoredOperation.self, from: data)
    }
}

extension PracticeStore {
    package func localHeldAttendanceMoveCount(for binding: PracticeSyncBinding) throws -> Int {
        try db.read { try PracticeBookingSync.localHeldAttendanceMoveCount(for: binding, in: $0) }
    }

    public func pendingBookingSyncOperations(for binding: PracticeSyncBinding) throws -> [PracticeSyncStoredOperation] {
        try db.read { try PracticeBookingSync.pending(for: binding, in: $0) }
    }

    public func acknowledgeBookingSyncOperations(_ addresses: [PracticeSyncRecordAddress], for binding: PracticeSyncBinding) throws {
        try db.write { try PracticeBookingSync.acknowledge(addresses, for: binding, in: $0) }
    }

    public func applyReceivedBookingSyncOperations(_ operations: [PracticeSyncStoredOperation], for binding: PracticeSyncBinding) throws {
        try db.write { try applyReceivedBookingSyncOperations(operations, for: binding, in: $0) }
    }

    func applyReceivedBookingSyncOperations(_ operations: [PracticeSyncStoredOperation], for binding: PracticeSyncBinding,
                                            in db: Database) throws {
        try PracticeBookingSync.requireActiveBinding(binding, in: db)
        let confirmed = try rememberReceivedBookingSyncOperations(operations, for: binding, in: db)
        try applyStagedBookingSyncOperations(for: binding, deferringUnreadyClients: false, in: db)
        // An exact fetch can confirm a save even if its original acknowledgment was lost.
        try PracticeBookingSync.acknowledge(confirmed, for: binding, in: db)
    }

    func applyStagedBookingSyncOperations(for binding: PracticeSyncBinding, deferringUnreadyClients: Bool = true,
                                          in db: Database) throws {
        let staged = try PracticeBookingSync.stagedOperations(for: binding, in: db)
        if !staged.isEmpty {
            try replayBookingOperations(staged, deferringUnreadyClients: deferringUnreadyClients,
                                        deferringUnreadySyncDependencies: true, in: db)
        }
    }

    func rememberReceivedBookingSyncOperations(_ operations: [PracticeSyncStoredOperation], for binding: PracticeSyncBinding,
                                               in db: Database) throws -> [PracticeSyncRecordAddress] {
        guard !operations.isEmpty else { return [] }
        let existing = try BookingRecords.operations(in: db)
        let stored = Dictionary(uniqueKeysWithValues: existing.map { ($0.id, $0) })
        var confirmed: [PracticeSyncRecordAddress] = []
        for operation in operations {
            try PracticeBookingSync.requireAddress(operation, for: binding)
            guard operation.operation.recordType == PracticeBookingSyncWire.recordType else {
                throw PracticeSyncImportError.unsupportedStream(operation.operation.recordType)
            }
            let variants = try PracticeBookingSync.variants(for: operation.operation.id, in: db)
            if variants.contains(operation) {
                if try PracticeBookingSync.pendingEntry(operation.operation.id, in: db) == operation {
                    confirmed.append(operation.address)
                }
                continue
            }
            if let conflict = variants.first {
                try PracticeBookingSync.quarantine(conflict, and: operation, for: binding, in: db)
            } else if let storedOperation = stored[operation.operation.id] {
                let known = try PracticeBookingSyncWire.entry(for: storedOperation, binding: binding)
                if known == operation { try PracticeBookingSync.remember(operation, asQuarantined: false, in: db) }
                else { try PracticeBookingSync.quarantine(known, and: operation, for: binding, in: db) }
            } else {
                _ = try PracticeBookingSyncWire.booking(operation)
                try PracticeBookingSync.remember(operation, asQuarantined: false, in: db)
            }
        }
        return confirmed
    }

    public func quarantineBookingSyncCollision(local: PracticeSyncStoredOperation, remote: PracticeSyncStoredOperation,
                                               for binding: PracticeSyncBinding) throws {
        try db.write { db in
            try PracticeBookingSync.requireActiveBinding(binding, in: db)
            guard local.address == remote.address else { throw PracticeSyncError.headChanged }
            let id = local.operation.id
            let exactLocal = try PracticeBookingSync.variants(for: id, in: db).contains(local) ||
                (local.operation.recordType == PracticeRecurringAttendeeWire.stopType &&
                 PracticeRecurringAttendeeOutbox.enrolled(id, for: binding, in: db) == local)
            guard exactLocal else { throw PracticeSyncError.headChanged }
            try PracticeBookingSync.quarantine(local, and: remote, for: binding, in: db)
        }
    }

    public func bookingSyncCollisionCount(for binding: PracticeSyncBinding) throws -> Int {
        try db.read { db in
            try PracticeBookingSync.requireBinding(binding, in: db)
            return try Int.fetchOne(db, sql: "SELECT COUNT(DISTINCT op_id) FROM practice_sync_received WHERE quarantined") ?? 0
        }
    }
}
