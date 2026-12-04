import Foundation
import GRDB
import SlotItDomain

/// Historical Keep and No-show payloads. The accepted binding and deliveries stay local.
enum PracticeAttendanceMoveKeepWireEvidence {
    static let table = "appointment_attendance_keep_wire_evidence"
    static let migration = "attendance-move-keep-wire-evidence"
    static let baselineRecordType = "ledger-with-attendance-move-keep-wire-v1"

    struct RowValue {
        let keep: PracticeSyncOperation
        let noShow: PracticeSyncOperation
    }

    struct Capture {
        let rows: [RowValue]
        let bookingPayloads: [UUID: String]
        let noShowPayloads: [UUID: String]
    }

    static func migrate(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE \(table) (
                keep_id TEXT PRIMARY KEY NOT NULL REFERENCES \(AttendanceMoveRecords.keepTable)(id) ON DELETE CASCADE,
                outcome_op_id TEXT NOT NULL REFERENCES ledger_op(id) ON DELETE CASCADE,
                keep_payload_json TEXT NOT NULL,
                no_show_payload_json TEXT NOT NULL
            )
            """)
    }

    /// Return historical bytes without treating them as proof of delivery in a new generation.
    static func operation(for id: UUID, in db: Database) throws -> PracticeSyncOperation? {
        try String.fetchOne(db, sql: "SELECT keep_payload_json FROM \(table) WHERE keep_id = ?", arguments: [id]).map {
            PracticeSyncOperation(id: id, recordType: PracticeAttendanceMoveKeepSync.recordType, payloadJSON: $0)
        }
    }

    static func capture(in db: Database) throws -> Capture {
        do {
            var byID = Dictionary(uniqueKeysWithValues: try storedRows(in: db).map { ($0.keep.id, $0) })
            var bookingPayloads: [UUID: String] = [:]
            if let binding = try PracticeSoloPrepaidAttendanceSyncInbox.acceptedBinding(in: db),
               binding.account.environment == .development {
                let blocked = try PracticeBookingSyncEngineState.readReplayBlock(for: binding, in: db)
                guard !blocked.contains(where: { $0.operation.recordType == PracticeAttendanceMoveKeepSync.recordType })
                else { throw PracticeBackupError.attendanceChangesHeld }
                for record in try PracticeAttendanceMoveKeepSync.acknowledgedChoices(for: binding, in: db) {
                    guard let proof = try PracticeAttendanceMoveKeepSync.acknowledgedDependencies(for: record, binding: binding, in: db)
                    else { throw PracticeBackupError.attendanceChangesHeld }
                    let current = RowValue(keep: record.operation, noShow: proof.noShow.operation)
                    if let earlier = byID[current.keep.id], earlier.keep != current.keep || earlier.noShow != current.noShow {
                        throw PracticeBackupError.attendanceChangesHeld
                    }
                    byID[current.keep.id] = current
                    for operation in [proof.bookingCreate.operation, proof.move.operation] {
                        try retain(operation.payloadJSON, for: operation.id, in: &bookingPayloads)
                    }
                }
            } else {
                let hasKeepReceipt = try Bool.fetchOne(db, sql: """
                    SELECT EXISTS(SELECT 1 FROM practice_sync_received
                        WHERE json_extract(CAST(envelope AS TEXT), '$.operation.recordType') = ?)
                    """, arguments: [PracticeAttendanceMoveKeepSync.recordType]) == true
                guard !hasKeepReceipt else { throw PracticeBackupError.attendanceChangesHeld }
            }
            let rows = byID.values.sorted { $0.keep.id.uuidString < $1.keep.id.uuidString }
            let noShowPayloads = try validate(rows, bookingPayloads: bookingPayloads, in: db)
            return Capture(rows: rows, bookingPayloads: bookingPayloads, noShowPayloads: noShowPayloads)
        } catch PracticeBackupError.damaged {
            throw PracticeBackupError.attendanceChangesHeld
        } catch is PracticeSyncImportError {
            throw PracticeBackupError.attendanceChangesHeld
        } catch is PracticeSyncError {
            throw PracticeBackupError.attendanceChangesHeld
        }
    }

    static func validateRestored(in db: Database) throws {
        do {
            _ = try validate(storedRows(in: db), bookingPayloads: [:], in: db)
        } catch is PracticeSyncImportError {
            throw PracticeBackupError.damaged
        }
    }

    private static func storedRows(in db: Database) throws -> [RowValue] {
        try Row.fetchAll(db, sql: "SELECT * FROM \(table)").map { row in
            RowValue(keep: .init(id: row["keep_id"], recordType: PracticeAttendanceMoveKeepSync.recordType,
                                 payloadJSON: row["keep_payload_json"]),
                     noShow: .init(id: row["outcome_op_id"], recordType: PracticeSoloAttendanceSyncWire.recordType,
                                   payloadJSON: row["no_show_payload_json"]))
        }
    }

    private static func validate(_ rows: [RowValue], bookingPayloads: [UUID: String], in db: Database) throws -> [UUID: String] {
        guard !rows.isEmpty else { return [:] }
        let bookings = Dictionary(uniqueKeysWithValues: try BookingRecords.operations(in: db).map { ($0.id, $0) })
        var noShowPayloads: [UUID: String] = [:]
        for row in rows {
            let keep = try PracticeAttendanceMoveKeepSync.decode(row.keep)
            let noShow = try PracticeSoloAttendanceSyncWire.decode(row.noShow)
            let create = try bookingEvidence(keep.payload.bookingCreateID, live: bookingPayloads, in: db)
            let move = try bookingEvidence(keep.payload.moveID, live: bookingPayloads, in: db)
            try PracticeAttendanceMoveKeepSync.validate(keep, bookingCreate: create, move: move, noShow: row.noShow)
            guard try PracticeBookingSyncWire.booking(create) == bookings[create.id],
                  try PracticeBookingSyncWire.booking(move) == bookings[move.id],
                  try PracticeLedgerSyncWire.stored(noShow.id, in: db)?.payload == noShow.ledger.payload,
                  try AttendanceMoveRecords.keep(id: keep.id, in: db) == keep.keep
            else { throw PracticeBackupError.damaged }
            try retain(row.noShow.payloadJSON, for: noShow.id, in: &noShowPayloads)
        }
        return noShowPayloads
    }

    private static func bookingEvidence(_ id: UUID, live: [UUID: String], in db: Database) throws -> PracticeSyncOperation {
        let stored = try PracticeBookingWireEvidence.installedPayload(for: id, in: db)
        if let stored, let current = live[id], !stored.utf8.elementsEqual(current.utf8) { throw PracticeBackupError.damaged }
        guard let payload = live[id] ?? stored else { throw PracticeBackupError.damaged }
        return PracticeSyncOperation(id: id, recordType: PracticeBookingSyncWire.recordType, payloadJSON: payload)
    }

    private static func retain(_ payload: String, for id: UUID, in payloads: inout [UUID: String]) throws {
        if let prior = payloads[id], !prior.utf8.elementsEqual(payload.utf8) { throw PracticeBackupError.damaged }
        payloads[id] = payload
    }
}
