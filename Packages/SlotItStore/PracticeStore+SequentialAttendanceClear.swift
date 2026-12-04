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
            let clear = try PracticeLedgerSyncWire.record(id: id, payload: ledgerPayload)
            try applyVerifiedSequentialAttendanceClear(clear, firstOutcomeID: firstOutcomeID, binding: binding, in: db)
        }
    }

    func applyVerifiedSequentialAttendanceClear(_ staged: PracticeSoloAttendanceClearSyncWire.Record,
                                                sibling: PracticeSoloAttendanceClearSyncWire.Record? = nil,
                                                binding: PracticeSyncBinding, in db: Database) throws {
        try PracticeBookingSync.requireAddress(staged.receipt, for: binding)
        try applyVerifiedSequentialAttendanceClear(staged.ledger, firstOutcomeID: staged.proof.firstOutcomeID,
            binding: binding, stagedReceipt: staged.receipt, firstOutcomeDigest: staged.proof.firstOutcomeDigest,
            sibling: sibling, in: db)
    }

    private func applyVerifiedSequentialAttendanceClear(_ clear: PracticeLedgerSyncWire.Record, firstOutcomeID: UUID,
                                                        binding: PracticeSyncBinding,
                                                        stagedReceipt: PracticeSyncStoredOperation? = nil,
                                                        firstOutcomeDigest: String? = nil,
                                                        sibling: PracticeSoloAttendanceClearSyncWire.Record? = nil,
                                                        in db: Database) throws {
        try PracticeBookingSync.requireActiveBinding(binding, in: db)
        let firstVariants = try PracticeBookingSync.variants(for: firstOutcomeID, in: db)
        guard firstVariants.count <= 1, try !PracticeBookingSync.isQuarantined(firstOutcomeID, in: db)
        else { throw AttendanceError.outcomeChanged }
        guard let first = firstVariants.first else { throw AttendanceError.outcomeNeedsReview }
        guard first.operation.recordType == PracticeSoloAttendanceSyncWire.recordType else { throw AttendanceError.outcomeChanged }
        try PracticeBookingSync.requireAddress(first, for: binding)
        if let firstOutcomeDigest, PracticeSoloAttendanceClearSyncWire.firstOutcomeDigest(first.operation) != firstOutcomeDigest {
            throw PracticeSyncImportError.unsupportedPayload
        }
        let recorded = try PracticeSoloAttendanceSyncWire.decode(first)
        guard try !PracticeBookingSync.isQuarantined(recorded.proof.bookingCreateID, in: db)
        else { throw AttendanceError.outcomeChanged }
        guard recorded.id == firstOutcomeID,
              let original = try PracticeLedgerSyncWire.stored(firstOutcomeID, in: db),
              let creation = try PracticeSoloAttendanceSyncInbox.exactBookingReceipt(recorded.proof.bookingCreateID,
                                                                                       for: binding, in: db)
        else { throw AttendanceError.outcomeNeedsReview }

        let root = try PracticeBookingSyncWire.booking(creation)
        let evidence = AttendanceSequentialClearRecords.Evidence(first: first.operation, creation: creation.operation, clear: clear)
        try evidence.validate(clear: clear, original: original, root: root)

        if let saved = try PracticeLedgerSyncWire.stored(clear.id, in: db) {
            guard saved.payload == clear.payload, try AttendanceSequentialClearRecords.evidence(for: clear.id, in: db) == evidence
            else { throw AttendanceError.invalidEntry }
            return
        }
        let authorizedVariants = stagedReceipt.map { [$0] } ?? []
        guard try PracticeBookingSync.variants(for: clear.id, in: db) == authorizedVariants,
              try !PracticeBookingSync.isQuarantined(clear.id, in: db),
              try !Self.containsBaselineOperationID(clear.id, in: db)
        else { throw PracticeSyncError.operationIdentityCollision }

        let history = try BookingRecords.operations(in: db, appointmentID: recorded.appointmentID)
        guard history.contains(root), try PracticeSoloAttendanceSyncInbox.isReady(root, in: db)
        else { throw AttendanceError.outcomeNeedsReview }
        let booking = try ledgerBooking(recorded.appointmentID, in: db)
        let snapshot = try ledgerSnapshot(db)
        let outcome = snapshot.outcomes[booking.id]
        guard booking.phase == .scheduled, booking.overlappingBookingIDs.isEmpty,
              outcome?.needsResolution == false, !snapshot.hasPendingOutcome(booking.id),
              snapshot.groupAttendance.reviews[booking.id] == nil,
              try !PracticeBookingSync.heldOperations(in: db).contains(where: { $0.appointmentID == booking.id })
        else { throw AttendanceError.outcomeChanged }
        do {
            guard try !AttendanceSequentialClearRecords.hasStagedRival(for: booking.id, binding: binding, in: db)
            else { throw AttendanceError.outcomeChanged }
        } catch PracticeSyncImportError.unsupportedPayload {
            // Unreadable competing evidence cannot discredit this Clear's exact receipt.
            throw AttendanceError.outcomeChanged
        }

        let staged = try PracticeBookingSync.stagedOperations(for: binding, in: db).filter { $0.appointmentID == booking.id }
        let expectedHeads: Set<UUID>
        let expectedDecision: AttendanceDecision?
        if let sibling {
            guard stagedReceipt != nil, sibling.ledger.id != clear.id,
                  history == [root], booking.headIDs == [root.id], staged.isEmpty,
                  try hasNoPlannedRoster(for: booking.id, in: db)
            else { throw AttendanceError.outcomeChanged }
            guard try Bool.fetchOne(db, sql: "SELECT NOT EXISTS(SELECT 1 FROM ledger_outbox WHERE op_id = ?)",
                                    arguments: [firstOutcomeID]) == true
            else { throw AttendanceError.outcomeNeedsReview }
            let installed = try hasInstalledClearSibling(sibling, first: first, creation: creation,
                                                        original: original, root: root, binding: binding, in: db)
            expectedHeads = [installed ? sibling.ledger.id : firstOutcomeID]
            expectedDecision = installed ? nil : recorded.decision
        } else {
            expectedHeads = [firstOutcomeID]
            expectedDecision = recorded.decision
        }
        guard outcome?.headIDs == expectedHeads, outcome?.decision == expectedDecision
        else { throw AttendanceError.outcomeChanged }

        if history == [root], booking.headIDs == [root.id] {
            guard staged.allSatisfy({ $0.kind == .move && $0.predecessors == [root.id] && $0.observedOutcomeHeads == [clear.id] })
            else { throw AttendanceError.outcomeChanged }
        } else {
            // Only the typed inbox can install a racing Clear. A staged move
            // must first pass ordinary booking projection with its first
            // outcome present, so this comparison uses an actual booked time.
            guard stagedReceipt != nil, staged.isEmpty,
                  try hasExactMoveCompetingWithSequentialClear(booking, history: history, root: root,
                    firstOutcomeID: firstOutcomeID, binding: binding, in: db)
            else { throw AttendanceError.outcomeChanged }
        }

        try validateLedgerEntry(clear.entry, in: db)
        try PracticeLedgerSyncWire.insert(clear, in: db)
        try AttendanceSequentialClearRecords.record(evidence, for: clear.id, in: db)
        if stagedReceipt == nil { try applyStagedBookingSyncOperations(for: binding, in: db) }
    }

    private func hasInstalledClearSibling(_ sibling: PracticeSoloAttendanceClearSyncWire.Record,
                                          first: PracticeSyncStoredOperation, creation: PracticeSyncStoredOperation,
                                          original: PracticeLedgerSyncWire.Record, root: BookingOperation,
                                          binding: PracticeSyncBinding, in db: Database) throws -> Bool {
        try PracticeBookingSync.requireAddress(sibling.receipt, for: binding)
        guard sibling.proof.firstOutcomeID == first.operation.id,
              sibling.proof.firstOutcomeDigest == PracticeSoloAttendanceClearSyncWire.firstOutcomeDigest(first.operation),
              try PracticeBookingSync.variants(for: sibling.ledger.id, in: db) == [sibling.receipt],
              try !PracticeBookingSync.isQuarantined(sibling.ledger.id, in: db)
        else { throw AttendanceError.outcomeChanged }
        let evidence = AttendanceSequentialClearRecords.Evidence(first: first.operation, creation: creation.operation,
                                                                clear: sibling.ledger)
        do { try evidence.validate(clear: sibling.ledger, original: original, root: root) }
        catch is PracticeSyncImportError { throw AttendanceError.outcomeChanged }
        guard let installed = try PracticeLedgerSyncWire.stored(sibling.ledger.id, in: db) else {
            guard try !Self.containsBaselineOperationID(sibling.ledger.id, in: db) else { throw AttendanceError.outcomeChanged }
            return false
        }
        guard installed.payload == sibling.ledger.payload,
              try AttendanceSequentialClearRecords.evidence(for: sibling.ledger.id, in: db) == evidence
        else { throw AttendanceError.outcomeChanged }
        return true
    }

    private func hasExactMoveCompetingWithSequentialClear(_ booking: BookingState, history: [BookingOperation],
                                                           root: BookingOperation, firstOutcomeID: UUID,
                                                           binding: PracticeSyncBinding, in db: Database) throws -> Bool {
        guard history.count == 2, let move = history.first(where: { $0.id != root.id }),
              booking.headIDs == [move.id], booking.time == move.time, move.time != root.time,
              move.kind == .move, move.predecessors == [root.id], move.observedOutcomeHeads == [firstOutcomeID],
              move.clientID == root.clientID, move.appointmentID == root.appointmentID,
              move.group == nil, move.standingSlotID == nil, move.occurrenceDate == nil,
              let receipt = try PracticeSoloAttendanceSyncInbox.exactBookingReceipt(move.id, for: binding, in: db),
              try PracticeBookingSyncWire.booking(receipt) == move
        else { return false }
        return try hasNoPlannedRoster(for: booking.id, in: db)
    }

    private func hasNoPlannedRoster(for appointmentID: UUID, in db: Database) throws -> Bool {
        return try Bool.fetchOne(db, sql: """
            SELECT NOT EXISTS(SELECT 1 FROM planned_attendees_revision WHERE visit_id = ?)
            """, arguments: [appointmentID]) == true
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
            let operation = try PracticeSoloAttendanceClearSyncWire.correction(in: clear, of: firstOutcomeID)
            guard original.id == firstOutcomeID, original.payload == first.ledger.payload,
                  root == (try PracticeBookingSyncWire.booking(creation)), root.kind == .create, root.predecessors.isEmpty,
                  root.group == nil, root.standingSlotID == nil, root.occurrenceDate == nil,
                  first.proof.bookingCreateID == bookingCreateID,
                  first.proof.bookingCreateDigest == PracticeSoloAttendanceSyncWire.bookingCreateDigest(creation),
                  root.appointmentID == first.appointmentID, root.clientID == first.clientID,
                  root.time == first.decision.scheduled, clear.id != firstOutcomeID, clear.id != bookingCreateID,
                  clearDigest == Self.digest(clear.payload),
                  clear.entry.clientID == first.clientID, operation.appointmentID == first.appointmentID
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
