import Foundation
import GRDB

enum PracticeProfileSyncOutbox {
    static let migration = "practice-profile-sync-outbox"

    static func migrate(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE practice_sync_profile_outbox (
                op_id TEXT PRIMARY KEY NOT NULL REFERENCES practice_data_outbox(client_op_id) ON DELETE CASCADE,
                envelope BLOB NOT NULL
            );
            """)
    }

    /// The caller has already saved the revision and its local outbox intent in
    /// this transaction. Only an already accepted generation can enroll it.
    static func enroll(_ id: UUID, in db: Database) throws {
        guard let data = try Data.fetchOne(db, sql: "SELECT state FROM practice_sync_state WHERE id = 1"),
              let binding = try JSONDecoder().decode(PracticeSyncInitializationState.self, from: data).acceptedBinding
        else { return }
        try PracticeBookingSync.requireActiveBinding(binding, in: db)
        guard let wire = try PracticeProfileSyncWire.storedRevision(id, in: db)
        else { throw PracticeSyncImportError.unsupportedPayload }
        let entry = try wire.entry(id: id, binding: binding)
        guard try PracticeBookingSync.variants(for: id, in: db).isEmpty else { throw PracticeSyncError.operationIdentityCollision }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        try db.execute(sql: "INSERT INTO practice_sync_profile_outbox VALUES (?, ?)", arguments: [id, try encoder.encode(entry)])
        try PracticeBookingSync.remember(entry, asQuarantined: false, in: db)
    }

    private static let blockedHistory = """
        WITH RECURSIVE ancestry(child_id, parent_id) AS (
            SELECT id, predecessor_id FROM client_profile_op WHERE predecessor_id IS NOT NULL
            UNION ALL
            SELECT revision_id, parent_id FROM client_profile_parent
        ), blocked(id) AS (
            SELECT intent.client_op_id FROM practice_data_outbox intent
            LEFT JOIN practice_sync_profile_outbox enrolled ON enrolled.op_id = intent.client_op_id
            WHERE intent.client_op_id IS NOT NULL AND enrolled.op_id IS NULL
            UNION
            SELECT op_id FROM practice_sync_received WHERE quarantined = 1
            UNION
            SELECT ancestry.child_id FROM ancestry JOIN blocked ON ancestry.parent_id = blocked.id
        )
        """

    static func pending(for binding: PracticeSyncBinding, in db: Database) throws -> [PracticeSyncStoredOperation] {
        try PracticeBookingSync.requireActiveBinding(binding, in: db)
        let rows = try Row.fetchAll(db, sql: """
            \(blockedHistory)
            SELECT enrolled.op_id, enrolled.envelope FROM practice_sync_profile_outbox enrolled
            JOIN client_profile_op profile ON profile.id = enrolled.op_id
            WHERE enrolled.op_id NOT IN (SELECT id FROM blocked)
            ORDER BY profile.sequence
            """)
        return try rows.map { row in
            let id: UUID = row["op_id"]
            let entry = try decode(row["envelope"], for: id)
            try PracticeBookingSync.requireAddress(entry, for: binding)
            return entry
        }
    }

    static func entry(for id: UUID, in db: Database) throws -> PracticeSyncStoredOperation? {
        try Data.fetchOne(db, sql: "SELECT envelope FROM practice_sync_profile_outbox WHERE op_id = ?",
                          arguments: [id]).map { try decode($0, for: id) }
    }

    static func acknowledge(_ addresses: [PracticeSyncRecordAddress], for binding: PracticeSyncBinding, in db: Database) throws {
        try PracticeBookingSync.requireActiveBinding(binding, in: db)
        let blocked = try Set(UUID.fetchAll(db, sql: "\(blockedHistory) SELECT id FROM blocked"))
        for address in addresses {
            guard let id = UUID(uuidString: address.recordName), address == binding.address(for: id)
            else { throw PracticeSyncError.headChanged }
            guard let entry = try entry(for: id, in: db) else { continue }
            guard entry.address == address else { throw PracticeSyncError.headChanged }
            if !blocked.contains(id) {
                try db.execute(sql: "DELETE FROM practice_data_outbox WHERE client_op_id = ?", arguments: [id])
            }
        }
    }

    private static func decode(_ data: Data, for id: UUID) throws -> PracticeSyncStoredOperation {
        let entry = try JSONDecoder().decode(PracticeSyncStoredOperation.self, from: data)
        guard entry.operation.recordType == PracticeProfileSyncWire.recordType, entry.operation.id == id, !entry.isBaseline
        else { throw PracticeSyncImportError.unsupportedPayload }
        return entry
    }
}

extension PracticeStore {
    /// Exact locally enrolled profile records. The development trial selects
    /// its enabled streams separately from this durable storage API.
    public func pendingProfileSyncOperations(for binding: PracticeSyncBinding) throws -> [PracticeSyncStoredOperation] {
        try db.read { try PracticeProfileSyncOutbox.pending(for: binding, in: $0) }
    }

    public func acknowledgeProfileSyncOperations(_ addresses: [PracticeSyncRecordAddress], for binding: PracticeSyncBinding) throws {
        try db.write { try PracticeProfileSyncOutbox.acknowledge(addresses, for: binding, in: $0) }
    }

    public func quarantineProfileSyncCollision(local: PracticeSyncStoredOperation, remote: PracticeSyncStoredOperation,
                                               for binding: PracticeSyncBinding) throws {
        try db.write { db in
            try PracticeBookingSync.requireActiveBinding(binding, in: db)
            guard local.operation.recordType == PracticeProfileSyncWire.recordType,
                  local.address == remote.address,
                  try PracticeBookingSync.variants(for: local.operation.id, in: db).contains(local)
            else { throw PracticeSyncError.headChanged }
            try PracticeBookingSync.quarantine(local, and: remote, for: binding, in: db)
        }
    }
}
