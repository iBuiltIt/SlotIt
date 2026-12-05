import CloudKit
import Foundation
@testable import SlotItStore
@testable import SlotItSync
import Testing

@Suite struct CloudKitPracticeRecordCodecTests {
    private let account = PracticeSyncAccount(containerIdentifier: "iCloud.dev.slotit.Test", environment: .development,
                                              userRecordName: "FakeAppleID")
    private let practiceID = UUID()

    @Test func customerAndDevelopmentAccountsCannotUseTheOtherDeployment() {
        let user = "SameExampleAppleAccount"
        let customer = PracticeSyncAccount(containerIdentifier: PracticeSyncDeployment.customer.containerIdentifier,
                                           environment: .production, userRecordName: user)
        let development = PracticeSyncAccount(containerIdentifier: PracticeSyncDeployment.development.containerIdentifier,
                                              environment: .development, userRecordName: user, developmentScope: UUID())
        let scopedCustomer = PracticeSyncAccount(containerIdentifier: customer.containerIdentifier, environment: .production,
                                                 userRecordName: user, developmentScope: UUID())
        let staging = PracticeSyncAccount(containerIdentifier: customer.containerIdentifier, environment: .development,
                                          userRecordName: user)
        #expect(PracticeSyncDeployment.customer.matches(customer))
        #expect(PracticeSyncDeployment.development.matches(development))
        #expect(!PracticeSyncDeployment.customer.matches(development))
        #expect(!PracticeSyncDeployment.development.matches(customer))
        #expect(!PracticeSyncDeployment.customer.matches(scopedCustomer))
        #expect(!PracticeSyncDeployment.customer.matches(staging))
    }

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

    @Test func readOnlyHeadAcceptsCurrentOwnerAliasWithTheExactEncryptedAccount() throws {
        let generation = try binding(number: 2, operations: []).generation
        let head = PracticeSyncHead(account: account, practiceID: practiceID, phase: .active(generation),
                                    highestAllocatedGeneration: generation.number, latestDisposition: .published(UUID()))
        let outgoing = try CloudKitPracticeRecordCodec.headRecord(head, updating: nil)
        let expected = outgoing.recordID
        func received(owner: String, zone: String, recordName: String = expected.recordName) -> CKRecord {
            let id = CKRecord.ID(recordName: recordName, zoneID: .init(zoneName: zone, ownerName: owner))
            let record = CKRecord(recordType: outgoing.recordType, recordID: id)
            record.encryptedValues["encryptedHead"] = outgoing.encryptedValues["encryptedHead"]
            return record
        }
        let alias = received(owner: CKCurrentUserDefaultName, zone: expected.zoneID.zoneName)
        #expect(try CloudKitPracticeRecordCodec.decodeHead(alias, for: account, allowsCurrentOwnerAlias: true) == head)
        #expect(throws: PracticeSyncError.invalidHead) { try CloudKitPracticeRecordCodec.decodeHead(alias, for: account) }
        let other = PracticeSyncAccount(containerIdentifier: account.containerIdentifier, environment: account.environment,
                                        userRecordName: "DifferentFakeOwner")
        #expect(throws: PracticeSyncError.wrongAccount) {
            try CloudKitPracticeRecordCodec.decodeHead(alias, for: other, allowsCurrentOwnerAlias: true)
        }
        for wrong in [received(owner: other.userRecordName, zone: expected.zoneID.zoneName),
                      received(owner: CKCurrentUserDefaultName, zone: "DifferentFakeZone"),
                      received(owner: CKCurrentUserDefaultName, zone: expected.zoneID.zoneName, recordName: "DifferentFakeRecord")] {
            #expect(throws: PracticeSyncError.invalidHead) {
                try CloudKitPracticeRecordCodec.decodeHead(wrong, for: account, allowsCurrentOwnerAlias: true)
            }
        }
    }

    private func binding(number: Int, operations: [PracticeSyncOperation]) throws -> PracticeSyncBinding {
        let baseline = try PracticeSyncBaseline(operations: operations)
        let generation = PracticeSyncGeneration(number: number, zone: PracticeSyncZoneID(ownerName: account.userRecordName),
                                                baseline: baseline)
        return PracticeSyncBinding(account: account, practiceID: practiceID, generation: generation)
    }
}
