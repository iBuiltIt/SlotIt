import Foundation
import GRDB
import SlotItDomain

public struct BoundDirectPrepaidConflictReview: Equatable, Sendable {
    public struct Claim: Equatable, Sendable {
        public let visitID: UUID
        public let bookingCreateID: UUID
        public let attendanceID: UUID
        public let decision: AttendanceDecision

        // Retain the exact bytes used for comparison, including unknown fields.
        let bookingReceipt: PracticeSyncStoredOperation
        let attendanceReceipt: PracticeSyncStoredOperation
    }

    public let binding: PracticeSyncBinding
    public let purchaseID: UUID
    public let clientID: UUID
    public let claims: [Claim]
}

extension PracticeStore {
    /// Compare two first solo attendances claiming the same one-session baseline purchase.
    public func reviewDirectPrepaidConflict(for visitID: UUID, expectedBookingHeads: Set<UUID>? = nil,
                                            binding: PracticeSyncBinding) throws -> BoundDirectPrepaidConflictReview? {
        try db.read { db in
            try PracticeBookingSync.requireActiveBinding(binding, in: db)
            let snapshot = try ledgerSnapshot(db, entries: LedgerRecords.entries(in: db))
            return try directPrepaidConflict(for: visitID, expectedBookingHeads: expectedBookingHeads, binding: binding,
                                             snapshot: snapshot, in: db)
        }
    }

    func directPrepaidConflict(for visitID: UUID, expectedBookingHeads: Set<UUID>? = nil,
                               binding: PracticeSyncBinding, snapshot: LedgerSnapshot,
                               mayIncludeUnacknowledgedClaims: Bool = false,
                               in db: Database) throws -> BoundDirectPrepaidConflictReview? {
        guard binding.account.environment == .development,
              try PracticeBookingSyncEngineState.replayBlockReason(for: binding, in: db) == nil else { return nil }
        guard snapshot.soloPackageConflicts.contains(visitID),
              let purchaseID = snapshot.outcomes[visitID]?.decision?.packagePayment?.purchaseID,
              snapshot.soloPackageClaims[purchaseID] == 2,
              let purchase = try PracticeLedgerSyncWire.stored(purchaseID, in: db),
              let clientID = purchase.entry.clientID,
              let terms = PracticeDirectPrepaidBaselineMembership.purchase(in: purchase.entry), terms.sessions == 1,
              try PracticeDirectPrepaidBaselineMembership.confirms(purchase, for: binding, in: db),
              try !PracticeBookingSync.isQuarantined(purchaseID, in: db),
              try snapshot.packagePurchaseVersion(id: purchaseID).headIDs == [purchaseID]
        else { return nil }

        let uses = snapshot.entries.filter {
            PracticeLedgerSyncReplay.dependencies($0, predecessors: previousEntries(for: $0)).contains(purchaseID)
        }
        guard uses.count == 2 else { return nil }
        let bookings = Dictionary(uniqueKeysWithValues: try bookingStates(in: db).map { ($0.id, $0) })
        let claims = try uses.compactMap {
            try directPrepaidClaim($0, purchase: purchase, clientID: clientID, duration: terms.package.duration,
                                  snapshot: snapshot, bookings: bookings, binding: binding, in: db)
        }
        guard claims.count == 2, Set(claims.map(\.visitID)).count == 2,
              Set(claims.map(\.attendanceReceipt.operation.recordType)).count == 1,
              let selected = claims.first(where: { $0.visitID == visitID }),
              expectedBookingHeads == nil || expectedBookingHeads == [selected.bookingCreateID],
              try !hasPendingDirectPrepaidEvidence(for: claims, purchaseID: purchaseID, binding: binding,
                                                   mayIncludeUnacknowledgedClaims: mayIncludeUnacknowledgedClaims, in: db)
        else { return nil }
        return BoundDirectPrepaidConflictReview(binding: binding, purchaseID: purchaseID, clientID: clientID,
            claims: claims.sorted { ($0.decision.scheduled.start, $0.visitID.uuidString) < ($1.decision.scheduled.start, $1.visitID.uuidString) })
    }

