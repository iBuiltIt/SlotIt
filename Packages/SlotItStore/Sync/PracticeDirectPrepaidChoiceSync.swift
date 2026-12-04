import CryptoKit
import Foundation
import GRDB
import SlotItDomain

extension PracticeStore {
    public func reviewTypedDirectPrepaidConflict(for visitID: UUID, expectedBookingHeads: Set<UUID>? = nil,
                                                binding: PracticeSyncBinding) throws -> BoundDirectPrepaidConflictReview? {
        try db.read { db in
            try PracticeBookingSync.requireActiveBinding(binding, in: db)
            let snapshot = try ledgerSnapshot(db, entries: LedgerRecords.entries(in: db))
            guard let review = try directPrepaidConflict(for: visitID, expectedBookingHeads: expectedBookingHeads,
                binding: binding, snapshot: snapshot, in: db),
                review.claims.allSatisfy({ $0.attendanceReceipt.operation.recordType == PracticeSoloPrepaidAttendanceSyncWire.recordType }),
                try !PracticeDirectPrepaidChoiceSync.hasChoice(for: review, in: db)
            else { return nil }
            return review
        }
    }

    func pendingDirectPrepaidChoiceSyncOperations(for binding: PracticeSyncBinding) throws -> [PracticeSyncStoredOperation] {
        try db.read { try PracticeDirectPrepaidChoiceSync.pending(for: binding, in: self, db: $0) }
    }

    func acknowledgeDirectPrepaidChoiceSyncOperations(_ receipts: [PracticeSyncStoredOperation],
                                                      for binding: PracticeSyncBinding) throws {
        try db.write { try PracticeDirectPrepaidChoiceSync.acknowledge(receipts, for: binding, in: self, db: $0) }
    }

    @discardableResult
    func applyReceivedDirectPrepaidChoiceSyncOperations(_ receipts: [PracticeSyncStoredOperation],
                                                        for binding: PracticeSyncBinding) throws -> Int {
        try db.write { db in
            try PracticeDirectPrepaidChoiceSync.remember(receipts, for: binding, in: db)
            return try PracticeDirectPrepaidChoiceSync.applyReady(for: binding, in: self, db: db)
        }
    }
}

enum PracticeDirectPrepaidChoiceSync {
    static let recordType = "dated-solo-direct-prepaid-choice-v1"

    fileprivate struct Payload: Codable {
        let auditPayload: Data
        let releasePayload: Data
        let purchaseDigest: Data
        let keptDigest: Data
        let releasedDigest: Data
    }

    struct Record {
        let operation: PracticeSyncOperation
        let audit: PracticeLedgerSyncWire.Record
        let release: PracticeLedgerSyncWire.Record
        let choice: DirectPrepaidSettlement
        fileprivate let proof: Payload

        var id: UUID { audit.id }
        var payload: Data { audit.payload }
        var purchaseID: UUID { choice.purchaseID }
        var visits: Set<UUID> { [choice.kept.visitID, choice.released.visitID] }
        var operationIDs: Set<UUID> { [audit.id, release.id] }

