import Foundation
import GRDB
import SlotItDomain

enum PracticeLedgerSyncOutbox {
    static let table = "practice_sync_ledger_outbox"
    static let migration = "practice-ledger-sync-outbox"

    static func migrate(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE \(table) (
                op_id TEXT PRIMARY KEY NOT NULL REFERENCES ledger_outbox(op_id) ON DELETE CASCADE,
                envelope BLOB NOT NULL
            );
            """)
    }

    /// The append already stored these exact bytes and the local ledger intent.
    static func enroll(_ entry: LedgerEntry, payload: Data, standalonePurchase: Bool, in db: Database) throws {
        guard let type = try deliveryType(for: entry, standalonePurchase: standalonePurchase, in: db),
              let state = try Data.fetchOne(db, sql: "SELECT state FROM practice_sync_state WHERE id = 1"),
              let binding = try JSONDecoder().decode(PracticeSyncInitializationState.self, from: state).acceptedBinding
        else { return }
        try PracticeBookingSync.requireActiveBinding(binding, in: db)
        if type == PracticeLedgerSyncWire.personalPurchaseRevisionType,
           case .reviseGroupPurchase(let revision) = entry.fact {
            guard try PracticeLedgerSyncWire.hasPersonalPurchaseRevisionEvidence(revision, for: binding, in: db)
            else { return }
        }
        if case .settlePersonalTransfer(let choice) = entry.fact {
            let claimIDs = [choice.kept.attendanceID, choice.released.attendanceID]
            guard try claimIDs.allSatisfy({ id in
                let receipts = try PracticeBookingSync.variants(for: id, in: db)
                return receipts.isEmpty || receipts.allSatisfy { $0.operation.recordType == PracticeLedgerSyncWire.ordinaryRecordType }
            }) else { return }
        }
        if case .outcome(let outcome) = entry.fact, let choiceID = outcome.personalTransferSettlementID {
            guard try PracticeLedgerSyncWire.hasOrdinaryReceipt(choiceID, for: binding, in: db) else { return }
        }
        guard try PracticeBookingSync.variants(for: entry.id, in: db).isEmpty else { throw PracticeSyncError.operationIdentityCollision }
        let envelope = PracticeLedgerSyncWire.envelope(.init(entry: entry, payload: payload, recordType: type), for: binding)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        try db.execute(sql: "INSERT INTO \(table) VALUES (?, ?)", arguments: [entry.id, try encoder.encode(envelope)])
        try PracticeBookingSync.remember(envelope, asQuarantined: false, in: db)
    }

    static func pending(for binding: PracticeSyncBinding, in store: PracticeStore, db: Database) throws -> [PracticeSyncStoredOperation] {
        try PracticeBookingSync.requireActiveBinding(binding, in: db)
        let envelopes = try enrolled(for: binding, in: db)
        guard !envelopes.isEmpty else { return [] }
        let eligible = try eligibleLedgerIDs(envelopes, in: store, db: db)
        return envelopes.filter { eligible.contains($0.operation.id) }
    }

    static func pendingOrdinary(for binding: PracticeSyncBinding, in store: PracticeStore,
                                db: Database) throws -> [PracticeSyncStoredOperation] {
        try PracticeBookingSync.requireActiveBinding(binding, in: db)
        let envelopes = try enrolled(for: binding, in: db).filter(PracticeLedgerSyncWire.isOrdinaryReceipt)
        guard !envelopes.isEmpty else { return [] }
        let eligible = try eligibleLedgerIDs(envelopes, in: store, db: db)
        return envelopes.filter { eligible.contains($0.operation.id) }
    }

    static func acknowledgeOrdinary(_ receipts: [PracticeSyncStoredOperation], for binding: PracticeSyncBinding,
                                    in store: PracticeStore, db: Database) throws {
        try PracticeBookingSync.requireActiveBinding(binding, in: db)
        let ordinary = try receipts.filter(PracticeLedgerSyncWire.isOrdinaryReceipt)
        guard !ordinary.isEmpty else { return }
        let enrolled = try enrolled(for: binding, in: db)
        let byID = Dictionary(uniqueKeysWithValues: enrolled.map { ($0.operation.id, $0) })
        for receipt in ordinary {
            try PracticeBookingSync.requireAddress(receipt, for: binding)
            let id = receipt.operation.id
            guard let pending = byID[id] else { continue }
            guard pending == receipt else { throw PracticeSyncError.operationIdentityCollision }
            guard try !PracticeBookingSync.isQuarantined(id, in: db) else { continue }
            try db.execute(sql: "DELETE FROM ledger_outbox WHERE op_id = ?", arguments: [id])
        }
    }

    static func acknowledge(_ receipts: [PracticeSyncStoredOperation], for binding: PracticeSyncBinding,
                            in store: PracticeStore, db: Database) throws {
        try PracticeBookingSync.requireActiveBinding(binding, in: db)
        guard !receipts.isEmpty else { return }
        let envelopes = try enrolled(for: binding, in: db)
        let byID = Dictionary(uniqueKeysWithValues: envelopes.map { ($0.operation.id, $0) })
        var confirmed: Set<UUID> = []
        for receipt in receipts {
            try PracticeBookingSync.requireAddress(receipt, for: binding)
            let id = receipt.operation.id
            // An unenrolled local intent has no immutable transport identity.
            guard let pending = byID[id] else { continue }
            guard pending == receipt else { throw PracticeSyncError.operationIdentityCollision }
            confirmed.insert(id)
        }
        guard !confirmed.isEmpty else { return }
        let eligible = try eligibleLedgerIDs(envelopes, in: store, db: db)
        for id in confirmed.intersection(eligible) {
            try db.execute(sql: "DELETE FROM ledger_outbox WHERE op_id = ?", arguments: [id])
        }
    }

    private static func deliveryType(for entry: LedgerEntry, standalonePurchase: Bool, in db: Database) throws -> String? {
        if entry.isDirectPrepaidSettlementEvidence {
            return entry.usesOrdinaryDirectPrepaidDelivery ? PracticeLedgerSyncWire.ordinaryRecordType : nil
        }
        switch entry.fact {
        case .purchase, .refund, .resolveRefunds:
            return PracticeLedgerSyncWire.recordType
        case .groupPurchase where standalonePurchase && PracticeLedgerSyncWire.isPersonalPurchase(entry):
            return PracticeLedgerSyncWire.personalPurchaseRecordType
        case .groupPurchase where standalonePurchase || entry.paymentApplicationID != nil:
            return PracticeLedgerSyncWire.ordinaryRecordType
        case .reviseGroupPurchase(let revision):
            if PracticeLedgerSyncWire.personalPurchaseRevision(entry) != nil,
               let purchase = try PracticeLedgerSyncWire.stored(revision.purchaseID, in: db),
               PracticeLedgerSyncWire.isPersonalPurchase(purchase.entry), purchase.entry.paymentApplicationID == nil {
                return PracticeLedgerSyncWire.personalPurchaseRevisionType
            }
            return PracticeLedgerSyncWire.ordinaryRecordType
        case .packageCreditMove, .settlePersonalTransfer, .resolveGroupCreditAssignment, .settleGroupAssignmentReuse:
            return PracticeLedgerSyncWire.ordinaryRecordType
        case .billing(let revision):
            if case .sessionPricing = revision.change { return nil }
            return PracticeLedgerSyncWire.ordinaryRecordType
        case .groupAttendance:
            return PracticeLedgerSyncWire.ordinaryRecordType
        case .outcome(let outcome) where outcome.reviewedMoveClear == nil:
            let solo = try Bool.fetchOne(db, sql: """
                SELECT EXISTS(SELECT 1 FROM appointment_op WHERE appointment_id = ? AND kind = 'create' AND group_roster IS NULL)
                """, arguments: [outcome.appointmentID]) == true
            guard solo else { return nil }
            if try PracticeSoloAttendanceConflictSync.hasTwoTypedParents(outcome, in: db) {
                return PracticeLedgerSyncWire.recordType
            }
            if outcome.predecessors.isEmpty, let decision = outcome.decision, PracticeSoloAttendanceSyncWire.isZeroEffect(decision) {
                return PracticeLedgerSyncWire.recordType
            }
            return PracticeLedgerSyncWire.ordinaryRecordType
        default:
            return nil
        }
    }

    static func enrolled(for binding: PracticeSyncBinding, in db: Database) throws -> [PracticeSyncStoredOperation] {
        let rows = try Row.fetchAll(db, sql: """
            SELECT pending.op_id, pending.envelope
            FROM \(table) pending JOIN ledger_op ledger ON pending.op_id = ledger.id
            ORDER BY ledger.created_at, ledger.id
            """)
        return try rows.map { row in
            let id: UUID = try row.decode(forColumn: "op_id")
            let envelope = try JSONDecoder().decode(PracticeSyncStoredOperation.self, from: row.decode(forColumn: "envelope"))
            let type = envelope.operation.recordType
            guard envelope.operation.id == id, var local = try PracticeLedgerSyncWire.stored(id, in: db) else {
                throw PracticeSyncImportError.unsupportedPayload
            }
            let standalonePurchase: Bool
            if case .groupPurchase = local.entry.fact, local.entry.paymentApplicationID == nil {
                standalonePurchase = true
            } else {
                standalonePurchase = false
            }
            guard try deliveryType(for: local.entry, standalonePurchase: standalonePurchase, in: db) == type
            else { throw PracticeSyncImportError.unsupportedPayload }
            try PracticeBookingSync.requireAddress(envelope, for: binding)
            local.recordType = type
            guard PracticeLedgerSyncWire.envelope(local, for: binding) == envelope else { throw PracticeSyncError.operationIdentityCollision }
            return envelope
        }
    }

    /// The receiver may stage ordinary ledger dependencies. Keep an edit local
    /// while it depends on an unsent, unenrolled root or a quarantined record.
    private static func eligibleLedgerIDs(_ envelopes: [PracticeSyncStoredOperation], in store: PracticeStore,
                                          db: Database) throws -> Set<UUID> {
        var entries: [UUID: LedgerEntry] = [:]
        for entry in try LedgerRecords.entries(in: db) {
            guard entries.updateValue(entry, forKey: entry.id) == nil else { throw PracticeSyncError.operationIdentityCollision }
        }
        let dependencies = PracticeLedgerSyncReplay.dependencies(of: entries, predecessors: store.previousEntries(for:))
        let order = try PracticeLedgerSyncReplay.order(dependencies)
        let scoped = Set(envelopes.map(\.operation.id))
        let pending = try Set(UUID.fetchAll(db, sql: "SELECT op_id FROM ledger_outbox"))
        let quarantined = try Set(UUID.fetchAll(db, sql: "SELECT op_id FROM practice_sync_received WHERE quarantined = 1"))
        let blocked = pending.subtracting(scoped).union(quarantined)
        // A receipt can overstate available credit when a dependent adjustment
        // or allocation is local-only or quarantined. Allocations name the
        // receipt root even if they draw on credit added by a revision.
        var heldAncestors = blocked
        for id in order.reversed() where heldAncestors.contains(id) {
            heldAncestors.formUnion(dependencies[id, default: []])
        }
        let heldReceipts = envelopes.filter {
            $0.operation.recordType == PracticeLedgerSyncWire.personalPurchaseRecordType ||
                $0.operation.recordType == PracticeLedgerSyncWire.personalPurchaseRevisionType
        }.map(\.operation.id).filter { id in
            if heldAncestors.contains(id) { return true }
            guard case .reviseGroupPurchase(let revision)? = entries[id]?.fact else { return false }
            return heldAncestors.contains(revision.purchaseID)
        }
        let unavailable = blocked.union(heldReceipts)
        let readyClients = try Set(UUID.fetchAll(db, sql: """
            SELECT client_id FROM client_profile_op root
            WHERE predecessor_id IS NULL
              AND NOT EXISTS(SELECT 1 FROM practice_data_outbox pending WHERE pending.client_op_id = root.id)
              AND NOT EXISTS(SELECT 1 FROM practice_sync_received receipt WHERE receipt.op_id = root.id AND receipt.quarantined = 1)
            """))
        let readyVisits = try Set(UUID.fetchAll(db, sql: """
            SELECT appointment_id FROM appointment_op root
            WHERE root.kind = 'create'
              AND NOT EXISTS(SELECT 1 FROM appointment_outbox pending WHERE pending.op_id = root.id)
              AND NOT EXISTS(
                  SELECT 1 FROM appointment_op visit JOIN practice_sync_received held ON held.op_id = visit.id
                  WHERE visit.appointment_id = root.appointment_id AND held.quarantined = 1
              )
            """))
        var ready: Set<UUID> = []
        for id in order {
            guard !unavailable.contains(id), dependencies[id, default: []].isSubset(of: ready), let entry = entries[id] else { continue }
            if let clientID = entry.clientID, !readyClients.contains(clientID) { continue }
            if case .packageCreditMove(let move) = entry.fact, move.sourceGroupID == nil,
               !readyClients.contains(move.sourceID) { continue }
            if case .outcome(let outcome) = entry.fact, !readyVisits.contains(outcome.appointmentID) { continue }
            if case .groupAttendance(let outcome) = entry.fact {
                guard readyVisits.contains(outcome.appointmentID) else { continue }
                if let comparison = outcome.reviewedMove,
                   try comparison.bookingHeads.contains(where: { id in
                       try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM appointment_outbox WHERE op_id = ?)", arguments: [id]) == true
                           || quarantined.contains(id)
                   }) { continue }
            }
            if case .billing(let revision) = entry.fact, case .visit(let id, _) = revision.change,
               !readyVisits.contains(id) { continue }
            if let applicationID = entry.paymentApplicationID {
                guard let application = entries[applicationID], !unavailable.contains(applicationID),
                      case .groupAttendance(let outcome) = application.fact, readyVisits.contains(outcome.appointmentID)
                else { continue }
            }
            ready.insert(id)
        }
        return ready
    }
}

extension PracticeStore {
    /// Inspect delivery eligibility for the full local ledger outbox.
    public func pendingLedgerSyncOperations(for binding: PracticeSyncBinding) throws -> [PracticeSyncStoredOperation] {
        try db.read { try PracticeLedgerSyncOutbox.pending(for: binding, in: self, db: $0) }
    }

    /// Clear only intents proved by the exact verified server envelopes. The
    /// caller can replay competing receipts through the ledger receive path.
    public func acknowledgeLedgerSyncReceipts(_ receipts: [PracticeSyncStoredOperation], for binding: PracticeSyncBinding) throws {
        try db.write { try PracticeLedgerSyncOutbox.acknowledge(receipts, for: binding, in: self, db: $0) }
    }
}
