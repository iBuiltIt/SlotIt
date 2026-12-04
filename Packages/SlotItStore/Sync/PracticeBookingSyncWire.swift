import Foundation
import SlotItDomain

struct PracticeBookingSyncWire: Codable {
    static let recordType = "dated-solo-visit-v1"

    private enum CodingKeys: String, CodingKey, CaseIterable {
        case appointmentID, clientID, kind, civilDate, minuteOfDay, duration, timeZone, predecessors
        case standingSlotID, occurrenceDate, reason, chosenOperationID, recordedAt, observedOutcomeHeads
    }

    let appointmentID: UUID
    let clientID: UUID
    let kind: String
    let civilDate: String
    let minuteOfDay: Int
    let duration: Int
    let timeZone: String
    let predecessors: [UUID]
    let standingSlotID: UUID?
    let occurrenceDate: String?
    let reason: String?
    let chosenOperationID: UUID?
    let recordedAt: Double
    let observedOutcomeHeads: [UUID]?

    private init(_ operation: BookingOperation) {
        appointmentID = operation.appointmentID
        clientID = operation.clientID
        kind = operation.kind.rawValue
        civilDate = operation.time.civilDate
        minuteOfDay = operation.time.minuteOfDay
        duration = operation.time.duration
        timeZone = operation.time.zone.identifier
        predecessors = operation.predecessors.sorted { $0.uuidString < $1.uuidString }
        standingSlotID = operation.standingSlotID
        occurrenceDate = operation.occurrenceDate
        reason = operation.reason
        chosenOperationID = operation.chosenOperationID
        recordedAt = operation.recordedAt.timeIntervalSince1970
        observedOutcomeHeads = operation.observedOutcomeHeads?.sorted { $0.uuidString < $1.uuidString }
    }

    static func entry(for operation: BookingOperation, binding: PracticeSyncBinding) throws -> PracticeSyncStoredOperation {
        guard operation.group == nil else { throw PracticeSyncImportError.unsupportedStream(recordType) }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let payload = String(decoding: try encoder.encode(Self(operation)), as: UTF8.self)
        let envelope = PracticeSyncOperation(id: operation.id, recordType: recordType, payloadJSON: payload)
        return PracticeSyncStoredOperation(operation: envelope, address: binding.address(for: operation.id), isBaseline: false)
    }

    static func booking(_ entry: PracticeSyncStoredOperation) throws -> BookingOperation {
        try booking(entry.operation)
    }

    static func booking(_ operation: PracticeSyncOperation) throws -> BookingOperation {
        guard operation.recordType == recordType else { throw PracticeSyncImportError.unsupportedStream(operation.recordType) }
        guard let payload = try? JSONDecoder().decode(Self.self, from: Data(operation.payloadJSON.utf8)),
              let zone = TimeZone(identifier: payload.timeZone), let kind = BookingOperation.Kind(rawValue: payload.kind),
              payload.recordedAt.isFinite, Set(payload.predecessors).count == payload.predecessors.count,
              payload.observedOutcomeHeads.map({ kind == .move && payload.standingSlotID == nil && Set($0).count == $0.count }) ?? true
        else { throw PracticeSyncImportError.unsupportedPayload }
        let time = try AppointmentTime(civilDate: payload.civilDate, minuteOfDay: payload.minuteOfDay,
                                       zone: zone, duration: payload.duration)
        return BookingOperation(id: operation.id, appointmentID: payload.appointmentID, clientID: payload.clientID,
                                kind: kind, time: time, predecessors: Set(payload.predecessors), standingSlotID: payload.standingSlotID,
                                occurrenceDate: payload.occurrenceDate, reason: payload.reason, chosenOperationID: payload.chosenOperationID,
                                recordedAt: Date(timeIntervalSince1970: payload.recordedAt),
                                observedOutcomeHeads: payload.observedOutcomeHeads.map { Set($0) })
    }

    static func hasUnknownFields(in payload: String) throws -> Bool {
        let fields = try JSONDecoder().decode(FieldNames.self, from: Data(payload.utf8))
        return !fields.names.isSubset(of: Set(CodingKeys.allCases.map(\.rawValue)))
    }

    private struct FieldNames: Decodable {
        let names: Set<String>

        init(from decoder: Decoder) throws {
            names = Set(try decoder.container(keyedBy: Key.self).allKeys.map(\.stringValue))
        }

        private struct Key: CodingKey {
            let stringValue: String
            var intValue: Int? { nil }

            init(stringValue: String) { self.stringValue = stringValue }
            init?(intValue: Int) { return nil }
        }
    }
}
