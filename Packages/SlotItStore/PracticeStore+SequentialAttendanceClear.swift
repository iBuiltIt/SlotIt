import CryptoKit
import Foundation
import GRDB
import SlotItDomain

extension PracticeStore {
    /// Closed foundation for an exact zero-effect Clear. The raw ledger
    /// correction keeps its original bytes. Its evidence is stored separately.
    func installVerifiedSequentialAttendanceClear(id: UUID, ledgerPayload: Data, firstOutcomeID: UUID,
                                                 binding: PracticeSyncBinding) throws {
        try db.write { db in
            try PracticeBookingSync.requireActiveBinding(binding, in: db)
            guard try PracticeBookingSyncEngineState.replayBlockReason(for: binding, in: db) == nil
            else { throw PracticeSyncError.headChanged }

            let firstVariants = try PracticeBookingSync.variants(for: firstOutcomeID, in: db)
            guard firstVariants.count == 1, let first = firstVariants.first,
                  try !PracticeBookingSync.isQuarantined(firstOutcomeID, in: db)
            else { throw AttendanceError.outcomeNeedsReview }
            try PracticeBookingSync.requireAddress(first, for: binding)
            let recorded = try PracticeSoloAttendanceSyncWire.decode(first)
            guard recorded.id == firstOutcomeID,
                  let original = try PracticeLedgerSyncWire.stored(firstOutcomeID, in: db),
                  let creation = try PracticeSoloAttendanceSyncInbox.exactBookingReceipt(recorded.proof.bookingCreateID,
                                                                                           for: binding, in: db)
            else { throw AttendanceError.outcomeNeedsReview }

            let clear = try PracticeLedgerSyncWire.record(id: id, payload: ledgerPayload)
            let root = try PracticeBookingSyncWire.booking(creation)
            let evidence = AttendanceSequentialClearRecords.Evidence(first: first.operation, creation: creation.operation, clear: clear)
            try evidence.validate(clear: clear, original: original, root: root)

            if let saved = try PracticeLedgerSyncWire.stored(id, in: db) {
                guard saved.payload == clear.payload, try AttendanceSequentialClearRecords.evidence(for: id, in: db) == evidence
                else { throw AttendanceError.invalidEntry }
                return
            }
            guard try PracticeBookingSync.variants(for: id, in: db).isEmpty,
                  try !Self.containsBaselineOperationID(id, in: db)
            else { throw PracticeSyncError.operationIdentityCollision }

            let booking = try ledgerBooking(recorded.appointmentID, in: db)
            let snapshot = try ledgerSnapshot(db)
            let outcome = snapshot.outcomes[booking.id]
            guard booking.phase == .scheduled, booking.overlappingBookingIDs.isEmpty, booking.headIDs == [root.id],
                  try BookingRecords.operations(in: db, appointmentID: booking.id) == [root],
                  try PracticeSoloAttendanceSyncInbox.isReady(root, in: db),
                  outcome?.headIDs == [firstOutcomeID], outcome?.decision == recorded.decision,
                  outcome?.needsResolution == false, !snapshot.hasPendingOutcome(booking.id),
                  snapshot.groupAttendance.reviews[booking.id] == nil,
                  try !PracticeBookingSync.heldOperations(in: db).contains(where: { $0.appointmentID == booking.id }),
                  try !AttendanceSequentialClearRecords.hasStagedRival(for: booking.id, binding: binding, in: db)
            else { throw AttendanceError.outcomeChanged }

            let staged = try PracticeBookingSync.stagedOperations(for: binding, in: db).filter { $0.appointmentID == booking.id }
            guard staged.allSatisfy({ $0.kind == .move && $0.predecessors == [root.id] && $0.observedOutcomeHeads == [id] })
            else { throw AttendanceError.outcomeChanged }

            try validateLedgerEntry(clear.entry, in: db)
            try PracticeLedgerSyncWire.insert(clear, in: db)
            try AttendanceSequentialClearRecords.record(evidence, for: id, in: db)
            try applyStagedBookingSyncOperations(for: binding, in: db)
        }
    }
}

enum AttendanceSequentialClearRecords {
    static let migration = "attendance-sequential-clear-evidence"
    static let table = "appointment_attendance_sequential_clear"
    static let baselineRecordType = "ledger-sequential-clear-v1"

    struct Evidence: Equatable {
        let firstOutcomeID: UUID
        let bookingCreateID: UUID
        let firstPayload: Data
        let bookingPayload: Data
        let clearDigest: String

        init(first: PracticeSyncOperation, creation: PracticeSyncOperation, clear: PracticeLedgerSyncWire.Record) {
            self.firstOutcomeID = first.id
            self.bookingCreateID = creation.id
            self.firstPayload = Data(first.payloadJSON.utf8)
            self.bookingPayload = Data(creation.payloadJSON.utf8)
            self.clearDigest = Self.digest(clear.payload)
        }

        init(row: Row) {
            firstOutcomeID = row["first_outcome_id"]
            bookingCreateID = row["booking_create_id"]
            firstPayload = row["first_payload"]
            bookingPayload = row["booking_payload"]
            clearDigest = row["clear_digest"]
        }

        private static func digest(_ payload: Data) -> String {
            SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
        }

