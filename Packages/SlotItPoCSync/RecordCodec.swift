import CloudKit
import Foundation
import SlotItPoCDomain

public struct DecodedRecord: Equatable, Sendable {
    public var record: SyncRecord
    public var rawPayload: String?
}

public enum RecordCodec {
    private static let protectedPayload = "encryptedOperation"
    private static let versionKey = "payloadFormatVersion"

    public static func appointmentRecord(
        _ op: AppointmentOp,
        zoneID: CKRecordZone.ID,
        systemFields: Data?,
        rawPayload: String? = nil
    ) -> CKRecord {
        protectedRecord(op, id: op.opId, type: "AppointmentOp", zoneID: zoneID, systemFields: systemFields,
                        rawPayload: rawPayload, legacyKeys: ["appointmentId", "kind", "idempotencyKey", "predecessorOpIds",
                            "civilDate", "minutesFromMidnight", "timeZoneIdentifier", "durationMinutes", "clientLabel",
                            "resolvesOpIds", "note", "patternId", "clientId", "authoredGeneration", "payloadJSON"])
    }

    public static func ledgerRecord(
        _ op: LedgerOp,
        zoneID: CKRecordZone.ID,
        systemFields: Data?,
        rawPayload: String? = nil
    ) -> CKRecord {
        protectedRecord(op, id: op.opId, type: "LedgerOp", zoneID: zoneID, systemFields: systemFields,
                        rawPayload: rawPayload, legacyKeys: ["idempotencyKey", "appointmentId", "reason", "units",
                            "correctsOpId", "resolvesOpIds", "chosenOpId", "authoredGeneration", "payloadJSON"])
    }

    private static func protectedRecord<Op: Codable & Equatable>(
        _ op: Op, id: UUID, type: String, zoneID: CKRecordZone.ID, systemFields: Data?,
        rawPayload: String?, legacyKeys: [String]
    ) -> CKRecord {
        let record = record(systemFieldData: systemFields, type: type, name: id.uuidString, zoneID: zoneID)
        // A changed-key save of a previously plaintext record must explicitly clear its old columns.
        if systemFields != nil { for key in legacyKeys { record[key] = nil } }
        record[versionKey] = NSNumber(value: 2)
        if let rawPayload, (try? JSONDecoder().decode(Op.self, from: Data(rawPayload.utf8))) == op {
            record.encryptedValues[protectedPayload] = rawPayload as CKRecordValue
        } else if let data = try? JSONEncoder().encode(op) {
            record.encryptedValues[protectedPayload] = String(decoding: data, as: UTF8.self) as CKRecordValue
        }
        return record
    }

    public static func generationRecord(
        generation: Int,
        contentHash: String,
        opCount: Int,
        zoneID: CKRecordZone.ID,
        systemFields: Data?
    ) -> CKRecord {
        let record = record(
            systemFieldData: systemFields,
            type: "PracticeGeneration",
            name: PoCConstants.generationRecordName,
            zoneID: zoneID
        )
        set(record, "generation", generation)
        set(record, "contentHash", contentHash)
        set(record, "opCount", opCount)
        return record
    }

    public static func decode(_ record: CKRecord) -> DecodedRecord? {
        if record[versionKey] != nil || record.allKeys().contains(protectedPayload) {
            guard intValue(record, versionKey) == 2, record.encryptedValues.allKeys().contains(protectedPayload),
                  let raw = record.encryptedValues[protectedPayload] as? String,
                  let id = UUID(uuidString: record.recordID.recordName) else { return nil }
            let data = Data(raw.utf8)
            switch record.recordType {
            case "AppointmentOp":
                guard let op = try? JSONDecoder().decode(AppointmentOp.self, from: data), op.opId == id else { return nil }
                return DecodedRecord(record: .appointment(op), rawPayload: raw)
            case "LedgerOp":
                guard let op = try? JSONDecoder().decode(LedgerOp.self, from: data), op.opId == id else { return nil }
                return DecodedRecord(record: .ledger(op), rawPayload: raw)
            default: return nil
            }
        }
        switch record.recordType {
        case "AppointmentOp":
            guard let op = appointmentOp(from: record), op.opId == UUID(uuidString: record.recordID.recordName) else { return nil }
            var raw = record["payloadJSON"] as? String
            // Older fake records could keep the note only in its own column. Insert
            // that member without re-encoding unknown numbers or changing their bytes.
            if let text = raw, let note = op.note {
                guard let old = try? JSONDecoder().decode(LegacyNote.self, from: Data(text.utf8)) else { return nil }
                if old.value != note {
                    guard !old.hasKey, let opening = text.firstIndex(of: "{"),
                          let encoded = try? JSONEncoder().encode(note) else { return nil }
                    let body = text.index(after: opening)
                    raw = String(text[..<body]) + "\"note\":" + String(decoding: encoded, as: UTF8.self) + "," + text[body...]
                }
            }
            return DecodedRecord(record: .appointment(op), rawPayload: raw)
        case "LedgerOp":
            guard let op = ledgerOp(from: record), op.opId == UUID(uuidString: record.recordID.recordName) else { return nil }
            return DecodedRecord(record: .ledger(op), rawPayload: record["payloadJSON"] as? String)
        case "PracticeGeneration":
            guard let generation = intValue(record, "generation"),
                  let hash = record["contentHash"] as? String,
                  let opCount = intValue(record, "opCount")
            else { return nil }
            return DecodedRecord(record: .generation(generation: generation, contentHash: hash, opCount: opCount), rawPayload: nil)
        default:
            return nil
        }
    }