        func matches(purchase: PracticeLedgerSyncWire.Record, kept: PracticeSyncOperation, released: PracticeSyncOperation)
            throws -> Bool {
            guard purchase.id == purchaseID, kept.id == choice.kept.attendanceID, released.id == choice.released.attendanceID,
                  proof.purchaseDigest == Self.digest(purchase.payload),
                  proof.keptDigest == Self.digest(Data(kept.payloadJSON.utf8)),
                  proof.releasedDigest == Self.digest(Data(released.payloadJSON.utf8))
            else { return false }
            let originals = try [kept, released].map(PracticeSoloPrepaidAttendanceSyncWire.decode)
            let entries = [purchase.entry, originals[0].ledger.entry, originals[1].ledger.entry, audit.entry, release.entry]
            return choice.matches(id: id, clientID: audit.entry.clientID,
                                  in: Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0) }))
        }

        fileprivate static func digest(_ bytes: Data) -> Data { Data(SHA256.hash(data: bytes)) }
    }

    static func decode(_ receipt: PracticeSyncStoredOperation) throws -> Record {
        guard !receipt.isBaseline else { throw PracticeSyncImportError.unsupportedPayload }
        return try decode(receipt.operation)
    }

    static func decode(_ operation: PracticeSyncOperation) throws -> Record {
        guard operation.recordType == recordType else { throw PracticeSyncImportError.unsupportedStream(operation.recordType) }
        guard let proof = try? JSONDecoder().decode(Payload.self, from: Data(operation.payloadJSON.utf8)),
              [proof.purchaseDigest, proof.keptDigest, proof.releasedDigest].allSatisfy({ $0.count == SHA256.Digest.byteCount })
        else { throw PracticeSyncImportError.unsupportedPayload }
        let audit = try PracticeLedgerSyncWire.record(id: operation.id, payload: proof.auditPayload)
        guard audit.entry.clientID != nil, case .settleDirectPrepaid(let choice) = audit.entry.fact,
              choice.releaseID == DirectPrepaidSettlement.releaseID(for: audit.id),
              Set([audit.id, choice.releaseID, choice.purchaseID, choice.kept.visitID, choice.released.visitID,
                   choice.kept.bookingCreateID, choice.released.bookingCreateID, choice.kept.attendanceID,
                   choice.released.attendanceID]).count == 9
        else { throw PracticeSyncImportError.unsupportedPayload }
        let release = try PracticeLedgerSyncWire.record(id: choice.releaseID, payload: proof.releasePayload)
        guard release.entry.clientID == audit.entry.clientID, release.entry.recordedAt == audit.entry.recordedAt,
              case .outcome(let outcome) = release.entry.fact, outcome.appointmentID == choice.released.visitID,
              outcome.predecessors == [choice.released.attendanceID], outcome.directPrepaidSettlementID == audit.id,
              outcome.decision?.kind == .attended, outcome.decision?.packagePayment == .needsPayment
        else { throw PracticeSyncImportError.unsupportedPayload }
        return Record(operation: operation, audit: audit, release: release, choice: choice, proof: proof)
    }

    static func enroll(_ id: UUID, choice: DirectPrepaidSettlement, review: BoundDirectPrepaidConflictReview,
                       in db: Database) throws {
        guard try !hasChoice(for: review, in: db),
              let audit = try PracticeLedgerSyncWire.stored(id, in: db),
              let release = try PracticeLedgerSyncWire.stored(choice.releaseID, in: db),
              let purchase = try PracticeLedgerSyncWire.stored(review.purchaseID, in: db),
              let kept = review.claims.first(where: { $0.evidence == choice.kept }),
              let released = review.claims.first(where: { $0.evidence == choice.released })
        else { throw AttendanceError.outcomeChanged }
        let proof = Payload(auditPayload: audit.payload, releasePayload: release.payload,
            purchaseDigest: Record.digest(purchase.payload),
            keptDigest: Record.digest(Data(kept.attendanceReceipt.operation.payloadJSON.utf8)),
            releasedDigest: Record.digest(Data(released.attendanceReceipt.operation.payloadJSON.utf8)))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let operation = PracticeSyncOperation(id: id, recordType: recordType,
            payloadJSON: String(decoding: try encoder.encode(proof), as: UTF8.self))
        let receipt = PracticeSyncStoredOperation(operation: operation, address: review.binding.address(for: id), isBaseline: false)
        guard try decode(receipt).matches(purchase: purchase, kept: kept.attendanceReceipt.operation,
                                           released: released.attendanceReceipt.operation)
        else { throw AttendanceError.outcomeChanged }
        try PracticeSoloAttendanceTypedOutbox.insert(receipt, in: db)
    }

    static func matchesSavedChoice(_ id: UUID, choice: DirectPrepaidSettlement, review: BoundDirectPrepaidConflictReview,
                                   in db: Database) throws -> Bool {
        let known = try PracticeBookingSync.variants(for: id, in: db)
        guard known.count == 1, let receipt = known.first, receipt.operation.recordType == recordType,
              try !PracticeBookingSync.isQuarantined(id, in: db) else { return false }
        try PracticeBookingSync.requireAddress(receipt, for: review.binding)
        let record = try decode(receipt)
        return try record.choice == choice && isInstalled(record, in: db) && matches(record, review: review, in: db)
    }

    static func remember(_ receipts: [PracticeSyncStoredOperation], for binding: PracticeSyncBinding,
                         in db: Database) throws {
        try requireActive(binding, in: db)
        for receipt in receipts {
            try PracticeBookingSync.requireAddress(receipt, for: binding)
            let record = try decode(receipt)
            let known = try PracticeBookingSync.variants(for: record.id, in: db)
            if known.contains(receipt) { continue }
            if let prior = known.first {
                try PracticeBookingSync.quarantine(prior, and: receipt, for: binding, in: db)
            } else {
                let collision = try !canInstall(record, for: binding, in: db)
                try PracticeBookingSync.remember(receipt, asQuarantined: collision, in: db)
            }
        }
    }

    @discardableResult
    static func applyReady(for binding: PracticeSyncBinding, in store: PracticeStore, db: Database) throws -> Int {
        try requireActive(binding, in: db)
        guard try PracticeBookingSyncEngineState.replayBlockReason(for: binding, in: db) == nil else { return 0 }
        let choices = try journal(for: binding, in: db)
        var applied = 0
        for item in choices where !item.quarantined && !conflicts(item, in: choices) {
            let record = item.record
            guard try canInstall(record, for: binding, in: db) else { continue }
            let snapshot = try store.ledgerSnapshot(db, entries: LedgerRecords.entries(in: db))
            guard let review = try store.directPrepaidConflict(for: record.choice.kept.visitID, binding: binding,
                                                               snapshot: snapshot, in: db),
                  try matches(record, review: review, in: db),
                  let kept = review.claims.first(where: { $0.evidence == record.choice.kept }),
                  let released = review.claims.first(where: { $0.evidence == record.choice.released })
            else { continue }
            try store.applyDirectPrepaidSettlement(record.choice, audit: record.audit.entry, release: record.release.entry,
                                                   keeping: kept, releasing: released, before: snapshot, in: db) { entry in
                try PracticeLedgerSyncWire.insert(entry.id == record.id ? record.audit : record.release, in: db)
            }
            applied += 1
        }
        return applied
    }

    static func pending(for binding: PracticeSyncBinding, in store: PracticeStore, db: Database) throws -> [PracticeSyncStoredOperation] {
        try requireActive(binding, in: db)
        guard try PracticeBookingSyncEngineState.replayBlockReason(for: binding, in: db) == nil else { return [] }
        let choices = try journal(for: binding, in: db)
        return try choices.compactMap { item in
            let record = item.record
            guard !item.quarantined, !conflicts(item, in: choices),
                  try pendingCount(record, in: db) == 2, try isInstalled(record, in: db),
                  try releaseHasNoOtherIdentity(record, in: db),
                  let data = try Data.fetchOne(db, sql: "SELECT envelope FROM \(PracticeSoloAttendanceTypedOutbox.table) WHERE op_id = ?",
                                               arguments: [record.id]),
                  try JSONDecoder().decode(PracticeSyncStoredOperation.self, from: data) == item.receipt
            else { return nil }
            let originals = try LedgerRecords.entries(in: db).filter { !record.operationIDs.contains($0.id) }
            let snapshot = try store.ledgerSnapshot(db, entries: originals)
            guard let review = try store.directPrepaidConflict(for: record.choice.kept.visitID, binding: binding,
                                                               snapshot: snapshot, in: db),
                  try matches(record, review: review, in: db)
            else { return nil }
            return item.receipt
        }
    }

    static func acknowledge(_ receipts: [PracticeSyncStoredOperation], for binding: PracticeSyncBinding,
                            in store: PracticeStore, db: Database) throws {
        let eligible = try pending(for: binding, in: store, db: db)
        for receipt in receipts {
            try PracticeBookingSync.requireAddress(receipt, for: binding)
            let record = try decode(receipt)
            guard try PracticeBookingSync.variants(for: record.id, in: db).contains(receipt)
            else { throw PracticeSyncError.operationIdentityCollision }
            if eligible.contains(receipt) {
                try db.execute(sql: "DELETE FROM ledger_outbox WHERE op_id IN (?, ?)", arguments: [record.id, record.release.id])
            }
        }
    }

    static func heldVisits(for binding: PracticeSyncBinding, in db: Database) throws -> Set<UUID> {
        let choices = try journal(for: binding, in: db)
        var held: Set<UUID> = []
        for item in choices {
            if try item.quarantined || conflicts(item, in: choices) || !releaseHasNoOtherIdentity(item.record, in: db) {
                held.formUnion(item.record.visits)
            }
        }
        return held
    }

    static func acknowledgedChoices(for binding: PracticeSyncBinding, in db: Database) throws -> [Record] {
        let choices = try journal(for: binding, in: db)
        return try choices.map { item in
            let record = item.record
            guard !item.quarantined, !conflicts(item, in: choices),
                  try PracticeBookingSync.variants(for: record.id, in: db) == [item.receipt],
                  try isInstalled(record, in: db), try releaseHasNoOtherIdentity(record, in: db),
                  try pendingCount(record, in: db) == 0
            else { throw PracticeBackupError.attendanceChangesHeld }
            return record
        }
    }

    static func hasJournalEvidence(in db: Database) throws -> Bool {
        try Bool.fetchOne(db, sql: """
            SELECT EXISTS(SELECT 1 FROM practice_sync_received
                WHERE json_extract(CAST(envelope AS TEXT), '$.operation.recordType') = ?)
            """, arguments: [recordType]) == true
    }

    private static func requireActive(_ binding: PracticeSyncBinding, in db: Database) throws {
        try PracticeBookingSync.requireActiveBinding(binding, in: db)
        guard binding.account.environment == .development else { throw PracticeSyncError.wrongAccount }
    }

    fileprivate static func hasChoice(for review: BoundDirectPrepaidConflictReview, in db: Database) throws -> Bool {
        let visits = Set(review.claims.map(\.visitID))
        return try journal(for: review.binding, in: db).contains {
            $0.record.purchaseID == review.purchaseID || !$0.record.visits.isDisjoint(with: visits)
        }
    }

    private static func matches(_ record: Record, review: BoundDirectPrepaidConflictReview, in db: Database) throws -> Bool {
        guard review.purchaseID == record.purchaseID, review.clientID == record.audit.entry.clientID,
              let purchase = try PracticeLedgerSyncWire.stored(review.purchaseID, in: db),
              let kept = review.claims.first(where: { $0.evidence == record.choice.kept }),
              let released = review.claims.first(where: { $0.evidence == record.choice.released })
        else { return false }
        return try record.matches(purchase: purchase, kept: kept.attendanceReceipt.operation,
                                  released: released.attendanceReceipt.operation)
    }

    private static func isInstalled(_ record: Record, in db: Database) throws -> Bool {
        try PracticeLedgerSyncWire.stored(record.id, in: db)?.payload == record.audit.payload &&
            PracticeLedgerSyncWire.stored(record.release.id, in: db)?.payload == record.release.payload
    }

    private static func canInstall(_ record: Record, for binding: PracticeSyncBinding, in db: Database) throws -> Bool {
        try !record.operationIDs.contains(binding.practiceID) &&
            !PracticeStore.containsBaselineOperationID(record.id, in: db) &&
            !PracticeStore.containsBaselineOperationID(record.release.id, in: db) &&
            releaseHasNoOtherIdentity(record, in: db)
    }

    private static func releaseHasNoOtherIdentity(_ record: Record, in db: Database) throws -> Bool {
        try PracticeBookingSync.variants(for: record.release.id, in: db).isEmpty
    }

    private static func pendingCount(_ record: Record, in db: Database) throws -> Int {
        try Int.fetchOne(db, sql: "SELECT count(*) FROM ledger_outbox WHERE op_id IN (?, ?)",
                         arguments: [record.id, record.release.id]) ?? 0
    }

    private static func conflicts(_ item: JournalRow, in choices: [JournalRow]) -> Bool {
        choices.contains { other in
            other.receipt != item.receipt &&
                (other.record.purchaseID == item.record.purchaseID ||
                 !other.record.visits.isDisjoint(with: item.record.visits) ||
                 !other.record.operationIDs.isDisjoint(with: item.record.operationIDs))
        }
    }

    private struct JournalRow {
        let receipt: PracticeSyncStoredOperation
        let record: Record
        let quarantined: Bool
    }

    private static func journal(for binding: PracticeSyncBinding, in db: Database) throws -> [JournalRow] {
        try Row.fetchAll(db, sql: """
            SELECT envelope, quarantined FROM practice_sync_received
            WHERE json_extract(CAST(envelope AS TEXT), '$.operation.recordType') = ?
            """, arguments: [recordType]).map { row in
                let receipt = try JSONDecoder().decode(PracticeSyncStoredOperation.self, from: row.decode(forColumn: "envelope"))
                try PracticeBookingSync.requireAddress(receipt, for: binding)
                return JournalRow(receipt: receipt, record: try decode(receipt), quarantined: row["quarantined"])
            }
    }
}
