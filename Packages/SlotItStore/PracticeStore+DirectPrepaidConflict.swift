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
    public let comparedChoiceIDs: Set<UUID>
}

public enum PracticePrepaidSessionReview: Equatable, Sendable {
    case transfer(BoundPersonalTransferConflictReview)
    case direct(BoundDirectPrepaidConflictReview)
    case reuse(BoundGroupAssignmentReuseConflictReview)

    public var claims: [(visitID: UUID, clientID: UUID, decision: AttendanceDecision)] {
        switch self {
        case .transfer(let review):
            review.review.claims.map { ($0.evidence.visitID, $0.clientID, $0.decision) }
        case .direct(let review):
            review.claims.map { ($0.visitID, review.clientID, $0.decision) }
        case .reuse(let review):
            review.claims.map { ($0.visitID, review.clientID, $0.decision) }
        }
    }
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

    public func reviewOrdinaryDirectPrepaidConflict(for visitID: UUID, expectedBookingHeads: Set<UUID>? = nil,
                                                    binding: PracticeSyncBinding) throws -> BoundDirectPrepaidConflictReview? {
        try db.read { db in
            try PracticeBookingSync.requireActiveBinding(binding, in: db)
            return try ordinaryDirectPrepaidConflict(for: visitID, expectedBookingHeads: expectedBookingHeads,
                binding: binding, snapshot: ledgerSnapshot(db), in: db)
        }
    }

    func ordinaryDirectPrepaidConflict(for visitID: UUID, expectedBookingHeads: Set<UUID>? = nil, binding: PracticeSyncBinding,
                                       snapshot: LedgerSnapshot, receiving: DirectPrepaidSettlement? = nil,
                                       known: [UUID: LedgerEntry]? = nil,
                                       in db: Database) throws -> BoundDirectPrepaidConflictReview? {
        let purchaseID = receiving?.purchaseID ?? snapshot.directPrepaidChoices.heldVisitPurchases[visitID]
        let contest = purchaseID.flatMap { snapshot.directPrepaidChoices.byPurchase[$0] }
        guard let reference = receiving ?? contest?.accountingChoice.settlement else {
            return try directPrepaidConflict(for: visitID, expectedBookingHeads: expectedBookingHeads, binding: binding,
                                            snapshot: snapshot, ordinaryDelivery: true, in: db)
        }
        let entries = known ?? snapshot.byID
        // Verify the original claims independently from the debit releases produced
        // by exact choices for this same pair, including a choice arriving late.
        let comparedRows = Set(entries.values.flatMap { entry -> [UUID] in
            guard case .settleDirectPrepaid(let choice) = entry.fact, choice.usesOrdinaryDelivery,
                  choice.isSameContest(as: reference), choice.matches(id: entry.id, clientID: entry.clientID, in: entries)
            else { return [] }
            return [entry.id, choice.releaseID]
        })
        let original = try ledgerSnapshot(db, entries: snapshot.entries.filter { !comparedRows.contains($0.id) })
        guard let review = try directPrepaidConflict(for: visitID, expectedBookingHeads: expectedBookingHeads, binding: binding,
                                                    snapshot: original, ordinaryDelivery: true, ignoring: comparedRows, in: db)
        else { return nil }
        return BoundDirectPrepaidConflictReview(binding: review.binding, purchaseID: review.purchaseID, clientID: review.clientID,
            claims: review.claims, comparedChoiceIDs: contest?.isDisputed == true ? Set(contest?.choices.map(\.id) ?? []) : [])
    }

    func directPrepaidConflict(for visitID: UUID, expectedBookingHeads: Set<UUID>? = nil,
                               binding: PracticeSyncBinding, snapshot: LedgerSnapshot,
                               mayIncludeUnacknowledgedClaims: Bool = false,
                               ordinaryDelivery: Bool = false, ignoring: Set<UUID> = [],
                               in db: Database) throws -> BoundDirectPrepaidConflictReview? {
        guard try PracticeBookingSyncEngineState.replayBlockReason(for: binding, in: db) == nil else { return nil }
        guard snapshot.soloPackageConflicts.contains(visitID),
              let purchaseID = snapshot.outcomes[visitID]?.decision?.packagePayment?.purchaseID,
              snapshot.soloPackageClaims[purchaseID] == 2,
              let purchase = try PracticeLedgerSyncWire.stored(purchaseID, in: db),
              let clientID = purchase.entry.clientID,
              let terms = PracticeDirectPrepaidBaselineMembership.purchase(in: purchase.entry), terms.sessions == 1,
              try !PracticeBookingSync.isQuarantined(purchaseID, in: db),
              try snapshot.packagePurchaseVersion(id: purchaseID).headIDs == [purchaseID],
              try Self.hasDirectPrepaidPurchaseEvidence(purchase, ordinaryDelivery: ordinaryDelivery, binding: binding, in: db)
        else { return nil }

        let uses = snapshot.entries.filter {
            PracticeLedgerSyncReplay.dependencies($0, predecessors: previousEntries(for: $0)).contains(purchaseID)
        }
        guard uses.count == 2 else { return nil }
        let bookings = Dictionary(uniqueKeysWithValues: try bookingStates(in: db).map { ($0.id, $0) })
        let claims = try uses.compactMap {
            try directPrepaidClaim($0, purchase: purchase, clientID: clientID, duration: terms.package.duration,
                                  snapshot: snapshot, bookings: bookings, binding: binding, ordinaryDelivery: ordinaryDelivery, in: db)
        }
        guard claims.count == 2, Set(claims.map(\.visitID)).count == 2,
              Set(claims.map(\.attendanceReceipt.operation.recordType)).count == 1,
              !ordinaryDelivery || claims.allSatisfy({ $0.attendanceReceipt.operation.recordType == PracticeLedgerSyncWire.ordinaryRecordType }),
              let selected = claims.first(where: { $0.visitID == visitID }),
              expectedBookingHeads == nil || expectedBookingHeads == [selected.bookingCreateID],
              try !hasPendingDirectPrepaidEvidence(for: claims, purchaseID: purchaseID, binding: binding,
                                                   mayIncludeUnacknowledgedClaims: mayIncludeUnacknowledgedClaims, ignoring: ignoring, in: db)
        else { return nil }
        return BoundDirectPrepaidConflictReview(binding: binding, purchaseID: purchaseID, clientID: clientID,
            claims: claims.sorted { ($0.decision.scheduled.start, $0.visitID.uuidString) < ($1.decision.scheduled.start, $1.visitID.uuidString) },
            comparedChoiceIDs: [])
    }

