import Foundation
import GRDB
import SlotItDomain

public struct SequentialNoShowClearPreview: Equatable, Sendable {
    public let appointmentID: UUID
    public let bookingHeadID: UUID
    public let noShowID: UUID
    public let impact: AttendanceImpact
    fileprivate let binding: PracticeSyncBinding
    fileprivate let first: PracticeSyncStoredOperation
    fileprivate let creation: PracticeSyncStoredOperation
}

extension PracticeStore {
    public func previewSequentialNoShowClear(appointmentID: UUID, for binding: PracticeSyncBinding) throws -> SequentialNoShowClearPreview? {
        try db.read { db in
            try requireSoloAttendanceTrialBinding(binding, in: db)
            return try PracticeSoloAttendanceClearDelivery.preview(appointmentID, for: binding, in: self, db: db)
        }
    }

    public func clearSequentialNoShow(_ preview: SequentialNoShowClearPreview, for binding: PracticeSyncBinding,
                                      id: UUID = UUID()) throws {
        try db.write { db in
            try requireSoloAttendanceTrialBinding(binding, in: db)
            try PracticeSoloAttendanceClearDelivery.save(preview, id: id, for: binding, in: self, db: db)
        }
    }
}

enum PracticeSoloAttendanceClearDelivery {
    static let migration = "practice-sequential-attendance-clear-delivery"
    static let table = "practice_sync_sequential_attendance_clear"

