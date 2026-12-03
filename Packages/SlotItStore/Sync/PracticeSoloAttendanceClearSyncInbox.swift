import Foundation
import GRDB
import SlotItDomain

enum PracticeSoloAttendanceClearReplayStatus: Equatable {
    case applied
    case waitingForEvidence
    case needsReview
    case quarantined
}

enum PracticeSoloAttendanceClearReplayError: LocalizedError, Equatable {
    case portableEvidenceRequired

    var errorDescription: String? {
        "A received attendance change is waiting for sync or review. SlotIt can make a verified copy once it’s resolved."
    }
}

extension PracticeStore {
    /// Closed replay for fake receipts. The ordinary dispatcher still holds
    /// this kind, and this entry point does not write an engine checkpoint.
    @discardableResult
    func applyReceivedSequentialAttendanceClearSyncOperations(_ operations: [PracticeSyncStoredOperation],
                                                               for binding: PracticeSyncBinding) throws
        -> [UUID: PracticeSoloAttendanceClearReplayStatus] {
        try db.write { db in
            try PracticeBookingSync.requireActiveBinding(binding, in: db)
            guard try PracticeBookingSyncEngineState.replayBlockReason(for: binding, in: db) == nil
            else { throw PracticeSyncError.headChanged }
            try PracticeSoloAttendanceClearSyncInbox.remember(operations, for: binding, in: db)
            try PracticeSoloAttendanceSyncInbox.applyReady(for: binding, in: self, db: db)
            try applyStagedBookingSyncOperations(for: binding, in: db)
            var result = try PracticeSoloAttendanceClearSyncInbox.applyReady(for: binding, in: self, db: db)
            for receipt in operations where result[receipt.operation.id] == nil {
                let id = receipt.operation.id
                if try PracticeBookingSync.isQuarantined(id, in: db) { result[id] = .quarantined }
                else if try AttendanceSequentialClearRecords.evidence(for: id, in: db) != nil { result[id] = .applied }
            }
            return result
        }
    }
}

enum PracticeSoloAttendanceClearSyncInbox {
    static func requirePortableProjection(in db: Database) throws {
        // A clean applied receipt has portable raw ledger bytes and witness
        // evidence. Pending or disputed receipts still live only in this inbox.
        let unrepresented = try Bool.fetchOne(db, sql: """
            SELECT EXISTS (
                SELECT 1 FROM practice_sync_received received
                LEFT JOIN \(AttendanceSequentialClearRecords.table) installed ON installed.ledger_op_id = received.op_id
                WHERE json_extract(CAST(received.envelope AS TEXT), '$.operation.recordType') = ?
                  AND (received.quarantined OR installed.ledger_op_id IS NULL)
            )
            """, arguments: [PracticeSoloAttendanceClearSyncWire.recordType])
        guard unrepresented == false else { throw PracticeSoloAttendanceClearReplayError.portableEvidenceRequired }
    }

    static func remember(_ operations: [PracticeSyncStoredOperation], for binding: PracticeSyncBinding,
                         in db: Database) throws {
        for receipt in operations {
            try PracticeBookingSync.requireAddress(receipt, for: binding)
            let operation = receipt.operation
            guard operation.recordType == PracticeSoloAttendanceClearSyncWire.recordType
            else { throw PracticeSyncImportError.unsupportedStream(operation.recordType) }
            let variants = try PracticeBookingSync.variants(for: operation.id, in: db)
            if variants.contains(receipt) { continue }
            for variant in variants { try PracticeBookingSync.requireAddress(variant, for: binding, allowBaseline: true) }

            if try !variants.isEmpty || operation.id == binding.practiceID
                || PracticeStore.containsBaselineOperationID(operation.id, in: db) {
                try quarantine(receipt, in: db)
                continue
            }
            do {
                _ = try PracticeSoloAttendanceClearSyncWire.decode(receipt)
                try PracticeBookingSync.remember(receipt, asQuarantined: false, in: db)
            } catch PracticeSyncImportError.unsupportedPayload {
                try quarantine(receipt, in: db)
            }
        }
    }

    static func applyReady(for binding: PracticeSyncBinding, in store: PracticeStore, db: Database) throws
        -> [UUID: PracticeSoloAttendanceClearReplayStatus] {
        let rows = try Row.fetchAll(db, sql: """
            SELECT envelope, quarantined FROM practice_sync_received received
            WHERE json_extract(CAST(received.envelope AS TEXT), '$.operation.recordType') = ?
              AND NOT EXISTS(SELECT 1 FROM ledger_op WHERE id = received.op_id)
            ORDER BY op_id, envelope
            """, arguments: [PracticeSoloAttendanceClearSyncWire.recordType])
        var result: [UUID: PracticeSoloAttendanceClearReplayStatus] = [:]
        var byVisit: [UUID: [PracticeSoloAttendanceClearSyncWire.Record]] = [:]
        for row in rows {
            let receipt = try JSONDecoder().decode(PracticeSyncStoredOperation.self, from: row.decode(forColumn: "envelope"))
            try PracticeBookingSync.requireAddress(receipt, for: binding)
            let quarantined: Bool = row["quarantined"]
            if quarantined { result[receipt.operation.id] = .quarantined }
            do {
                let record = try PracticeSoloAttendanceClearSyncWire.decode(receipt)
                byVisit[record.appointmentID, default: []].append(record)
            } catch PracticeSyncImportError.unsupportedPayload {
                try quarantine(receipt, in: db)
                result[receipt.operation.id] = .quarantined
            }
        }

        for visit in byVisit.keys.sorted(by: { $0.uuidString < $1.uuidString }) {
            let candidates = byVisit[visit, default: []]
            for candidate in candidates {
                let id = candidate.receipt.operation.id
                guard result[id] == nil else { continue }
                guard candidates.count == 1 else {
                    result[id] = .needsReview
                    continue
                }
                do {
                    try store.applyVerifiedSequentialAttendanceClear(candidate, binding: binding, in: db)
                    result[id] = .applied
                } catch AttendanceError.outcomeNeedsReview {
                    result[id] = .waitingForEvidence
                } catch AttendanceError.outcomeChanged {
                    result[id] = .needsReview
                } catch PracticeSyncImportError.unsupportedPayload, PracticeSyncError.operationIdentityCollision {
                    try quarantine(candidate.receipt, in: db)
                    result[id] = .quarantined
                }
                if result[id] == .applied {
                    // Booking replay errors roll back the Clear and its evidence together.
                    try store.applyStagedBookingSyncOperations(for: binding, in: db)
                }
            }
        }
        return result
    }

    private static func quarantine(_ receipt: PracticeSyncStoredOperation, in db: Database) throws {
        try PracticeBookingSync.remember(receipt, asQuarantined: true, in: db)
        try db.execute(sql: "UPDATE practice_sync_received SET quarantined = 1 WHERE op_id = ?",
                       arguments: [receipt.operation.id])
    }
}
