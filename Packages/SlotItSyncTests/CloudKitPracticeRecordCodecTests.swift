import CloudKit
import Foundation
@testable import SlotItStore
@testable import SlotItSync
import Testing

@Suite struct CloudKitPracticeRecordCodecTests {
    private let account = PracticeSyncAccount(containerIdentifier: "iCloud.dev.slotit.Test", environment: .development,
                                              userRecordName: "FakeAppleID")
    private let practiceID = UUID()

    @Test func businessPayloadExistsOnlyInAnEncryptedField() throws {
        let operation = PracticeSyncOperation(id: UUID(), recordType: "clientProfile",
                                              payloadJSON: #"{"name":"Taylor Example","future":1.234567890123456789}"#)
        let binding = try binding(number: 1, operations: [operation])
        let entry = PracticeSyncStoredOperation(operation: operation, address: binding.address(for: operation.id),
                                                isBaseline: true)
        let record = try CloudKitPracticeRecordCodec.operationRecord(entry)
        #expect(Set(record.encryptedValues.allKeys()) == ["encryptedOperation"])
        #expect(Set(record.allKeys()).subtracting(record.encryptedValues.allKeys()) == ["transportGeneration", "isBaseline"])
        #expect(record["encryptedOperation"] == nil)
        #expect(try CloudKitPracticeRecordCodec.readEntry(record, for: binding) == .operation(entry))

        record["name"] = "Taylor Example" as NSString
        #expect(throws: PracticeSyncError.invalidBaseline) {
            try CloudKitPracticeRecordCodec.readEntry(record, for: binding)
        }
    }

    @Test func recordIDsKeepTheOriginalOwnerAndZoneAcrossGenerationChanges() throws {
        let operation = PracticeSyncOperation(id: UUID(), recordType: "appointment", payloadJSON: "{}")
        let original = try binding(number: 1, operations: [operation])
        let next = try binding(number: 2, operations: [operation])
        let entry = PracticeSyncStoredOperation(operation: operation, address: original.address(for: operation.id), isBaseline: true)
        let record = try CloudKitPracticeRecordCodec.operationRecord(entry)
        let nextRecordID = CloudKitPracticeRecordCodec.recordID(next.address(for: operation.id))
        #expect(record.recordID.recordName == nextRecordID.recordName)
        #expect(record.recordID.zoneID.ownerName == account.userRecordName)
        #expect(record.recordID.zoneID != nextRecordID.zoneID)
        #expect(throws: PracticeSyncError.invalidBaseline) {
            try CloudKitPracticeRecordCodec.readEntry(record, for: next)
        }
    }

    @Test func generationManifestIsEncryptedAndCheckedAgainstTheExactBinding() throws {
        let first = try binding(number: 1, operations: [])
        let next = try binding(number: 2, operations: [])
        let manifest = PracticeSyncManifest(binding: first)
        let record = try CloudKitPracticeRecordCodec.manifestRecord(manifest)
        #expect(Set(record.encryptedValues.allKeys()) == ["encryptedGeneration"])
        #expect(record["encryptedGeneration"] == nil)
        #expect(try CloudKitPracticeRecordCodec.readEntry(record, for: first) == .manifest(manifest))
        #expect(throws: PracticeSyncError.invalidBaseline) {
            try CloudKitPracticeRecordCodec.readEntry(record, for: next)
        }
    }

    @Test func receivedCurrentOwnerAliasKeepsTheExactOriginalAddress() throws {
        let operation = PracticeSyncOperation(id: UUID(), recordType: "appointment", payloadJSON: "{}")
        let original = try binding(number: 1, operations: [operation])
        let next = try binding(number: 2, operations: [operation])
        let entry = PracticeSyncStoredOperation(operation: operation, address: original.address(for: operation.id),
                                                isBaseline: true)
        let outgoing = try CloudKitPracticeRecordCodec.operationRecord(entry)
        let expected = outgoing.recordID
        func received(owner: String, zoneName: String) -> CKRecord {
            let zone = CKRecordZone.ID(zoneName: zoneName, ownerName: owner)
            let incoming = CKRecord(recordType: outgoing.recordType, recordID: CKRecord.ID(recordName: expected.recordName, zoneID: zone))
            incoming.encryptedValues["encryptedOperation"] = outgoing.encryptedValues["encryptedOperation"]
            incoming["transportGeneration"] = outgoing["transportGeneration"]
            incoming["isBaseline"] = outgoing["isBaseline"]
            return incoming
        }

        let aliased = received(owner: CKCurrentUserDefaultName, zoneName: expected.zoneID.zoneName)
        #expect(try CloudKitPracticeRecordCodec.readEntry(aliased, for: original) == .operation(entry))
        #expect(CloudKitPracticeRecordCodec.recordID(entry.address) == expected)
        #expect(throws: PracticeSyncError.invalidBaseline) {
            try CloudKitPracticeRecordCodec.readEntry(aliased, for: next)
        }
        let differentOwner = received(owner: "DifferentFakeOwner", zoneName: expected.zoneID.zoneName)
        #expect(throws: PracticeSyncError.invalidBaseline) {
            try CloudKitPracticeRecordCodec.readEntry(differentOwner, for: original)
        }
    }

    private func binding(number: Int, operations: [PracticeSyncOperation]) throws -> PracticeSyncBinding {
        let baseline = try PracticeSyncBaseline(operations: operations)
        let generation = PracticeSyncGeneration(number: number, zone: PracticeSyncZoneID(ownerName: account.userRecordName),
                                                baseline: baseline)
        return PracticeSyncBinding(account: account, practiceID: practiceID, generation: generation)
    }
}
