import Foundation
import SlotItDomain
@testable import SlotItStore
import Testing

@MainActor
struct DevelopmentGroupMembershipSyncTests {
    private typealias Fixture = DevelopmentProfileCloudFixture

    @Test(arguments: [false, true])
    func addingAndRemovingMembersPreservesConfirmedVisitsAndPersonalCredit(addOnFirst: Bool) async throws {
        let fixture = try await Fixture(withThirdClient: true, maximumPeople: 3)
        let third = try #require(fixture.thirdClientID)
        let adder = addOnFirst ? fixture.first : fixture.second
        let remover = addOnFirst ? fixture.second : fixture.first
        let original = try adder.store.createClientGroup(memberIDs: [fixture.clientID, fixture.recipientID], defaults: .init(duration: 60))
        let firstTime = try time("2026-12-10")
        let series = try adder.store.bookRepeatingAppointment(groupID: original.id, expectedRevisionID: original.revisionID,
                                                              startingAt: firstTime, recurrence: .weekly)
        try adder.store.setBookingConfirmation(true, for: series.firstVisit)
        let quote = try #require(adder.store.packagePurchaseOffer(for: .personal(fixture.recipientID)).quote(
            Fixture.package, sessions: 2, date: "2026-11-30", planID: fixture.originalPlan.id))
        let creditID = UUID()
        try adder.store.recordPackagePurchase(quote, for: .personal(fixture.recipientID), id: creditID)
        let setup = try await fixture.upload(adder)
        try await fixture.fetch(Array(setup.map(\.operation.id).reversed()), on: remover)
        let originalHistory = try adder.store.bookingHistory(appointmentID: series.firstVisit.id)
        let expectedBalance = Decimal(Fixture.originalBalance + 2)

        let added = try adder.store.updateGroupDefaults(groupID: original.id, expectedRevisionID: original.revisionID,
                                                       defaults: original.defaults, adding: [third])
        let named = try remover.store.updateGroupDefaults(groupID: original.id, expectedRevisionID: original.revisionID,
                                                          defaults: .init(duration: 60, name: "Morning Group"))
        let addedPending = try await fixture.pending(adder)
        #expect(addedPending.map(\.operation.id) == [added.revisionID])
        let addWire = try PracticeGroupSync.Revision.decode(try #require(addedPending.first), zone: .gmt)
        #expect(addWire.parents == [original.revisionID])
        #expect(addWire.members.map(\.clientID) == [fixture.clientID, fixture.recipientID, third])
        #expect(addWire.members.map(\.position) == [0, 1, 2])
        #expect(addWire.ownerID == original.ownerID)
        #expect(addWire.defaults == original.defaults)
        #expect(addWire.handovers.isEmpty)
        let pendingAdd = try fixture.restoreLocal(from: adder.store, expectedRemainingSessions: expectedBalance)
        #expect(try pendingAdd.prepareBackupExport().summary.pending == 1)
        #expect(try pendingAdd.clientGroups() == [added])
        #expect(try pendingAdd.bookingHistory(appointmentID: series.firstVisit.id) == originalHistory)
        #expect(try await fixture.upload(adder) == addedPending)
        #expect(try await fixture.upload(remover).map(\.operation.id) == [named.revisionID])
        try await fixture.fetch([named.revisionID], on: adder)
        try await fixture.fetch([added.revisionID, added.revisionID], on: remover)
        let merged = try #require(try remover.store.clientGroups().first)
        #expect(try adder.store.clientGroups() == [merged])
        #expect(merged.members.map(\.id) == addWire.members.map(\.clientID))
        #expect(merged.defaults == named.defaults)
        #expect(try remover.store.reviewGroupMetadata(for: original.id) == nil)

        let removed = try remover.store.updateGroupDefaults(groupID: original.id, expectedRevisionID: merged.revisionID,
                                                            defaults: merged.defaults, removing: fixture.recipientID)
        let removal = try await fixture.pending(remover)
        let removeWire = try PracticeGroupSync.Revision.decode(try #require(removal.first), zone: .gmt)
        #expect(removal.map(\.operation.id) == [removed.revisionID])
        #expect(removeWire.parents == [added.revisionID, named.revisionID])
        #expect(removeWire.members.map(\.clientID) == [fixture.clientID, third])
        #expect(removeWire.members.map(\.position) == [0, 2])
        #expect(removeWire.ownerID == original.ownerID)
        #expect(removeWire.handovers.isEmpty)
        let pendingRemove = try fixture.restoreLocal(from: remover.store, expectedRemainingSessions: expectedBalance)
        #expect(try pendingRemove.prepareBackupExport().summary.pending == 1)
        #expect(try pendingRemove.clientGroups() == [removed])
        #expect(try pendingRemove.bookingHistory(appointmentID: series.firstVisit.id) == originalHistory)
        #expect(try await fixture.upload(remover) == removal)
        try await fixture.fetch([removed.revisionID, removed.revisionID], on: adder)
        try await fixture.checkCaughtUp()

        let fromPending = try await fixture.restore(from: pendingRemove, expectedRemainingSessions: expectedBalance)
        let settled = try await fixture.restore(from: adder.store, expectedRemainingSessions: expectedBalance)
        for system in [fixture, fromPending, settled] {
            for peer in [system.first, system.second] {
                #expect(try peer.store.clientGroups() == [removed])
                #expect(try peer.store.reviewGroupMetadata(for: original.id) == nil)
                #expect(try peer.store.bookingHistory(appointmentID: series.firstVisit.id) == originalHistory)
                #expect(try peer.store.bookingStates().first { $0.id == series.firstVisit.id }?.phase == .confirmed)
                #expect(try peer.store.soloPackageBalances()[fixture.recipientID]?[Fixture.package] == 2)
            }
            let next = try system.second.store.bookStandingVisit(slotID: series.slot.id, on: try time("2026-12-17").start)
            #expect(next.group == removed.roster)
            let entries = try await system.upload(system.second)
            #expect(entries.count == 1)
            #expect(try PracticeBookingSyncWire.booking(try #require(entries.first)).group == removed.roster)
            try await system.fetch(entries.map(\.operation.id), on: system.first)
            #expect(try system.first.store.appointments() == [series.firstVisit, next])
            try await system.checkCaughtUp()
        }

        let fromPendingAdd = try await fixture.restore(from: pendingAdd, expectedRemainingSessions: expectedBalance)
        let followup = try fromPendingAdd.second.store.updateGroupDefaults(groupID: added.id, expectedRevisionID: added.revisionID,
                                                                            defaults: added.defaults, removing: third)
        let entries = try await fromPendingAdd.upload(fromPendingAdd.second)
        #expect(entries.map(\.operation.id) == [followup.revisionID])
        let furtherWire = try PracticeGroupSync.Revision.decode(try #require(entries.first), zone: .gmt)
        #expect(furtherWire.parents == [added.revisionID])
        #expect(furtherWire.members.map(\.clientID) == original.members.map(\.id))
        try await fromPendingAdd.fetch([followup.revisionID], on: fromPendingAdd.first)
        #expect(try fromPendingAdd.first.store.clientGroups() == [followup])
        #expect(try fromPendingAdd.first.store.bookingHistory(appointmentID: series.firstVisit.id) == originalHistory)
        try await fromPendingAdd.checkCaughtUp()
    }

    @Test func identicalConcurrentMembershipChangesPreserveBothReceiptsAndBothBackups() async throws {
        let fixture = try await Fixture(withThirdClient: true, maximumPeople: 3)
        let third = try #require(fixture.thirdClientID)
        let group = try fixture.first.store.createClientGroup(memberIDs: [fixture.clientID, fixture.recipientID], defaults: .init(duration: 60))
        try await fixture.upload(fixture.first)
        try await fixture.fetch([group.revisionID], on: fixture.second)
        for adding in [true, false] {
            let current = try #require(try fixture.first.store.clientGroups().first)
            #expect(try fixture.second.store.clientGroups() == [current])
            let replacement = [fixture.clientID, fixture.recipientID] + (adding ? [third] : [])
            let left = try fixture.first.store.updateGroupDefaults(groupID: current.id, expectedRevisionID: current.revisionID,
                defaults: current.defaults, adding: adding ? [third] : [], removing: adding ? nil : third)
            let right = try fixture.second.store.updateGroupDefaults(groupID: current.id, expectedRevisionID: current.revisionID,
                defaults: current.defaults, adding: adding ? [third] : [], removing: adding ? nil : third)
            let leftEntries = try await fixture.upload(fixture.first)
            let rightEntries = try await fixture.upload(fixture.second)
            #expect(leftEntries.map(\.operation.id) == [left.revisionID])
            #expect(rightEntries.map(\.operation.id) == [right.revisionID])
            try await fixture.fetch([right.revisionID], on: fixture.first)
            try await fixture.fetch([left.revisionID], on: fixture.second)
            let projected = try #require(try fixture.first.store.clientGroups().first)
            #expect(try fixture.second.store.clientGroups() == [projected])
            #expect(projected.members.map(\.id) == replacement)
            for peer in [fixture.first, fixture.second] {
                #expect(try peer.store.reviewGroupMetadata(for: group.id) == nil)
                try fixture.checkRetained(leftEntries + rightEntries, on: peer)
                let restored = try fixture.restoreLocal(from: peer.store)
                #expect(try restored.clientGroups() == [projected])
                #expect(try restored.prepareBackupExport().summary.pending == 0)
            }
            try await fixture.checkCaughtUp()
        }
    }

    @Test func aHandedOverSoloRepeatKeepsItsBookedOccurrenceAndUsesLaterGroupMembership() async throws {
        let fixture = try await Fixture(withThirdClient: true, maximumPeople: 3)
        let third = try #require(fixture.thirdClientID)
        let series = try fixture.first.store.bookRepeatingAppointment(clientID: fixture.clientID, startingAt: time("2026-12-10"),
                                                                      recurrence: .weekly)
        let soloHistory = try fixture.first.store.bookingHistory(appointmentID: series.firstVisit.id)
        let handover = try #require(try fixture.first.store.groupScheduleHandover(for: fixture.clientID))
        let group = try fixture.first.store.createClientGroup(memberIDs: [fixture.clientID, fixture.recipientID],
                                                              defaults: .init(duration: 60), handingOver: handover)
        let operations = try await fixture.upload(fixture.first)
        let groupEntry = try #require(operations.first { $0.operation.id == group.revisionID })
        let wire = try PracticeGroupSync.Revision.decode(groupEntry, zone: .gmt)
        #expect(wire.handovers == [.init(standingID: series.slot.id, effectiveDate: handover.effectiveDate)])
        try await fixture.fetch([group.revisionID], on: fixture.second)
        #expect(try fixture.second.store.clientGroups().isEmpty)
        try await fixture.fetch(operations.filter { $0.operation.id != group.revisionID }.map(\.operation.id), on: fixture.second)
        #expect(try fixture.second.store.clientGroups() == [group])

        let added = try fixture.second.store.updateGroupDefaults(groupID: group.id, expectedRevisionID: group.revisionID,
                                                                 defaults: group.defaults, adding: [third])
        let membership = try await fixture.upload(fixture.second)
        #expect(membership.map(\.operation.id) == [added.revisionID])
        let addWire = try PracticeGroupSync.Revision.decode(try #require(membership.first), zone: .gmt)
        #expect(addWire.handovers.isEmpty)
        try await fixture.fetch([added.revisionID], on: fixture.first)
        try await fixture.checkCaughtUp()
        let recovered = try await fixture.restore(from: fixture.second.store)
        let next = try recovered.first.store.bookStandingVisit(slotID: series.slot.id, on: time("2026-12-17").start)
        let further = try await recovered.upload(recovered.first)
        #expect(further.count == 1)
        #expect(try PracticeBookingSyncWire.booking(try #require(further.first)).group == added.roster)
        try await recovered.fetch(further.map(\.operation.id), on: recovered.second)
        for peer in [recovered.first, recovered.second] {
            #expect(try peer.store.appointments() == [series.firstVisit, next])
            #expect(try peer.store.bookingHistory(appointmentID: series.firstVisit.id) == soloHistory)
        }
        try await recovered.checkCaughtUp()
    }

    @Test func membershipUndoAndRedoKeepAnIndependentGroupName() async throws {
        let fixture = try await Fixture(withThirdClient: true, maximumPeople: 3)
        let third = try #require(fixture.thirdClientID)
        let group = try fixture.first.store.createClientGroup(memberIDs: [fixture.clientID, fixture.recipientID], defaults: .init(duration: 60))
        try await fixture.upload(fixture.first)
        try await fixture.fetch([group.revisionID], on: fixture.second)
        var recorded: GroupEditReceipt?
        let added = try fixture.first.store.updateGroupDefaults(groupID: group.id, expectedRevisionID: group.revisionID,
            defaults: group.defaults, adding: [third]) { recorded = $0 }
        let edit = try #require(recorded)
        let undone = try fixture.first.store.restoreGroupEdit(edit.before, ifCurrent: edit.after)
        let redone = try fixture.first.store.restoreGroupEdit(edit.after, ifCurrent: undone.revision)
        let named = try fixture.second.store.updateGroupDefaults(groupID: group.id, expectedRevisionID: group.revisionID,
                                                                  defaults: .init(duration: 60, name: "Afternoons"))
        let pending = try fixture.restoreLocal(from: fixture.first.store)
        #expect(try pending.prepareBackupExport().summary.pending == 3)
        #expect(try pending.clientGroups() == [redone.group])

        let revisions = [added, undone.group, redone.group]
        let sent = try await fixture.upload(fixture.first)
        #expect(Set(sent.map(\.operation.id)) == Set(revisions.map(\.revisionID)))
        for (groupState, parent) in zip(revisions, [group.revisionID, added.revisionID, undone.group.revisionID]) {
            let entry = try #require(sent.first { $0.operation.id == groupState.revisionID })
            let revision = try PracticeGroupSync.Revision.decode(entry, zone: .gmt)
            #expect(revision.parents == [parent])
            #expect(revision.members.map(\.clientID) == groupState.members.map(\.id))
        }
        #expect(try await fixture.upload(fixture.second).map(\.operation.id) == [named.revisionID])
        try await fixture.fetch(Array(revisions.map(\.revisionID).reversed()), on: fixture.second)
        try await fixture.fetch([named.revisionID], on: fixture.first)
        let merged = try #require(try fixture.first.store.clientGroups().first)
        #expect(merged.defaults == named.defaults)
        #expect(merged.members == added.members)
        #expect(try fixture.second.store.clientGroups() == [merged])
        try await fixture.checkCaughtUp()

        let recovered = try await fixture.restore(from: fixture.second.store)
        let further = try recovered.second.store.updateGroupDefaults(groupID: group.id, expectedRevisionID: merged.revisionID,
                                                                      defaults: merged.defaults, removing: third)
        let entries = try await recovered.upload(recovered.second)
        #expect(entries.map(\.operation.id) == [further.revisionID])
        let wire = try PracticeGroupSync.Revision.decode(try #require(entries.first), zone: .gmt)
        #expect(wire.parents == [redone.group.revisionID, named.revisionID])
        #expect(wire.members.map(\.clientID) == group.members.map(\.id))
        try await recovered.fetch([further.revisionID], on: recovered.first)
        #expect(try recovered.first.store.clientGroups() == [further])
        try await recovered.checkCaughtUp()
    }

    private func time(_ date: String) throws -> AppointmentTime {
        try AppointmentTime(civilDate: date, minuteOfDay: 540, zone: .gmt, duration: 60)
    }
}
