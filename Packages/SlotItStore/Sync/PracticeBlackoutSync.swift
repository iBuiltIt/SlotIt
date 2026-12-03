import Foundation
import GRDB

enum PracticeBlackoutSync {
    static let table = "practice_sync_blackout_outbox"
    static let migration = "practice-dated-blackout-sync-outbox"

    static func migrate(_ db: Database) throws {
        // Deferred GRDB foreign-key checks keep trainer_block_outbox and its
        // triggers in place. Reference the final table name directly because
        // SQLite can leave foreign-key names unchanged during a rename.
        try db.execute(sql: """
            CREATE TABLE trainer_block_next (
                id TEXT PRIMARY KEY NOT NULL,
                civil_date TEXT,
                start_minute INTEGER,
                end_minute INTEGER,
                withdraws_id TEXT REFERENCES trainer_block_op(id),
                details BLOB,
                CHECK (
                    (withdraws_id IS NULL AND civil_date IS NOT NULL
                        AND start_minute IS NOT NULL AND end_minute IS NOT NULL)
                    OR (withdraws_id IS NOT NULL AND civil_date IS NULL
                        AND start_minute IS NULL AND end_minute IS NULL)
                )
            );
            INSERT INTO trainer_block_next (id, civil_date, start_minute, end_minute, withdraws_id, details)
                SELECT id, civil_date, start_minute, end_minute, withdraws_id, details FROM trainer_block_op;
            DROP TABLE trainer_block_op;
            ALTER TABLE trainer_block_next RENAME TO trainer_block_op;
            CREATE INDEX trainer_block_withdraws ON trainer_block_op (withdraws_id);
            CREATE TABLE \(table) (
                op_id TEXT PRIMARY KEY NOT NULL REFERENCES trainer_block_outbox(op_id) ON DELETE CASCADE,
                envelope BLOB NOT NULL
            );
            """)
    }

    static func enroll(_ operation: TrainerBlockRecords.Operation, id: UUID, in db: Database) throws {
        guard let data = try Data.fetchOne(db, sql: "SELECT state FROM practice_sync_state WHERE id = 1"),
              let binding = try JSONDecoder().decode(PracticeSyncInitializationState.self, from: data).acceptedBinding
        else { return }
        try PracticeBookingSync.requireActiveBinding(binding, in: db)
        guard try PracticeBookingSync.variants(for: id, in: db).isEmpty else { throw PracticeSyncError.operationIdentityCollision }
        let entry = try PracticeBlackoutSyncWire.entry(operation, id: id, binding: binding)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        try db.execute(sql: "INSERT INTO \(table) VALUES (?, ?)", arguments: [id, try encoder.encode(entry)])
        try PracticeBookingSync.remember(entry, asQuarantined: false, in: db)
    }

    static func pending(for binding: PracticeSyncBinding, zone: TimeZone, in db: Database) throws -> [PracticeSyncStoredOperation] {
        try PracticeBookingSync.requireActiveBinding(binding, in: db)
        let rows = try Row.fetchAll(db, sql: """
            SELECT pending.op_id, pending.envelope
            FROM \(table) pending JOIN trainer_block_op operation ON operation.id = pending.op_id
            WHERE NOT EXISTS (
                SELECT 1 FROM trainer_block_op removal JOIN trainer_block_outbox raw ON raw.op_id = removal.id
                WHERE removal.withdraws_id = operation.id
                  AND NOT EXISTS(SELECT 1 FROM \(table) enrolled WHERE enrolled.op_id = removal.id)
            )
            ORDER BY operation.withdraws_id IS NOT NULL, operation.id
            """)
        return try rows.compactMap { row in
            let entry = try decodeEnvelope(row, for: binding)
            let operation = try PracticeBlackoutSyncWire.decode(entry, zone: zone)
            guard try !PracticeBookingSync.isQuarantined(entry.operation.id, in: db) else { return nil }
            if case .withdraw(let target) = operation,
               try !targetIsReady(target, forSend: true, zone: zone, in: db) { return nil }
            return entry
        }
    }

    static func acknowledge(_ addresses: [PracticeSyncRecordAddress], for binding: PracticeSyncBinding, zone: TimeZone,
                            in db: Database) throws {
        let pending = try Set(pending(for: binding, zone: zone, in: db).map(\.address))
        for address in addresses {
            guard let id = UUID(uuidString: address.recordName), address == binding.address(for: id)
            else { throw PracticeSyncError.headChanged }
            if pending.contains(address) {
                try db.execute(sql: "DELETE FROM trainer_block_outbox WHERE op_id = ?", arguments: [id])
            }
        }
    }

    static func acknowledgeExact(_ receipts: [PracticeSyncStoredOperation], for binding: PracticeSyncBinding, zone: TimeZone,
                                 in db: Database) throws {
        try PracticeBookingSync.requireActiveBinding(binding, in: db)
        for receipt in receipts {
            try PracticeBookingSync.requireAddress(receipt, for: binding)
            let id = receipt.operation.id
            guard let row = try Row.fetchOne(db, sql: "SELECT op_id, envelope FROM \(table) WHERE op_id = ?", arguments: [id])
            else { continue }
            guard try decodeEnvelope(row, for: binding) == receipt else { throw PracticeSyncError.operationIdentityCollision }
        }
        try acknowledge(receipts.map(\.address), for: binding, zone: zone, in: db)
    }

