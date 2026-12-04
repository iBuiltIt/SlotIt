import CryptoKit
import Foundation
import GRDB
import SlotItDomain

/// A first use of an exact single-session baseline purchase on one unchanged dated booking.
/// The wrapper keeps the authored ledger row bytes, including any optional fields.
enum PracticeSoloPrepaidAttendanceSyncWire {
    static let recordType = "dated-solo-first-prepaid-attendance-v1"

    struct Payload: Codable {
        let bookingCreateID: UUID
        let bookingCreateDigest: String
        let purchaseID: UUID
        let purchaseDigest: String
        let ledgerPayload: String
    }

    struct Record {
        let proof: Payload
        let ledger: PracticeLedgerSyncWire.Record
        let clientID: UUID
        let appointmentID: UUID
        let decision: AttendanceDecision

        var id: UUID { ledger.id }
    }

    static func envelope(id: UUID, ledgerPayload: Data, bookingCreate: PracticeSyncStoredOperation,
                         purchase: PracticeLedgerSyncWire.Record,
                         for binding: PracticeSyncBinding) throws -> PracticeSyncStoredOperation {
        try PracticeBookingSync.requireAddress(bookingCreate, for: binding)
        guard let original = String(data: ledgerPayload, encoding: .utf8),
              let terms = PracticeDirectPrepaidBaselineMembership.purchase(in: purchase.entry)
        else { throw PracticeSyncImportError.unsupportedPayload }
        let proof = Payload(bookingCreateID: bookingCreate.operation.id,
                            bookingCreateDigest: PracticeSoloAttendanceSyncWire.bookingCreateDigest(bookingCreate),
                            purchaseID: purchase.id, purchaseDigest: digest(purchase.payload), ledgerPayload: original)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let operation = PracticeSyncOperation(id: id, recordType: recordType,
                                              payloadJSON: String(decoding: try encoder.encode(proof), as: UTF8.self))
        let result = PracticeSyncStoredOperation(operation: operation, address: binding.address(for: id), isBaseline: false)
        let record = try decode(result)
        let booking = try PracticeBookingSyncWire.booking(bookingCreate)
        guard booking.kind == .create, booking.predecessors.isEmpty, booking.group == nil,
              booking.standingSlotID == nil, booking.occurrenceDate == nil,
              booking.appointmentID == record.appointmentID, booking.clientID == record.clientID,
              booking.time == record.decision.scheduled, purchase.entry.clientID == record.clientID,
              terms.package.duration == booking.time.duration
        else { throw PracticeSyncImportError.unsupportedPayload }
        return result
    }

    static func decode(_ receipt: PracticeSyncStoredOperation) throws -> Record {
        guard !receipt.isBaseline else { throw PracticeSyncImportError.unsupportedPayload }
        return try decode(receipt.operation)
    }

    static func decode(_ operation: PracticeSyncOperation) throws -> Record {
        guard operation.recordType == recordType else { throw PracticeSyncImportError.unsupportedStream(operation.recordType) }
        guard let proof = try? JSONDecoder().decode(Payload.self, from: Data(operation.payloadJSON.utf8)),
              Set([operation.id, proof.bookingCreateID, proof.purchaseID]).count == 3,
              isDigest(proof.bookingCreateDigest), isDigest(proof.purchaseDigest)
        else { throw PracticeSyncImportError.unsupportedPayload }

        let ledger = try PracticeLedgerSyncWire.record(id: operation.id, payload: Data(proof.ledgerPayload.utf8))
        guard let clientID = ledger.entry.clientID, case .outcome(let outcome) = ledger.entry.fact,
              outcome.predecessors.isEmpty, outcome.note == nil, outcome.chosenOperationID == nil,
              outcome.refundContext == nil, outcome.personalTransferSettlementID == nil,
              outcome.directPrepaidSettlementID == nil, outcome.reviewedMoveClear == nil,
              outcome.observedBookingHeads == [proof.bookingCreateID], let decision = outcome.decision,
              decision.kind == .attended, decision.noCharge != true, !decision.chargedMissedVisit,
              decision.actual == nil, decision.reportedCancellation == nil, decision.policyRevision == nil,
              decision.requiredPeople == 1, decision.guestUsage == .none, decision.guestValue == 0,
              decision.regularValue >= 0, decision.scheduled.end <= ledger.entry.recordedAt,
              decision.packagePayment == .prepaid(proof.purchaseID)
        else { throw PracticeSyncImportError.unsupportedPayload }
        return Record(proof: proof, ledger: ledger, clientID: clientID, appointmentID: outcome.appointmentID,
                      decision: decision)
    }

    static func matchesWitnesses(_ record: Record, bookingCreate: PracticeSyncStoredOperation,
                                 purchase: PracticeLedgerSyncWire.Record) -> Bool {
        matchesWitnesses(record, bookingCreate: bookingCreate.operation, purchase: purchase)
    }

    static func matchesWitnesses(_ record: Record, bookingCreate: PracticeSyncOperation,
                                 purchase: PracticeLedgerSyncWire.Record) -> Bool {
        record.proof.bookingCreateID == bookingCreate.id &&
            record.proof.bookingCreateDigest == PracticeSoloAttendanceSyncWire.bookingCreateDigest(bookingCreate) &&
            record.proof.purchaseID == purchase.id && record.proof.purchaseDigest == digest(purchase.payload)
    }

    enum SequentialMove: Equatable {
        case none
        case waitingToReceive
        case locallyPending
    }

