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
        if let binding = try PracticeSoloPrepaidAttendanceSyncInbox.acceptedBinding(in: db),
           try PracticeBookingSyncEngineState.readReplayBlock(for: binding, in: db).contains(where: {
               $0.operation.recordType == PracticeSoloAttendanceClearSyncWire.recordType
           }) { throw PracticeSoloAttendanceClearReplayError.portableEvidenceRequired }
        // A clean applied receipt has portable raw ledger bytes and witness
        // evidence. V3 cannot hold optional fields on the Clear wrapper.
        let rows = try Row.fetchAll(db, sql: """
            SELECT received.envelope, received.quarantined, installed.ledger_op_id IS NOT NULL AS has_evidence
            FROM practice_sync_received received
            LEFT JOIN \(AttendanceSequentialClearRecords.table) installed ON installed.ledger_op_id = received.op_id
            WHERE json_extract(CAST(received.envelope AS TEXT), '$.operation.recordType') = ?
            """, arguments: [PracticeSoloAttendanceClearSyncWire.recordType])
        for row in rows {
            let quarantined: Bool = row["quarantined"]
            let hasEvidence: Bool = row["has_evidence"]
            guard !quarantined, hasEvidence else { throw PracticeSoloAttendanceClearReplayError.portableEvidenceRequired }
            let receipt = try JSONDecoder().decode(PracticeSyncStoredOperation.self, from: row.decode(forColumn: "envelope"))
            guard let fields = try JSONSerialization.jsonObject(with: Data(receipt.operation.payloadJSON.utf8)) as? [String: Any],
                  Set(fields.keys).isSubset(of: ["firstOutcomeID", "firstOutcomeDigest", "ledgerPayload"])
            else { throw PracticeSoloAttendanceClearReplayError.portableEvidenceRequired }
        }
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

    private struct Candidate {
        let record: PracticeSoloAttendanceClearSyncWire.Record
        let installed: Bool
        let quarantined: Bool

        var id: UUID { record.ledger.id }
    }

    static func receipts(for visit: UUID, binding: PracticeSyncBinding, in db: Database) throws -> [PracticeSyncStoredOperation] {
        let rows = try Row.fetchAll(db, sql: """
            SELECT envelope, quarantined FROM practice_sync_received
            WHERE json_extract(CAST(envelope AS TEXT), '$.operation.recordType') = ?
            """, arguments: [PracticeSoloAttendanceClearSyncWire.recordType])
        return try rows.compactMap { row in
            let receipt = try JSONDecoder().decode(PracticeSyncStoredOperation.self, from: row.decode(forColumn: "envelope"))
            let quarantined: Bool = row["quarantined"]
            try PracticeBookingSync.requireAddress(receipt, for: binding, allowBaseline: quarantined)
            do {
                return try PracticeSoloAttendanceClearSyncWire.decode(receipt).appointmentID == visit ? receipt : nil
            } catch where quarantined { return nil }
        }
    }

    static func matchesOrdinaryParent(_ noShow: PracticeSoloAttendanceConflictSync.Witness,
                                      for binding: PracticeSyncBinding, in db: Database) throws -> Bool {
        guard !noShow.installed, noShow.record.decision.kind == .noShow,
              try !PracticeSoloAttendanceConflictSync.hasPrepaidEvidence(for: noShow.record.appointmentID, binding: binding, in: db)
        else { return false }
        let candidates = try receipts(for: noShow.record.appointmentID, binding: binding, in: db)
        guard
              candidates.count == 1, let clear = candidates.first,
              try !PracticeBookingSync.isQuarantined(clear.operation.id, in: db),
              try PracticeBookingSync.variants(for: clear.operation.id, in: db) == [clear]
        else { return false }
        let proof = try PracticeSoloAttendanceClearSyncWire.decode(clear).proof
        return proof.firstOutcomeID == noShow.id &&
            proof.firstOutcomeDigest == PracticeSoloAttendanceClearSyncWire.firstOutcomeDigest(noShow.receipt.operation)
    }

    static func applyReadyOrdinary(for binding: PracticeSyncBinding, in store: PracticeStore, db: Database) throws -> Int {
        guard binding.account.environment == .development, try !PracticeBookingSync.areWritesPaused(in: db),
              try PracticeBookingSyncEngineState.replayBlockReason(for: binding, in: db) == nil else { return 0 }
        return try applyReady(for: binding, in: store, db: db, ordinaryNoShowOnly: true).values.filter { $0 == .applied }.count
    }

    static func applyReady(for binding: PracticeSyncBinding, in store: PracticeStore, db: Database,
                           ordinaryNoShowOnly: Bool = false) throws
        -> [UUID: PracticeSoloAttendanceClearReplayStatus] {
        let rows = try Row.fetchAll(db, sql: """
            SELECT received.envelope, received.quarantined, ledger.id IS NOT NULL AS installed
            FROM practice_sync_received received LEFT JOIN ledger_op ledger ON ledger.id = received.op_id
            WHERE json_extract(CAST(received.envelope AS TEXT), '$.operation.recordType') = ?
            ORDER BY received.op_id, received.envelope
            """, arguments: [PracticeSoloAttendanceClearSyncWire.recordType])
        var result: [UUID: PracticeSoloAttendanceClearReplayStatus] = [:]
        var byVisit: [UUID: [Candidate]] = [:]
        for row in rows {
            let receipt = try JSONDecoder().decode(PracticeSyncStoredOperation.self, from: row.decode(forColumn: "envelope"))
            let quarantined: Bool = row["quarantined"]
            let installed: Bool = row["installed"]
            try PracticeBookingSync.requireAddress(receipt, for: binding, allowBaseline: quarantined)
            if quarantined, !installed { result[receipt.operation.id] = .quarantined }
            do {
                let record = try PracticeSoloAttendanceClearSyncWire.decode(receipt)
                byVisit[record.appointmentID, default: []].append(.init(record: record, installed: installed, quarantined: quarantined))
            } catch PracticeSyncImportError.unsupportedPayload {
                if !quarantined { try quarantine(receipt, in: db) }
                if !installed { result[receipt.operation.id] = .quarantined }
            }
        }

        for visit in byVisit.keys.sorted(by: { $0.uuidString < $1.uuidString }) {
            let candidates = byVisit[visit, default: []]
            let pending = candidates.filter { !$0.installed && result[$0.id] == nil }
            guard let first = pending.first else { continue }
            if ordinaryNoShowOnly {
                guard candidates.count == 1, !first.quarantined,
                      let prepared = try PracticeSoloAttendanceClearDelivery.preview(visit, applying: first.record.receipt,
                          for: binding, in: store, db: db),
                      prepared.noShowID == first.record.proof.firstOutcomeID
                else {
                    for candidate in pending { result[candidate.id] = .waitingForEvidence }
                    continue
                }
            }
            let isPair = candidates.count == 2 && candidates[0].id != candidates[1].id &&
                candidates[0].record.proof.firstOutcomeID == candidates[1].record.proof.firstOutcomeID &&
                candidates[0].record.proof.firstOutcomeDigest == candidates[1].record.proof.firstOutcomeDigest &&
                candidates.allSatisfy { !$0.quarantined }
            guard candidates.count == 1 || isPair else {
                for candidate in pending { result[candidate.id] = .needsReview }
                continue
            }

            var current = first
            do {
                // If both are new, no member of the pair can project alone
                // after either evidence or identity check fails.
                try db.inSavepoint {
                    for candidate in pending {
                        current = candidate
                        let sibling = isPair ? candidates.first(where: { $0.id != candidate.id })?.record : nil
                        try store.applyVerifiedSequentialAttendanceClear(candidate.record, sibling: sibling, binding: binding, in: db)
                        if ordinaryNoShowOnly { try PracticeSoloAttendanceClearDelivery.retainApplied(candidate.record.receipt, in: db) }
                    }
                    return .commit
                }
                for candidate in pending { result[candidate.id] = .applied }
            } catch AttendanceError.outcomeNeedsReview {
                for candidate in pending { result[candidate.id] = .waitingForEvidence }
            } catch AttendanceError.outcomeChanged {
                for candidate in pending { result[candidate.id] = .needsReview }
            } catch PracticeSyncImportError.unsupportedPayload, PracticeSyncError.operationIdentityCollision {
                try quarantine(current.record.receipt, in: db)
                for candidate in pending {
                    result[candidate.id] = candidate.id == current.id ? .quarantined : .needsReview
                }
            }
            if result[first.id] == .applied {
                // Booking replay errors roll back the Clear evidence too.
                try store.applyStagedBookingSyncOperations(for: binding, in: db)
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