    private func directPrepaidClaim(_ entry: LedgerEntry, purchase: PracticeLedgerSyncWire.Record, clientID: UUID, duration: Int,
                                    snapshot: LedgerSnapshot, bookings: [UUID: BookingState], binding: PracticeSyncBinding,
                                    in db: Database) throws -> BoundDirectPrepaidConflictReview.Claim? {
        guard case .outcome(let operation) = entry.fact,
              let booking = bookings[operation.appointmentID], booking.clientID == clientID,
              booking.phase == .scheduled, booking.overlappingBookingIDs.isEmpty,
              let bookingCreate = booking.headIDs.first, booking.headIDs == [bookingCreate],
              let decision = DirectPrepaidSettlement.chargedVisit(
                .init(visitID: booking.id, bookingCreateID: bookingCreate, attendanceID: entry.id),
                purchaseID: purchase.id, clientID: clientID, duration: duration, in: snapshot.byID),
              let outcome = snapshot.outcomes[booking.id], outcome.headIDs == [entry.id], outcome.decision == decision,
              !outcome.needsResolution, !snapshot.hasPendingOutcome(booking.id),
              snapshot.groupAttendance.reviews[booking.id] == nil,
              PracticeSoloAttendanceConflictSync.outcomeHistory(for: booking.id, in: snapshot.entries).map(\.id) == [entry.id],
              let bookingReceipt = try PracticeSoloAttendanceTypedOutbox.unchangedBookingReceipt(appointmentID: booking.id,
                  clientID: clientID, time: decision.scheduled, rootID: bookingCreate, binding: binding, in: db),
              let stored = try PracticeLedgerSyncWire.stored(entry.id, in: db),
              let attendanceReceipt = try Self.directPrepaidReceipt(for: stored, purchase: purchase,
                  bookingCreate: bookingReceipt, binding: binding, in: db)
        else { return nil }
        if attendanceReceipt.operation.recordType == PracticeSoloPrepaidAttendanceSyncWire.recordType,
           try !PracticeSoloPrepaidAttendanceSyncWire.hasExactDependencies(attendanceReceipt, for: binding, in: self, db: db) {
            return nil
        }
        let client = try Self.client(withID: clientID, in: db)
        let planned = try plannedAttendance(for: booking, roster: .solo(client), in: db)
        guard planned.dropIns.isEmpty, planned.away.isEmpty else { return nil }
        return .init(visitID: booking.id, bookingCreateID: bookingCreate, attendanceID: entry.id, decision: decision,
                     bookingReceipt: bookingReceipt, attendanceReceipt: attendanceReceipt)
    }

    /// Read the original receipt and verify its immutable witnesses. A terminal retry
    /// can use this after its paid decision or booking is no longer the current head.
    static func directPrepaidReceipt(for original: PracticeLedgerSyncWire.Record, purchase: PracticeLedgerSyncWire.Record,
                                     bookingCreate: PracticeSyncStoredOperation, binding: PracticeSyncBinding, in db: Database)
        throws -> PracticeSyncStoredOperation? {
        let receipts = try PracticeBookingSync.variants(for: original.id, in: db)
        guard receipts.count == 1, let receipt = receipts.first, try !PracticeBookingSync.isQuarantined(original.id, in: db)
        else { return nil }
        try PracticeBookingSync.requireAddress(receipt, for: binding)
        try PracticeBookingSync.requireAddress(bookingCreate, for: binding)
        switch receipt.operation.recordType {
        case PracticeLedgerSyncWire.recordType:
            return receipt == PracticeLedgerSyncWire.envelope(original, for: binding) ? receipt : nil
        case PracticeSoloPrepaidAttendanceSyncWire.recordType:
            let record = try PracticeSoloPrepaidAttendanceSyncWire.decode(receipt)
            guard record.ledger.payload == original.payload,
                  PracticeSoloPrepaidAttendanceSyncWire.matchesWitnesses(record, bookingCreate: bookingCreate, purchase: purchase)
            else { return nil }
            return receipt
        default:
            return nil
        }
    }

    private func hasPendingDirectPrepaidEvidence(for claims: [BoundDirectPrepaidConflictReview.Claim], purchaseID: UUID,
                                                 binding: PracticeSyncBinding, mayIncludeUnacknowledgedClaims: Bool,
                                                 in db: Database) throws -> Bool {
        let visits = Set(claims.map(\.visitID))
        let pendingBookings = try PracticeSoloAttendanceTypedOutbox.pendingBookingChanges(for: binding, in: db)
        if !pendingBookings.isDisjoint(with: visits) { return true }
        let observedAttendance = try PracticeSoloAttendanceSyncDelivery.receivedAttendanceIDs(for: binding, in: db)
        let typedReceipts = claims.map(\.attendanceReceipt).filter {
            $0.operation.recordType == PracticeSoloPrepaidAttendanceSyncWire.recordType
        }
        if !typedReceipts.isEmpty, !mayIncludeUnacknowledgedClaims,
           try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM ledger_outbox WHERE op_id IN (?, ?))",
                             arguments: [claims[0].attendanceID, claims[1].attendanceID]) == true {
            return true
        }
        for claim in claims {
            let expected: Set<UUID> = typedReceipts.isEmpty ? [claim.attendanceID] : []
            if observedAttendance[claim.visitID, default: []] != expected { return true }
        }
        guard try PracticeSoloPrepaidAttendanceSyncInbox.hasExactClaims(typedReceipts, purchaseID: purchaseID,
            visits: visits, for: binding, in: db) else { return true }

        let funding = Set(claims.map(\.attendanceID)).union([purchaseID])
        let staged = try PracticeLedgerSyncReplay.unprojectedRecords(for: binding, includingQuarantined: true, in: db)
        return staged.contains {
            let entry = $0.entry
            if !funding.isDisjoint(with: PracticeLedgerSyncReplay.dependencies(entry, predecessors: previousEntries(for: entry))) {
                return true
            }
            switch entry.fact {
            case .outcome(let operation): return visits.contains(operation.appointmentID)
            case .groupAttendance(let operation): return visits.contains(operation.appointmentID)
            default: return false
            }
        }
    }
}