        func validate(clear: PracticeLedgerSyncWire.Record, original: PracticeLedgerSyncWire.Record,
                      root: BookingOperation) throws {
            guard let firstJSON = String(data: firstPayload, encoding: .utf8),
                  let bookingJSON = String(data: bookingPayload, encoding: .utf8)
            else { throw PracticeSyncImportError.unsupportedPayload }
            let first = try PracticeSoloAttendanceSyncWire.decode(.init(id: firstOutcomeID,
                recordType: PracticeSoloAttendanceSyncWire.recordType, payloadJSON: firstJSON))
            let creation = PracticeSyncOperation(id: bookingCreateID, recordType: PracticeBookingSyncWire.recordType,
                                                 payloadJSON: bookingJSON)
            guard original.id == firstOutcomeID, original.payload == first.ledger.payload,
                  root == (try PracticeBookingSyncWire.booking(creation)), root.kind == .create, root.predecessors.isEmpty,
                  root.group == nil, root.standingSlotID == nil, root.occurrenceDate == nil,
                  first.proof.bookingCreateID == bookingCreateID,
                  first.proof.bookingCreateDigest == PracticeSoloAttendanceSyncWire.bookingCreateDigest(creation),
                  root.appointmentID == first.appointmentID, root.clientID == first.clientID,
                  root.time == first.decision.scheduled, clear.id != firstOutcomeID, clear.id != bookingCreateID,
                  clearDigest == Self.digest(clear.payload),
                  clear.entry.clientID == first.clientID, case .outcome(let operation) = clear.entry.fact,
                  operation.appointmentID == first.appointmentID, operation.predecessors == [firstOutcomeID],
                  operation.decision == nil, operation.chosenOperationID == nil, operation.refundContext == nil,
                  operation.observedBookingHeads == nil, operation.personalTransferSettlementID == nil,
                  operation.reviewedMoveClear == nil, let note = operation.note,
                  !note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else { throw PracticeSyncImportError.unsupportedPayload }
        }
    }

    static func migrate(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE \(table) (
                ledger_op_id TEXT PRIMARY KEY NOT NULL REFERENCES ledger_op(id) ON DELETE CASCADE,
                first_outcome_id TEXT NOT NULL REFERENCES ledger_op(id),
                booking_create_id TEXT NOT NULL REFERENCES appointment_op(id),
                first_payload BLOB NOT NULL,
                booking_payload BLOB NOT NULL,
                clear_digest TEXT NOT NULL CHECK(length(clear_digest) = 64)
            );
            """)
    }

    static func evidence(for id: UUID, in db: Database) throws -> Evidence? {
        try Row.fetchOne(db, sql: "SELECT * FROM \(table) WHERE ledger_op_id = ?", arguments: [id]).map(Evidence.init)
    }

    static func record(_ evidence: Evidence, for id: UUID, in db: Database) throws {
        try db.execute(sql: "INSERT INTO \(table) VALUES (?, ?, ?, ?, ?, ?)",
            arguments: [id, evidence.firstOutcomeID, evidence.bookingCreateID, evidence.firstPayload,
                        evidence.bookingPayload, evidence.clearDigest])
    }

    static func validateRestoredContext(bookings: [UUID: BookingOperation], in db: Database) throws {
        for row in try Row.fetchAll(db, sql: "SELECT * FROM \(table)") {
            let id: UUID = row["ledger_op_id"]
            let evidence = Evidence(row: row)
            guard let clear = try PracticeLedgerSyncWire.stored(id, in: db),
                  let original = try PracticeLedgerSyncWire.stored(evidence.firstOutcomeID, in: db),
                  let root = bookings[evidence.bookingCreateID] else { throw PracticeBackupError.damaged }
            do { try evidence.validate(clear: clear, original: original, root: root) }
            catch is PracticeSyncImportError { throw PracticeBackupError.damaged }
        }
    }

    static func hasStagedRival(for appointmentID: UUID, binding: PracticeSyncBinding, in db: Database) throws -> Bool {
        let pending = try Data.fetchAll(db, sql: """
            SELECT envelope FROM practice_sync_received received
            WHERE json_extract(CAST(envelope AS TEXT), '$.operation.recordType') IN (?, ?)
              AND NOT EXISTS(SELECT 1 FROM ledger_op WHERE id = received.op_id)
            """, arguments: [PracticeLedgerSyncWire.recordType, PracticeSoloAttendanceSyncWire.recordType])
        for bytes in pending {
            let entry = try JSONDecoder().decode(PracticeSyncStoredOperation.self, from: bytes)
            try PracticeBookingSync.requireAddress(entry, for: binding, allowBaseline: true)
            if entry.operation.recordType == PracticeSoloAttendanceSyncWire.recordType {
                if try PracticeSoloAttendanceSyncWire.decode(entry).appointmentID == appointmentID { return true }
            } else {
                switch try PracticeLedgerSyncWire.decode(entry).entry.fact {
                case .outcome(let outcome) where outcome.appointmentID == appointmentID: return true
                case .groupAttendance(let outcome) where outcome.appointmentID == appointmentID: return true
                default: continue
                }
            }
        }
        return false
    }
}
