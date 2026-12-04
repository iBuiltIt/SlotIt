import Foundation
import GRDB
import SlotItDomain

extension PracticeStore {
    /// Inspection of raw local ledger intents, including those without a delivery identity.
    public func previewPendingLedgerSyncOperations(for binding: PracticeSyncBinding) throws -> [PracticeSyncStoredOperation] {
        try db.read { db in
            try PracticeBookingSync.requireActiveBinding(binding, in: db)
            return try PracticeLedgerSyncWire.pending(in: db).map { PracticeLedgerSyncWire.envelope($0, for: binding) }
        }
    }

    /// Local replay only. All known ledger kinds can be staged. This path materializes
    /// legacy receipts and refunds, standalone personal purchases and their corrections,
    /// and solo outcomes whose dependencies exist.
    public func applyReceivedLegacyLedgerSyncOperations(_ operations: [PracticeSyncStoredOperation],
                                                        for binding: PracticeSyncBinding) throws {
        try db.write { db in
            try PracticeBookingSync.requireActiveBinding(binding, in: db)
            try PracticeLedgerSyncReplay.remember(operations, for: binding, in: db)
            try applyReadyLegacyLedger(for: binding, in: db)
            try applyStagedBookingSyncOperations(for: binding, in: db)
        }
    }

    /// Admit only exact standalone personal purchases under the paid trial.
    func applyReadyStandalonePersonalPurchases(for binding: PracticeSyncBinding, in db: Database) throws {
        for row in try PracticeLedgerSyncReplay.personalPurchaseJournal(in: db) {
            guard (row["quarantined"] as Bool) == false, (row["installed"] as Data?) == nil else { continue }
            let record = try PracticeLedgerSyncReplay.personalPurchase(row, for: binding)
            guard case .groupPurchase(let purchase) = record.entry.fact, (try? validateLedgerDate(purchase.date)) != nil
            else { throw PracticeSyncImportError.unsupportedPayload }
            let hasClient = try Bool.fetchOne(db, sql: """
                SELECT EXISTS(SELECT 1 FROM client_profile_op root
                    WHERE root.client_id = ? AND root.predecessor_id IS NULL
                      AND NOT EXISTS(SELECT 1 FROM practice_sync_received receipt
                                     WHERE receipt.op_id = root.id AND receipt.quarantined = 1))
                """, arguments: [record.entry.clientID]) == true
            guard hasClient else { continue }
            try validateLedgerEntry(record.entry, in: db)
            try PracticeLedgerSyncWire.insert(record, in: db)
        }
    }

    private func applyReadyLegacyLedger(for binding: PracticeSyncBinding, in db: Database) throws {
        let staged = try PracticeLedgerSyncReplay.staged(for: binding, in: db)
        guard !staged.isEmpty else { return }
        let saved = try ledgerSnapshot(db).byID
        let known = saved.merging(staged.mapValues(\.entry)) { local, _ in local }
        let dependencies = known.mapValues { PracticeLedgerSyncReplay.dependencies($0, predecessors: previousEntries(for: $0)) }
        let order = try PracticeLedgerSyncReplay.order(dependencies)
        for entry in known.values { try validateDependencies(entry, with: known) }

        let quarantined = try Set(UUID.fetchAll(db, sql: "SELECT DISTINCT op_id FROM practice_sync_received WHERE quarantined = 1"))
        let clientRoots = try Row.fetchAll(db, sql: "SELECT id, client_id FROM client_profile_op WHERE predecessor_id IS NULL")
        let clients: Set<UUID> = Set(clientRoots.compactMap { row in
            let root: UUID = row["id"]
            return quarantined.contains(root) ? nil : row["client_id"]
        })
        let bookings = try BookingRecords.operations(in: db)
        let heldAppointments = Set(bookings.filter { quarantined.contains($0.id) }.map(\.appointmentID))
        let soloAppointments = Set(bookings.filter { $0.kind == .create && $0.group == nil }.map(\.appointmentID))
            .subtracting(heldAppointments)

        var ready: Set<UUID> = []
        for id in order {
            guard !quarantined.contains(id), dependencies[id, default: []].isSubset(of: ready), let entry = known[id] else { continue }
            if let clientID = entry.clientID, !clients.contains(clientID) { continue }
            switch entry.fact {
            case .outcome(let outcome):
                if staged[id] != nil {
                    if outcome.personalTransferSettlementID != nil { continue }
                    if try PracticeSoloAttendanceConflictSync.hasTwoTypedParents(outcome, in: db) { continue }
                }
                guard soloAppointments.contains(outcome.appointmentID) else { continue }
                if let id = outcome.decision?.policyRevision, let policy = known[id] {
                    guard case .billing(let revision) = policy.fact, case .practice = revision.change, policy.clientID == nil
                    else { throw AttendanceError.invalidEntry }
                }
            case .purchase, .refund, .resolveRefunds: break
            case .groupPurchase where staged[id]?.recordType == PracticeLedgerSyncWire.personalPurchaseRecordType: break
            case .reviseGroupPurchase(let revision)
                where staged[id]?.recordType == PracticeLedgerSyncWire.personalPurchaseRevisionType:
                guard try PracticeLedgerSyncWire.hasPersonalPurchaseRevisionEvidence(revision, for: binding, in: db)
                else { continue }
            default: guard saved[id] != nil else { continue }
            }
            if let record = staged[id] {
                try validateLedgerEntry(record.entry, in: db)
                try PracticeLedgerSyncWire.insert(record, in: db)
            }
            ready.insert(id)
        }
    }
}

