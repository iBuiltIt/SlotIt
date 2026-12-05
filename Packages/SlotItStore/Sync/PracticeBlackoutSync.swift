import Foundation
import GRDB
import SlotItDomain

enum PracticeBlackoutSync {
    static let table = "practice_sync_blackout_outbox"
    static let migration = "practice-dated-blackout-sync-outbox"
    static let commandMigration = "practice-blackout-command-history"

    static func migrateCommands(_ db: Database) throws {
        try db.execute(sql: """
            ALTER TABLE trainer_block_op ADD COLUMN blackout_command TEXT;
            ALTER TABLE trainer_block_op ADD COLUMN blackout_command_id TEXT;
            CREATE INDEX trainer_block_command_member ON trainer_block_op (blackout_command_id);
            """)
    }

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
        guard let binding = try acceptedBinding(in: db) else { return }
        let entry = try PracticeBlackoutSyncWire.entry(operation, id: id, binding: binding)
        try enroll(entry, for: binding, in: db)
    }

    static func enrollCommand(_ command: PracticeBlackoutCommandWire, in db: Database) throws {
        guard let primary = command.parts.first?.id else { throw PracticeSyncImportError.unsupportedPayload }
        let payload = try command.payloadJSON()
        try retain(command, primary: primary, payload: payload, in: db)
        if let binding = try acceptedBinding(in: db) {
            try enroll(command.entry(binding: binding), for: binding, in: db)
        }
    }

    private static func acceptedBinding(in db: Database) throws -> PracticeSyncBinding? {
        guard let data = try Data.fetchOne(db, sql: "SELECT state FROM practice_sync_state WHERE id = 1") else { return nil }
        return try JSONDecoder().decode(PracticeSyncInitializationState.self, from: data).acceptedBinding
    }

    private static func enroll(_ entry: PracticeSyncStoredOperation, for binding: PracticeSyncBinding, in db: Database) throws {
        try PracticeBookingSync.requireActiveBinding(binding, in: db)
        let id = entry.operation.id
        guard try PracticeBookingSync.variants(for: id, in: db).isEmpty else { throw PracticeSyncError.operationIdentityCollision }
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
                  AND NOT EXISTS(SELECT 1 FROM \(table) enrolled WHERE enrolled.op_id = COALESCE(removal.blackout_command_id, removal.id))
            )
            ORDER BY operation.withdraws_id IS NOT NULL, operation.id
            """)
        return try rows.compactMap { row in
            let entry = try decodeEnvelope(row, for: binding)
            guard try !PracticeBookingSync.isQuarantined(entry.operation.id, in: db) else { return nil }
            let change = try Change(entry, zone: zone)
            guard try change.targets.allSatisfy({ try targetIsReady($0, forSend: true, zone: zone, in: db) }),
                  try change.choiceDependencies.allSatisfy({ try commandIsReady($0, forSend: true, in: db) }) else { return nil }
            return entry
        }
    }

    static func acknowledge(_ addresses: [PracticeSyncRecordAddress], for binding: PracticeSyncBinding, zone: TimeZone,
                            in db: Database) throws {
        let entries = try pending(for: binding, zone: zone, in: db)
        for address in addresses {
            guard let id = UUID(uuidString: address.recordName), address == binding.address(for: id) else {
                throw PracticeSyncError.headChanged
            }
        }
        let requested = Set(addresses)
        try acknowledgeExact(entries.filter { requested.contains($0.address) }, for: binding, zone: zone, in: db)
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
            guard try !PracticeBookingSync.isQuarantined(id, in: db) else { continue }
            let change = try Change(receipt, zone: zone)
            for part in change.ids {
                try db.execute(sql: "DELETE FROM trainer_block_outbox WHERE op_id = ?", arguments: [part])
            }
        }
    }

    static func remember(_ entries: [PracticeSyncStoredOperation], for binding: PracticeSyncBinding, zone: TimeZone,
                         in db: Database) throws {
        for entry in entries {
            try PracticeBookingSync.requireAddress(entry, for: binding)
            _ = try Change(entry, zone: zone)
            let id = entry.operation.id
            guard id != binding.practiceID else { throw PracticeSyncError.operationIdentityCollision }
            let variants = try PracticeBookingSync.variants(for: id, in: db)
            if variants.contains(entry) { continue }
            if let rival = variants.first {
                try PracticeBookingSync.quarantine(entry, and: rival, for: binding, in: db)
                continue
            }
            if let stored = try storedEntry(id, binding: binding, zone: zone, in: db) {
                if stored != entry {
                    try PracticeBookingSync.quarantine(entry, and: stored, for: binding, in: db)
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
            WHERE quarantined = 0 AND json_extract(CAST(envelope AS TEXT), '$.operation.recordType') IN (?, ?)
              AND NOT EXISTS(SELECT 1 FROM trainer_block_op WHERE id = received.op_id)
            ORDER BY op_id
            """, arguments: [PracticeBlackoutSyncWire.recordType, PracticeBlackoutSyncWire.commandType])
        var waiting = try rows.map { row in
            let entry = try decodeEnvelope(row, for: binding)
            return (entry, try Change(entry, zone: zone))
        }
        while !waiting.isEmpty {
            var held: [(PracticeSyncStoredOperation, Change)] = []
            for (entry, change) in waiting {
                guard try change.targets.allSatisfy({ try targetIsReady($0, forSend: false, zone: zone, in: db) }),
                      try change.choiceDependencies.allSatisfy({ try commandIsReady($0, forSend: false, in: db) }) else {
                    held.append((entry, change))
                    continue
                }
                try change.insert(entry, zone: zone, in: db)
            }
            guard held.count < waiting.count else { return }
            waiting = held
        }
    }

    private enum Change {
        case primitive(UUID, TrainerBlockRecords.Operation)
        case command(PracticeBlackoutCommandWire)

        init(_ entry: PracticeSyncStoredOperation, zone: TimeZone) throws {
            if entry.operation.recordType == PracticeBlackoutSyncWire.commandType {
                self = try .command(PracticeBlackoutCommandWire.decode(entry, zone: zone))
            } else {
                self = try .primitive(entry.operation.id, PracticeBlackoutSyncWire.decode(entry, zone: zone))
            }
        }

        var ids: [UUID] {
            switch self {
            case .primitive(let id, _): [id]
            case .command(let command): command.parts.map(\.id)
            }
        }

        var targets: Set<UUID> {
            switch self {
            case .primitive(_, .withdraw(let target)): [target]
            case .primitive(_, .add): []
            case .command(let command): command.withdrawals
            }
        }

        var choiceDependencies: Set<UUID> {
            guard case .command(let command) = self else { return [] }
            return command.choiceDependencies
        }

        func insert(_ entry: PracticeSyncStoredOperation, zone: TimeZone, in db: Database) throws {
            switch self {
            case .primitive(let id, let operation):
                try Self.insert(operation, id: id, in: db)
            case .command(let command):
                try command.validateTargets(zone: zone, in: db)
                for part in command.parts {
                    if part.id != entry.operation.id, try PracticeStore.containsBaselineOperationID(part.id, in: db) {
                        throw PracticeSyncError.operationIdentityCollision
                    }
                    try Self.insert(part.operation(zone: zone), id: part.id, in: db)
                }
                try PracticeBlackoutSync.retain(command, primary: entry.operation.id, payload: entry.operation.payloadJSON, in: db)
            }
        }

        private static func insert(_ operation: TrainerBlockRecords.Operation, id: UUID, in db: Database) throws {
            switch operation {
            case .add(let block): try TrainerBlockRecords.insert(block, in: db)
            case .withdraw(let target): try TrainerBlockRecords.insertWithdrawal(id, target: target, in: db)
            }
        }
    }

    private static func retain(_ command: PracticeBlackoutCommandWire, primary: UUID, payload: String, in db: Database) throws {
        try db.execute(sql: "UPDATE trainer_block_op SET blackout_command = ? WHERE id = ?", arguments: [payload, primary])
        for part in command.parts {
            try db.execute(sql: "UPDATE trainer_block_op SET blackout_command_id = ? WHERE id = ?", arguments: [primary, part.id])
        }
    }

    private static func storedEntry(_ id: UUID, binding: PracticeSyncBinding, zone: TimeZone,
                                    in db: Database) throws -> PracticeSyncStoredOperation? {
        if let row = try Row.fetchOne(db, sql: "SELECT blackout_command, blackout_command_id FROM trainer_block_op WHERE id = ?",
                                      arguments: [id]) {
            if let payload: String = row["blackout_command"] {
                let operation = PracticeSyncOperation(id: id, recordType: PracticeBlackoutSyncWire.commandType, payloadJSON: payload)
                return PracticeSyncStoredOperation(operation: operation, address: binding.address(for: id), isBaseline: false)
            }
            let command: UUID? = row["blackout_command_id"]
            guard command == nil, let operation = try TrainerBlockRecords.storedOperation(id, zone: zone, in: db)
            else { throw PracticeSyncError.operationIdentityCollision }
            return try PracticeBlackoutSyncWire.entry(operation, id: id, binding: binding)
        }
        return nil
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
            guard case .add = stored else { throw PracticeSyncImportError.unsupportedPayload }
            if !forSend { return true }
            return try Bool.fetchOne(db, sql: """
                SELECT NOT EXISTS(SELECT 1 FROM trainer_block_outbox WHERE op_id = ?)
                    OR EXISTS(SELECT 1 FROM \(table) WHERE op_id = COALESCE(
                        (SELECT blackout_command_id FROM trainer_block_op WHERE id = ?), ?))
                """, arguments: [target, target, target]) == true
        }
        if let receipt = try PracticeBookingSync.variants(for: target, in: db).first {
            let hasAddition: Bool
            if receipt.operation.recordType == PracticeBlackoutSyncWire.commandType {
                let command = try PracticeBlackoutCommandWire.decode(receipt, zone: zone)
                hasAddition = command.parts.contains { $0.id == target && $0.payload.block != nil }
            } else if let operation = try? PracticeBlackoutSyncWire.decode(receipt, zone: zone), case .add = operation {
                hasAddition = true
            } else {
                hasAddition = false
            }
            guard hasAddition else { throw PracticeSyncImportError.unsupportedPayload }
        } else if try PracticeStore.containsBaselineOperationID(target, in: db) {
            throw PracticeSyncImportError.unsupportedPayload
        }
        return false
    }

    private static func commandIsReady(_ id: UUID, forSend: Bool, in db: Database) throws -> Bool {
        guard try !PracticeBookingSync.isQuarantined(id, in: db) else { return false }
        return try Bool.fetchOne(db, sql: """
            SELECT EXISTS(SELECT 1 FROM trainer_block_op operation WHERE operation.id = ? AND operation.blackout_command IS NOT NULL
                AND (NOT ? OR NOT EXISTS(SELECT 1 FROM trainer_block_outbox WHERE op_id = operation.id)
                    OR EXISTS(SELECT 1 FROM \(table) WHERE op_id = operation.id)))
            """, arguments: [id, forSend]) == true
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