    static func hasFundingEvidence(_ purchase: PracticeLedgerSyncWire.Record, for binding: PracticeSyncBinding,
                                   in db: Database) throws -> Bool {
        try PracticeDirectPrepaidBaselineMembership.confirms(purchase, for: binding, in: db) ||
            PracticeLedgerSyncWire.hasAcknowledgedPersonalPurchase(purchase, for: binding, in: db)
    }

    /// Exact static witnesses, shared by later closed enrollment and replay.
    /// A match does not choose or settle a claim on the purchase.
    static func hasExactDependencies(_ receipt: PracticeSyncStoredOperation, for binding: PracticeSyncBinding,
                                     allowing move: SequentialMove = .none,
                                     in store: PracticeStore, db: Database) throws -> Bool {
        try PracticeBookingSync.requireActiveBinding(binding, in: db)
        try PracticeBookingSync.requireAddress(receipt, for: binding)
        let record = try decode(receipt)
        let proof = record.proof
        guard binding.account.environment == .development, record.id != binding.practiceID,
              try PracticeBookingSyncEngineState.replayBlockReason(for: binding, in: db) == nil,
              try !PracticeBookingSync.isQuarantined(record.id, in: db),
              let booking = try store.bookingStates(in: db).first(where: { $0.id == record.appointmentID }),
              booking.phase == .scheduled, booking.overlappingBookingIDs.isEmpty,
              let create = try bookingCreateReceipt(for: record, booking: booking, allowing: move, binding: binding, in: store, db: db),
              let purchase = try PracticeLedgerSyncWire.stored(proof.purchaseID, in: db),
              purchase.entry.clientID == record.clientID,
              let terms = PracticeDirectPrepaidBaselineMembership.purchase(in: purchase.entry),
              terms.package.duration == record.decision.scheduled.duration,
              matchesWitnesses(record, bookingCreate: create, purchase: purchase),
              try !PracticeBookingSync.isQuarantined(purchase.id, in: db),
              try hasFundingEvidence(purchase, for: binding, in: db),
              try Bool.fetchOne(db, sql: "SELECT NOT EXISTS(SELECT 1 FROM ledger_outbox WHERE op_id = ?)",
                                arguments: [purchase.id]) == true
        else { return false }
        let snapshot = try store.ledgerSnapshot(db)
        guard try snapshot.packagePurchaseVersion(id: purchase.id).headIDs == [purchase.id],
              snapshot.credits.records[purchase.id]?.purchase == terms,
              snapshot.credits.reserved[purchase.id, default: 0] == 0,
              snapshot.groupAttendance.reviews[record.appointmentID] == nil
        else { return false }
        let client = try PracticeStore.client(withID: record.clientID, in: db)
        let planned = try store.plannedAttendance(for: booking, roster: .solo(client), in: db)
        return planned.dropIns.isEmpty && planned.away.isEmpty
    }

    private static func bookingCreateReceipt(for record: Record, booking: BookingState, allowing move: SequentialMove,
                                             binding: PracticeSyncBinding, in store: PracticeStore, db: Database)
        throws -> PracticeSyncStoredOperation? {
        let visit = record.appointmentID
        let rootID = record.proof.bookingCreateID
        guard try !PracticeBookingSync.heldOperations(in: db).contains(where: { $0.appointmentID == visit }) else { return nil }
        let staged = try PracticeBookingSync.stagedOperations(for: binding, in: db).filter { $0.appointmentID == visit }
        if staged.isEmpty, booking.headIDs == [rootID] {
            return try PracticeSoloAttendanceTypedOutbox.unchangedBookingReceipt(appointmentID: visit, clientID: record.clientID,
                time: record.decision.scheduled, rootID: rootID, binding: binding, in: db)
        }
        guard move != .none else { return nil }
        let history = try BookingRecords.operations(in: db, appointmentID: visit)
        guard let root = history.first(where: { $0.id == rootID }), root.kind == .create, root.predecessors.isEmpty,
              root.group == nil, root.standingSlotID == nil, root.occurrenceDate == nil,
              root.clientID == record.clientID, root.time == record.decision.scheduled,
              let create = try PracticeSoloAttendanceSyncInbox.exactBookingReceipt(rootID, for: binding, in: db),
              try PracticeBookingSyncWire.booking(create) == root,
              try PracticeSoloAttendanceSyncInbox.isReady(root, in: db)
        else { return nil }

        let moved: BookingOperation
        switch move {
        case .none:
            return nil
        case .waitingToReceive:
            guard history == [root], booking.headIDs == [rootID], staged.count == 1, let successor = staged.first,
                  try !store.bookingStates(in: db).contains(where: { state in
                      state.id != visit && state.occupiedTimes.contains { $0.overlaps(successor.time) }
                  })
            else { return nil }
            moved = successor
        case .locallyPending:
            guard staged.isEmpty, history.count == 2, booking.heads.count == 1, let successor = booking.heads.first,
                  history.contains(successor) else { return nil }
            moved = successor
        }
        guard moved.kind == .move, moved.predecessors == [rootID], moved.observedOutcomeHeads == [record.id],
              moved.group == nil, moved.standingSlotID == nil, moved.occurrenceDate == nil,
              moved.clientID == root.clientID, moved.time != root.time,
              let movement = try PracticeSoloAttendanceSyncInbox.exactBookingReceipt(moved.id, for: binding, in: db),
              try PracticeBookingSyncWire.booking(movement) == moved
        else { return nil }
        if move == .locallyPending, try PracticeBookingSync.pendingEntry(moved.id, in: db) != movement { return nil }
        return create
    }

    private static func digest(_ bytes: Data) -> String {
        SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    private static func isDigest(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
}
