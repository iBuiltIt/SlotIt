import Foundation
import GRDB
import SlotItDomain

enum PracticePersonalTransferSyncReplayStatus: Equatable, Sendable {
    case applied, waitingForEvidence, needsReview, quarantined
}

enum PracticePersonalTransferSyncReplayError: LocalizedError, Equatable {
    case portableEvidenceRequired

    var errorDescription: String? {
        "A received session transfer cannot yet be included in a verified copy of this practice."
    }
}

extension PracticeStore {
    /// Closed replay for the first exact transfer and its funding and profile witnesses.
    @discardableResult
    func applyReceivedPersonalTransferSyncOperations(_ operations: [PracticeSyncStoredOperation],
                                                    for binding: PracticeSyncBinding) throws
        -> [UUID: PracticePersonalTransferSyncReplayStatus] {
        try db.write { db in
            try PracticePersonalTransferSyncInbox.requireAccess(binding, in: db)
            try PracticePersonalTransferSyncInbox.remember(operations, for: binding, in: db)
            return try PracticePersonalTransferSyncInbox.applyReady(for: binding, in: self, db: db)
        }
    }
}

enum PracticePersonalTransferSyncInbox {
    private struct Candidate {
        let record: PracticePersonalTransferSyncWire.Record
        let quarantined: Bool
        let installed: Bool
    }

    static func requireAccess(_ binding: PracticeSyncBinding, in db: Database) throws {
        try PracticeBookingSync.requireActiveBinding(binding, in: db)
        guard binding.account.environment == .development,
              try PracticeBookingSyncEngineState.replayBlockReason(for: binding, in: db) == nil
        else { throw PracticeSyncError.headChanged }
    }

    static func remember(_ operations: [PracticeSyncStoredOperation], for binding: PracticeSyncBinding,
                         in db: Database) throws {
        try requireAccess(binding, in: db)
        for receipt in operations {
            try PracticeBookingSync.requireAddress(receipt, for: binding)
            let operation = receipt.operation
            guard operation.recordType == PracticePersonalTransferSyncWire.recordType
            else { throw PracticeSyncImportError.unsupportedStream(operation.recordType) }
            guard operation.id != binding.practiceID else { throw PracticeSyncError.operationIdentityCollision }
            let variants = try PracticeBookingSync.variants(for: operation.id, in: db)
            if variants.contains(receipt) { continue }
            if let prior = variants.first {
                try PracticeBookingSync.quarantine(prior, and: receipt, for: binding, in: db)
            } else if try PracticeStore.containsBaselineOperationID(operation.id, in: db)
                || AttendanceMoveRecords.keep(id: operation.id, in: db) != nil {
                // The existing materialized identity may have no retained wire bytes.
                try quarantine(receipt, in: db)
            } else {
                do {
                    _ = try PracticePersonalTransferSyncWire.decode(receipt)
                    try PracticeBookingSync.remember(receipt, asQuarantined: false, in: db)
                } catch PracticeSyncImportError.unsupportedPayload {
                    try quarantine(receipt, in: db)
                }
            }
        }
    }

    static func applyReady(for binding: PracticeSyncBinding, in store: PracticeStore, db: Database) throws
        -> [UUID: PracticePersonalTransferSyncReplayStatus] {
        try requireAccess(binding, in: db)
        var result: [UUID: PracticePersonalTransferSyncReplayStatus] = [:]
        let byPurchase = try Dictionary(grouping: candidates(for: binding, reportingQuarantine: &result, in: db),
                                        by: { $0.record.purchaseID })
        for candidates in byPurchase.values {
            for candidate in candidates where !candidate.quarantined {
                let record = candidate.record
                if candidate.installed {
                    result[record.id] = .applied
                } else if candidates.count != 1 {
                    result[record.id] = .needsReview
                } else {
                    do {
                        result[record.id] = try apply(record, for: binding, in: store, db: db)
                    } catch PracticeSyncImportError.unsupportedPayload {
                        try quarantine(record.receipt, in: db)
                        result[record.id] = .quarantined
                    }
                }
            }
        }
        return result
    }

