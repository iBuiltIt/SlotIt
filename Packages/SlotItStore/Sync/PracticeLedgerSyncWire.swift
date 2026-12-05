import Foundation
import GRDB
import SlotItDomain

/// The wire uses the original ledger row bytes so unknown optional values, set
/// order, and numbers we cannot represent are retained across older builds.
enum PracticeLedgerSyncWire {
    static let recordType = "ledger-entry-v1"
    static let ordinaryRecordType = "ledger-practice-entry-v1"
    static let personalPurchaseRecordType = "ledger-personal-package-purchase-v1"
    static let personalPurchaseRevisionType = "ledger-personal-package-revision-v1"
    static let ordinaryRecordTypes: Set<String> = [recordType, ordinaryRecordType, personalPurchaseRecordType, personalPurchaseRevisionType]

    struct Record {
        let entry: LedgerEntry
        let payload: Data
        var recordType = PracticeLedgerSyncWire.recordType

        var id: UUID { entry.id }

        var supportsOrdinaryReplay: Bool {
            guard recordType == PracticeLedgerSyncWire.recordType else { return true }
            switch entry.fact {
            case .purchase, .refund, .resolveRefunds: return true
            case .outcome(let operation):
                return operation.chosenOperationID == nil && operation.predecessors.isEmpty &&
                    operation.decision.map(PracticeSoloAttendanceSyncWire.isZeroEffect) == true
            default: return false
            }
        }
    }

    private struct TypedPayload: Decodable {
        let entry: LedgerEntry

        enum Member: String, CodingKey { case fact }
        struct FactKey: CodingKey {
            let stringValue: String
            var intValue: Int? { nil }
            init(stringValue: String) { self.stringValue = stringValue }
            init?(intValue: Int) { return nil }
        }

        init(from decoder: any Decoder) throws {
            let payload = try decoder.container(keyedBy: Member.self)
            let fact = try payload.nestedContainer(keyedBy: FactKey.self, forKey: .fact)
            guard fact.allKeys.count == 1 else { throw PracticeSyncImportError.unsupportedPayload }
            entry = try LedgerEntry(from: decoder)
        }
    }

    static func envelope(_ record: Record, for binding: PracticeSyncBinding) -> PracticeSyncStoredOperation {
        let operation = PracticeSyncOperation(id: record.id, recordType: record.recordType,
                                              payloadJSON: String(decoding: record.payload, as: UTF8.self))
        return PracticeSyncStoredOperation(operation: operation, address: binding.address(for: record.id), isBaseline: false)
    }

