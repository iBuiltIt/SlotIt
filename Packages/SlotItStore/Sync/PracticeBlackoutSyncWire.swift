import Foundation
import SlotItDomain

enum PracticeBlackoutSyncWire {
    static let recordType = "practice-dated-blackout-v1"
    static let commandType = "practice-blackout-command-v1"
    static let recordTypes: Set<String> = [recordType, commandType]

    struct Block: Codable {
        let civilDate: String
        let startMinute: Int
        let endMinute: Int
        let title: String?
        let lastDate: String?
        let recordedAt: Date?
        let recurrence: StandingRecurrence?
        let endsBefore: String?
        let skippedDates: [String]?
        let seriesID: UUID?

        init(_ block: TrainerBlock) {
            civilDate = block.civilDate
            startMinute = block.localMinutes.lowerBound
            endMinute = block.localMinutes.upperBound
            title = block.title
            lastDate = block.lastDate
            recordedAt = block.details.recordedAt
            recurrence = block.recurrence
            endsBefore = block.details.endsBefore
            skippedDates = block.details.skippedDates.isEmpty ? nil : block.details.skippedDates
            seriesID = block.details.seriesID
        }

        func domainValue(id: UUID, zone: TimeZone) throws -> TrainerBlock {
            let skipped = skippedDates ?? []
            guard startMinute >= 0, startMinute < endMinute, endMinute <= 1440,
                  recordedAt?.timeIntervalSince1970.isFinite != false,
                  skipped == Array(Set(skipped)).sorted(),
                  (skipped + (endsBefore.map { [$0] } ?? [])).allSatisfy({ date in
                      date >= civilDate && (try? AppointmentTime(civilDate: date, minuteOfDay: 720, zone: zone, duration: 1)) != nil
                  }) else { throw PracticeSyncImportError.unsupportedPayload }
            var details = TrainerBlock.Details()
            details.title = title
            details.lastDate = lastDate
            details.recordedAt = recordedAt
            details.recurrence = recurrence
            details.endsBefore = endsBefore
            details.skippedDates = skipped
            details.seriesID = seriesID
            guard let block = try? TrainerBlock(id: id, civilDate: civilDate, localMinutes: startMinute..<endMinute,
                                                zone: zone, details: details) else { throw PracticeSyncImportError.unsupportedPayload }
            return block
        }
    }

    struct Payload: Codable {
        let block: Block?
        let withdrawsID: UUID?

        init(_ operation: TrainerBlockRecords.Operation, id: UUID) throws {
            switch operation {
            case .add(let saved):
                guard saved.id == id, saved.details.recordedAt?.timeIntervalSince1970.isFinite != false
                else { throw PracticeSyncImportError.unsupportedPayload }
                block = Block(saved)
                withdrawsID = nil
            case .withdraw(let target):
                guard id != target else { throw PracticeSyncImportError.unsupportedPayload }
                block = nil
                withdrawsID = target
            }
        }

        func operation(id: UUID, zone: TimeZone) throws -> TrainerBlockRecords.Operation {
            switch (block, withdrawsID) {
            case (nil, let target?) where target != id: .withdraw(target)
            case (let block?, nil): try .add(block.domainValue(id: id, zone: zone))
            default: throw PracticeSyncImportError.unsupportedPayload
            }
        }
    }

    static func isStandalone(_ details: TrainerBlock.Details) -> Bool {
        details.endsBefore == nil && details.skippedDates.isEmpty && details.seriesID == nil
    }

    static func entry(_ operation: TrainerBlockRecords.Operation, id: UUID, binding: PracticeSyncBinding) throws -> PracticeSyncStoredOperation {
        if case .add(let block) = operation, !isStandalone(block.details) { throw PracticeSyncImportError.unsupportedPayload }
        return try entry(Payload(operation, id: id), type: recordType, id: id, binding: binding)
    }

    static func entry(_ payload: some Encodable, type: String, id: UUID, binding: PracticeSyncBinding) throws -> PracticeSyncStoredOperation {
        let wire = PracticeSyncOperation(id: id, recordType: type, payloadJSON: try payloadJSON(payload))
        return PracticeSyncStoredOperation(operation: wire, address: binding.address(for: id), isBaseline: false)
    }

    static func payloadJSON(_ payload: some Encodable) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let bytes = try encoder.encode(payload)
        return String(decoding: bytes, as: UTF8.self)
    }

    static func decode(_ entry: PracticeSyncStoredOperation, zone: TimeZone) throws -> TrainerBlockRecords.Operation {
        let wire = entry.operation
        guard wire.recordType == recordType else { throw PracticeSyncImportError.unsupportedStream(wire.recordType) }
        guard let payload = try? JSONDecoder().decode(Payload.self, from: Data(wire.payloadJSON.utf8))
        else { throw PracticeSyncImportError.unsupportedPayload }
        let operation = try payload.operation(id: wire.id, zone: zone)
        if case .add(let block) = operation, !isStandalone(block.details) { throw PracticeSyncImportError.unsupportedPayload }
        return operation
    }
}