    static func hasDirectPrepaidPurchaseEvidence(_ purchase: PracticeLedgerSyncWire.Record, ordinaryDelivery: Bool,
                                                 binding: PracticeSyncBinding, in db: Database) throws -> Bool {
        if try PracticeDirectPrepaidBaselineMembership.confirms(purchase, for: binding, in: db) { return true }
        return try ordinaryDelivery && purchase.entry.paymentApplicationID == nil &&
            (PracticeDirectPrepaidBaselineMembership.confirmsRevisionDependency(purchase, for: binding, in: db) ||
             PracticeLedgerSyncWire.hasAcknowledgedPersonalPurchase(purchase, for: binding, in: db))
    }

    private func directPrepaidClaim(_ entry: LedgerEntry, purchase: PracticeLedgerSyncWire.Record, clientID: UUID, duration: Int,
                                    snapshot: LedgerSnapshot, bookings: [UUID: BookingState], binding: PracticeSyncBinding,
                                    ordinaryDelivery: Bool, in db: Database) throws -> BoundDirectPrepaidConflictReview.Claim? {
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
              let stored = try PracticeLedgerSyncWire.stored(entry.id, in: db)
        else { return nil }
        let bookingReceipt: PracticeSyncStoredOperation
        let attendanceReceipt: PracticeSyncStoredOperation
        if let liveBooking = try PracticeSoloAttendanceTypedOutbox.unchangedBookingReceipt(appointmentID: booking.id,
            clientID: clientID, time: decision.scheduled, rootID: bookingCreate, binding: binding, in: db),
           let liveAttendance = try Self.directPrepaidReceipt(for: stored, purchase: purchase,
                bookingCreate: liveBooking, binding: binding, in: db) {
            bookingReceipt = liveBooking
            attendanceReceipt = liveAttendance
        } else if ordinaryDelivery, let baseline = try Self.restoredOrdinaryDirectClaim(stored, bookingCreateID: bookingCreate,
            visitID: booking.id, clientID: clientID, scheduled: decision.scheduled, binding: binding, in: db) {
            bookingReceipt = baseline.booking
            attendanceReceipt = baseline.attendance
        } else { return nil }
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

    static func restoredOrdinaryDirectClaim(_ stored: PracticeLedgerSyncWire.Record, bookingCreateID: UUID, visitID: UUID,
                                            clientID: UUID, scheduled: AppointmentTime, binding: PracticeSyncBinding,
                                            in db: Database) throws
        -> (booking: PracticeSyncStoredOperation, attendance: PracticeSyncStoredOperation)? {
        guard try PracticeDirectPrepaidBaselineMembership.confirmsOrdinaryPaidClaim(stored, for: binding, in: db),
              try PracticeBookingSync.variants(for: stored.id, in: db).isEmpty,
              try PracticeBookingSync.variants(for: bookingCreateID, in: db).isEmpty
        else { return nil }
        let history = try BookingRecords.operations(in: db, appointmentID: visitID)
        guard history.count == 1, let root = history.first, root.id == bookingCreateID,
              root.kind == .create, root.predecessors.isEmpty, root.clientID == clientID, root.time == scheduled,
              root.group == nil, root.standingSlotID == nil, root.occurrenceDate == nil,
              try PracticeSoloAttendanceSyncInbox.isReady(root, in: db)
        else { return nil }
        let booking = try PracticeBookingSyncWire.entry(for: root, binding: binding)
        var exact = stored
        exact.recordType = PracticeLedgerSyncWire.ordinaryRecordType
        let attendance = PracticeLedgerSyncWire.envelope(exact, for: binding)
        return (.init(operation: booking.operation, address: booking.address, isBaseline: true),
                .init(operation: attendance.operation, address: attendance.address, isBaseline: true))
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
        case PracticeLedgerSyncWire.recordType, PracticeLedgerSyncWire.ordinaryRecordType:
            var exact = original
            exact.recordType = receipt.operation.recordType
            return receipt == PracticeLedgerSyncWire.envelope(exact, for: binding) ? receipt : nil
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
                                                 ignoring: Set<UUID>,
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
            let expected: Set<UUID> = typedReceipts.isEmpty && !claim.attendanceReceipt.isBaseline ? [claim.attendanceID] : []
            if observedAttendance[claim.visitID, default: []].subtracting(ignoring) != expected { return true }
        }
        guard try PracticeSoloPrepaidAttendanceSyncInbox.hasExactClaims(typedReceipts, purchaseID: purchaseID,
            visits: visits, for: binding, in: db) else { return true }

        let funding = Set(claims.map(\.attendanceID)).union([purchaseID])
        let staged = try PracticeLedgerSyncReplay.unprojectedRecords(for: binding, includingQuarantined: true, in: db)
        return staged.contains {
            let entry = $0.entry
            if ignoring.contains(entry.id) { return false }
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