    static func remember(_ entries: [PracticeSyncStoredOperation], for binding: PracticeSyncBinding, zone: TimeZone,
                         in db: Database) throws {
        for entry in entries {
            try PracticeBookingSync.requireAddress(entry, for: binding)
            _ = try PracticeBlackoutSyncWire.decode(entry, zone: zone)
            let id = entry.operation.id
            guard id != binding.practiceID else { throw PracticeSyncError.operationIdentityCollision }
            let variants = try PracticeBookingSync.variants(for: id, in: db)
            if variants.contains(entry) { continue }
            if let rival = variants.first {
                try PracticeBookingSync.quarantine(entry, and: rival, for: binding, in: db)
                continue
            }
            if let stored = try TrainerBlockRecords.storedOperation(id, zone: zone, in: db) {
                let previous = try PracticeBlackoutSyncWire.entry(stored, id: id, binding: binding)
                if previous != entry {
                    try PracticeBookingSync.quarantine(entry, and: previous, for: binding, in: db)
                    continue
                }
            } else if try PracticeStore.containsBaselineOperationID(id, in: db) {
                throw PracticeSyncError.operationIdentityCollision
            }
            try PracticeBookingSync.remember(entry, asQuarantined: false, in: db)
        }
    }

    static func applyReady(for binding: PracticeSyncBinding, zone: TimeZone, in db: Database) throws {
        let rows = try Row.fetchAll(db, sql: """
            SELECT op_id, envelope FROM practice_sync_received received
            WHERE quarantined = 0 AND json_extract(CAST(envelope AS TEXT), '$.operation.recordType') = ?
              AND NOT EXISTS(SELECT 1 FROM trainer_block_op WHERE id = received.op_id)
            ORDER BY op_id
            """, arguments: [PracticeBlackoutSyncWire.recordType])
        var withdrawals: [(id: UUID, target: UUID)] = []
        for row in rows {
            let entry = try decodeEnvelope(row, for: binding)
            switch try PracticeBlackoutSyncWire.decode(entry, zone: zone) {
            case .add(let block): try TrainerBlockRecords.insert(block, in: db)
            case .withdraw(let target): withdrawals.append((entry.operation.id, target))
            }
        }
        for (id, target) in withdrawals where try targetIsReady(target, forSend: false, zone: zone, in: db) {
            try TrainerBlockRecords.insertWithdrawal(id, target: target, in: db)
        }
    }

    private static func decodeEnvelope(_ row: Row, for binding: PracticeSyncBinding) throws -> PracticeSyncStoredOperation {
        let bytes: Data = try row.decode(forColumn: "envelope")
        let id: UUID = try row.decode(forColumn: "op_id")
        let entry = try JSONDecoder().decode(PracticeSyncStoredOperation.self, from: bytes)
        guard entry.operation.id == id else { throw PracticeSyncImportError.unsupportedPayload }
        try PracticeBookingSync.requireAddress(entry, for: binding)
        return entry
    }

    private static func targetIsReady(_ target: UUID, forSend: Bool, zone: TimeZone, in db: Database) throws -> Bool {
        guard try !PracticeBookingSync.isQuarantined(target, in: db) else { return false }
        if let stored = try TrainerBlockRecords.storedOperation(target, zone: zone, in: db) {
            guard case .add(let block) = stored, PracticeBlackoutSyncWire.isStandalone(block.details)
            else { throw PracticeSyncImportError.unsupportedPayload }
            if !forSend { return true }
            return try Bool.fetchOne(db, sql: """
                SELECT NOT EXISTS(SELECT 1 FROM trainer_block_outbox WHERE op_id = ?)
                    OR EXISTS(SELECT 1 FROM \(table) WHERE op_id = ?)
                """, arguments: [target, target]) == true
        }
        if let receipt = try PracticeBookingSync.variants(for: target, in: db).first {
            guard let operation = try? PracticeBlackoutSyncWire.decode(receipt, zone: zone), case .add = operation
            else { throw PracticeSyncImportError.unsupportedPayload }
        } else if try PracticeStore.containsBaselineOperationID(target, in: db) {
            throw PracticeSyncImportError.unsupportedPayload
        }
        return false
    }
}

extension PracticeStore {
    public func pendingBlackoutSyncOperations(for binding: PracticeSyncBinding) throws -> [PracticeSyncStoredOperation] {
        try db.read { try PracticeBlackoutSync.pending(for: binding, zone: timeZone, in: $0) }
    }

    public func acknowledgeBlackoutSyncOperations(_ addresses: [PracticeSyncRecordAddress], for binding: PracticeSyncBinding) throws {
        try db.write { try PracticeBlackoutSync.acknowledge(addresses, for: binding, zone: timeZone, in: $0) }
    }

    public func applyReceivedBlackoutSyncOperations(_ operations: [PracticeSyncStoredOperation], for binding: PracticeSyncBinding) throws {
        try db.write { db in
            try PracticeBookingSync.requireActiveBinding(binding, in: db)
            try PracticeBlackoutSync.remember(operations, for: binding, zone: timeZone, in: db)
            try PracticeBlackoutSync.applyReady(for: binding, zone: timeZone, in: db)
        }
    }
}
