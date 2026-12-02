import CryptoKit
import Foundation
import SlotItPoCDomain

public enum SnapshotIntegrityError: Error, Equatable {
    case unsupported, damaged, identityCollision
}

extension SnapshotEnvelope {
    // payloadJSON is the immutable wire field itself. Keeping its original
    // bytes also covers unknown keys and numbers outside Foundation's precision.
    private struct Record: Codable {
        let id: String
        let recordType: String
        let payloadJSON: String
    }

    private enum Keys: String, CodingKey {
        case format, formatVersion, appSchemaVersion, exportedAt, zoneName, generation, opCount, records, contentHash
    }

    public var opCount: Int { appointmentOps.count + ledgerOps.count }

    public static func payload<T: Encodable>(_ value: T) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(value), as: UTF8.self)
    }

    static func wirePayload<T: Codable & Equatable>(_ value: T, raw: String?) throws -> String {
        guard let raw else { return try payload(value) }
        guard try JSONDecoder().decode(T.self, from: Data(raw.utf8)) == value else { throw SnapshotIntegrityError.damaged }
        return raw
    }

    private static func records(appointments: [AppointmentOp], ledger: [LedgerOp], rawPayloads: [UUID: String]) throws -> [Record] {
        func record<T: Codable & Equatable>(_ op: T, id: UUID, type: String) throws -> Record {
            let raw = try wirePayload(op, raw: rawPayloads[id])
            return Record(id: id.uuidString.lowercased(), recordType: type, payloadJSON: raw)
        }
        let ids = Set(appointments.map(\.opId) + ledger.map(\.opId))
        guard ids.count == appointments.count + ledger.count, rawPayloads.keys.allSatisfy(ids.contains)
        else { throw SnapshotIntegrityError.damaged }
        let a = try appointments.map { try record($0, id: $0.opId, type: "AppointmentOp") }
        let b = try ledger.map { try record($0, id: $0.opId, type: "LedgerOp") }
        return (a + b).sorted { $0.id < $1.id }
    }

    // Each envelope member is a string, including the original immutable payload
    // field. RFC 8785 fixes the member order and JSON escaping. Interior JSON is
    // never reparsed or rounded while serializing this wire string.
    private static func quoted(_ string: String) -> String {
        var text = "\""
        for scalar in string.unicodeScalars {
            switch scalar.value {
            case 0x08: text += "\\b"
            case 0x09: text += "\\t"
            case 0x0A: text += "\\n"
            case 0x0C: text += "\\f"
            case 0x0D: text += "\\r"
            case 0x22: text += "\\\""
            case 0x5C: text += "\\\\"
            case 0x00...0x1F: text += String(format: "\\u%04x", scalar.value)
            default: text.unicodeScalars.append(scalar)
            }
        }
        return text + "\""
    }

    public static func digest(appointments: [AppointmentOp], ledger: [LedgerOp], rawPayloads: [UUID: String] = [:]) throws -> String {
        let records = try records(appointments: appointments, ledger: ledger, rawPayloads: rawPayloads)
        let canonical = records.map { record in
            "{\"id\":\(quoted(record.id)),\"payloadJSON\":\(quoted(record.payloadJSON)),\"recordType\":\(quoted(record.recordType))}"
        }.joined(separator: ",")
        return SHA256.hash(data: Data(("[" + canonical + "]").utf8)).map { String(format: "%02x", $0) }.joined()
    }

    public func verified() throws {
        guard format == "slotit-snapshot", formatVersion == 2, appSchemaVersion == 2 else { throw SnapshotIntegrityError.unsupported }
        guard generation >= 0, !zoneName.isEmpty,
              try Self.digest(appointments: appointmentOps, ledger: ledgerOps, rawPayloads: rawPayloads) == contentHash
        else { throw SnapshotIntegrityError.damaged }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: Keys.self)
        guard try container.decode(Int.self, forKey: .formatVersion) == 2 else { throw SnapshotIntegrityError.unsupported }
        let records = try container.decode([Record].self, forKey: .records)
        var appointments: [AppointmentOp] = [], ledger: [LedgerOp] = [], raw: [UUID: String] = [:]
        for record in records {
            let data = Data(record.payloadJSON.utf8)
            let id: UUID
            switch record.recordType {
            case "AppointmentOp":
                let op = try JSONDecoder().decode(AppointmentOp.self, from: data)
                id = op.opId
                appointments.append(op)
            case "LedgerOp":
                let op = try JSONDecoder().decode(LedgerOp.self, from: data)
                id = op.opId
                ledger.append(op)
            default: throw SnapshotIntegrityError.unsupported
            }
            guard id.uuidString.lowercased() == record.id, raw.updateValue(record.payloadJSON, forKey: id) == nil
            else { throw SnapshotIntegrityError.damaged }
        }
        self.init(format: try container.decode(String.self, forKey: .format),
                  appSchemaVersion: try container.decode(Int.self, forKey: .appSchemaVersion),
                  exportedAt: try container.decode(Date.self, forKey: .exportedAt),
                  zoneName: try container.decode(String.self, forKey: .zoneName),
                  generation: try container.decode(Int.self, forKey: .generation),
                  appointmentOps: appointments, ledgerOps: ledger, rawPayloads: raw,
                  contentHash: try container.decode(String.self, forKey: .contentHash))
        guard try container.decode(Int.self, forKey: .opCount) == opCount else { throw SnapshotIntegrityError.damaged }
        try verified()
    }

    public func encode(to encoder: Encoder) throws {
        try verified()
        var container = encoder.container(keyedBy: Keys.self)
        try container.encode(format, forKey: .format)
        try container.encode(formatVersion, forKey: .formatVersion)
        try container.encode(appSchemaVersion, forKey: .appSchemaVersion)
        try container.encode(exportedAt, forKey: .exportedAt)
        try container.encode(zoneName, forKey: .zoneName)
        try container.encode(generation, forKey: .generation)
        try container.encode(opCount, forKey: .opCount)
        try container.encode(Self.records(appointments: appointmentOps, ledger: ledgerOps, rawPayloads: rawPayloads), forKey: .records)
        try container.encode(contentHash, forKey: .contentHash)
    }
}
