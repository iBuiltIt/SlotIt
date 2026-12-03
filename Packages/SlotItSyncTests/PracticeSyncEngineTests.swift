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

    @Test func fetchScopeKeepsOneMatchingZoneAndHonorsAliasExclusions() throws {
        let local = try binding(number: 1, account: account)
        let replacement = try binding(number: 2, account: account)
        let data = CloudKitPracticeRecordCodec.zoneID(local.generation.zone)
        let control = CloudKitPracticeRecordCodec.headID(for: account).zoneID
        let alias = CKRecordZone.ID(zoneName: data.zoneName, ownerName: CKCurrentUserDefaultName)
        let controlAlias = CKRecordZone.ID(zoneName: control.zoneName, ownerName: CKCurrentUserDefaultName)
        let foreign = CKRecordZone.ID(zoneName: data.zoneName, ownerName: "DifferentFakeOwner")
        let otherGeneration = CloudKitPracticeRecordCodec.zoneID(replacement.generation.zone)

        #expect(PracticeSyncEngineScope.fetchZones(in: .all, allowed: [control, data]) == [controlAlias, alias])
        #expect(PracticeSyncEngineScope.fetchZones(in: .zoneIDs([alias, data, foreign, otherGeneration]),
                                                   allowed: [control, data]) == [alias])
        #expect(PracticeSyncEngineScope.fetchZones(in: .zoneIDs([data, alias]), allowed: [control, data]) == [data])
        #expect(PracticeSyncEngineScope.fetchZones(in: .zoneIDs([foreign, otherGeneration]), allowed: [control, data]).isEmpty)
        #expect(PracticeSyncEngineScope.fetchZones(in: .allExcluding([alias]), allowed: [control, data]) == [controlAlias])
    }

    @Test func aNoOpOrControlOnlyFetchCannotAdvanceTheVerifiedFetchTime() throws {
        let local = try binding(number: 1, account: account)
        let replacement = try binding(number: 2, account: account)
        let data = CloudKitPracticeRecordCodec.zoneID(local.generation.zone)
        let control = CloudKitPracticeRecordCodec.headID(for: account).zoneID
        let other = CloudKitPracticeRecordCodec.zoneID(replacement.generation.zone)
        let alias = CKRecordZone.ID(zoneName: data.zoneName, ownerName: CKCurrentUserDefaultName)
        let foreign = CKRecordZone.ID(zoneName: data.zoneName, ownerName: "DifferentFakeOwner")
        let date = Date(timeIntervalSince1970: 17)

        for incomplete in [nil, control, other, foreign] {
            #expect(PracticeSyncEngineScope.completedFetchDate(for: data, completed: incomplete, at: date) == nil)
        }
        #expect(PracticeSyncEngineScope.completedFetchDate(for: data, completed: data, at: date) == date)
        #expect(PracticeSyncEngineScope.completedFetchDate(for: data, completed: alias, at: date) == date)
    }

    @Test func outboundAliasesSelectOneCanonicalSaveAndNeverRetargetForeignWork() throws {
        let local = try binding(number: 1, account: account)
        let replacement = try binding(number: 2, account: account)
        let operationID = UUID()
        let address = local.address(for: operationID)
        let canonical = CloudKitPracticeRecordCodec.recordID(address)
        let zone = canonical.zoneID
        let alias = CKRecordZone.ID(zoneName: zone.zoneName, ownerName: CKCurrentUserDefaultName)
        let queuedAlias = CKRecord.ID(recordName: canonical.recordName, zoneID: alias)
        let unknownAlias = CKRecord.ID(recordName: UUID().uuidString, zoneID: alias)
        let retired = CloudKitPracticeRecordCodec.recordID(replacement.address(for: operationID))
        let foreign = CKRecord.ID(recordName: canonical.recordName,
                                  zoneID: CKRecordZone.ID(zoneName: zone.zoneName, ownerName: "DifferentFakeOwner"))
        let tracked: [CKSyncEngine.PendingRecordZoneChange] = [
            .saveRecord(queuedAlias), .saveRecord(canonical), .saveRecord(unknownAlias), .deleteRecord(queuedAlias),
            .saveRecord(retired), .saveRecord(foreign),
        ]
        let selected = PracticeSyncEngineScope.selectSaves(tracked, in: .zoneIDs([alias]), boundZone: zone, pending: [canonical])
        #expect(selected.ids == [canonical])
        #expect(selected.stale == [.saveRecord(unknownAlias), .deleteRecord(queuedAlias)])
        #expect(PracticeSyncEngineScope.sendZone(for: zone, tracking: tracked) == alias)
        #expect(PracticeSyncEngineScope.sendZone(for: zone, tracking: [.saveRecord(canonical)]) == zone)
        #expect(PracticeSyncEngineScope.selectSaves(tracked, in: .recordIDs([queuedAlias]),
                                                   boundZone: zone, pending: [canonical]).ids == [canonical])
        #expect(PracticeSyncEngineScope.selectSaves(tracked, in: .allExcluding([alias]),
                                                   boundZone: zone, pending: [canonical]).ids.isEmpty)
        #expect(PracticeSyncEngineScope.canonicalRecordID(foreign, in: zone) == nil)
        #expect(PracticeSyncEngineScope.canonicalRecordID(retired, in: zone) == nil)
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