    static func decode(_ envelope: PracticeSyncStoredOperation) throws -> Record {
        let type = envelope.operation.recordType
        guard type == recordType || ordinaryRecordTypes.contains(type) else {
            throw PracticeSyncImportError.unsupportedStream(type)
        }
        var record = try record(id: envelope.operation.id, payload: Data(envelope.operation.payloadJSON.utf8))
        if record.entry.isDirectPrepaidSettlementEvidence {
            guard type == ordinaryRecordType, record.entry.usesOrdinaryDirectPrepaidDelivery
            else { throw PracticeSyncImportError.unsupportedPayload }
        }
        if case .resolveGroupCreditAssignment(let decision) = record.entry.fact {
            guard type == ordinaryRecordType, record.entry.clientID == nil, decision.hasValidIDs(id: record.id)
            else { throw PracticeSyncImportError.unsupportedPayload }
        }
        if case .settleGroupAssignmentReuse(let settlement) = record.entry.fact {
            guard type == ordinaryRecordType, record.entry.clientID != nil, settlement.hasValidIDs(id: record.id)
            else { throw PracticeSyncImportError.unsupportedPayload }
        }
        if case .outcome(let operation) = record.entry.fact {
            guard operation.reviewedMoveClear == nil,
                  operation.reviewedPaidMove == nil || type == ordinaryRecordType
            else { throw PracticeSyncImportError.unsupportedPayload }
            if operation.terminalClearChoice != nil {
                guard type == ordinaryRecordType, AttendanceMoveClearRecords.validTerminalChoiceShape(operation, id: record.id)
                else { throw PracticeSyncImportError.unsupportedPayload }
            }
        }
        if type == personalPurchaseRecordType {
            guard isPersonalPurchase(record.entry), record.entry.paymentApplicationID == nil else {
                throw PracticeSyncImportError.unsupportedPayload
            }
        }
        if type == personalPurchaseRevisionType, personalPurchaseRevision(record.entry) == nil {
            throw PracticeSyncImportError.unsupportedPayload
        }
        if type == ordinaryRecordType {
            switch record.entry.fact {
            case .packageCreditMove(let move):
                guard move.isValid, record.entry.clientID == move.recipientID else { throw PracticeSyncImportError.unsupportedPayload }
            case .settlePersonalTransfer, .settleDirectPrepaid, .settleGroupAssignmentReuse, .outcome:
                guard record.entry.clientID != nil else { throw PracticeSyncImportError.unsupportedPayload }
            case .billing(let revision):
                if case .sessionPricing = revision.change { throw PracticeSyncImportError.unsupportedPayload }
            case .groupPurchase, .reviseGroupPurchase, .groupAttendance, .resolveGroupCreditAssignment:
                break
            default:
                throw PracticeSyncImportError.unsupportedPayload
            }
        }
        record.recordType = type
        return record
    }

    static func isOrdinaryReceipt(_ receipt: PracticeSyncStoredOperation) throws -> Bool {
        let type = receipt.operation.recordType
        guard ordinaryRecordTypes.contains(type) else { return false }
        guard type == recordType else { return true }
        return try decode(receipt).supportsOrdinaryReplay
    }

    static func isPersonalPurchase(_ entry: LedgerEntry) -> Bool {
        guard case .groupPurchase(let purchase) = entry.fact else { return false }
        return entry.clientID == purchase.groupID && purchase.sharedGroupID == nil && purchase.hasValidTerms
    }

    static func personalPurchaseRevision(_ entry: LedgerEntry) -> GroupPurchaseRevision? {
        guard case .reviseGroupPurchase(let revision) = entry.fact, let buyer = entry.clientID,
              revision.purchaseID != entry.id, !revision.predecessors.isEmpty, !revision.predecessors.contains(entry.id)
        else { return nil }
        if let purchase = revision.purchase {
            guard purchase.groupID == buyer, purchase.sharedGroupID == nil, purchase.hasValidTerms else { return nil }
        }
        return revision
    }

    static func hasPersonalPurchaseRevisionEvidence(_ revision: GroupPurchaseRevision, for binding: PracticeSyncBinding,
                                                    in db: Database) throws -> Bool {
        // A matching shape can also come from Buy & Apply. Require the
        // standalone envelope or its exact history in the verified baseline.
        guard try hasPersonalPurchaseEvidence(revision.purchaseID, type: personalPurchaseRecordType, for: binding, in: db)
        else { return false }
        return try revision.predecessors.subtracting([revision.purchaseID]).allSatisfy {
            try hasPersonalPurchaseEvidence($0, type: personalPurchaseRevisionType, for: binding, in: db)
        }
    }

    private static func hasPersonalPurchaseEvidence(_ id: UUID, type: String, for binding: PracticeSyncBinding,
                                                    in db: Database) throws -> Bool {
        guard var stored = try stored(id, in: db), try !PracticeBookingSync.isQuarantined(id, in: db)
        else { return false }
        stored.recordType = type
        if try PracticeBookingSync.variants(for: id, in: db).contains(envelope(stored, for: binding)) { return true }
        if try PracticeDirectPrepaidBaselineMembership.confirmsRevisionDependency(stored, for: binding, in: db) { return true }
        return try type == personalPurchaseRecordType && PracticeDirectPrepaidBaselineMembership.confirms(stored, for: binding, in: db)
    }

