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
            try applyReadyLedgerOperations(for: binding, includesLegacy: true, in: db)
            try applyStagedBookingSyncOperations(for: binding, in: db)
        }
    }

    @discardableResult
    func applyReadyLedgerOperations(for binding: PracticeSyncBinding, includesLegacy: Bool = false,
                                    in db: Database) throws -> Int {
        let staged = try PracticeLedgerSyncReplay.staged(for: binding, includesLegacy: includesLegacy, in: db)
        guard !staged.isEmpty else { return 0 }
        let saved = try ledgerSnapshot(db).byID
        let known = saved.merging(staged.mapValues(\.entry)) { local, _ in local }
        let dependencies = PracticeLedgerSyncReplay.dependencies(of: known, predecessors: previousEntries(for:))
        let order = try PracticeLedgerSyncReplay.order(dependencies)
        for entry in known.values { try validateDependencies(entry, with: known) }

        let quarantined = try Set(UUID.fetchAll(db, sql: "SELECT DISTINCT op_id FROM practice_sync_received WHERE quarantined = 1"))
        let clientRoots = try Row.fetchAll(db, sql: "SELECT id, client_id FROM client_profile_op WHERE predecessor_id IS NULL")
        let clients: Set<UUID> = Set(clientRoots.compactMap { row in
            let root: UUID = row["id"]
            return quarantined.contains(root) ? nil : row["client_id"]
        })
        let bookings = try BookingRecords.operations(in: db)
        let bookingsByID = Dictionary(uniqueKeysWithValues: bookings.map { ($0.id, $0) })
        let groupIDs = try Set(UUID.fetchAll(db, sql: "SELECT id FROM client_group"))
        let heldAppointments = Set(bookings.filter { quarantined.contains($0.id) }.map(\.appointmentID))
        let soloAppointments = Set(bookings.filter { $0.kind == .create && $0.group == nil }.map(\.appointmentID))
            .subtracting(heldAppointments)
        let bookingIDs = Set(bookings.map(\.id)).subtracting(quarantined)

        var ready: Set<UUID> = []
        var projected = 0
        var changedGroupCredit = false
        for id in order {
            guard !quarantined.contains(id), dependencies[id, default: []].isSubset(of: ready), let entry = known[id] else { continue }
            if let clientID = entry.clientID, !clients.contains(clientID) { continue }
            switch entry.fact {
            case .outcome(let outcome):
                if let stagedRecord = staged[id] {
                    if let choice = outcome.reviewedPaidMove {
                        let compared = Set(choice.comparison.bookingHeads).union(choice.comparison.competingMoveIDs)
                        guard compared.isSubset(of: bookingIDs),
                              try !PracticeSoloAttendanceConflictSync.holdsOrdinaryCorrection(for: outcome.appointmentID,
                                  heads: outcome.predecessors, in: db)
                        else { continue }
                        guard AttendanceMoveRecords.validOrdinaryChoice(entry, operation: outcome, bookings: bookingsByID, ledger: known)
                        else { throw PracticeSyncImportError.unsupportedPayload }
                    }
                    if let choice = outcome.terminalClearChoice {
                        let compared = Set(choice.comparison.bookingHeads).union(choice.comparison.competingMoveIDs)
                        guard compared.isSubset(of: bookingIDs) else { continue }
                        guard AttendanceMoveClearRecords.validTerminalChoice(entry, operation: outcome, bookings: bookingsByID, ledger: known)
                        else { throw PracticeSyncImportError.unsupportedPayload }
                    }
                    if let choiceID = outcome.personalTransferSettlementID {
                        guard stagedRecord.recordType == PracticeLedgerSyncWire.ordinaryRecordType,
                              case .settlePersonalTransfer(let choice)? = known[choiceID]?.fact, choice.releaseID == id
                        else { continue }
                    }
                    if let choiceID = outcome.directPrepaidSettlementID {
                        guard stagedRecord.recordType == PracticeLedgerSyncWire.ordinaryRecordType,
                              outcome.ordinaryDirectPrepaidRelease == true,
                              case .settleDirectPrepaid(let choice)? = known[choiceID]?.fact,
                              choice.usesOrdinaryDelivery, choice.releaseID == id
                        else { continue }
                    }
                    if stagedRecord.recordType == PracticeLedgerSyncWire.recordType,
                       try PracticeSoloAttendanceConflictSync.hasTwoTypedParents(outcome, in: db) { continue }
                    if !includesLegacy, let heads = outcome.observedBookingHeads {
                        guard heads.isSubset(of: bookingIDs) else { continue }
                        guard heads.allSatisfy({ bookingsByID[$0]?.appointmentID == outcome.appointmentID })
                        else { throw PracticeSyncImportError.unsupportedPayload }
                    }
                }
                guard soloAppointments.contains(outcome.appointmentID) else { continue }
                if let id = outcome.decision?.policyRevision, let policy = known[id] {
                    guard case .billing(let revision) = policy.fact, case .practice = revision.change, policy.clientID == nil
                    else { throw AttendanceError.invalidEntry }
                }
            case .purchase, .refund, .resolveRefunds: break
            case .groupPurchase where staged[id]?.recordType == PracticeLedgerSyncWire.personalPurchaseRecordType: break
            case .groupPurchase(let purchase) where staged[id]?.recordType == PracticeLedgerSyncWire.ordinaryRecordType:
                if let groupID = entry.clientID == nil ? purchase.groupID : purchase.sharedGroupID {
                    guard groupIDs.contains(groupID) else { continue }
                    if let clientID = entry.clientID {
                        guard try GroupRecords.hasRecordedMember(clientID, in: groupID, db: db) else { continue }
                    }
                }
                if let applicationID = entry.paymentApplicationID {
                    guard let application = known[applicationID], !quarantined.contains(applicationID) else { continue }
                    guard entry.matchesPaymentApplication(application), case .groupAttendance(let operation) = application.fact
                    else { throw PracticeSyncImportError.unsupportedPayload }
                    guard try hasGroupAttendanceDependencies(operation, bookingIDs: bookingIDs, clients: clients, in: db) else {
                        continue
                    }
                    if let pending = staged[applicationID] {
                        guard pending.recordType == PracticeLedgerSyncWire.ordinaryRecordType else {
                            throw PracticeSyncImportError.unsupportedPayload
                        }
                        try validateLedgerEntry(application, in: db)
                        try PracticeLedgerSyncWire.insert(pending, in: db)
                        projected += 1
                        if GroupDisbandCredit.releasedGroup(for: operation, lookup: { known[$0] }) != nil {
                            changedGroupCredit = true
                        }
                    }
                }
            case .reviseGroupPurchase(let revision)
                where staged[id]?.recordType == PracticeLedgerSyncWire.personalPurchaseRevisionType:
                guard try PracticeLedgerSyncWire.hasPersonalPurchaseRevisionEvidence(revision, for: binding, in: db)
                else { continue }
            case .reviseGroupPurchase where staged[id]?.recordType == PracticeLedgerSyncWire.ordinaryRecordType: break
            case .billing(let revision) where staged[id]?.recordType == PracticeLedgerSyncWire.ordinaryRecordType:
                if case .visit(let visitID, _) = revision.change, !soloAppointments.contains(visitID) { continue }
            case .groupAttendance(let outcome) where staged[id]?.recordType == PracticeLedgerSyncWire.ordinaryRecordType:
                guard try hasGroupAttendanceDependencies(outcome, bookingIDs: bookingIDs, clients: clients, in: db) else { continue }
                if outcome.reviewedMove != nil {
                    guard GroupAttendanceMoveEvidence.valid(outcome, entries: known, bookings: bookingsByID)
                    else { throw PracticeSyncImportError.unsupportedPayload }
                }
                if outcome.dropInPaymentResolution == .purchase {
                    guard let purchaseID = outcome.decision?.purchaseID, let purchase = known[purchaseID],
                          purchase.matchesPaymentApplication(entry)
                    else { throw PracticeSyncImportError.unsupportedPayload }
                }
            case .packageCreditMove(let move) where staged[id]?.recordType == PracticeLedgerSyncWire.ordinaryRecordType:
                if let sourceGroupID = move.sourceGroupID {
                    guard groupIDs.contains(sourceGroupID) else { continue }
                } else {
                    guard clients.contains(move.sourceID) else { continue }
                }
            case .settleGroupAssignmentReuse(let settlement) where staged[id]?.recordType == PracticeLedgerSyncWire.ordinaryRecordType:
                guard settlement.bookingIDs.isSubset(of: bookingIDs),
                      settlement.claims.allSatisfy({ soloAppointments.contains($0.visitID) }) else { continue }
            case .resolveGroupCreditAssignment(let decision) where staged[id]?.recordType == PracticeLedgerSyncWire.ordinaryRecordType:
                guard groupIDs.contains(decision.groupID) else { continue }
            case .settleDirectPrepaid(let settlement) where staged[id]?.recordType == PracticeLedgerSyncWire.ordinaryRecordType:
                guard settlement.usesOrdinaryDelivery, let audit = staged[id], let release = staged[settlement.releaseID],
                      release.recordType == PracticeLedgerSyncWire.ordinaryRecordType, !quarantined.contains(release.id),
                      bookingIDs.contains(settlement.kept.bookingCreateID), bookingIDs.contains(settlement.released.bookingCreateID)
                else { continue }
                let snapshot = try ledgerSnapshot(db, entries: LedgerRecords.entries(in: db))
                guard let review = try ordinaryDirectPrepaidConflict(for: settlement.kept.visitID, binding: binding,
                          snapshot: snapshot, receiving: settlement, known: known, in: db),
                      let kept = review.claims.first(where: { $0.evidence == settlement.kept }),
                      let released = review.claims.first(where: { $0.evidence == settlement.released })
                else { continue }
                try applyDirectPrepaidSettlement(settlement, audit: audit.entry, release: release.entry,
                                                  keeping: kept, releasing: released, before: snapshot,
                                                  requiresAuthoredChoice: false, in: db) { entry in
                    try PracticeLedgerSyncWire.insert(entry.id == id ? audit : release, in: db)
                }
                projected += 2
            case .settlePersonalTransfer(let settlement) where staged[id]?.recordType == PracticeLedgerSyncWire.ordinaryRecordType:
                guard let release = known[settlement.releaseID], !quarantined.contains(release.id),
                      settlement.kept.bookingHeads.union(settlement.released.bookingHeads).isSubset(of: bookingIDs)
                else { continue }
                if let direct = [settlement.kept, settlement.released].first(where: { $0.transferID == settlement.purchaseID }),
                   try !Self.hasOrdinaryTransferContestClaim(direct.attendanceID, for: binding, in: db) { continue }
                guard settlement.matches(id: id, clientID: entry.clientID, in: known) else {
                    throw PracticeSyncImportError.unsupportedPayload
                }
                // Project the decision and its debit release in the same write.
                if let stagedRelease = staged[release.id] {
                    guard stagedRelease.recordType == PracticeLedgerSyncWire.ordinaryRecordType else {
                        throw PracticeSyncImportError.unsupportedPayload
                    }
                    try validateLedgerEntry(release, in: db)
                    try PracticeLedgerSyncWire.insert(stagedRelease, in: db)
                    projected += 1
                }
            default: guard saved[id] != nil else { continue }
            }
            if let record = staged[id], try PracticeLedgerSyncWire.stored(id, in: db) == nil {
                try validateLedgerEntry(record.entry, in: db)
                try PracticeLedgerSyncWire.insert(record, in: db)
                projected += 1
                switch entry.fact {
                case .groupPurchase, .reviseGroupPurchase:
                    if entry.clientID == nil { changedGroupCredit = true }
                case .packageCreditMove(let move):
                    if move.sourceGroupID != nil { changedGroupCredit = true }
                case .resolveGroupCreditAssignment, .settleGroupAssignmentReuse:
                    changedGroupCredit = true
                case .groupAttendance(let attendance):
                    if GroupDisbandCredit.releasedGroup(for: attendance, lookup: { known[$0] }) != nil {
                        changedGroupCredit = true
                    }
                default: break
                }
            }
            ready.insert(id)
        }
        if changedGroupCredit { try GroupDisbandProjection.reconcileRosters(in: db) }
        return projected
    }

    private func hasGroupAttendanceDependencies(_ outcome: GroupAttendanceOperation, bookingIDs: Set<UUID>,
                                                clients: Set<UUID>, in db: Database) throws -> Bool {
        guard outcome.bookingHeads.isSubset(of: bookingIDs),
              outcome.reviewedMove.map({ Set($0.bookingHeads).isSubset(of: bookingIDs) }) != false,
              Set(outcome.roster.members.map(\.id)).union(outcome.decision?.attendeeIDs ?? []).isSubset(of: clients)
        else { return false }
        if outcome.soloHostID != nil { return true }
        guard try GroupRecords.hasRecordedRoster(outcome.roster, in: db) else { return false }
        if let payerID = outcome.decision?.payerID {
            return try GroupRecords.hasRecordedMember(payerID, in: outcome.roster.id, db: db)
        }
        return true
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

    private static func personalPurchaseJournal(in db: Database) throws -> [Row] {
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

    fileprivate static func staged(for binding: PracticeSyncBinding, includesLegacy: Bool,
                                   in db: Database) throws -> [UUID: PracticeLedgerSyncWire.Record] {
        var result: [UUID: PracticeLedgerSyncWire.Record] = [:]
        for record in try unprojectedRecords(for: binding, includingQuarantined: false, in: db)
            where includesLegacy || record.supportsOrdinaryReplay {
            guard result.updateValue(record, forKey: record.id) == nil else { throw PracticeSyncError.operationIdentityCollision }
        }
        return result
    }

    static func unprojectedRecords(for binding: PracticeSyncBinding, includingQuarantined: Bool, in db: Database) throws
        -> [PracticeLedgerSyncWire.Record] {
        let rows = try Data.fetchAll(db, sql: """
            SELECT envelope FROM practice_sync_received received
            WHERE (quarantined = 0 OR ?)
              AND json_extract(CAST(envelope AS TEXT), '$.operation.recordType') IN (?, ?, ?, ?)
              AND NOT EXISTS (SELECT 1 FROM ledger_op ledger WHERE ledger.id = received.op_id)
            """, arguments: [includingQuarantined, PracticeLedgerSyncWire.recordType, PracticeLedgerSyncWire.personalPurchaseRecordType,
                              PracticeLedgerSyncWire.personalPurchaseRevisionType, PracticeLedgerSyncWire.ordinaryRecordType])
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
            if let choice = outcome.terminalClearChoice { ids.formUnion(choice.clearIDs) }
            if let payment = outcome.decision?.packagePayment?.purchaseID { ids.insert(payment) }
            if let reuse = outcome.groupAssignmentReuse { ids.formUnion(reuse.dependencies) }
            if let billing = outcome.decision?.policyRevision { ids.insert(billing) }
            if let context = outcome.refundContext {
                ids.formUnion(context.purchases)
                ids.formUnion(context.appliedRefunds)
            }
        case .reviseGroupPurchase(let revision): ids.insert(revision.purchaseID)
        case .packageCreditMove(let move):
            ids.formUnion(move.allocations.keys)
            for heads in move.purchaseRevisions.values { ids.formUnion(heads) }
            for heads in move.assignmentDecisions.values { ids.formUnion(heads) }
        case .settlePersonalTransfer(let settlement): ids.formUnion(settlement.fundingEntries)
        case .settleDirectPrepaid(let settlement):
            ids.formUnion(settlement.fundingEntries)
            ids.formUnion(settlement.predecessors)
        case .settleGroupAssignmentReuse(let settlement): ids.formUnion(settlement.dependencies)
        case .resolveGroupCreditAssignment(let decision): ids.formUnion(decision.dependencies)
        case .groupAttendance(let attendance):
            if let review = attendance.reviewedMove { ids.insert(review.attendanceSourceID) }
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

    static func dependencies(of entries: [UUID: LedgerEntry], predecessors: (LedgerEntry) -> Set<UUID>) -> [UUID: Set<UUID>] {
        var result = entries.mapValues { dependencies($0, predecessors: predecessors($0)) }
        for entry in entries.values {
            guard let application = entry.paymentApplicationID, let required = result[application] else { continue }
            result[entry.id, default: []].formUnion(required.subtracting([entry.id]))
        }
        return result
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
