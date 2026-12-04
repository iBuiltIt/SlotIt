import CryptoKit
import Foundation
import GRDB
import SlotItDomain

enum PracticeSoloMixedAttendanceChoiceDelivery {
    static let recordType = "dated-solo-paid-attendance-choice-v1"

    fileprivate struct Payload: Codable {
        let paidID: UUID
        let noShowID: UUID
        let paidDigest: Data
        let noShowDigest: Data
        let ledgerPayload: Data
    }

    struct Record {
        let operation: PracticeSyncOperation
        let ledger: PracticeLedgerSyncWire.Record
        let outcome: OutcomeOperation
        fileprivate let proof: Payload

        var id: UUID { ledger.id }
        var visit: UUID { outcome.appointmentID }
        var paidID: UUID { proof.paidID }
        var noShowID: UUID { proof.noShowID }

        func matches(_ pair: PracticeSoloMixedAttendanceConflictSync.Pair) -> Bool {
            matches(paid: pair.paid.receipt.operation, noShow: pair.noShow.receipt.operation,
                    paidRecord: pair.paid.record, noShowRecord: pair.noShow.record)
        }

        func matches(paid: PracticeSyncOperation, noShow: PracticeSyncOperation,
                     paidRecord: PracticeSoloPrepaidAttendanceSyncWire.Record, noShowRecord: PracticeSoloAttendanceSyncWire.Record) -> Bool {
            guard proof.paidID == paid.id, proof.noShowID == noShow.id,
                  proof.paidDigest == PracticeSoloMixedAttendanceChoiceDelivery.digest(paid),
                  proof.noShowDigest == PracticeSoloMixedAttendanceChoiceDelivery.digest(noShow),
                  ledger.entry.clientID == paidRecord.clientID,
                  outcome.observedBookingHeads == [paidRecord.proof.bookingCreateID]
            else { return false }
            let selected = outcome.chosenOperationID == paid.id ? paidRecord.decision : noShowRecord.decision
            return outcome.decision == selected
        }
    }

    private static func digest(_ operation: PracticeSyncOperation) -> Data {
        Data(SHA256.hash(data: Data(operation.payloadJSON.utf8)))
    }

    static func decode(_ receipt: PracticeSyncStoredOperation) throws -> Record {
        guard !receipt.isBaseline else { throw PracticeSyncImportError.unsupportedPayload }
        return try decode(receipt.operation)
    }

    static func decode(_ operation: PracticeSyncOperation) throws -> Record {
        guard operation.recordType == recordType,
              let proof = try? JSONDecoder().decode(Payload.self, from: Data(operation.payloadJSON.utf8)),
              proof.paidDigest.count == SHA256.Digest.byteCount, proof.noShowDigest.count == SHA256.Digest.byteCount
        else { throw PracticeSyncImportError.unsupportedPayload }
        let ledger = try PracticeLedgerSyncWire.record(id: operation.id, payload: proof.ledgerPayload)
        guard ledger.entry.clientID != nil, case .outcome(let outcome) = ledger.entry.fact,
              Set([ledger.id, proof.paidID, proof.noShowID]).count == 3,
              outcome.predecessors == [proof.paidID, proof.noShowID],
              let selected = outcome.chosenOperationID, outcome.predecessors.contains(selected),
              let decision = outcome.decision, decision.kind == (selected == proof.paidID ? .attended : .noShow),
              outcome.observedBookingHeads?.count == 1, outcome.note == nil, outcome.refundContext == nil,
              outcome.personalTransferSettlementID == nil, outcome.directPrepaidSettlementID == nil, outcome.reviewedMoveClear == nil
        else { throw PracticeSyncImportError.unsupportedPayload }
        return Record(operation: operation, ledger: ledger, outcome: outcome, proof: proof)
    }

