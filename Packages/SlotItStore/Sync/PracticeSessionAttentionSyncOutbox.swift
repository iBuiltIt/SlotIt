import Foundation
import GRDB
import SlotItDomain

enum PracticeSessionAttentionSyncOutbox {
    static let table = "practice_sync_attention_outbox"
    static let migration = "practice-session-attention-sync-outbox"

    static func migrate(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE \(table) (
                op_id TEXT PRIMARY KEY NOT NULL REFERENCES session_attention_outbox(op_id) ON DELETE CASCADE,
                envelope BLOB NOT NULL
            );
            """)
    }

    static func prepareLocalEdit(key: SessionAttention.Key, zone: TimeZone, in db: Database) throws -> PracticeSyncBinding? {
        if try PracticePortableVisitReviews.holdsReminder(key, zone: zone, in: db) { throw SessionAttentionError.issueChanged }
        guard let data = try Data.fetchOne(db, sql: "SELECT state FROM practice_sync_state WHERE id = 1"),
              let binding = try JSONDecoder().decode(PracticeSyncInitializationState.self, from: data).acceptedBinding
        else { return nil }
        try PracticeBookingSync.requireActiveBinding(binding, in: db)
        guard try !PracticeSessionAttentionSyncInbox.conflictedKeys(for: binding, zone: zone, in: db).contains(key)
        else { throw SessionAttentionError.issueChanged }
        return binding
    }

    static func enroll(_ wire: PracticeSessionAttentionSyncWire, id: UUID, binding: PracticeSyncBinding, in db: Database) throws {
        let entry = try wire.entry(id: id, binding: binding)
        guard try PracticeBookingSync.variants(for: id, in: db).isEmpty else { throw PracticeSyncError.operationIdentityCollision }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        try db.execute(sql: "INSERT INTO \(table) VALUES (?, ?)", arguments: [id, try encoder.encode(entry)])
        try PracticeBookingSync.remember(entry, asQuarantined: false, in: db)
    }

    private static let blockedHistory = """
        WITH RECURSIVE blocked(id) AS (
            SELECT intent.op_id FROM session_attention_outbox intent
            LEFT JOIN \(table) enrolled ON enrolled.op_id = intent.op_id
            WHERE enrolled.op_id IS NULL
            UNION
            SELECT op_id FROM practice_sync_received WHERE quarantined = 1
            UNION
            SELECT marker.id FROM session_attention_op marker JOIN blocked ON marker.predecessor_id = blocked.id
        )
        """

    static func pending(for binding: PracticeSyncBinding, ordinaryDelivery: Bool = false,
                        in store: PracticeStore, db: Database) throws -> [PracticeSyncStoredOperation] {
        try PracticeBookingSync.requireActiveBinding(binding, in: db)
        if ordinaryDelivery {
            let state = try PracticeBookingSyncEngineState.read(for: binding, in: db)
            guard (state?["replay_block"] as Data?) == nil else { return [] }
        }
        let conflicts = try PracticeSessionAttentionSyncInbox.conflictedKeys(for: binding, zone: store.timeZone, in: db)
        let reviewable = ordinaryDelivery
            ? try PracticeSessionAttentionSyncInbox.reviewableKeys(for: binding, zone: store.timeZone, in: db) : []
        let rows = try Row.fetchAll(db, sql: """
            \(blockedHistory)
            SELECT marker.id, enrolled.envelope FROM \(table) enrolled
            JOIN session_attention_op marker ON enrolled.op_id = marker.id
            WHERE marker.id NOT IN (SELECT id FROM blocked)
            ORDER BY marker.rowid
            """)
        return try rows.compactMap { row in
            let (entry, key) = try decode(row, for: binding, zone: store.timeZone)
            if conflicts.contains(key), !reviewable.contains(key) { return nil }
            let dependencies = try PracticeSessionAttentionSyncDependencies(key, zone: store.timeZone)
            guard try dependencies.isReady(in: store, forSend: true, db: db) else { return nil }
            if ordinaryDelivery {
                guard try dependencies.hasOrdinaryDeliveryEvidence(for: binding, in: store, db: db) else { return nil }
                try requireExactEnrollment(entry, for: binding, in: db)
            }
            return entry
        }
    }

    static func acknowledge(_ addresses: [PracticeSyncRecordAddress], for binding: PracticeSyncBinding,
                            zone: TimeZone, in db: Database) throws {
        try PracticeBookingSync.requireActiveBinding(binding, in: db)
        let conflicts = try PracticeSessionAttentionSyncInbox.conflictedKeys(for: binding, zone: zone, in: db)
        let blocked = try Set(UUID.fetchAll(db, sql: "\(blockedHistory) SELECT id FROM blocked"))
        for address in addresses {
            guard let id = UUID(uuidString: address.recordName), address == binding.address(for: id)
            else { throw PracticeSyncError.headChanged }
            guard let row = try Row.fetchOne(db, sql: "SELECT op_id AS id, envelope FROM \(table) WHERE op_id = ?",
                                             arguments: [id])
            else { continue }
            let (_, key) = try decode(row, for: binding, zone: zone)
            if !blocked.contains(id), !conflicts.contains(key) {
                try db.execute(sql: "DELETE FROM session_attention_outbox WHERE op_id = ?", arguments: [id])
            }
        }
    }

    static func acknowledgeExact(_ receipts: [PracticeSyncStoredOperation], for binding: PracticeSyncBinding,
                                 in store: PracticeStore, db: Database) throws {
        try PracticeBookingSync.requireActiveBinding(binding, in: db)
        let eligible = try Set(pending(for: binding, ordinaryDelivery: true, in: store, db: db).map(\.operation.id))
        for receipt in receipts {
            try PracticeBookingSync.requireAddress(receipt, for: binding)
            guard receipt.operation.recordType == PracticeSessionAttentionSyncWire.recordType else {
                throw PracticeSyncImportError.unsupportedStream(receipt.operation.recordType)
            }
            let id = receipt.operation.id
            guard let row = try Row.fetchOne(db, sql: "SELECT op_id AS id, envelope FROM \(table) WHERE op_id = ?",
                                             arguments: [id]) else { continue }
            let (entry, _) = try decode(row, for: binding, zone: store.timeZone)
            guard entry == receipt else { throw PracticeSyncError.operationIdentityCollision }
            try requireExactEnrollment(entry, for: binding, in: db)
            if eligible.contains(id) {
                try db.execute(sql: "DELETE FROM session_attention_outbox WHERE op_id = ?", arguments: [id])
            }
        }
    }

    private static func requireExactEnrollment(_ entry: PracticeSyncStoredOperation, for binding: PracticeSyncBinding,
                                               in db: Database) throws {
        let id = entry.operation.id
        guard let marker = try PracticeSessionAttentionSyncWire.stored(id, in: db),
              try marker.entry(id: id, binding: binding) == entry,
              try PracticeBookingSync.variants(for: id, in: db).contains(entry)
        else { throw PracticeSyncImportError.unsupportedPayload }
    }

    private static func decode(_ row: Row, for binding: PracticeSyncBinding, zone: TimeZone) throws
        -> (PracticeSyncStoredOperation, SessionAttention.Key) {
        let bytes: Data = try row.decode(forColumn: "envelope")
        let id: UUID = try row.decode(forColumn: "id")
        let entry = try JSONDecoder().decode(PracticeSyncStoredOperation.self, from: bytes)
        guard entry.operation.id == id else { throw PracticeSyncImportError.unsupportedPayload }
        try PracticeBookingSync.requireAddress(entry, for: binding)
        let wire = try PracticeSessionAttentionSyncWire.decode(entry, zone: zone)
        return try (entry, wire.key)
    }
}

extension PracticeStore {
    public func pendingSessionAttentionSyncOperations(for binding: PracticeSyncBinding) throws -> [PracticeSyncStoredOperation] {
        try db.read { try PracticeSessionAttentionSyncOutbox.pending(for: binding, in: self, db: $0) }
    }

    public func acknowledgeSessionAttentionSyncOperations(_ addresses: [PracticeSyncRecordAddress],
                                                           for binding: PracticeSyncBinding) throws {
        try db.write { try PracticeSessionAttentionSyncOutbox.acknowledge(addresses, for: binding, zone: timeZone, in: $0) }
    }

    /// The booked solo subset whose dependencies the ordinary receiver can obtain.
    public func pendingOrdinarySessionAttentionSyncOperations(for binding: PracticeSyncBinding) throws -> [PracticeSyncStoredOperation] {
        try db.read { try PracticeSessionAttentionSyncOutbox.pending(for: binding, ordinaryDelivery: true, in: self, db: $0) }
    }

    public func acknowledgeExactOrdinarySessionAttentionSyncOperations(_ receipts: [PracticeSyncStoredOperation],
                                                                       for binding: PracticeSyncBinding) throws {
        try db.write { try PracticeSessionAttentionSyncOutbox.acknowledgeExact(receipts, for: binding, in: self, db: $0) }
    }
}
