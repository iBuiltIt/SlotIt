import CryptoKit
import Foundation
import SlotItDomain

/// A first no-charge result authored on one exact ordinary booking creation.
/// The original ledger bytes are retained independently of the receipt wrapper.
enum PracticeSoloAttendanceSyncWire {
    static let recordType = "dated-solo-first-attendance-v1"

    struct Payload: Codable {
        let bookingCreateID: UUID
        let bookingCreateDigest: String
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

    static func bookingCreateDigest(_ receipt: PracticeSyncStoredOperation) -> String {
        bookingCreateDigest(receipt.operation)
    }

    static func bookingCreateDigest(_ operation: PracticeSyncOperation) -> String {
        SHA256.hash(data: Data(operation.payloadJSON.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func envelope(id: UUID, ledgerPayload: Data, bookingCreate: PracticeSyncStoredOperation,
                         for binding: PracticeSyncBinding) throws -> PracticeSyncStoredOperation {
        let proof = Payload(bookingCreateID: bookingCreate.operation.id,
                            bookingCreateDigest: bookingCreateDigest(bookingCreate),
                            ledgerPayload: String(decoding: ledgerPayload, as: UTF8.self))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let operation = PracticeSyncOperation(id: id, recordType: recordType,
                                              payloadJSON: String(decoding: try encoder.encode(proof), as: UTF8.self))
        return .init(operation: operation, address: binding.address(for: id), isBaseline: false)
    }

    static func decode(_ receipt: PracticeSyncStoredOperation) throws -> Record {
        try decode(receipt.operation)
    }

    static func decode(_ envelope: PracticeSyncOperation) throws -> Record {
        guard envelope.recordType == recordType else { throw PracticeSyncImportError.unsupportedStream(envelope.recordType) }
        guard let proof = try? JSONDecoder().decode(Payload.self, from: Data(envelope.payloadJSON.utf8)),
              envelope.id != proof.bookingCreateID,
              proof.bookingCreateDigest.utf8.count == 64,
              proof.bookingCreateDigest.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
        else { throw PracticeSyncImportError.unsupportedPayload }

        let ledger = try PracticeLedgerSyncWire.record(id: envelope.id, payload: Data(proof.ledgerPayload.utf8))
        guard let clientID = ledger.entry.clientID, case .outcome(let outcome) = ledger.entry.fact,
              outcome.predecessors.isEmpty, outcome.note == nil, outcome.chosenOperationID == nil,
              outcome.refundContext == nil, outcome.personalTransferSettlementID == nil,
              outcome.directPrepaidSettlementID == nil, outcome.reviewedMoveClear == nil,
              outcome.observedBookingHeads == [proof.bookingCreateID],
              let decision = outcome.decision, decision.kind.canRecord(for: decision.scheduled, at: ledger.entry.recordedAt),
              isZeroEffect(decision)
        else { throw PracticeSyncImportError.unsupportedPayload }
        return Record(proof: proof, ledger: ledger, clientID: clientID, appointmentID: outcome.appointmentID,
                      decision: decision)
    }

    static func isZeroEffect(_ decision: AttendanceDecision) -> Bool {
        (decision.kind == .noShow || (decision.kind == .attended && decision.noCharge == true)) &&
            decision.actual == nil && decision.reportedCancellation == nil && !decision.chargedMissedVisit &&
            decision.policyRevision == nil && decision.packagePayment == nil && decision.requiredPeople == nil &&
            decision.regularValue == 0 && decision.guestValue == 0 && decision.guestUsage == .none &&
            decision.quarterUnits == 0 && decision.value == 0
    }
}