    static func migrate(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE \(table) (
                op_id TEXT PRIMARY KEY NOT NULL REFERENCES ledger_op(id) ON DELETE CASCADE,
                envelope BLOB
            )
            """)
    }

    /// A verified baseline carries the historical correction without its
    /// original transport address. Keep connected successors held after adoption.
    static func markVerifiedBaseline(in db: Database) throws {
        try db.execute(sql: """
            INSERT INTO \(table) (op_id, envelope)
            SELECT ledger_op_id, NULL FROM \(AttendanceSequentialClearRecords.table)
            """)
    }

    static func preview(_ visit: UUID, applying clear: PracticeSyncStoredOperation? = nil, for binding: PracticeSyncBinding,
                        in store: PracticeStore, db: Database) throws -> SequentialNoShowClearPreview? {
        let snapshot = try store.ledgerSnapshot(db)
        guard let outcome = snapshot.outcomes[visit], outcome.headIDs.count == 1, let head = outcome.headIDs.first,
              let decision = outcome.decision, !outcome.needsResolution, !snapshot.hasPendingOutcome(visit),
              snapshot.groupAttendance.reviews[visit] == nil,
              PracticeSoloAttendanceConflictSync.outcomeHistory(for: visit, in: snapshot.entries).map(\.id) == [head],
              let original = try acknowledgedNoShow(head, visit: visit, for: binding, in: store, db: db),
              decision == original.record.decision,
              try PracticeSoloAttendanceClearSyncInbox.receipts(for: visit, binding: binding, in: db) == (clear.map { [$0] } ?? [])
        else { return nil }
        return SequentialNoShowClearPreview(appointmentID: visit, bookingHeadID: original.creation.operation.id,
            noShowID: head, impact: AttendanceImpact(previous: decision, proposed: nil), binding: binding,
            first: original.first, creation: original.creation)
    }

    static func save(_ reviewed: SequentialNoShowClearPreview, id: UUID, for binding: PracticeSyncBinding,
                     in store: PracticeStore, db: Database) throws {
        guard reviewed.binding == binding else { throw PracticeSyncError.headChanged }
        if let receipt = try installedReceipt(id, in: db) {
            try PracticeBookingSync.requireAddress(receipt, for: binding)
            let record = try PracticeSoloAttendanceClearSyncWire.decode(receipt)
            let evidence = AttendanceSequentialClearRecords.Evidence(first: reviewed.first.operation,
                creation: reviewed.creation.operation, clear: record.ledger)
            guard record.appointmentID == reviewed.appointmentID, record.proof.firstOutcomeID == reviewed.noShowID,
                  record.proof.firstOutcomeDigest == PracticeSoloAttendanceClearSyncWire.firstOutcomeDigest(reviewed.first.operation),
                  try PracticeLedgerSyncWire.stored(id, in: db)?.payload == record.ledger.payload,
                  try AttendanceSequentialClearRecords.evidence(for: id, in: db) == evidence,
                  try PracticeBookingSync.variants(for: id, in: db) == [receipt],
                  try !PracticeBookingSync.isQuarantined(id, in: db)
            else { throw PracticeSyncError.operationIdentityCollision }
            return
        }
        guard try preview(reviewed.appointmentID, for: binding, in: store, db: db) == reviewed
        else { throw AttendanceError.outcomeChanged }
        guard id != binding.practiceID, try !PracticeStore.containsBaselineOperationID(id, in: db),
              try PracticeLedgerSyncWire.stored(id, in: db) == nil,
              try PracticeBookingSync.variants(for: id, in: db).isEmpty
        else { throw PracticeSyncError.operationIdentityCollision }

        let first = try PracticeSoloAttendanceSyncWire.decode(reviewed.first)
        let correction = OutcomeOperation(appointmentID: reviewed.appointmentID, decision: nil,
                                          predecessors: [reviewed.noShowID], note: "Cleared attendance")
        let entry = LedgerEntry(id: id, clientID: first.clientID, recordedAt: store.now(), fact: .outcome(correction))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let proof = PracticeSoloAttendanceClearSyncWire.Payload(firstOutcomeID: reviewed.noShowID,
            firstOutcomeDigest: PracticeSoloAttendanceClearSyncWire.firstOutcomeDigest(reviewed.first.operation),
            ledgerPayload: String(decoding: try encoder.encode(entry), as: UTF8.self))
        let receipt = PracticeSyncStoredOperation(operation: .init(id: id, recordType: PracticeSoloAttendanceClearSyncWire.recordType,
            payloadJSON: String(decoding: try encoder.encode(proof), as: UTF8.self)), address: binding.address(for: id), isBaseline: false)
        try PracticeSoloAttendanceClearSyncInbox.remember([receipt], for: binding, in: db)
        try store.applyVerifiedSequentialAttendanceClear(PracticeSoloAttendanceClearSyncWire.decode(receipt), binding: binding, in: db)
        try retainApplied(receipt, in: db)
        try db.execute(sql: "INSERT INTO ledger_outbox (op_id) VALUES (?)", arguments: [id])
    }

    static func retainApplied(_ receipt: PracticeSyncStoredOperation, in db: Database) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        try db.execute(sql: "INSERT INTO \(table) (op_id, envelope) VALUES (?, ?)",
                       arguments: [receipt.operation.id, try encoder.encode(receipt)])
    }

    static func pending(for binding: PracticeSyncBinding, in store: PracticeStore, db: Database) throws -> [PracticeSyncStoredOperation] {
        try PracticeBookingSync.requireBinding(binding, in: db)
        guard binding.account.environment == .development, try !PracticeBookingSync.areWritesPaused(in: db),
              try PracticeBookingSyncEngineState.replayBlockReason(for: binding, in: db) == nil else { return [] }
        let envelopes = try Data.fetchAll(db, sql: """
            SELECT clear.envelope FROM \(table) clear JOIN ledger_outbox pending ON clear.op_id = pending.op_id
            WHERE clear.envelope IS NOT NULL ORDER BY clear.op_id
            """)
        guard !envelopes.isEmpty else { return [] }
        let snapshot = try store.ledgerSnapshot(db)
        return try envelopes.map { try JSONDecoder().decode(PracticeSyncStoredOperation.self, from: $0) }.filter { receipt in
            try PracticeBookingSync.requireAddress(receipt, for: binding)
            let id = receipt.operation.id
            let record = try PracticeSoloAttendanceClearSyncWire.decode(receipt)
            let visit = record.appointmentID
            let history = PracticeSoloAttendanceConflictSync.outcomeHistory(for: visit, in: snapshot.entries)
            guard let outcome = snapshot.outcomes[visit], outcome.headIDs == [id], outcome.decision == nil,
                  !outcome.needsResolution, !snapshot.hasPendingOutcome(visit), snapshot.groupAttendance.reviews[visit] == nil,
                  Set(history.map(\.id)) == [id, record.proof.firstOutcomeID],
                  try !PracticeBookingSync.isQuarantined(id, in: db),
                  try PracticeBookingSync.variants(for: id, in: db) == [receipt],
                  try PracticeLedgerSyncWire.stored(id, in: db)?.payload == record.ledger.payload,
                  let original = try acknowledgedNoShow(record.proof.firstOutcomeID, visit: visit,
                                                         for: binding, in: store, db: db),
                  PracticeSoloAttendanceClearSyncWire.firstOutcomeDigest(original.first.operation) == record.proof.firstOutcomeDigest,
                  try PracticeSoloAttendanceClearSyncInbox.receipts(for: visit, binding: binding, in: db) == [receipt],
                  try AttendanceSequentialClearRecords.evidence(for: id, in: db) ==
                    AttendanceSequentialClearRecords.Evidence(first: original.first.operation, creation: original.creation.operation,
                                                              clear: record.ledger)
            else { return false }
            return true
        }
    }

    static func acknowledge(_ receipts: [PracticeSyncStoredOperation], for binding: PracticeSyncBinding,
                            in store: PracticeStore, db: Database) throws {
        try PracticeBookingSync.requireActiveBinding(binding, in: db)
        let eligible = try pending(for: binding, in: store, db: db)
        for receipt in receipts {
            try PracticeBookingSync.requireAddress(receipt, for: binding)
            let id = try PracticeSoloAttendanceClearSyncWire.decode(receipt).ledger.id
            if let original = try installedReceipt(id, in: db), original != receipt {
                throw PracticeSyncError.operationIdentityCollision
            }
            if eligible.contains(receipt) { try db.execute(sql: "DELETE FROM ledger_outbox WHERE op_id = ?", arguments: [id]) }
        }
    }

    static func blocksUnsupportedSuccessor(_ heads: Set<UUID>, in db: Database) throws -> Bool {
        guard !heads.isEmpty, let binding = try PracticeSoloPrepaidAttendanceSyncInbox.acceptedBinding(in: db),
              binding.account.environment == .development else { return false }
        return try heads.contains { id in
            try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM \(table) WHERE op_id = ?)", arguments: [id]) == true
        }
    }

    private struct NoShow {
        let first: PracticeSyncStoredOperation
        let creation: PracticeSyncStoredOperation
        let record: PracticeSoloAttendanceSyncWire.Record
    }

    private static func acknowledgedNoShow(_ id: UUID, visit: UUID, for binding: PracticeSyncBinding,
                                           in store: PracticeStore, db: Database) throws -> NoShow? {
        let variants = try PracticeBookingSync.variants(for: id, in: db)
        guard binding.account.environment == .development, variants.count == 1, let first = variants.first,
              first.operation.recordType == PracticeSoloAttendanceSyncWire.recordType,
              try !PracticeBookingSync.isQuarantined(id, in: db),
              try Bool.fetchOne(db, sql: "SELECT NOT EXISTS(SELECT 1 FROM ledger_outbox WHERE op_id = ?)", arguments: [id]) == true
        else { return nil }
        try PracticeBookingSync.requireAddress(first, for: binding)
        let record = try PracticeSoloAttendanceSyncWire.decode(first)
        guard record.appointmentID == visit, record.decision.kind == .noShow,
              try PracticeLedgerSyncWire.stored(id, in: db)?.payload == record.ledger.payload,
              let booking = try store.bookingStates(in: db).first(where: { $0.id == visit }),
              try store.isEligibleSoloAttendanceTrialBooking(booking, binding: binding, in: db),
              let creation = try PracticeSoloAttendanceTypedOutbox.unchangedBookingReceipt(appointmentID: visit,
                  clientID: record.clientID, time: record.decision.scheduled, rootID: record.proof.bookingCreateID, binding: binding, in: db),
              PracticeSoloAttendanceSyncWire.bookingCreateDigest(creation) == record.proof.bookingCreateDigest,
              try PracticeSoloAttendanceSyncDelivery.receivedAttendanceIDs(for: binding, in: db)[visit] == [id],
              try !PracticeSoloAttendanceConflictSync.hasPrepaidEvidence(for: visit, binding: binding, in: db)
        else { return nil }
        return NoShow(first: first, creation: creation, record: record)
    }

    private static func installedReceipt(_ id: UUID, in db: Database) throws -> PracticeSyncStoredOperation? {
        try Data.fetchOne(db, sql: "SELECT envelope FROM \(table) WHERE op_id = ?", arguments: [id]).map {
            try JSONDecoder().decode(PracticeSyncStoredOperation.self, from: $0)
        }
    }
}