enum PracticeLedgerSyncReplay {
    static func remember(_ operations: [PracticeSyncStoredOperation], for binding: PracticeSyncBinding, in db: Database) throws {
        for envelope in operations {
            try PracticeBookingSync.requireAddress(envelope, for: binding)
            let record = try PracticeLedgerSyncWire.decode(envelope)
            let variants = try PracticeBookingSync.variants(for: record.id, in: db)
            if variants.contains(envelope) { continue }
            if let prior = variants.first {
                try PracticeBookingSync.quarantine(prior, and: envelope, for: binding, in: db)
            } else if let local = try PracticeLedgerSyncWire.stored(record.id, in: db) {
                let stored = PracticeLedgerSyncWire.envelope(local, for: binding)
                if stored == envelope {
                    try PracticeBookingSync.remember(envelope, asQuarantined: false, in: db)
                } else {
                    try PracticeBookingSync.quarantine(stored, and: envelope, for: binding, in: db)
                }
            } else {
                if record.recordType != PracticeLedgerSyncWire.recordType {
                    guard record.id != binding.practiceID, try !PracticeStore.containsBaselineOperationID(record.id, in: db)
                    else { throw PracticeSyncError.operationIdentityCollision }
                }
                let otherStream = try Bool.fetchOne(db, sql: """
                    SELECT EXISTS (SELECT 1 FROM appointment_op WHERE id = ?)
                        OR EXISTS (SELECT 1 FROM client_profile_op WHERE id = ?)
                    """, arguments: [record.id, record.id]) == true
                guard !otherStream else { throw PracticeSyncError.operationIdentityCollision }
                try PracticeBookingSync.remember(envelope, asQuarantined: false, in: db)
            }
        }
    }

    fileprivate static func personalPurchaseJournal(in db: Database) throws -> [Row] {
        try Row.fetchAll(db, sql: """
            SELECT received.envelope, received.quarantined, ledger.payload AS installed
            FROM practice_sync_received received LEFT JOIN ledger_op ledger ON ledger.id = received.op_id
            WHERE json_extract(CAST(received.envelope AS TEXT), '$.operation.recordType') = ?
            """, arguments: [PracticeLedgerSyncWire.personalPurchaseRecordType])
    }

    fileprivate static func personalPurchase(_ row: Row, for binding: PracticeSyncBinding) throws -> PracticeLedgerSyncWire.Record {
        let receipt = try JSONDecoder().decode(PracticeSyncStoredOperation.self, from: row.decode(forColumn: "envelope"))
        try PracticeBookingSync.requireAddress(receipt, for: binding)
        return try PracticeLedgerSyncWire.decode(receipt)
    }

    static func hasUnrepresentedPersonalPurchases(for binding: PracticeSyncBinding, in db: Database) throws -> Bool {
        try personalPurchaseJournal(in: db).contains { row in
            try (row["quarantined"] as Bool) || personalPurchase(row, for: binding).payload != (row["installed"] as Data?)
        }
    }

