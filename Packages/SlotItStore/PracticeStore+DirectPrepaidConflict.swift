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
                               in db: Database) throws -> BoundDirectPrepaidConflictReview? {
        guard binding.account.environment == .development,
              try PracticeBookingSyncEngineState.replayBlockReason(for: binding, in: db) == nil else { return nil }
        guard snapshot.soloPackageConflicts.contains(visitID),
              let purchaseID = snapshot.outcomes[visitID]?.decision?.packagePayment?.purchaseID,
              snapshot.soloPackageClaims[purchaseID] == 2,
              let purchase = try PracticeLedgerSyncWire.stored(purchaseID, in: db),
              let clientID = purchase.entry.clientID,
              let terms = PracticeDirectPrepaidBaselineMembership.purchase(in: purchase.entry),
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
            try directPrepaidClaim($0, purchaseID: purchaseID, clientID: clientID, duration: terms.package.duration,
                                  snapshot: snapshot, bookings: bookings, binding: binding, in: db)
        }
        guard claims.count == 2, Set(claims.map(\.visitID)).count == 2,
              let selected = claims.first(where: { $0.visitID == visitID }),
              expectedBookingHeads == nil || expectedBookingHeads == [selected.bookingCreateID],
              try !hasPendingDirectPrepaidEvidence(for: claims, purchaseID: purchaseID, binding: binding, in: db)
        else { return nil }
        return BoundDirectPrepaidConflictReview(binding: binding, purchaseID: purchaseID, clientID: clientID,
            claims: claims.sorted { ($0.decision.scheduled.start, $0.visitID.uuidString) < ($1.decision.scheduled.start, $1.visitID.uuidString) })
    }

    private func directPrepaidClaim(_ entry: LedgerEntry, purchaseID: UUID, clientID: UUID, duration: Int,
                                    snapshot: LedgerSnapshot, bookings: [UUID: BookingState], binding: PracticeSyncBinding,
                                    in db: Database) throws -> BoundDirectPrepaidConflictReview.Claim? {
        guard case .outcome(let operation) = entry.fact,
              let booking = bookings[operation.appointmentID], booking.clientID == clientID,
              booking.phase == .scheduled, booking.overlappingBookingIDs.isEmpty,
              let bookingCreate = booking.headIDs.first, booking.headIDs == [bookingCreate],
              let decision = DirectPrepaidSettlement.chargedVisit(
                .init(visitID: booking.id, bookingCreateID: bookingCreate, attendanceID: entry.id),
                purchaseID: purchaseID, clientID: clientID, duration: duration, in: snapshot.byID),
              let outcome = snapshot.outcomes[booking.id], outcome.headIDs == [entry.id], outcome.decision == decision,
              !outcome.needsResolution, !snapshot.hasPendingOutcome(booking.id),
              snapshot.groupAttendance.reviews[booking.id] == nil,
              PracticeSoloAttendanceConflictSync.outcomeHistory(for: booking.id, in: snapshot.entries).map(\.id) == [entry.id],
              let bookingReceipt = try PracticeSoloAttendanceTypedOutbox.unchangedBookingReceipt(appointmentID: booking.id,
                  clientID: clientID, time: decision.scheduled, rootID: bookingCreate, binding: binding, in: db),
              let stored = try PracticeLedgerSyncWire.stored(entry.id, in: db),
              try !PracticeBookingSync.isQuarantined(entry.id, in: db)
        else { return nil }
        let attendanceReceipt = PracticeLedgerSyncWire.envelope(stored, for: binding)
        guard try PracticeBookingSync.variants(for: entry.id, in: db) == [attendanceReceipt] else { return nil }
        let client = try Self.client(withID: clientID, in: db)
        let planned = try plannedAttendance(for: booking, roster: .solo(client), in: db)
        guard planned.dropIns.isEmpty, planned.away.isEmpty else { return nil }
        return .init(visitID: booking.id, bookingCreateID: bookingCreate, attendanceID: entry.id, decision: decision,
                     bookingReceipt: bookingReceipt, attendanceReceipt: attendanceReceipt)
    }

    private func hasPendingDirectPrepaidEvidence(for claims: [BoundDirectPrepaidConflictReview.Claim], purchaseID: UUID,
                                                 binding: PracticeSyncBinding, in db: Database) throws -> Bool {
        let visits = Set(claims.map(\.visitID))
        let pendingBookings = try PracticeSoloAttendanceTypedOutbox.pendingBookingChanges(for: binding, in: db)
        if !pendingBookings.isDisjoint(with: visits) { return true }
        let observedAttendance = try PracticeSoloAttendanceSyncDelivery.receivedAttendanceIDs(for: binding, in: db)
        if claims.contains(where: { observedAttendance[$0.visitID] != [$0.attendanceID] }) { return true }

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