    static func enroll(_ id: UUID, pair: PracticeSoloMixedAttendanceConflictSync.Pair,
                       for binding: PracticeSyncBinding, in db: Database) throws {
        guard let ledger = try PracticeLedgerSyncWire.stored(id, in: db) else { throw AttendanceError.outcomeChanged }
        let proof = Payload(paidID: pair.paid.id, noShowID: pair.noShow.id, paidDigest: digest(pair.paid.receipt.operation),
                            noShowDigest: digest(pair.noShow.receipt.operation), ledgerPayload: ledger.payload)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let operation = PracticeSyncOperation(id: id, recordType: recordType,
                                              payloadJSON: String(decoding: try encoder.encode(proof), as: UTF8.self))
        let receipt = PracticeSyncStoredOperation(operation: operation, address: binding.address(for: id), isBaseline: false)
        guard try decode(receipt).matches(pair) else { throw AttendanceError.outcomeChanged }
        try PracticeSoloAttendanceTypedOutbox.insert(receipt, in: db)
    }

    static func isSavedChoice(_ variants: [PracticeSyncStoredOperation], id: UUID,
                              pair: PracticeSoloMixedAttendanceConflictSync.Pair, in db: Database) throws -> Bool {
        guard variants.count == 1, let receipt = variants.first, receipt.operation.recordType == recordType,
              try !PracticeBookingSync.isQuarantined(id, in: db)
        else { return false }
        let record = try decode(receipt)
        return try record.matches(pair) && isInstalled(record, in: db)
    }

    static func remember(_ receipts: [PracticeSyncStoredOperation], for binding: PracticeSyncBinding, in db: Database) throws {
        for receipt in receipts {
            try PracticeBookingSync.requireAddress(receipt, for: binding)
            let record = try decode(receipt)
            let known = try PracticeBookingSync.variants(for: record.id, in: db)
            if known.contains(receipt) { continue }
            if let prior = known.first {
                try PracticeBookingSync.quarantine(prior, and: receipt, for: binding, in: db)
            } else {
                let collision = try record.id == binding.practiceID || PracticeStore.containsBaselineOperationID(record.id, in: db)
                try PracticeBookingSync.remember(receipt, asQuarantined: collision, in: db)
            }
        }
    }

    static func hasAcknowledgedRoots(_ pair: PracticeSoloMixedAttendanceConflictSync.Pair, in db: Database) throws -> Bool {
        try Bool.fetchOne(db, sql: "SELECT NOT EXISTS(SELECT 1 FROM ledger_outbox WHERE op_id IN (?, ?))",
                          arguments: [pair.paid.id, pair.noShow.id]) == true
    }

    static func journalEnvelopes(in db: Database) throws -> [PracticeSyncStoredOperation] {
        try Data.fetchAll(db, sql: """
            SELECT envelope FROM practice_sync_received
            WHERE json_extract(CAST(envelope AS TEXT), '$.operation.recordType') = ?
            """, arguments: [recordType]).map {
                try JSONDecoder().decode(PracticeSyncStoredOperation.self, from: $0)
            }
    }

    private static func records(for binding: PracticeSyncBinding, in db: Database) throws -> [Record] {
        try journalEnvelopes(in: db).map {
            try PracticeBookingSync.requireAddress($0, for: binding)
            return try decode($0)
        }
    }

    static func heldVisits(for binding: PracticeSyncBinding, in db: Database) throws -> Set<UUID> {
        var visits: Set<UUID> = []
        for record in try records(for: binding, in: db) {
            if try !isCanonical(record, for: binding, in: db) || !isInstalled(record, in: db) { visits.insert(record.visit) }
        }
        return visits
    }

    private static func isCanonical(_ record: Record, for binding: PracticeSyncBinding, in db: Database) throws -> Bool {
        let receipt = PracticeSyncStoredOperation(operation: record.operation, address: binding.address(for: record.id), isBaseline: false)
        return try PracticeBookingSync.variants(for: record.id, in: db) == [receipt] &&
            !PracticeBookingSync.isQuarantined(record.id, in: db)
    }

    private static func isInstalled(_ record: Record, in db: Database) throws -> Bool {
        try PracticeLedgerSyncWire.stored(record.id, in: db)?.payload == record.ledger.payload
    }