    fileprivate static func staged(for binding: PracticeSyncBinding, in db: Database) throws -> [UUID: PracticeLedgerSyncWire.Record] {
        var result: [UUID: PracticeLedgerSyncWire.Record] = [:]
        for record in try unprojectedRecords(for: binding, includingQuarantined: false, in: db) {
            guard result.updateValue(record, forKey: record.id) == nil else { throw PracticeSyncError.operationIdentityCollision }
        }
        return result
    }

    static func unprojectedRecords(for binding: PracticeSyncBinding, includingQuarantined: Bool, in db: Database) throws
        -> [PracticeLedgerSyncWire.Record] {
        let rows = try Data.fetchAll(db, sql: """
            SELECT envelope FROM practice_sync_received received
            WHERE (quarantined = 0 OR ?)
              AND json_extract(CAST(envelope AS TEXT), '$.operation.recordType') IN (?, ?, ?)
              AND NOT EXISTS (SELECT 1 FROM ledger_op ledger WHERE ledger.id = received.op_id)
            """, arguments: [includingQuarantined, PracticeLedgerSyncWire.recordType, PracticeLedgerSyncWire.personalPurchaseRecordType,
                              PracticeLedgerSyncWire.personalPurchaseRevisionType])
        return try rows.map { row in
            let envelope = try JSONDecoder().decode(PracticeSyncStoredOperation.self, from: row)
            try PracticeBookingSync.requireAddress(envelope, for: binding)
            return try PracticeLedgerSyncWire.decode(envelope)
        }
    }

    static func dependencies(_ entry: LedgerEntry, predecessors: Set<UUID>) -> Set<UUID> {
        var ids = predecessors
        switch entry.fact {
        case .billing, .purchase, .groupPurchase:
            break
        case .outcome(let outcome):
            if let settlement = outcome.personalTransferSettlementID { ids.insert(settlement) }
            if let settlement = outcome.directPrepaidSettlementID { ids.insert(settlement) }
            if let choice = outcome.chosenOperationID { ids.insert(choice) }
            if let payment = outcome.decision?.packagePayment?.purchaseID { ids.insert(payment) }
            if let billing = outcome.decision?.policyRevision { ids.insert(billing) }
            if let context = outcome.refundContext {
                ids.formUnion(context.purchases)
                ids.formUnion(context.appliedRefunds)
            }
        case .reviseGroupPurchase(let revision): ids.insert(revision.purchaseID)
        case .packageCreditMove(let move): ids.formUnion(move.allocations.keys)
        case .settlePersonalTransfer(let settlement): ids.formUnion(settlement.fundingEntries)
        case .settleDirectPrepaid(let settlement): ids.formUnion(settlement.fundingEntries)
        case .groupAttendance(let attendance):
            if let decision = attendance.decision {
                if let purchase = decision.purchaseID { ids.insert(purchase) }
                ids.formUnion(decision.attendeePayments.values.compactMap(\.purchaseID))
            }
        case .refund(let refund):
            ids.insert(refund.purchaseID)
            ids.formUnion(refund.creditReleases ?? [])
            if let funding = refund.funding {
                ids.formUnion(funding.purchases)
                ids.formUnion(funding.charges)
            }
        case .resolveRefunds(let resolution):
            ids.insert(resolution.purchaseID)
            ids.formUnion(resolution.keeping)
            if let funding = resolution.funding {
                ids.formUnion(funding.credit.purchases)
                ids.formUnion(funding.credit.charges)
                ids.formUnion(funding.outcomes)
            }
        }
        return ids
    }

    static func order(_ dependencies: [UUID: Set<UUID>]) throws -> [UUID] {
        var incoming: [UUID: Int] = [:]
        var dependents: [UUID: [UUID]] = [:]
        let known = Set(dependencies.keys)
        for (id, parents) in dependencies {
            let present = parents.intersection(known)
            incoming[id] = present.count
            for parent in present { dependents[parent, default: []].append(id) }
        }
        var roots = incoming.compactMap { $0.value == 0 ? $0.key : nil }.sorted { $0.uuidString > $1.uuidString }
        var ordered: [UUID] = []
        while let root = roots.popLast() {
            ordered.append(root)
            for dependent in dependents[root, default: []].sorted(by: { $0.uuidString > $1.uuidString }) {
                incoming[dependent, default: 0] -= 1
                if incoming[dependent] == 0 { roots.append(dependent) }
            }
        }
        guard ordered.count == dependencies.count else { throw PracticeSyncImportError.unsupportedPayload }
        return ordered
    }
}
