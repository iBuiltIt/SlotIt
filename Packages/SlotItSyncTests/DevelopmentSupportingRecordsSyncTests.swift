import Foundation
import SlotItDomain
@testable import SlotItStore
@testable import SlotItSync
import Testing

@MainActor
struct DevelopmentSupportingRecordsSyncTests {
    @Test(arguments: [false, true])
    func datedAbsencesAndBlackoutExchangeInEitherOrderAndRoundTrip(reverseFetch: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let full = try fixture.first.store.saveClientAbsence(clientID: fixture.clientID,
            firstDate: "2026-12-08", lastDate: "2026-12-09")
        let partial = try fixture.first.store.saveClientAbsence(clientID: fixture.clientID,
            civilDate: "2026-12-10", localMinutes: 600..<670)
        let blackout = try fixture.second.store.saveTrainerBlock(civilDate: "2026-12-11", localMinutes: 720..<810)
        let pendingFirst = try await fixture.pending(fixture.first)
        let pendingSecond = try await fixture.pending(fixture.second)
        #expect(Set(pendingFirst.map(\.operation.id)) == [full.id, partial.id])
        #expect(pendingFirst.allSatisfy { $0.operation.recordType == PracticeClientAbsenceSyncWire.recordType })
        #expect(pendingSecond.map(\.operation.id) == [blackout.id])
        #expect(pendingSecond.map(\.operation.recordType) == [PracticeBlackoutSyncWire.recordType])

        let savedAbsences = try fixture.restoreLocal(from: fixture.first.store)
        let savedBlackout = try fixture.restoreLocal(from: fixture.second.store)
        #expect(try savedAbsences.clientAbsences(for: fixture.clientID) == [full, partial])
        #expect(try savedBlackout.trainerBlocks() == [blackout])

        #expect(try await fixture.upload(fixture.first) == pendingFirst)
        #expect(try await fixture.upload(fixture.second) == pendingSecond)
        let ids = reverseFetch ? [partial.id, full.id] : [full.id, partial.id]
        try await fixture.fetch(ids, on: fixture.second)
        try await fixture.fetch([blackout.id], on: fixture.first)
        for peer in [fixture.first, fixture.second] {
            #expect(try peer.store.clientAbsences(for: fixture.clientID) == [full, partial])
            #expect(try peer.store.trainerBlocks() == [blackout])
            try fixture.checkRetained(pendingFirst + pendingSecond, on: peer)
        }
        try await fixture.checkCaughtUp()

        let recovered = try await fixture.restore(from: fixture.first.store)
        try recovered.second.store.withdrawClientAbsence(id: partial.id)
        try recovered.first.store.withdrawTrainerBlock(id: blackout.id)
        let absenceWithdrawal = try await recovered.upload(recovered.second)
        let blackoutWithdrawal = try await recovered.upload(recovered.first)
        #expect(absenceWithdrawal.map(\.operation.recordType) == [PracticeClientAbsenceSyncWire.recordType])
        #expect(blackoutWithdrawal.map(\.operation.recordType) == [PracticeBlackoutSyncWire.recordType])
        try await recovered.fetch(absenceWithdrawal.map(\.operation.id), on: recovered.first)
        try await recovered.fetch(blackoutWithdrawal.map(\.operation.id), on: recovered.second)
        for peer in [recovered.first, recovered.second] {
            #expect(try peer.store.clientAbsences(for: fixture.clientID) == [full])
            #expect(try peer.store.trainerBlocks().isEmpty)
        }
        try await recovered.checkCaughtUp()
    }

    @Test func groupCreateEditUndoAndRedoSendRevisionsWithStableRoster() async throws {
        let fixture = try await DevelopmentProfileCloudFixture(maximumPeople: 2)
        let first = fixture.first
        let second = fixture.second
        let roster = [fixture.clientID, fixture.recipientID]
        let initialDefaults = GroupDefaults(duration: 60, name: "Fake Pair")
        let editedDefaults = GroupDefaults(duration: 60, name: "Evening Pair")
        let group = try first.store.createClientGroup(memberIDs: roster, defaults: initialDefaults)
        let root = try await fixture.upload(first)
        #expect(root.map(\.operation.id) == [group.revisionID])
        try await fixture.fetch([group.revisionID], on: second)
        #expect(try second.store.clientGroups() == [group])

        var edit: GroupEditReceipt?
        let edited = try second.store.updateGroupDefaults(groupID: group.id, expectedRevisionID: group.revisionID,
            defaults: editedDefaults, recording: { edit = $0 })
        let receipt = try #require(edit)
        let pendingWork = try fixture.restoreLocal(from: second.store)
        #expect(try pendingWork.clientGroups() == [edited])
        let change = try await fixture.upload(second)
        #expect(change.map(\.operation.id) == [edited.revisionID])
        try await fixture.fetch([edited.revisionID], on: first)

        let undo = try first.store.restoreGroupEdit(receipt.before, ifCurrent: receipt.after)
        let inverse = try await fixture.upload(first)
        #expect(inverse.map(\.operation.id) == [undo.group.revisionID])
        try await fixture.fetch([undo.group.revisionID], on: second)
        #expect(try second.store.clientGroups().map(\.defaults) == [initialDefaults])

        let redo = try first.store.restoreGroupEdit(receipt.after, ifCurrent: undo.revision)
        let reapplied = try await fixture.upload(first)
        #expect(reapplied.map(\.operation.id) == [redo.group.revisionID])
        try await fixture.fetch([redo.group.revisionID], on: second)
        #expect(try second.store.clientGroups().map(\.defaults) == [editedDefaults])
        #expect((root + change + inverse + reapplied).allSatisfy { $0.operation.recordType == PracticeGroupSync.recordType })
        try await fixture.checkCaughtUp()

        let recovered = try await fixture.restore(from: second.store)
        let stored = try #require(try recovered.second.store.clientGroups().first)
        #expect(stored == redo.group)
        let owner = try recovered.second.store.transferGroupOwnership(groupID: stored.id, expectedRevisionID: stored.revisionID,
            to: fixture.recipientID)
        let transfer = try await recovered.upload(recovered.second)
        #expect(transfer.map(\.operation.id) == [owner.revisionID])
        try await recovered.fetch([owner.revisionID], on: recovered.first)
        #expect(try recovered.first.store.clientGroups() == [owner])
        #expect(owner.members.map(\.id) == roster)
        try await recovered.checkCaughtUp()
    }
}