    static func unprojectedPurchaseIDs(for binding: PracticeSyncBinding, in db: Database) throws -> Set<UUID> {
        var quarantined: [UUID: PracticePersonalTransferSyncReplayStatus] = [:]
        return try Set(candidates(for: binding, reportingQuarantine: &quarantined, in: db).compactMap { candidate in
            candidate.quarantined || !candidate.installed ? candidate.record.purchaseID : nil
        })
    }

    static func requirePortableProjection(in db: Database) throws {
        // The raw ledger can restore balances, but it cannot preserve the exact
        // outer receipt or prove the three reviewed dependencies in another generation.
        if try Bool.fetchOne(db, sql: """
            SELECT EXISTS(SELECT 1 FROM practice_sync_received
                WHERE json_extract(CAST(envelope AS TEXT), '$.operation.recordType') = ?)
            """, arguments: [PracticePersonalTransferSyncWire.recordType]) == true {
            throw PracticePersonalTransferSyncReplayError.portableEvidenceRequired
        }
        if let binding = try PracticeSoloPrepaidAttendanceSyncInbox.acceptedBinding(in: db),
           try PracticeBookingSyncEngineState.readReplayBlock(for: binding, in: db).contains(where: {
               $0.operation.recordType == PracticePersonalTransferSyncWire.recordType
           }) { throw PracticePersonalTransferSyncReplayError.portableEvidenceRequired }
    }

    private static func candidates(for binding: PracticeSyncBinding,
                                   reportingQuarantine statuses: inout [UUID: PracticePersonalTransferSyncReplayStatus],
                                   in db: Database) throws -> [Candidate] {
        let rows = try Row.fetchAll(db, sql: """
            SELECT received.envelope, received.quarantined, ledger.payload AS installed
            FROM practice_sync_received received LEFT JOIN ledger_op ledger ON ledger.id = received.op_id
            WHERE json_extract(CAST(envelope AS TEXT), '$.operation.recordType') = ?
            ORDER BY received.op_id, received.envelope
            """, arguments: [PracticePersonalTransferSyncWire.recordType])
        return try rows.compactMap { row in
            let receipt = try JSONDecoder().decode(PracticeSyncStoredOperation.self, from: row.decode(forColumn: "envelope"))
            let quarantined: Bool = row["quarantined"]
            try PracticeBookingSync.requireAddress(receipt, for: binding, allowBaseline: quarantined)
            if quarantined { statuses[receipt.operation.id] = .quarantined }
            do {
                let record = try PracticePersonalTransferSyncWire.decode(receipt)
                return Candidate(record: record, quarantined: quarantined,
                                 installed: record.ledger.payload == (row["installed"] as Data?))
            } catch where quarantined { return nil }
        }
    }

    private static func apply(_ record: PracticePersonalTransferSyncWire.Record, for binding: PracticeSyncBinding,
                              in store: PracticeStore, db: Database) throws -> PracticePersonalTransferSyncReplayStatus {
        guard try PracticeBookingSync.variants(for: record.id, in: db) == [record.receipt],
              try !PracticeStore.containsBaselineOperationID(record.id, in: db)
        else { throw PracticeSyncError.operationIdentityCollision }
        guard let purchase = try PracticeLedgerSyncWire.stored(record.purchaseID, in: db),
              try PracticeLedgerSyncWire.hasAcknowledgedPersonalPurchase(purchase, for: binding, in: db)
        else { return .waitingForEvidence }
        guard let terms = PracticeDirectPrepaidBaselineMembership.purchase(in: purchase.entry),
              purchase.entry.clientID == record.move.sourceID, terms.package == record.move.package,
              record.move.sessions <= terms.sessions, record.proof.purchase.matches(purchase.payload)
        else { throw PracticeSyncImportError.unsupportedPayload }

        let move = record.move
        guard try hasAcknowledgedProfile(record.proof.sourceProfile, clientID: move.sourceID, expectedName: move.sourceName,
                                         on: move.date, binding: binding, in: store, db: db),
              try hasAcknowledgedProfile(record.proof.recipientProfile, clientID: move.recipientID, expectedName: move.recipientName,
                                         on: move.date, binding: binding, in: store, db: db)
        else { return .waitingForEvidence }

        let entries = try LedgerRecords.entries(in: db)
        let before = try store.ledgerSnapshot(db, entries: entries)
        let staged = try PracticeLedgerSyncReplay.unprojectedRecords(for: binding, includingQuarantined: true, in: db).map(\.entry)
        guard try PracticeSoloPrepaidAttendanceSyncInbox.records(for: binding, in: db).allSatisfy({ $0.purchase != purchase.id }),
              PracticeSoloPrepaidAttendanceSyncInbox.relatedLedgerIDs(in: entries + staged, purchase: purchase.id, visits: [],
                                                                      store: store).isEmpty,
              try before.packagePurchaseVersion(id: purchase.id).headIDs == [purchase.id],
              let credit = before.credits.records[purchase.id], credit.purchase == terms,
              before.remainingSoloSessions(in: credit) == terms.sessions
        else { return .needsReview }
        do {
            guard try store.assessPersonalTransferReplay(record.ledger.entry, in: db) == .ready else { return .needsReview }
        } catch AttendanceError.invalidEntry {
            throw PracticeSyncImportError.unsupportedPayload
        }

        try PracticeLedgerSyncWire.insert(record.ledger, in: db)
        let after = try store.ledgerSnapshot(db, entries: LedgerRecords.entries(in: db))
        guard after.credits.applied.contains(record.id), after.preservesPackageUses(from: before),
              after.remainingSoloSessions(in: credit) == terms.sessions - move.sessions,
              let moved = after.credits.records[record.id], moved.isMovedCredit, moved.purchase.groupID == move.recipientID,
              moved.purchase.package == move.package, after.remainingSoloSessions(in: moved) == move.sessions,
              after.payments() == before.payments()
        else { throw AttendanceError.outcomeChanged }
        return .applied
    }