    static func applyReady(for binding: PracticeSyncBinding, in store: PracticeStore, db: Database) throws -> Int {
        guard try PracticeBookingSyncEngineState.replayBlockReason(for: binding, in: db) == nil else { return 0 }
        let recordsByVisit = Dictionary(grouping: try records(for: binding, in: db), by: \.visit)
        guard !recordsByVisit.isEmpty else { return 0 }
        var inserted = 0
        for (visit, group) in recordsByVisit {
            guard group.count == 1, let record = group.first,
                  try !isInstalled(record, in: db), try isCanonical(record, for: binding, in: db)
            else { continue }
            let snapshot = try store.ledgerSnapshot(db)
            guard let pair = try PracticeSoloMixedAttendanceConflictSync.exactOpenPair(for: visit, binding: binding,
                    snapshot: snapshot, allowingHeldChoice: true, in: store, db: db),
                  record.matches(pair), try hasAcknowledgedRoots(pair, in: db)
            else { continue }
            try store.validateLedgerEntry(record.ledger.entry, in: db)
            try store.validateDependencies(record.ledger.entry, with: snapshot.byID)
            try PracticeLedgerSyncWire.insert(record.ledger, in: db)
            let after = try store.ledgerSnapshot(db)
            guard let decision = record.outcome.decision,
                  store.isAppliedMixedAttendanceChoice(id: record.id, decision: decision, pair: pair, snapshot: after),
                  after.credits.applied == snapshot.credits.applied, after.credits.reserved == snapshot.credits.reserved
            else { throw AttendanceError.outcomeChanged }
            inserted += 1
        }
        return inserted
    }

    static func pending(for binding: PracticeSyncBinding, in store: PracticeStore, db: Database) throws -> [PracticeSyncStoredOperation] {
        try PracticeBookingSync.requireBinding(binding, in: db)
        guard try !PracticeBookingSync.areWritesPaused(in: db),
              try PracticeBookingSyncEngineState.replayBlockReason(for: binding, in: db) == nil
        else { return [] }
        let queued = try Data.fetchAll(db, sql: """
            SELECT enrolled.envelope FROM \(PracticeSoloAttendanceTypedOutbox.table) enrolled
            JOIN ledger_op ledger ON ledger.id = enrolled.op_id
            WHERE json_extract(CAST(enrolled.envelope AS TEXT), '$.operation.recordType') = ?
            ORDER BY ledger.created_at, ledger.id
            """, arguments: [recordType])
        guard !queued.isEmpty else { return [] }
        let groups = Dictionary(grouping: try records(for: binding, in: db), by: \.visit)
        let snapshot = try store.ledgerSnapshot(db)
        return try queued.compactMap { bytes in
            let receipt = try JSONDecoder().decode(PracticeSyncStoredOperation.self, from: bytes)
            try PracticeBookingSync.requireAddress(receipt, for: binding)
            let record = try decode(receipt)
            guard groups[record.visit]?.count == 1, try isCanonical(record, for: binding, in: db), try isInstalled(record, in: db),
                  let pair = try PracticeSoloMixedAttendanceConflictSync.installedPair(for: record.visit, binding: binding,
                      in: store, db: db),
                  record.matches(pair), try hasAcknowledgedRoots(pair, in: db),
                  try PracticeSoloMixedAttendanceConflictSync.hasOnlyLedgerIDs(pair.heads.union([record.id]), for: pair,
                      binding: binding, snapshot: snapshot, in: store, db: db),
                  let decision = record.outcome.decision,
                  store.isAppliedMixedAttendanceChoice(id: record.id, decision: decision, pair: pair, snapshot: snapshot)
            else { return nil }
            return receipt
        }
    }

    static func acknowledge(_ receipts: [PracticeSyncStoredOperation], for binding: PracticeSyncBinding,
                            in store: PracticeStore, db: Database) throws {
        let sendable = try pending(for: binding, in: store, db: db)
        for receipt in receipts {
            let record = try decode(receipt)
            guard try PracticeBookingSync.variants(for: record.id, in: db).contains(receipt),
                  try isInstalled(record, in: db)
            else { throw PracticeSyncError.operationIdentityCollision }
            if sendable.contains(receipt) {
                try db.execute(sql: "DELETE FROM ledger_outbox WHERE op_id = ?", arguments: [record.id])
            }
        }
    }
}
