import CloudKit
import Foundation
import SlotItStore

enum CloudKitPracticeRecordCodec {
    private enum Wire {
        static let head = "PracticeHead"
        static let headJSON = "encryptedHead"
        static let manifest = "PracticeGeneration"
        static let manifestJSON = "encryptedGeneration"
        static let operation = "PracticeOperation"
        static let operationJSON = "encryptedOperation"
        static let generation = "transportGeneration"
        static let baseline = "isBaseline"
    }

    enum Entry: Equatable {
        case manifest(PracticeSyncManifest)
        case operation(PracticeSyncStoredOperation)
    }

    static func headID(for account: PracticeSyncAccount) -> CKRecord.ID {
        CKRecord.ID(recordName: Wire.head,
                    zoneID: CKRecordZone.ID(zoneName: "SlotIt-Control", ownerName: account.userRecordName))
    }

    static func zoneID(_ zone: PracticeSyncZoneID) -> CKRecordZone.ID {
        CKRecordZone.ID(zoneName: zone.zoneName, ownerName: zone.ownerName)
    }

    static func recordID(_ address: PracticeSyncRecordAddress) -> CKRecord.ID {
        CKRecord.ID(recordName: address.recordName, zoneID: zoneID(address.zone))
    }

    static func headRecord(_ head: PracticeSyncHead, updating existing: CKRecord?) throws -> CKRecord {
        let record = existing ?? CKRecord(recordType: Wire.head, recordID: headID(for: head.account))
        record.encryptedValues[Wire.headJSON] = try JSONEncoder().encode(head) as NSData
        return record
    }

    static func readHead(_ record: CKRecord, for account: PracticeSyncAccount) throws -> PracticeSyncHeadRevision {
        guard record.recordType == Wire.head, record.recordID == headID(for: account),
              let tag = record.recordChangeTag, let data = sealedValue(Wire.headJSON, from: record),
              let head = try? JSONDecoder().decode(PracticeSyncHead.self, from: data)
        else { throw PracticeSyncError.invalidHead }
        let revision = PracticeSyncHeadRevision(head: head, changeTag: tag)
        try revision.verify(for: account)
        return revision
    }

    static func manifestRecord(_ manifest: PracticeSyncManifest) throws -> CKRecord {
        let zone = zoneID(manifest.binding.generation.zone)
        let record = CKRecord(recordType: Wire.manifest, recordID: CKRecord.ID(recordName: Wire.manifest, zoneID: zone))
        record.encryptedValues[Wire.manifestJSON] = try JSONEncoder().encode(manifest) as NSData
        return record
    }

    static func operationRecord(_ entry: PracticeSyncStoredOperation) throws -> CKRecord {
        let record = CKRecord(recordType: Wire.operation, recordID: recordID(entry.address))
        record.encryptedValues[Wire.operationJSON] = try JSONEncoder().encode(entry.operation) as NSData
        record[Wire.generation] = entry.address.generation as NSNumber
        record[Wire.baseline] = entry.isBaseline as NSNumber
        return record
    }

    static func readEntry(_ record: CKRecord, for binding: PracticeSyncBinding) throws -> Entry {
        guard record.recordID.zoneID == zoneID(binding.generation.zone) else { throw PracticeSyncError.invalidBaseline }
        switch record.recordType {
        case Wire.manifest:
            guard record.recordID.recordName == Wire.manifest,
                  let data = sealedValue(Wire.manifestJSON, from: record),
                  let manifest = try? JSONDecoder().decode(PracticeSyncManifest.self, from: data),
                  manifest.binding == binding else { throw PracticeSyncError.invalidBaseline }
            return .manifest(manifest)
        case Wire.operation:
            let metadata: Set = [Wire.generation, Wire.baseline]
            guard let data = sealedValue(Wire.operationJSON, from: record, metadata: metadata),
                  let operation = try? JSONDecoder().decode(PracticeSyncOperation.self, from: data),
                  record[Wire.generation] as? NSNumber == NSNumber(value: binding.generation.number),
                  let flag = record[Wire.baseline] as? NSNumber, flag == 0 || flag == 1
            else { throw PracticeSyncError.invalidBaseline }
            let address = binding.address(for: operation.id)
            guard record.recordID == recordID(address) else { throw PracticeSyncError.invalidBaseline }
            return .operation(PracticeSyncStoredOperation(operation: operation, address: address, isBaseline: flag.boolValue))
        default:
            throw PracticeSyncError.invalidBaseline
        }
    }

    private static func sealedValue(_ field: String, from record: CKRecord, metadata: Set<String> = []) -> Data? {
        let encrypted = Set(record.encryptedValues.allKeys())
        guard encrypted == [field], Set(record.allKeys()).subtracting(encrypted) == metadata else { return nil }
        return record.encryptedValues[field] as? Data
    }
}