    private static func hasAcknowledgedProfile(_ proof: PracticePersonalTransferSyncWire.Witness, clientID: UUID,
                                               expectedName: String, on date: String, binding: PracticeSyncBinding,
                                               in store: PracticeStore, db: Database) throws -> Bool {
        let variants = try PracticeBookingSync.variants(for: proof.id, in: db)
        guard variants.count == 1, let receipt = variants.first, receipt.operation.recordType == PracticeProfileSyncWire.recordType,
              try !PracticeBookingSync.isQuarantined(proof.id, in: db),
              let installed = try PracticeProfileSyncWire.storedRevision(proof.id, in: db)
        else { return false }
        try PracticeBookingSync.requireAddress(receipt, for: binding)
        let wire = try PracticeProfileSyncWire.projectedRevision(receipt, zone: store.timeZone).wire
        guard wire.clientID == clientID, wire.parents.isEmpty,
              wire.name.utf8.elementsEqual(expectedName.utf8), proof.matches(Data(receipt.operation.payloadJSON.utf8))
        else { throw PracticeSyncImportError.unsupportedPayload }
        guard installed.clientID == clientID, installed.parents.isEmpty, installed.name.utf8.elementsEqual(wire.name.utf8),
              installed.detailsJSON.utf8.elementsEqual(wire.detailsJSON.utf8),
              try UUID.fetchAll(db, sql: "SELECT id FROM client_profile_op WHERE client_id = ?", arguments: [clientID]) == [proof.id],
              try Bool.fetchOne(db, sql: """
                  SELECT NOT EXISTS(SELECT 1 FROM practice_data_outbox WHERE client_op_id = ?)
                     AND NOT EXISTS(SELECT 1 FROM practice_sync_received receipt
                        WHERE json_extract(CAST(receipt.envelope AS TEXT), '$.operation.recordType') = ?
                          AND lower(json_extract(json_extract(CAST(receipt.envelope AS TEXT), '$.operation.payloadJSON'), '$.clientID')) = ?
                          AND (receipt.quarantined OR NOT EXISTS(SELECT 1 FROM client_profile_op WHERE id = receipt.op_id)))
                  """, arguments: [proof.id, PracticeProfileSyncWire.recordType, clientID.uuidString.lowercased()]) == true
        else { return false }
        return try PracticeStore.client(withID: clientID, in: db).isActive(on: date)
    }

    private static func quarantine(_ receipt: PracticeSyncStoredOperation, in db: Database) throws {
        try PracticeBookingSync.remember(receipt, asQuarantined: true, in: db)
        try db.execute(sql: "UPDATE practice_sync_received SET quarantined = 1 WHERE op_id = ?", arguments: [receipt.operation.id])
    }
}
