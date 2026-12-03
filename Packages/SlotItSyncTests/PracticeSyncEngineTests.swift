import CloudKit
import Foundation
@testable import SlotItStore
@testable import SlotItSync
import Testing

@Suite struct PracticeSyncEngineTests {
    private let account = PracticeSyncAccount(containerIdentifier: "iCloud.dev.slotit.Test", environment: .development,
                                              userRecordName: "FakeOwner")
    private let practiceID = UUID()

    @Test func ordinaryBatchCannotCarryAnOldAddressIntoTheReplacementZone() throws {
        let original = try binding(number: 1, account: account)
        let replacement = try binding(number: 2, account: account)
        let operation = PracticeSyncOperation(id: UUID(), recordType: "visit-v1", payloadJSON: "{}")
        let originalEntry = entry(operation, for: original)

        let pending = try PracticeSyncEngineRecords.pending([originalEntry], for: original)
        let expectedID = CloudKitPracticeRecordCodec.recordID(originalEntry.address)
        #expect(pending == [expectedID: originalEntry])
        #expect(throws: PracticeSyncError.invalidBaseline) {
            try PracticeSyncEngineRecords.pending([originalEntry], for: replacement)
        }
        #expect(throws: PracticeSyncError.invalidBaseline) {
            let marker = PracticeSyncStoredOperation(operation: operation, address: originalEntry.address, isBaseline: true)
            return try PracticeSyncEngineRecords.pending([marker], for: original)
        }
        #expect(throws: PracticeSyncError.operationIdentityCollision) {
            try PracticeSyncEngineRecords.pending([originalEntry, originalEntry], for: original)
        }
    }

    @Test func ordinaryBatchRequiresTheVerifiedAccountEvenWhenTheZoneNameIsIdentical() throws {
        let original = try binding(number: 1, account: account)
        let anotherAccount = PracticeSyncAccount(containerIdentifier: account.containerIdentifier, environment: .production,
                                                  userRecordName: account.userRecordName)
        let anotherBinding = PracticeSyncBinding(account: anotherAccount, practiceID: practiceID, generation: original.generation)
        let operation = PracticeSyncOperation(id: UUID(), recordType: "visit-v1", payloadJSON: "{}")
        let originalEntry = entry(operation, for: original)
        let anotherEntry = entry(operation, for: anotherBinding)
        #expect(CloudKitPracticeRecordCodec.recordID(originalEntry.address) == CloudKitPracticeRecordCodec.recordID(anotherEntry.address))
        #expect(throws: PracticeSyncError.invalidBaseline) {
            try PracticeSyncEngineRecords.pending([anotherEntry], for: original)
        }
    }

    @Test func acknowledgmentsCheckTheOriginalAddressAndExactImmutableBytes() throws {
        let original = try binding(number: 1, account: account)
        let replacement = try binding(number: 2, account: account)
        let id = UUID()
        let operation = PracticeSyncOperation(id: id, recordType: "visit-v1", payloadJSON: #"{"future":1.0}"#)
        let local = entry(operation, for: original)
        let changed = PracticeSyncOperation(id: id, recordType: "visit-v1", payloadJSON: #"{"future":1}"#)
        let inBaseline = PracticeSyncStoredOperation(operation: operation, address: local.address, isBaseline: true)
        #expect(try PracticeSyncEngineRecords.receiptMatches(local, inBaseline))
        #expect(try !PracticeSyncEngineRecords.receiptMatches(local, entry(changed, for: original)))
        #expect(throws: PracticeSyncError.invalidBaseline) {
            try PracticeSyncEngineRecords.receiptMatches(local, entry(operation, for: replacement))
        }
    }

    private func binding(number: Int, account: PracticeSyncAccount) throws -> PracticeSyncBinding {
        let baseline = try PracticeSyncBaseline(operations: [])
        let generation = PracticeSyncGeneration(number: number, zone: PracticeSyncZoneID(ownerName: account.userRecordName),
                                                baseline: baseline)
        return PracticeSyncBinding(account: account, practiceID: practiceID, generation: generation)
    }

    private func entry(_ operation: PracticeSyncOperation, for binding: PracticeSyncBinding) -> PracticeSyncStoredOperation {
        PracticeSyncStoredOperation(operation: operation, address: binding.address(for: operation.id), isBaseline: false)
    }
}
