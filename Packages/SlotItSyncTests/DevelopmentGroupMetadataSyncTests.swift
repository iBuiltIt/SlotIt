import Foundation
import SlotItDomain
@testable import SlotItStore
import Testing

@Suite @MainActor struct DevelopmentGroupMetadataSyncTests {
    private typealias Fixture = DevelopmentProfileCloudFixture
    private typealias Peer = Fixture.Peer

    @Test(arguments: [false, true])
    func independentGroupNameAndLengthMergeAcrossRecovery(reverseDelivery: Bool) async throws {
        let fixture = try await Fixture()
        let group = try await createGroup(in: fixture)
        let time = try AppointmentTime(civilDate: "2026-12-11", minuteOfDay: 540, zone: .gmt, duration: 60)
        let existing = try fixture.first.store.book(groupID: group.id, expectedRevisionID: group.revisionID, at: time)
        let booked = try await fixture.upload(fixture.first)
        try await fixture.fetch(booked.map(\.operation.id), on: fixture.second)
        let bookedHistory = try fixture.first.store.bookingHistory(appointmentID: existing.id)
        let left = try edit(group, on: fixture.first, defaults: .init(duration: 60, name: "Updated group"))
        let right = try edit(group, on: fixture.second, defaults: .init(duration: 90, name: group.defaults.name))
        let unsent = try fixture.restoreLocal(from: fixture.first.store)
        #expect(try unsent.prepareBackupExport().summary.pending == 1)
        #expect(try unsent.clientGroups() == [left])
        let operations = try await exchange(left, right, in: fixture, reversed: reverseDelivery)
        for entry in operations {
            let revision = try PracticeGroupSync.Revision.decode(entry, zone: .gmt)
            #expect(revision.parents == [group.revisionID])
            #expect(revision.members.map(\.clientID) == group.members.map(\.id))
            #expect(revision.metadataChoice == nil)
        }
        let expected = GroupDefaults(duration: 90, name: "Updated group")
        let restored = try await fixture.restore(from: fixture.second.store)
        for system in [fixture, restored] {
            let merged = try #require(try system.first.store.clientGroups().first)
            #expect(merged.defaults == expected && merged.ownerID == group.ownerID)
            #expect(![left.revisionID, right.revisionID].contains(merged.revisionID))
            #expect(try system.second.store.clientGroups() == [merged])
            for peer in [system.first, system.second] {
                #expect(try peer.store.reviewGroupMetadata(for: group.id) == nil)
                #expect(try peer.store.bookingHistory(appointmentID: existing.id) == bookedHistory)
            }
            let next = try edit(merged, on: system.second, defaults: .init(duration: 45, name: expected.name))
            let outbound = try await system.upload(system.second)
            #expect(outbound.map(\.operation.id) == [next.revisionID])
            let entry = try #require(outbound.first)
            #expect(try PracticeGroupSync.Revision.decode(entry, zone: .gmt).parents == [left.revisionID, right.revisionID])
            try await system.fetch([next.revisionID, next.revisionID], on: system.first)
            #expect(try system.first.store.clientGroups() == [next])
            try await checkCaughtUp(system)
        }
    }

