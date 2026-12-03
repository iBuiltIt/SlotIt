import Foundation
import GRDB

enum PracticeClientAbsenceSync {
    static let table = "practice_sync_client_absence_outbox"
    static let migration = "practice-client-absence-sync-outbox"

    struct Enrollment {
        let binding: PracticeSyncBinding
        let wire: PracticeClientAbsenceSyncWire

        func enroll(_ id: UUID, in db: Database) throws {
            guard try PracticeBookingSync.variants(for: id, in: db).isEmpty else { throw PracticeSyncError.operationIdentityCollision }
            let entry = try wire.entry(id: id, binding: binding)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            try db.execute(sql: "INSERT INTO \(PracticeClientAbsenceSync.table) VALUES (?, ?)", arguments: [id, try encoder.encode(entry)])
            try PracticeBookingSync.remember(entry, asQuarantined: false, in: db)
        }
    }

    static func migrate(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE \(table) (
                op_id TEXT PRIMARY KEY NOT NULL REFERENCES client_schedule_outbox(op_id) ON DELETE CASCADE,
                envelope BLOB NOT NULL
            );
            """)
    }

    static func prepare(_ change: ClientScheduleRecords.Change, clientID: UUID, in db: Database) throws -> Enrollment? {
        guard let wire = PracticeClientAbsenceSyncWire(clientID: clientID, change: change),
              let data = try Data.fetchOne(db, sql: "SELECT state FROM practice_sync_state WHERE id = 1"),
              let binding = try JSONDecoder().decode(PracticeSyncInitializationState.self, from: data).acceptedBinding
        else { return nil }
        try PracticeBookingSync.requireActiveBinding(binding, in: db)
        return Enrollment(binding: binding, wire: wire)
    }

    static func pending(for binding: PracticeSyncBinding, zone: TimeZone, in db: Database) throws -> [PracticeSyncStoredOperation] {
        try PracticeBookingSync.requireActiveBinding(binding, in: db)
        let rows = try Row.fetchAll(db, sql: """
            SELECT pending.op_id, pending.envelope
            FROM \(table) pending JOIN client_schedule_op operation ON operation.id = pending.op_id
            ORDER BY operation.sequence
            """)
        return try rows.compactMap { row in
            let entry = try decodeEnvelope(row, for: binding)
            return try isReadyToSend(entry, zone: zone, in: db) ? entry : nil
        }
    }

    static func acknowledge(_ addresses: [PracticeSyncRecordAddress], for binding: PracticeSyncBinding, zone: TimeZone,
                            in db: Database) throws {
        let pending = try Set(pending(for: binding, zone: zone, in: db).map(\.address))
        for address in addresses {
            guard let id = UUID(uuidString: address.recordName), address == binding.address(for: id)
            else { throw PracticeSyncError.headChanged }
            if pending.contains(address) {
                try db.execute(sql: "DELETE FROM client_schedule_outbox WHERE op_id = ?", arguments: [id])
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
            let entry = try decodeEnvelope(row, for: binding)
            guard entry == receipt else { throw PracticeSyncError.operationIdentityCollision }
            guard try isReadyToSend(entry, zone: zone, in: db) else { continue }
            try db.execute(sql: "DELETE FROM client_schedule_outbox WHERE op_id = ?", arguments: [id])
        }
    }

    private static func isReadyToSend(_ entry: PracticeSyncStoredOperation, zone: TimeZone, in db: Database) throws -> Bool {
        let wire = try PracticeClientAbsenceSyncWire.decode(entry, zone: zone)
        return try !PracticeBookingSync.isQuarantined(entry.operation.id, in: db)
            && clientIsReady(wire.clientID, forSend: true, in: db)
            && targetIsReady(wire, forSend: true, zone: zone, in: db)
    }

    static func apply(_ entries: [PracticeSyncStoredOperation], for binding: PracticeSyncBinding, zone: TimeZone, in db: Database) throws {
        try PracticeBookingSync.requireActiveBinding(binding, in: db)
        try remember(entries, for: binding, zone: zone, in: db)
        try applyReady(for: binding, zone: zone, in: db)
    }

    static func remember(_ entries: [PracticeSyncStoredOperation], for binding: PracticeSyncBinding, zone: TimeZone, in db: Database) throws {
        for entry in entries {
            try PracticeBookingSync.requireAddress(entry, for: binding)
            _ = try PracticeClientAbsenceSyncWire.decode(entry, zone: zone)
            let id = entry.operation.id
            let variants = try PracticeBookingSync.variants(for: id, in: db)
            if variants.contains(entry) { continue }
            if let rival = variants.first {
                try PracticeBookingSync.quarantine(entry, and: rival, for: binding, in: db)
                continue
            }
            if let stored = try ClientScheduleRecords.storedOperation(id, in: db) {
                guard let wire = PracticeClientAbsenceSyncWire(clientID: stored.clientID, change: stored.change)
                else { throw PracticeSyncError.operationIdentityCollision }
                let nativeEnvelope = try wire.entry(id: id, binding: binding)
                if nativeEnvelope != entry {
                    try PracticeBookingSync.quarantine(entry, and: nativeEnvelope, for: binding, in: db)
                    continue
                }
            }
            try PracticeBookingSync.remember(entry, asQuarantined: false, in: db)
        }
    }

    static func applyReady(for binding: PracticeSyncBinding, zone: TimeZone, in db: Database) throws {
        let rows = try Row.fetchAll(db, sql: """
            SELECT op_id, envelope FROM practice_sync_received received
            WHERE quarantined = 0 AND json_extract(CAST(envelope AS TEXT), '$.operation.recordType') = ?
              AND NOT EXISTS(SELECT 1 FROM client_schedule_op WHERE id = received.op_id)
            ORDER BY op_id
            """, arguments: [PracticeClientAbsenceSyncWire.recordType])
        var withdrawals: [(id: UUID, wire: PracticeClientAbsenceSyncWire)] = []
        for row in rows {
            let entry = try decodeEnvelope(row, for: binding)
            let wire = try PracticeClientAbsenceSyncWire.decode(entry, zone: zone)
            if wire.targetID != nil {
                withdrawals.append((entry.operation.id, wire))
            } else if try clientIsReady(wire.clientID, forSend: false, in: db) {
                try ClientScheduleRecords.insert(wire.change, clientID: wire.clientID, id: entry.operation.id, in: db)
            }
        }
        for (id, wire) in withdrawals {
            guard try targetIsReady(wire, forSend: false, zone: zone, in: db),
                  try clientIsReady(wire.clientID, forSend: false, in: db) else { continue }
            try ClientScheduleRecords.insert(wire.change, clientID: wire.clientID, id: id, in: db)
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

    private static func clientIsReady(_ id: UUID, forSend: Bool, in db: Database) throws -> Bool {
        try Bool.fetchOne(db, sql: """
            SELECT EXISTS(
                SELECT 1 FROM client_revision root WHERE root.client_id = ?
                  AND NOT EXISTS(SELECT 1 FROM practice_sync_received WHERE op_id = root.id AND quarantined = 1)
                  AND (NOT ? OR NOT EXISTS(SELECT 1 FROM practice_data_outbox WHERE client_op_id = root.id))
            )
            """, arguments: [id, forSend]) == true
    }

    private static func targetIsReady(_ wire: PracticeClientAbsenceSyncWire, forSend: Bool, zone: TimeZone, in db: Database) throws -> Bool {
        guard let target = wire.targetID else { return true }
        guard try !PracticeBookingSync.isQuarantined(target, in: db) else { return false }
        if let stored = try ClientScheduleRecords.storedOperation(target, in: db) {
            guard let addition = PracticeClientAbsenceSyncWire(clientID: stored.clientID, change: stored.change),
                  addition.targetID == nil, addition.clientID == wire.clientID
            else { throw PracticeSyncImportError.unsupportedPayload }
            if !forSend { return true }
            // A legacy pending add has no exact envelope to send.
            return try Bool.fetchOne(db, sql: """
                SELECT NOT EXISTS(SELECT 1 FROM client_schedule_outbox WHERE op_id = ?)
                    OR EXISTS(SELECT 1 FROM \(table) WHERE op_id = ?)
                """, arguments: [target, target]) == true
        }
        // A known receipt may still be waiting for its client root. It must
        // describe the exact kind and client this withdrawal names.
        if let receipt = try PracticeBookingSync.variants(for: target, in: db).first {
            guard let addition = try? PracticeClientAbsenceSyncWire.decode(receipt, zone: zone),
                  addition.targetID == nil, addition.clientID == wire.clientID
            else { throw PracticeSyncImportError.unsupportedPayload }
        }
        return false
    }
}

extension PracticeStore {
    public func pendingClientAbsenceSyncOperations(for binding: PracticeSyncBinding) throws -> [PracticeSyncStoredOperation] {
        try db.read { try PracticeClientAbsenceSync.pending(for: binding, zone: timeZone, in: $0) }
    }

    public func acknowledgeClientAbsenceSyncOperations(_ addresses: [PracticeSyncRecordAddress], for binding: PracticeSyncBinding) throws {
        try db.write { try PracticeClientAbsenceSync.acknowledge(addresses, for: binding, zone: timeZone, in: $0) }
    }

    public func applyReceivedClientAbsenceSyncOperations(_ operations: [PracticeSyncStoredOperation], for binding: PracticeSyncBinding) throws {
        try db.write { try PracticeClientAbsenceSync.apply(operations, for: binding, zone: timeZone, in: $0) }
    }
}
