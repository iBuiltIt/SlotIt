import Foundation
import GRDB

enum PracticeBookingWireEvidence {
    static let migration = "dated-booking-wire-evidence"
    static let table = "appointment_wire_evidence"
    static let baselineRecordType = "visit-with-wire-evidence-v2"

    static func migrate(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE \(table) (
                booking_op_id TEXT PRIMARY KEY NOT NULL REFERENCES appointment_op(id) ON DELETE CASCADE,
                payload_json TEXT NOT NULL
            )
            """)
    }

    static func installedPayload(for id: UUID, in db: Database) throws -> String? {
        try String.fetchOne(db, sql: "SELECT payload_json FROM \(table) WHERE booking_op_id = ?", arguments: [id])
    }

    static func retain(_ operation: PracticeSyncOperation, in db: Database) throws {
        guard PracticeBookingSyncWire.recordTypes.contains(operation.recordType) else {
            throw PracticeSyncImportError.unsupportedStream(operation.recordType)
        }
        if let prior = try installedPayload(for: operation.id, in: db) {
            guard prior.utf8.elementsEqual(operation.payloadJSON.utf8) else { throw PracticeSyncError.operationIdentityCollision }
            return
        }
        try validate([operation.id: operation.payloadJSON], in: db)
        try db.execute(sql: "INSERT INTO \(table) VALUES (?, ?)", arguments: [operation.id, operation.payloadJSON])
    }

    /// Carry the applied booking’s original JSON across a portable restore or a new generation.
    /// The receipt’s old zone address and delivery state stay in its device journal.
    static func snapshotPayloads(in db: Database) throws -> [(id: UUID, payload: String)] {
        var payloads = try installedPayloads(in: db)
        let receipts = try Data.fetchAll(db, sql: """
            SELECT received.envelope FROM practice_sync_received received
            JOIN appointment_op booking ON booking.id = received.op_id
            WHERE received.quarantined = 0
              AND json_extract(CAST(received.envelope AS TEXT), '$.operation.recordType') IN (?, ?)
            """, arguments: [PracticeBookingSyncWire.recordType, PracticeBookingSyncWire.groupRecordType])
        let decoder = JSONDecoder()
        for bytes in receipts {
            let operation = try decoder.decode(PracticeSyncStoredOperation.self, from: bytes).operation
            guard try PracticeBookingSyncWire.hasUnknownFields(in: operation.payloadJSON) else { continue }
            if let previous = payloads[operation.id], !previous.utf8.elementsEqual(operation.payloadJSON.utf8) {
                throw PracticeSyncError.operationIdentityCollision
            }
            payloads[operation.id] = operation.payloadJSON
        }
        try validate(payloads, in: db)
        return payloads.sorted { $0.key.uuidString < $1.key.uuidString }.map { ($0.key, $0.value) }
    }

    static func validateRestored(in db: Database) throws {
        try validate(installedPayloads(in: db), in: db)
    }

    private static func installedPayloads(in db: Database) throws -> [UUID: String] {
        try Dictionary(uniqueKeysWithValues: Row.fetchAll(db, sql: "SELECT booking_op_id, payload_json FROM \(table)")
            .map { row in (try row.decode(forColumn: "booking_op_id"), try row.decode(forColumn: "payload_json")) })
    }

    private static func validate(_ payloads: [UUID: String], in db: Database) throws {
        guard !payloads.isEmpty else { return }
        let bookings = try Dictionary(uniqueKeysWithValues: BookingRecords.operations(in: db).map { ($0.id, $0) })
        for (id, payload) in payloads {
            guard let booking = bookings[id] else { throw PracticeSyncImportError.unsupportedPayload }
            let operation = PracticeSyncOperation(id: id, recordType: PracticeBookingSyncWire.type(for: booking), payloadJSON: payload)
            guard try PracticeBookingSyncWire.booking(operation) == booking else {
                throw PracticeSyncImportError.unsupportedPayload
            }
        }
    }
}
