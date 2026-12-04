import CryptoKit
import Foundation
import SlotItDomain

enum PracticeSoloAttendanceClearSyncWire {
    static let recordType = "dated-solo-attendance-clear-v1"

    struct Payload: Codable {
        let firstOutcomeID: UUID
        let firstOutcomeDigest: String
        let ledgerPayload: String
    }

    struct Record {
        let receipt: PracticeSyncStoredOperation
        let proof: Payload
        let ledger: PracticeLedgerSyncWire.Record
        let appointmentID: UUID
    }

    static func firstOutcomeDigest(_ operation: PracticeSyncOperation) -> String {
        SHA256.hash(data: Data(operation.payloadJSON.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func decode(_ receipt: PracticeSyncStoredOperation) throws -> Record {
        let envelope = receipt.operation
        guard envelope.recordType == recordType else { throw PracticeSyncImportError.unsupportedStream(envelope.recordType) }
        guard let proof = try? JSONDecoder().decode(Payload.self, from: Data(envelope.payloadJSON.utf8)),
              proof.firstOutcomeDigest.utf8.count == 64,
              proof.firstOutcomeDigest.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
        else { throw PracticeSyncImportError.unsupportedPayload }
        let ledger = try PracticeLedgerSyncWire.record(id: envelope.id, payload: Data(proof.ledgerPayload.utf8))
        let clear = try correction(in: ledger, of: proof.firstOutcomeID)
        return Record(receipt: receipt, proof: proof, ledger: ledger, appointmentID: clear.appointmentID)
    }

    static func correction(in clear: PracticeLedgerSyncWire.Record, of firstOutcomeID: UUID) throws -> OutcomeOperation {
        guard clear.id != firstOutcomeID, clear.entry.clientID != nil, case .outcome(let operation) = clear.entry.fact,
              operation.predecessors == [firstOutcomeID], operation.decision == nil, operation.chosenOperationID == nil,
              operation.refundContext == nil, operation.observedBookingHeads == nil, operation.personalTransferSettlementID == nil,
              operation.directPrepaidSettlementID == nil, operation.reviewedMoveClear == nil, let note = operation.note,
              !note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { throw PracticeSyncImportError.unsupportedPayload }
        return operation
    }
}
