import CryptoKit
import Foundation
import SlotItDomain

/// An exact direct personal move and the immutable receipts that authorized it.
enum PracticePersonalTransferSyncWire {
    static let recordType = "ledger-personal-package-transfer-v1"

    struct Witness: Codable {
        let id: UUID
        let digest: String

        init(_ operation: PracticeSyncOperation) {
            id = operation.id
            digest = Self.digest(Data(operation.payloadJSON.utf8))
        }

        init(id: UUID, bytes: Data) {
            self.id = id
            digest = Self.digest(bytes)
        }

        func matches(_ bytes: Data) -> Bool { digest == Self.digest(bytes) }

        var isValid: Bool {
            digest.utf8.count == 64 && digest.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
        }

        private static func digest(_ bytes: Data) -> String {
            SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        }
    }

    struct Payload: Codable {
        let purchase: Witness
        let sourceProfile: Witness
        let recipientProfile: Witness
        let ledgerPayload: String
    }

    struct Record {
        let receipt: PracticeSyncStoredOperation
        let proof: Payload
        let ledger: PracticeLedgerSyncWire.Record
        let move: PackageCreditMove

        var id: UUID { ledger.id }
        var purchaseID: UUID { proof.purchase.id }
    }

    static func envelope(_ transfer: PracticeLedgerSyncWire.Record, purchase: PracticeLedgerSyncWire.Record,
                         source: PracticeSyncStoredOperation, recipient: PracticeSyncStoredOperation,
                         for binding: PracticeSyncBinding) throws -> PracticeSyncStoredOperation {
        try PracticeBookingSync.requireAddress(source, for: binding)
        try PracticeBookingSync.requireAddress(recipient, for: binding)
        guard source.operation.recordType == PracticeProfileSyncWire.recordType,
              recipient.operation.recordType == PracticeProfileSyncWire.recordType,
              let ledger = String(data: transfer.payload, encoding: .utf8)
        else { throw PracticeSyncImportError.unsupportedPayload }
        let proof = Payload(purchase: Witness(id: purchase.id, bytes: purchase.payload),
            sourceProfile: Witness(source.operation), recipientProfile: Witness(recipient.operation), ledgerPayload: ledger)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let operation = PracticeSyncOperation(id: transfer.id, recordType: recordType,
                                              payloadJSON: String(decoding: try encoder.encode(proof), as: UTF8.self))
        let receipt = PracticeSyncStoredOperation(operation: operation, address: binding.address(for: transfer.id), isBaseline: false)
        _ = try decode(receipt)
        return receipt
    }

    static func decode(_ receipt: PracticeSyncStoredOperation) throws -> Record {
        let operation = receipt.operation
        guard operation.recordType == recordType else { throw PracticeSyncImportError.unsupportedStream(operation.recordType) }
        guard !receipt.isBaseline,
              let proof = try? JSONDecoder().decode(Payload.self, from: Data(operation.payloadJSON.utf8)),
              [proof.purchase, proof.sourceProfile, proof.recipientProfile].allSatisfy(\.isValid),
              Set([operation.id, proof.purchase.id, proof.sourceProfile.id, proof.recipientProfile.id]).count == 4
        else { throw PracticeSyncImportError.unsupportedPayload }
        let ledger = try PracticeLedgerSyncWire.record(id: operation.id, payload: Data(proof.ledgerPayload.utf8))
        guard case .packageCreditMove(let move) = ledger.entry.fact, move.isValid, move.sourceGroupID == nil,
              ledger.entry.clientID == move.recipientID, move.package.people == 1,
              move.allocations.count == 1, move.allocations[proof.purchase.id] != nil
        else { throw PracticeSyncImportError.unsupportedPayload }
        return Record(receipt: receipt, proof: proof, ledger: ledger, move: move)
    }
}
