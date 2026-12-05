import Foundation
import SlotItDomain

struct PracticeBookingSyncWire: Codable {
    static let recordType = "dated-solo-visit-v1"
    static let groupRecordType = "dated-group-visit-v1"
    static let recordTypes: Set<String> = [recordType, groupRecordType]

    private enum CodingKeys: String, CodingKey, CaseIterable {
        case appointmentID, clientID, kind, civilDate, minuteOfDay, duration, timeZone, predecessors
        case standingSlotID, occurrenceDate, reason, chosenOperationID, recordedAt, observedOutcomeHeads
        case group, observesSharedAttendanceClear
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
    let group: GroupRoster?
    let observesSharedAttendanceClear: Bool?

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
        group = operation.group
        observesSharedAttendanceClear = operation.observesSharedAttendanceClear ? true : nil
    }

    static func entry(for operation: BookingOperation, binding: PracticeSyncBinding) throws -> PracticeSyncStoredOperation {
        PracticeSyncStoredOperation(operation: try envelope(for: operation), address: binding.address(for: operation.id), isBaseline: false)
    }

    static func envelope(for operation: BookingOperation) throws -> PracticeSyncOperation {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let payload = String(decoding: try encoder.encode(Self(operation)), as: UTF8.self)
        return PracticeSyncOperation(id: operation.id, recordType: type(for: operation), payloadJSON: payload)
    }

    static func type(for operation: BookingOperation) -> String {
        operation.group == nil ? recordType : groupRecordType
    }

    static func booking(_ entry: PracticeSyncStoredOperation) throws -> BookingOperation {
        try booking(entry.operation)
    }

    static func booking(_ operation: PracticeSyncOperation) throws -> BookingOperation {
        guard recordTypes.contains(operation.recordType) else { throw PracticeSyncImportError.unsupportedStream(operation.recordType) }
        guard let payload = try? JSONDecoder().decode(Self.self, from: Data(operation.payloadJSON.utf8)),
              let zone = TimeZone(identifier: payload.timeZone), let kind = BookingOperation.Kind(rawValue: payload.kind),
              (payload.group == nil) == (operation.recordType == recordType),
              payload.recordedAt.isFinite, Set(payload.predecessors).count == payload.predecessors.count,
              payload.observesSharedAttendanceClear.map({ $0 && payload.observedOutcomeHeads?.isEmpty == false }) ?? true,
              payload.observedOutcomeHeads.map({ kind.supportsAttendanceWitness(sharedClear: payload.observesSharedAttendanceClear == true) &&
                  (payload.group == nil || !$0.isEmpty) &&
                  (payload.standingSlotID == nil) == (payload.occurrenceDate == nil) &&
                  Set($0).count == $0.count }) ?? true
        else { throw PracticeSyncImportError.unsupportedPayload }
        if let group = payload.group {
            let members = group.members.map(\.id)
            guard !members.isEmpty, Set(members).count == members.count,
                  payload.standingSlotID != nil || members.first == payload.clientID else {
                throw PracticeSyncImportError.unsupportedPayload
            }
        }
        let time = try AppointmentTime(civilDate: payload.civilDate, minuteOfDay: payload.minuteOfDay,
                                       zone: zone, duration: payload.duration)
        return BookingOperation(id: operation.id, appointmentID: payload.appointmentID, clientID: payload.clientID,
                                kind: kind, time: time, predecessors: Set(payload.predecessors), standingSlotID: payload.standingSlotID,
                                occurrenceDate: payload.occurrenceDate, reason: payload.reason, chosenOperationID: payload.chosenOperationID,
                                recordedAt: Date(timeIntervalSince1970: payload.recordedAt), group: payload.group,
                                observedOutcomeHeads: payload.observedOutcomeHeads.map { Set($0) },
                                observesSharedAttendanceClear: payload.observesSharedAttendanceClear == true)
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
