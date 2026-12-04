import Foundation
import GRDB
import SlotItDomain

extension PracticeStore {
    /// The normal dispatcher still keeps the paid stream closed.
    func pendingFirstSoloPrepaidAttendance(for binding: PracticeSyncBinding) throws -> [PracticeSyncStoredOperation] {
        try db.read { try PracticeSoloPrepaidAttendanceSyncOutbox.pending(for: binding, in: self, db: $0) }
    }

    func acknowledgeFirstSoloPrepaidAttendance(_ receipts: [PracticeSyncStoredOperation],
                                               for binding: PracticeSyncBinding) throws {
        try db.write { db in
            try requireSoloAttendanceTrialBinding(binding, in: db)
            try PracticeSoloPrepaidAttendanceSyncOutbox.acknowledge(receipts, for: binding, in: self, db: db)
        }
    }
}

enum PracticeSoloPrepaidAttendanceSyncOutbox {
    @discardableResult
    static func acknowledge(_ receipts: [PracticeSyncStoredOperation], for binding: PracticeSyncBinding,
                            includesMixedConflict: Bool = false, in store: PracticeStore, db: Database) throws -> Int {
        let sendable = try pending(for: binding, includesMixedConflict: includesMixedConflict, in: store, db: db)
        var cleared = 0
        for receipt in receipts {
            try PracticeBookingSync.requireAddress(receipt, for: binding)
            guard try exactInstalled(receipt.operation.id, for: binding, in: db) == receipt
            else { throw PracticeSyncError.operationIdentityCollision }
            if sendable.contains(receipt) {
                try db.execute(sql: "DELETE FROM ledger_outbox WHERE op_id = ?", arguments: [receipt.operation.id])
                cleared += db.changesCount
            }
        }
        return cleared
    }

    static func enroll(_ id: UUID, booking: BookingState, for binding: PracticeSyncBinding,
                       in store: PracticeStore, db: Database) throws {
        guard id != binding.practiceID, try PracticeBookingSync.variants(for: id, in: db).isEmpty,
              let stored = try PracticeLedgerSyncWire.stored(id, in: db),
              case .outcome(let outcome) = stored.entry.fact, let decision = outcome.decision,
              case .prepaid(let purchaseID) = decision.packagePayment,
              let purchase = try PracticeLedgerSyncWire.stored(purchaseID, in: db),
              let root = booking.headIDs.first,
              let create = try PracticeSoloAttendanceTypedOutbox.unchangedBookingReceipt(appointmentID: booking.id,
                  clientID: booking.clientID, time: decision.scheduled, rootID: root, binding: binding, in: db)
        else { throw AttendanceError.outcomeChanged }
        let receipt = try PracticeSoloPrepaidAttendanceSyncWire.envelope(
            id: id, ledgerPayload: stored.payload, bookingCreate: create, purchase: purchase, for: binding)
        guard try PracticeSoloPrepaidAttendanceSyncWire.hasExactDependencies(receipt, for: binding, in: store, db: db),
              try PracticeSoloPrepaidAttendanceSyncInbox.permitsAdditionalClaim(purchase, on: booking.id, adding: id,
                                                                               for: binding, in: store, db: db)
        else { throw AttendanceError.outcomeChanged }
        try db.execute(sql: "INSERT INTO ledger_outbox VALUES (?)", arguments: [id])
        try PracticeSoloAttendanceTypedOutbox.insert(receipt, in: db)
        try PracticeSoloPrepaidAttendanceWireEvidence.record(receipt, for: binding, in: db)
    }

    static func exactInstalled(_ id: UUID, for binding: PracticeSyncBinding, in db: Database)
        throws -> PracticeSyncStoredOperation? {
        let variants = try PracticeBookingSync.variants(for: id, in: db)
        guard variants.count == 1, let receipt = variants.first,
              receipt.operation.recordType == PracticeSoloPrepaidAttendanceSyncWire.recordType,
              try !PracticeBookingSync.isQuarantined(id, in: db),
              try PracticeSoloPrepaidAttendanceSyncWire.decode(receipt).ledger.payload ==
                  PracticeLedgerSyncWire.stored(id, in: db)?.payload
        else { return nil }
        try PracticeBookingSync.requireAddress(receipt, for: binding)
        return receipt
    }

