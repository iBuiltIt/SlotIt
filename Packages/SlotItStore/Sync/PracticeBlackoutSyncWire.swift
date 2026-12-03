import Foundation
import SlotItDomain

enum PracticeBlackoutSyncWire {
    static let recordType = "practice-dated-blackout-v1"

    private struct Block: Codable {
        let civilDate: String
        let startMinute: Int
        let endMinute: Int
        let title: String?
        let lastDate: String?
        let recordedAt: Date?
    }

    private struct Payload: Codable {
        let block: Block?
        let withdrawsID: UUID?
    }

    static func isStandalone(_ details: TrainerBlock.Details) -> Bool {
        details.recurrence == nil && details.endsBefore == nil && details.skippedDates.isEmpty && details.seriesID == nil
    }

    static func entry(_ operation: TrainerBlockRecords.Operation, id: UUID, binding: PracticeSyncBinding) throws -> PracticeSyncStoredOperation {
        let payload: Payload
        switch operation {
        case .add(let block):
            guard block.id == id, isStandalone(block.details), block.details.recordedAt?.timeIntervalSince1970.isFinite != false
            else { throw PracticeSyncImportError.unsupportedPayload }
            payload = Payload(block: Block(civilDate: block.civilDate, startMinute: block.localMinutes.lowerBound,
                endMinute: block.localMinutes.upperBound, title: block.title, lastDate: block.lastDate,
                recordedAt: block.details.recordedAt), withdrawsID: nil)
        case .withdraw(let target):
            guard id != target else { throw PracticeSyncImportError.unsupportedPayload }
            payload = Payload(block: nil, withdrawsID: target)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let bytes = try encoder.encode(payload)
        let wire = PracticeSyncOperation(id: id, recordType: recordType, payloadJSON: String(decoding: bytes, as: UTF8.self))
        return PracticeSyncStoredOperation(operation: wire, address: binding.address(for: id), isBaseline: false)
    }

    static func decode(_ entry: PracticeSyncStoredOperation, zone: TimeZone) throws -> TrainerBlockRecords.Operation {
        let wire = entry.operation
        guard wire.recordType == recordType else { throw PracticeSyncImportError.unsupportedStream(wire.recordType) }
        guard let payload = try? JSONDecoder().decode(Payload.self, from: Data(wire.payloadJSON.utf8))
        else { throw PracticeSyncImportError.unsupportedPayload }
        switch (payload.block, payload.withdrawsID) {
        case (nil, let target?) where target != wire.id:
            return .withdraw(target)
        case (let block?, nil):
            guard block.startMinute >= 0, block.startMinute < block.endMinute, block.endMinute <= 1440,
                  block.recordedAt?.timeIntervalSince1970.isFinite != false else { throw PracticeSyncImportError.unsupportedPayload }
            var details = TrainerBlock.Details()
            details.title = block.title
            details.lastDate = block.lastDate
            details.recordedAt = block.recordedAt
            guard let dated = try? TrainerBlock(id: wire.id, civilDate: block.civilDate,
                localMinutes: block.startMinute..<block.endMinute, zone: zone, details: details)
            else { throw PracticeSyncImportError.unsupportedPayload }
            return .add(dated)
        default:
            throw PracticeSyncImportError.unsupportedPayload
        }
    }
}