    static func hasAcknowledgedPersonalPurchase(_ purchase: Record, for binding: PracticeSyncBinding,
                                                in db: Database) throws -> Bool {
        guard isPersonalPurchase(purchase.entry), try !PracticeBookingSync.isQuarantined(purchase.id, in: db),
              try Bool.fetchOne(db, sql: "SELECT NOT EXISTS(SELECT 1 FROM ledger_outbox WHERE op_id = ?)",
                                arguments: [purchase.id]) == true
        else { return false }
        var typed = purchase
        typed.recordType = personalPurchaseRecordType
        return try PracticeBookingSync.variants(for: purchase.id, in: db) == [envelope(typed, for: binding)]
    }

    static func hasAcknowledgedTransfer(_ record: Record, for binding: PracticeSyncBinding,
                                        in db: Database) throws -> Bool {
        guard case .packageCreditMove = record.entry.fact,
              try !PracticeBookingSync.isQuarantined(record.id, in: db),
              try Bool.fetchOne(db, sql: "SELECT NOT EXISTS(SELECT 1 FROM ledger_outbox WHERE op_id = ?)",
                                arguments: [record.id]) == true else { return false }
        let receipts = try PracticeBookingSync.variants(for: record.id, in: db)
        // A verified baseline installs the typed ledger history without an ordinary receipt.
        if receipts.isEmpty { return true }
        return try hasOrdinaryReceipt(record.id, for: binding, in: db)
    }

    static func hasOrdinaryReceipt(_ id: UUID, for binding: PracticeSyncBinding, in db: Database) throws -> Bool {
        guard var record = try stored(id, in: db), try !PracticeBookingSync.isQuarantined(id, in: db) else { return false }
        record.recordType = ordinaryRecordType
        return try PracticeBookingSync.variants(for: id, in: db) == [envelope(record, for: binding)]
    }

    static func stored(_ id: UUID, in db: Database) throws -> Record? {
        guard let row = try Row.fetchOne(db, sql: "SELECT id, client_id, created_at, payload FROM ledger_op WHERE id = ?",
                                         arguments: [id]) else { return nil }
        return try record(row)
    }

    static func pending(in db: Database) throws -> [Record] {
        try Row.fetchAll(db, sql: """
            SELECT ledger.id, ledger.client_id, ledger.created_at, ledger.payload
            FROM ledger_op ledger JOIN ledger_outbox pending ON pending.op_id = ledger.id
            WHERE ledger.id NOT IN (SELECT ledger_op_id FROM \(AttendanceMoveClearRecords.table))
            ORDER BY ledger.created_at, ledger.id
            """).map(record)
    }

    static func insert(_ record: Record, in db: Database) throws {
        try db.execute(sql: "INSERT INTO ledger_op (id, client_id, created_at, payload) VALUES (?, ?, ?, ?)", arguments: [
            record.id, record.entry.clientID, record.entry.recordedAt.timeIntervalSince1970, record.payload
        ])
    }

    private static func record(_ row: Row) throws -> Record {
        let result = try record(id: row.decode(forColumn: "id"), payload: row.decode(forColumn: "payload"))
        guard result.entry.clientID == (try row.decode(UUID?.self, forColumn: "client_id")),
              result.entry.recordedAt.timeIntervalSince1970 == (try row.decode(Double.self, forColumn: "created_at"))
        else { throw PracticeSyncImportError.unsupportedPayload }
        return result
    }

    static func record(id: UUID, payload: Data) throws -> Record {
        guard String(data: payload, encoding: .utf8) != nil,
              let entry = try? JSONDecoder().decode(TypedPayload.self, from: payload).entry,
              entry.id == id, entry.recordedAt.timeIntervalSince1970.isFinite
        else { throw PracticeSyncImportError.unsupportedPayload }
        return Record(entry: entry, payload: payload)
    }
}