    static func pending(for binding: PracticeSyncBinding, includesMixedConflict: Bool = false, in store: PracticeStore, db: Database)
        throws -> [PracticeSyncStoredOperation] {
        try PracticeBookingSync.requireBinding(binding, in: db)
        guard binding.account.environment == .development, try !PracticeBookingSync.areWritesPaused(in: db),
              try PracticeBookingSyncEngineState.replayBlockReason(for: binding, in: db) == nil
        else { return [] }
        let envelopes = try Data.fetchAll(db, sql: """
            SELECT enrolled.envelope FROM \(PracticeSoloAttendanceTypedOutbox.table) enrolled
            JOIN ledger_op ledger ON ledger.id = enrolled.op_id
            WHERE json_extract(CAST(enrolled.envelope AS TEXT), '$.operation.recordType') = ?
            ORDER BY ledger.created_at, ledger.id
            """, arguments: [PracticeSoloPrepaidAttendanceSyncWire.recordType])
        guard !envelopes.isEmpty else { return [] }
        let snapshot = try store.ledgerSnapshot(db)
        let funding = try snapshot.entries + unprojectedLedger(for: binding, in: db)
        let otherAttendance = try PracticeSoloAttendanceSyncDelivery.receivedAttendanceIDs(for: binding, in: db)
        let allClaims = try PracticeSoloPrepaidAttendanceSyncInbox.records(for: binding, in: db)
        return try envelopes.compactMap { bytes in
            let receipt = try JSONDecoder().decode(PracticeSyncStoredOperation.self, from: bytes)
            let record = try PracticeSoloPrepaidAttendanceSyncWire.decode(receipt)
            if includesMixedConflict, snapshot.heldAttendanceReviewPurchasesByVisit[record.appointmentID] != nil {
                let pair = try PracticeSoloMixedAttendanceConflictSync.exactOpenPair(for: record.appointmentID,
                    binding: binding, snapshot: snapshot, allowingHeldChoice: true, in: store, db: db)
                return pair?.paid.receipt == receipt ? receipt : nil
            }
            let purchaseID = record.proof.purchaseID
            let count = snapshot.soloPackageClaims[purchaseID, default: 0]
            let capacity = snapshot.credits.records[purchaseID]?.purchase.sessions ?? 0
            let fits = count > 0 && count <= capacity
            guard try exactInstalled(record.id, for: binding, in: db) == receipt,
                  try PracticeSoloPrepaidAttendanceSyncWire.hasExactDependencies(receipt, for: binding,
                                                                                allowing: fits ? .locallyPending : .none,
                                                                                in: store, db: db),
                  otherAttendance[record.appointmentID] == nil,
                  !snapshot.hasPendingOutcome(record.appointmentID),
                  let outcome = snapshot.outcomes[record.appointmentID],
                  outcome.headIDs == [record.id], !outcome.needsResolution, outcome.decision == record.decision
            else { return nil }
            if fits {
                let claims = allClaims.filter { $0.purchase == purchaseID }
                let visits = Set(claims.map(\.visit))
                guard claims.count == count, visits.count == count,
                      claims.allSatisfy({ $0.installed && !$0.quarantined &&
                          otherAttendance[$0.visit] == nil && !snapshot.soloPackageConflicts.contains($0.visit) }),
                      !allClaims.contains(where: { $0.purchase != purchaseID && visits.contains($0.visit) }),
                      try claims.allSatisfy({ try PracticeSoloPrepaidAttendanceSyncWire.hasExactDependencies(
                          $0.receipt, for: binding, allowing: .locallyPending, in: store, db: db) })
                else { return nil }
                let fundingIDs = PracticeSoloPrepaidAttendanceSyncInbox.relatedLedgerIDs(in: funding,
                    purchase: purchaseID, visits: visits, store: store)
                return fundingIDs == Set(claims.map(\.id)) ? receipt : nil
            }
            // The peer’s claim may arrive before our first upload. Send the exact
            // installed original so both devices can receive both choices.
            let review = try store.directPrepaidConflict(for: record.appointmentID, binding: binding, snapshot: snapshot,
                                                         mayIncludeUnacknowledgedClaims: true, in: db)
            return review?.claims.contains(where: { $0.attendanceReceipt == receipt }) == true ? receipt : nil
        }
    }

    private static func unprojectedLedger(for binding: PracticeSyncBinding, in db: Database) throws -> [LedgerEntry] {
        try PracticeLedgerSyncReplay.unprojectedRecords(for: binding, includingQuarantined: true, in: db).map(\.entry)
    }
}
