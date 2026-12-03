import Foundation
import SlotItDomain

struct PracticeClientAbsenceSyncWire {
    static let recordType = "client-dated-absence-v1"

    private struct Payload: Codable {
        enum Kind: String, Codable { case wholeDays, partOfDay, withdraw }

        let clientID: UUID
        let kind: Kind
        var firstDate: String? = nil
        var lastDate: String? = nil
        var civilDate: String? = nil
        var startMinute: Int? = nil
        var endMinute: Int? = nil
        var absenceID: UUID? = nil
    }

    let clientID: UUID
    let change: ClientScheduleRecords.Change

    init?(clientID: UUID, change: ClientScheduleRecords.Change) {
        if case .setAvailability = change { return nil }
        self.clientID = clientID
        self.change = change
    }

    var targetID: UUID? {
        guard case .withdrawAbsence(let id) = change else { return nil }
        return id
    }

    func entry(id: UUID, binding: PracticeSyncBinding) throws -> PracticeSyncStoredOperation {
        let payload: Payload
        switch change {
        case .addAbsence(let firstDate, let lastDate):
            payload = .init(clientID: clientID, kind: .wholeDays, firstDate: firstDate, lastDate: lastDate)
        case .addPartialDayAbsence(let date, let minutes):
            payload = .init(clientID: clientID, kind: .partOfDay, civilDate: date,
                            startMinute: minutes.lowerBound, endMinute: minutes.upperBound)
        case .withdrawAbsence(let target):
            payload = .init(clientID: clientID, kind: .withdraw, absenceID: target)
        case .setAvailability:
            throw PracticeSyncImportError.unsupportedPayload
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let bytes = try encoder.encode(payload)
        let operation = PracticeSyncOperation(id: id, recordType: Self.recordType, payloadJSON: String(decoding: bytes, as: UTF8.self))
        return PracticeSyncStoredOperation(operation: operation, address: binding.address(for: id), isBaseline: false)
    }

    static func decode(_ entry: PracticeSyncStoredOperation, zone: TimeZone) throws -> Self {
        let operation = entry.operation
        guard operation.recordType == recordType else { throw PracticeSyncImportError.unsupportedStream(operation.recordType) }
        guard let payload = try? JSONDecoder().decode(Payload.self, from: Data(operation.payloadJSON.utf8))
        else { throw PracticeSyncImportError.unsupportedPayload }
        let change: ClientScheduleRecords.Change
        switch payload.kind {
        case .wholeDays:
            guard let first = payload.firstDate, let last = payload.lastDate,
                  (try? ClientAbsenceRecord(id: operation.id, clientID: payload.clientID, firstDate: first, lastDate: last, zone: zone)) != nil
            else { throw PracticeSyncImportError.unsupportedPayload }
            change = .addAbsence(firstDate: first, lastDate: last)
        case .partOfDay:
            guard let date = payload.civilDate, let start = payload.startMinute, let end = payload.endMinute,
                  start >= 0, start < end, end <= 1440,
                  (try? ClientAbsenceRecord(id: operation.id, clientID: payload.clientID, civilDate: date,
                                            localMinutes: start..<end, zone: zone)) != nil
            else { throw PracticeSyncImportError.unsupportedPayload }
            change = .addPartialDayAbsence(civilDate: date, localMinutes: start..<end)
        case .withdraw:
            guard let target = payload.absenceID, target != operation.id else { throw PracticeSyncImportError.unsupportedPayload }
            change = .withdrawAbsence(target)
        }
        guard let wire = Self(clientID: payload.clientID, change: change) else { throw PracticeSyncImportError.unsupportedPayload }
        return wire
    }
}