    public static func systemFieldData(_ record: CKRecord) -> Data {
        let archiver = NSKeyedArchiver(requiringSecureCoding: true)
        record.encodeSystemFields(with: archiver)
        archiver.finishEncoding()
        return archiver.encodedData
    }

    public static func cloudKitKeychainReset(_ userInfo: [String: Any]) -> Bool {
        if let value = userInfo[CKErrorUserDidResetEncryptedDataKey] as? Bool { return value }
        if let value = userInfo[CKErrorUserDidResetEncryptedDataKey] as? NSNumber { return value.boolValue }
        return false
    }

    private struct LegacyNote: Decodable {
        private enum Key: String, CodingKey { case note }
        let hasKey: Bool
        let value: String?

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: Key.self)
            hasKey = fields.contains(.note)
            value = try fields.decodeIfPresent(String.self, forKey: .note)
        }
    }

    private static func appointmentOp(from record: CKRecord) -> AppointmentOp? {
        if let raw = record["payloadJSON"] as? String,
           let data = raw.data(using: .utf8),
           var op = try? JSONDecoder().decode(AppointmentOp.self, from: data) {
            if op.note == nil { op.note = record["note"] as? String }
            return op
        }
        guard let appointmentId = uuid(record, "appointmentId"),
              let kindRaw = record["kind"] as? String,
              let kind = AppointmentOpKind(rawValue: kindRaw),
              let key = record["idempotencyKey"] as? String,
              let name = UUID(uuidString: record.recordID.recordName)
        else { return nil }
        return AppointmentOp(
            opId: name,
            appointmentId: appointmentId,
            kind: kind,
            idempotencyKey: key,
            predecessorOpIds: ids(record, "predecessorOpIds"),
            civilDate: (record["civilDate"] as? String).flatMap(CivilDate.init(iso:)),
            minutesFromMidnight: intValue(record, "minutesFromMidnight"),
            timeZoneIdentifier: record["timeZoneIdentifier"] as? String,
            durationMinutes: intValue(record, "durationMinutes"),
            patternId: uuid(record, "patternId"),
            clientId: uuid(record, "clientId"),
            resolvesOpIds: ids(record, "resolvesOpIds"),
            clientLabel: record["clientLabel"] as? String,
            note: record["note"] as? String,
            authoredGeneration: intValue(record, "authoredGeneration")
        )
    }

    private static func ledgerOp(from record: CKRecord) -> LedgerOp? {
        if let raw = record["payloadJSON"] as? String,
           let data = raw.data(using: .utf8),
           let op = try? JSONDecoder().decode(LedgerOp.self, from: data) {
            return op
        }
        guard let appointmentId = uuid(record, "appointmentId"),
              let reasonRaw = record["reason"] as? String,
              let reason = LedgerReason(rawValue: reasonRaw),
              let key = record["idempotencyKey"] as? String,
              let units = intValue(record, "units"),
              let name = UUID(uuidString: record.recordID.recordName)
        else { return nil }
        return LedgerOp(
            opId: name,
            idempotencyKey: key,
            appointmentId: appointmentId,
            reason: reason,
            units: units,
            correctsOpId: uuid(record, "correctsOpId"),
            resolvesOpIds: ids(record, "resolvesOpIds"),
            chosenOpId: uuid(record, "chosenOpId"),
            authoredGeneration: intValue(record, "authoredGeneration")
        )
    }

    private static func record(systemFieldData data: Data?, type: String, name: String, zoneID: CKRecordZone.ID) -> CKRecord {
        if let data, let unarchiver = try? NSKeyedUnarchiver(forReadingFrom: data) {
            unarchiver.requiresSecureCoding = true
            defer { unarchiver.finishDecoding() }
            if let restored = CKRecord(coder: unarchiver), restored.recordType == type,
               restored.recordID == CKRecord.ID(recordName: name, zoneID: zoneID) { return restored }
        }
        return CKRecord(recordType: type, recordID: CKRecord.ID(recordName: name, zoneID: zoneID))
    }

    private static func set(_ record: CKRecord, _ key: String, _ value: String?) {
        if let value { record[key] = value as CKRecordValue }
    }

    private static func set(_ record: CKRecord, _ key: String, _ value: Int?) {
        if let value { record[key] = NSNumber(value: value) }
    }

    private static func ids(_ record: CKRecord, _ key: String) -> [UUID] {
        guard let text = record[key] as? String else { return [] }
        return text.split(separator: ",").compactMap { UUID(uuidString: String($0)) }
    }

    private static func uuid(_ record: CKRecord, _ key: String) -> UUID? {
        (record[key] as? String).flatMap(UUID.init(uuidString:))
    }

    private static func intValue(_ record: CKRecord, _ key: String) -> Int? {
        guard let number = record[key] as? NSNumber, number == NSNumber(value: number.intValue) else { return nil }
        return number.intValue
    }
}