    @Test(arguments: [false, true])
    func eitherPeerCanKeepTheOtherGroupValueAndRecoverTheSecondChoice(chooseOnSecondPeer: Bool) async throws {
        let fixture = try await Fixture()
        let group = try await createGroup(in: fixture)
        let left = try edit(group, on: fixture.first, defaults: .init(duration: 45))
        let right = try edit(group, on: fixture.second, defaults: .init(duration: 90, name: "Afternoon group"))
        _ = try await exchange(left, right, in: fixture, reversed: chooseOnSecondPeer)
        let both: Set<UUID> = [left.revisionID, right.revisionID]
        for peer in [fixture.first, fixture.second] {
            let review = try #require(try peer.store.reviewGroupMetadata(for: group.id))
            #expect(review.fields.map(\.field) == [.name, .duration])
            #expect(review.defaults == group.defaults)
            #expect(review.fields.allSatisfy { $0.observedHeads == both && Set($0.options.map(\.id)) == both })
            #expect(Set(review.fields[0].options.map(\.id)) == both)
            #expect(review.fields[0].options.first { $0.id == left.revisionID }?.value == .name(nil))
            #expect(review.fields[1].options.first { $0.id == right.revisionID }?.value == .duration(90))
        }
        let author = chooseOnSecondPeer ? fixture.second : fixture.first
        let receiver = chooseOnSecondPeer ? fixture.first : fixture.second
        let selected = chooseOnSecondPeer ? left : right
        let firstReview = try #require(try author.store.reviewGroupMetadata(for: group.id))
        let nameChoice = UUID()
        try author.store.resolveGroupMetadata(group.id, choosing: selected.revisionID,
                                             in: try #require(firstReview.fields.first), id: nameChoice)
        let partial = try #require(try author.store.reviewGroupMetadata(for: group.id))
        #expect(partial.fields.map(\.field) == [.duration])
        #expect(partial.defaults == GroupDefaults(duration: 60, name: selected.defaults.name))
        #expect(throws: ClientGroupError.groupChanged) {
            try author.store.resolveGroupMetadata(group.id, choosing: selected.revisionID,
                                                 in: try #require(firstReview.fields.last))
        }
        let pendingRestore = try fixture.restoreLocal(from: author.store)
        #expect(try pendingRestore.prepareBackupExport().summary.pending == 1)
        #expect(try pendingRestore.reviewGroupMetadata(for: group.id) == partial)
        let restored = try await fixture.restore(from: author.store)
        let outgoing = try await fixture.upload(author)
        #expect(outgoing.map(\.operation.id) == [nameChoice])
        let receipt = try #require(outgoing.first)
        let proof = try #require(try PracticeGroupSync.Revision.decode(receipt, zone: .gmt).metadataChoice)
        #expect(proof.field == .name && proof.source == selected.revisionID && Set(proof.reviewed) == both)
        try await fixture.fetch([nameChoice, nameChoice], on: receiver)
        for system in [fixture, restored] {
            let local = chooseOnSecondPeer ? system.second : system.first
            let remote = chooseOnSecondPeer ? system.first : system.second
            #expect(try local.store.reviewGroupMetadata(for: group.id) == partial)
            #expect(try remote.store.reviewGroupMetadata(for: group.id) == partial)
            let final = UUID()
            try local.store.resolveGroupMetadata(group.id, choosing: selected.revisionID,
                                                 in: try #require(partial.fields.first), id: final)
            #expect(try await system.upload(local).map(\.operation.id) == [final])
            try await system.fetch([final], on: remote)
            let settled = try #require(try remote.store.clientGroups().first)
            #expect(settled.defaults == selected.defaults)
            #expect(try remote.store.reviewGroupMetadata(for: group.id) == nil)
            let later = try edit(settled, on: remote, defaults: .init(duration: settled.defaults.duration, name: "After group review"))
            #expect(try await system.upload(remote).map(\.operation.id) == [later.revisionID])
            try await system.fetch([later.revisionID], on: local)
            #expect(try local.store.clientGroups() == [later])
            try await checkCaughtUp(system)
        }
    }

    @Test func groupMetadataUndoAndRedoSendTheirOwnRevisionsAndKeepTheOtherPeersLength() async throws {
        let fixture = try await Fixture()
        let group = try await createGroup(in: fixture)
        var recorded: GroupEditReceipt?
        let author = fixture.first.store
        let edited = try author.updateGroupDefaults(groupID: group.id, expectedRevisionID: group.revisionID,
            defaults: .init(duration: 60, name: "Updated group"), recording: { recorded = $0 })
        let edit = try #require(recorded)
        let undone = try author.restoreGroupEdit(edit.before, ifCurrent: edit.after)
        let redone = try author.restoreGroupEdit(edit.after, ifCurrent: undone.revision)
        let other = try self.edit(group, on: fixture.second, defaults: .init(duration: 90, name: group.defaults.name))
        let recovered = try fixture.restoreLocal(from: author)
        #expect(try recovered.prepareBackupExport().summary.pending == 3)
        #expect(try recovered.clientGroups() == [redone.group])

        let revisions = [edited, undone.group, redone.group]
        let entries = try await fixture.upload(fixture.first)
        #expect(Set(entries.map(\.operation.id)) == Set(revisions.map(\.revisionID)))
        let received = Dictionary(uniqueKeysWithValues: entries.map { ($0.operation.id, $0) })
        for (state, predecessor) in zip(revisions, [group.revisionID, edited.revisionID, undone.group.revisionID]) {
            let entry = try #require(received[state.revisionID])
            let revision = try PracticeGroupSync.Revision.decode(entry, zone: .gmt)
            #expect(revision.parents == [predecessor])
            #expect(revision.defaults == state.defaults)
        }
        #expect(try await fixture.upload(fixture.second).map(\.operation.id) == [other.revisionID])
        try await fixture.fetch(Array(revisions.map(\.revisionID).reversed()), on: fixture.second)
        try await fixture.fetch([other.revisionID], on: fixture.first)
        let restored = try await fixture.restore(from: fixture.first.store)
        for peer in [fixture.first, fixture.second, restored.first, restored.second] {
            let final = try #require(try peer.store.clientGroups().first)
            #expect(final.defaults == GroupDefaults(duration: 90, name: "Updated group"))
            #expect(final.roster.members == group.roster.members)
            #expect(try peer.store.reviewGroupMetadata(for: group.id) == nil)
        }
        let current = try #require(try restored.second.store.clientGroups().first)
        let further = try self.edit(current, on: restored.second, defaults: .init(duration: 90, name: "After restoring"))
        #expect(try await restored.upload(restored.second).map(\.operation.id) == [further.revisionID])
        try await restored.fetch([further.revisionID], on: restored.first)
        #expect(try restored.first.store.clientGroups() == [further])
        try await checkCaughtUp(fixture)
        try await checkCaughtUp(restored)
    }

    @Test(arguments: [false, true])
    func groupUndoAndRedoPreserveAlreadyReceivedDuration(authorOnSecond: Bool) async throws {
        let fixture = try await Fixture()
        let group = try await createGroup(in: fixture)
        let author = authorOnSecond ? fixture.second : fixture.first
        let peer = authorOnSecond ? fixture.first : fixture.second
        var original: GroupEditReceipt?
        let named = try author.store.updateGroupDefaults(groupID: group.id, expectedRevisionID: group.revisionID,
            defaults: .init(duration: group.defaults.duration, name: "Revised group"), recording: { original = $0 })
        let history = try #require(original)
        let length = try edit(group, on: peer, defaults: .init(duration: 90, name: group.defaults.name))
        #expect(try await fixture.upload(author).map(\.operation.id) == [named.revisionID])
        #expect(try await fixture.upload(peer).map(\.operation.id) == [length.revisionID])
        try await fixture.fetch([length.revisionID], on: author)
        try await fixture.fetch([named.revisionID], on: peer)
        #expect(try author.store.clientGroups().first?.defaults == .init(duration: 90, name: "Revised group"))

        let undo = try author.store.restoreGroupEdit(history.before, ifCurrent: history.after, originalEdit: history)
        #expect(undo.group.defaults == .init(duration: 90, name: group.defaults.name))
        let undoPending = try #require(try await fixture.pending(author).first)
        let undoWire = try PracticeGroupSync.Revision.decode(undoPending, zone: .gmt)
        #expect(undoWire.parents == [named.revisionID, length.revisionID] && undoWire.defaults == undo.group.defaults)
        let pendingUndo = try fixture.restoreLocal(from: author.store)
        #expect(try pendingUndo.prepareBackupExport().summary.pending == 1)
        #expect(try pendingUndo.clientGroups().first?.defaults == undo.group.defaults)
        #expect(try await fixture.upload(author) == [undoPending])
        try await fixture.fetch([undo.group.revisionID], on: peer)

        let otherCurrent = try #require(try peer.store.clientGroups().first)
        let shorter = try edit(otherCurrent, on: peer, defaults: .init(duration: 45, name: group.defaults.name))
        #expect(try await fixture.upload(peer).map(\.operation.id) == [shorter.revisionID])
        try await fixture.fetch([shorter.revisionID], on: author)
        let redo = try author.store.restoreGroupEdit(history.after, ifCurrent: undo.revision, originalEdit: history)
        #expect(redo.group.defaults == .init(duration: 45, name: "Revised group"))
        let redoPending = try #require(try await fixture.pending(author).first)
        let redoWire = try PracticeGroupSync.Revision.decode(redoPending, zone: .gmt)
        #expect(redoWire.parents == [shorter.revisionID] && redoWire.defaults == redo.group.defaults)
        let pendingRedo = try fixture.restoreLocal(from: author.store)
        #expect(try pendingRedo.prepareBackupExport().summary.pending == 1)
        #expect(try pendingRedo.clientGroups().first?.defaults == redo.group.defaults)
        #expect(try await fixture.upload(author) == [redoPending])
        try await fixture.fetch([redo.group.revisionID], on: peer)
        #expect(try peer.store.clientGroups().first?.defaults == redo.group.defaults)
        try await checkCaughtUp(fixture)

        let recovered = try await fixture.restore(from: peer.store)
        let current = try #require(try recovered.second.store.clientGroups().first)
        let next = try edit(current, on: recovered.second, defaults: .init(duration: 45, name: "Newer group name"))
        #expect(try await recovered.upload(recovered.second).map(\.operation.id) == [next.revisionID])
        try await recovered.fetch([next.revisionID], on: recovered.first)
        #expect(throws: ClientGroupError.groupChanged) {
            try recovered.first.store.restoreGroupEdit(history.before, ifCurrent: redo.revision, originalEdit: history)
        }
        #expect(try recovered.first.store.clientGroups() == [next])
        try await checkCaughtUp(recovered)
    }

    private func createGroup(in fixture: Fixture) async throws -> ClientGroup {
        let pricing = try fixture.first.store.sessionPricing()
        let rates = SessionPricing(durations: [45, 60, 90], maximumPeople: 2, plans: [fixture.originalPlan])
        let pricingID = try fixture.first.store.saveSessionPricing(rates, expectedRevisionID: pricing.revisionID)
        #expect(try await fixture.upload(fixture.first).map(\.operation.id) == [pricingID])
        try await fixture.fetch([pricingID], on: fixture.second)
        let group = try fixture.first.store.createClientGroup(memberIDs: [fixture.clientID, fixture.recipientID],
                                                              defaults: .init(duration: 60, name: "Fake partners"))
        #expect(try await fixture.upload(fixture.first).map(\.operation.id) == [group.revisionID])
        try await fixture.fetch([group.revisionID], on: fixture.second)
        return group
    }

    private func edit(_ group: ClientGroup, on peer: Peer, defaults: GroupDefaults) throws -> ClientGroup {
        try peer.store.updateGroupDefaults(groupID: group.id, expectedRevisionID: group.revisionID, defaults: defaults)
    }

    private func exchange(_ left: ClientGroup, _ right: ClientGroup, in fixture: Fixture,
                          reversed: Bool) async throws -> [PracticeSyncStoredOperation] {
        let sentLeft = try await fixture.upload(fixture.first)
        let sentRight = try await fixture.upload(fixture.second)
        #expect(sentLeft.map(\.operation.id) == [left.revisionID])
        #expect(sentRight.map(\.operation.id) == [right.revisionID])
        let order = reversed ? [right.revisionID, left.revisionID] : [left.revisionID, right.revisionID]
        try await fixture.fetch(order + [right.revisionID], on: fixture.first)
        try await fixture.fetch(Array(order.reversed()) + [left.revisionID], on: fixture.second)
        return sentLeft + sentRight
    }

    private func checkCaughtUp(_ fixture: Fixture) async throws {
        try await fixture.checkCaughtUp()
        for peer in [fixture.first, fixture.second] {
            #expect(try peer.store.prepareBackupExport().summary.pending == 0)
        }
    }
}
