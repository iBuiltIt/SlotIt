import Foundation
import SlotItDomain
@testable import SlotItStore
import Testing

@MainActor
struct DevelopmentGroupDisbandSyncTests {
    @Test(arguments: [false, true])
    func disbandDeliversTheRosterCutoffAndCancellationsTogetherAndRetainsCredit(disbandOnFirst: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture(maximumPeople: 2)
        let author = disbandOnFirst ? fixture.first : fixture.second
        let receiver = disbandOnFirst ? fixture.second : fixture.first
        let group = try author.store.createClientGroup(memberIDs: [fixture.clientID, fixture.recipientID],
                                                       defaults: .init(duration: 60, name: "Morning Pair"))
        let firstTime = try time("2026-12-03", minute: 540)
        let series = try author.store.bookRepeatingAppointment(groupID: group.id, expectedRevisionID: group.revisionID,
                                                               startingAt: firstTime, recurrence: .weekly)
        let bookedRepeat = try author.store.bookStandingVisit(slotID: series.slot.id, on: time("2026-12-10", minute: 540).start)
        let bookedDated = try author.store.book(groupID: group.id, expectedRevisionID: group.revisionID,
                                                at: time("2026-12-11", minute: 540))
        let personal = try author.store.book(clientID: fixture.recipientID, at: time("2026-12-11", minute: 720))
        let originalHistory = try author.store.bookingHistory(appointmentID: series.firstVisit.id)
        let setup = try await fixture.upload(author)
        try await fixture.fetch(setup.map(\.operation.id), on: receiver)

        let package = GroupPackage(duration: 60, people: 2)
        let account = PackagePurchaseAccount.group(group.id)
        let quote = try #require(try author.store.packagePurchaseOffer(for: account).quote(package, sessions: 2, date: "2026-12-01"))
        let purchaseID = UUID()
        try author.store.recordPackagePurchase(quote, for: account, id: purchaseID)
        #expect(try await fixture.upload(author).map(\.operation.id) == [purchaseID])
        try await fixture.fetch([purchaseID], on: receiver)
        let needsCreditAssignment = try author.store.previewGroupDisband(groupID: group.id)
        #expect(needsCreditAssignment.unassigned == [package: 2])
        #expect(throws: ClientGroupError.groupDisbandNeedsReview) { try author.store.disbandGroup(needsCreditAssignment) }
        let creditID = UUID()
        try author.store.movePackageCredit(from: account, to: fixture.recipientID, package: package, sessions: 2,
                                          expectedBalance: 2, id: creditID)

        try author.store.setBookingConfirmation(true, for: bookedRepeat)
        let preview = try author.store.previewGroupDisband(groupID: group.id)
        #expect(preview.canDisband)
        #expect(preview.repeats.map(\.id) == [series.slot.id])
        #expect(preview.repeats.map(\.firstRemovedDate) == ["2026-12-10"])
        #expect(preview.visits.map(\.id) == [bookedRepeat.id, bookedDated.id])
        #expect(preview.visits.map(\.isLocked) == [true, false])
        let disband = UUID()
        try author.store.disbandGroup(preview, id: disband)
        try author.store.disbandGroup(preview, id: disband)
        let prerequisites = try await fixture.upload(author)
        #expect(prerequisites.count == 2)
        let lock = try #require(prerequisites.first { $0.operation.id != creditID })
        #expect(prerequisites.contains { $0.operation.id == creditID })
        #expect(try PracticeBookingSyncWire.booking(lock).kind == .confirm)
        #expect(try PracticeBookingSyncWire.booking(lock).appointmentID == bookedRepeat.id)
        let pending = try await fixture.pending(author)
        #expect(pending.map(\.operation.id) == [disband])
        let receipt = try #require(pending.first)
        let revision = try PracticeGroupSync.Revision.decode(receipt, zone: .gmt)
        #expect(revision.groupID == group.id)
        #expect(revision.parents == [group.revisionID])
        #expect(revision.members.isEmpty)
        #expect(revision.ownerID == fixture.clientID)
        #expect(revision.defaults == group.defaults)
        let effects = try #require(revision.disband)
        #expect(effects.creditAssignments == [creditID])
        #expect(effects.ends.map(\.standingID) == [series.slot.id])
        #expect(effects.ends.map(\.effectiveDate) == ["2026-12-10"])
        let changes = try effects.bookingReceipts.map(PracticeBookingSyncWire.booking)
        #expect(Set(changes.map(\.appointmentID)) == [bookedRepeat.id, bookedDated.id])
        #expect(changes.allSatisfy { $0.kind == .cancel && $0.reason == GroupRecords.disbandReason && $0.group == group.roster })
        let bookedChange = try #require(try effects.cancellations.first {
            try PracticeBookingSyncWire.booking($0.operation).appointmentID == bookedRepeat.id
        })
        #expect(bookedChange.confirmations == [lock.operation.id])
        #expect(effects.cancellations.filter { $0.operation.id != bookedChange.operation.id }.allSatisfy { $0.confirmations.isEmpty })
        #expect(try await fixture.pendingInventory(author) == ["client_group_outbox": 1])

        let local = try fixture.restoreLocal(from: author.store, expectedRemainingSessions: 4)
        #expect(try local.prepareBackupExport().summary.pending == 1)
        #expect(try local.clientGroups().isEmpty)
        #expect(try local.bookingHistory(appointmentID: series.firstVisit.id) == originalHistory)
        #expect(try local.disbandedClientGroups().first?.members == group.members)
        #expect(try local.soloPackages(clientID: fixture.recipientID).balances[package] == 2)

        let unrelated = UUID()
        try author.store.movePackageCredit(from: .personal(fixture.clientID), to: fixture.recipientID,
                                           package: DevelopmentProfileCloudFixture.package, sessions: 1,
                                           expectedBalance: DevelopmentProfileCloudFixture.originalBalance, id: unrelated)
        let outgoing = try await fixture.upload(author)
        #expect(Set(outgoing.map(\.operation.id)) == [disband, unrelated])
        #expect(outgoing.first { $0.operation.id == disband } == receipt)
        try await fixture.fetch([disband, disband], on: receiver)
        #expect(try receiver.store.clientGroups() == [group])
        #expect(try receiver.store.bookingStates().first { $0.id == bookedRepeat.id }?.phase == .scheduled)
        #expect(try receiver.store.bookingStates().first { $0.id == bookedDated.id }?.phase == .scheduled)
        #expect(try receiver.store.standingSlots().first { $0.id == series.slot.id }?.endsBefore == nil)
        let firstDependency = disbandOnFirst ? lock.operation.id : creditID
        let lastDependency = disbandOnFirst ? creditID : lock.operation.id
        try await fixture.fetch([firstDependency], on: receiver)
        #expect(try receiver.store.clientGroups() == [group])
        #expect(try receiver.store.bookingStates().first { $0.id == bookedDated.id }?.phase == .scheduled)
        #expect(try receiver.store.standingSlots().first { $0.id == series.slot.id }?.endsBefore == nil)
        try await fixture.fetch([lastDependency], on: receiver)
        for peer in [author, receiver] {
            #expect(try peer.store.clientGroups().isEmpty)
            #expect(try peer.store.disbandedClientGroups().first?.members == group.members)
            #expect(try peer.store.bookingHistory(appointmentID: series.firstVisit.id) == originalHistory)
            #expect(try peer.store.appointments() == [series.firstVisit, personal])
            #expect(try peer.store.standingSlots().first { $0.id == series.slot.id }?.endsBefore == "2026-12-10")
            #expect(try peer.store.soloPackages(clientID: fixture.recipientID).balances[package] == 2)
            for change in changes {
                #expect(try peer.store.bookingStates().first { $0.id == change.appointmentID }?.phase == .cancelled)
                #expect(try peer.store.bookingHistory(appointmentID: change.appointmentID).contains(change))
            }
        }
        try await fixture.fetch([unrelated], on: receiver)
        try await fixture.checkCaughtUp()

        let restored = try await fixture.restore(from: local, expectedRemainingSessions: 4)
        for peer in [restored.first, restored.second] {
            #expect(try peer.store.appointments() == [series.firstVisit, personal])
            #expect(try peer.store.standingSlots().first { $0.id == series.slot.id }?.endsBefore == "2026-12-10")
        }
        let further = UUID()
        try restored.second.store.movePackageCredit(from: .personal(fixture.recipientID), to: fixture.clientID, package: package,
                                                    sessions: 1, expectedBalance: 2, id: further)
        let sent = try await restored.upload(restored.second)
        #expect(sent.map(\.operation.id) == [further])
        guard case .packageCreditMove(let moved) = try PracticeLedgerSyncWire.decode(try #require(sent.first)).entry.fact else {
            Issue.record("Expected the further edit to move retained personal credit")
            return
        }
        #expect(moved.sourceID == fixture.recipientID)
        #expect(moved.recipientID == fixture.clientID)
        #expect(moved.sessions == 1)
        #expect(moved.allocations == [creditID: 1])
        try await restored.fetch([further], on: restored.first)
        for peer in [restored.first, restored.second] {
            #expect(try peer.store.soloPackages(clientID: fixture.recipientID).balances[package] == 1)
            #expect(try peer.store.soloPackages(clientID: fixture.clientID).balances[package] == 1)
            #expect(try peer.store.clientGroups().isEmpty)
        }
        try await restored.checkCaughtUp()
    }

    @Test func pendingBackupKeepsADisbandCancellationAndAnIndependentMoveForReview() async throws {
        let fixture = try await DevelopmentProfileCloudFixture(maximumPeople: 2)
        let group = try fixture.first.store.createClientGroup(memberIDs: [fixture.clientID, fixture.recipientID],
            defaults: .init(duration: 60))
        let original = try time("2026-12-10", minute: 540)
        let movedTime = try time("2026-12-10", minute: 660)
        let visit = try fixture.first.store.book(groupID: group.id, expectedRevisionID: group.revisionID, at: original)
        let setup = try await fixture.upload(fixture.first)
        try await fixture.fetch(setup.map(\.operation.id), on: fixture.second)

        let disband = UUID()
        try fixture.first.store.disbandGroup(fixture.first.store.previewGroupDisband(groupID: group.id), id: disband)
        _ = try fixture.second.store.move(appointmentID: visit.id, to: movedTime)
        let disbandEntries = try await fixture.upload(fixture.first)
        let moveEntries = try await fixture.upload(fixture.second)
        #expect(disbandEntries.map(\.operation.id) == [disband])
        #expect(moveEntries.count == 1)
        let moved = try PracticeBookingSyncWire.booking(try #require(moveEntries.first))
        let disbandEntry = try #require(disbandEntries.first)
        let effects = try #require(try PracticeGroupSync.Revision.decode(disbandEntry, zone: .gmt).disband)
        let cancelled = try PracticeBookingSyncWire.booking(try #require(effects.bookingReceipts.first))
        #expect(effects.bookingReceipts.count == 1)
        try await fixture.fetch([moved.id], on: fixture.first)
        try await fixture.fetch([disband], on: fixture.second)
        let heads: Set<UUID> = [moved.id, cancelled.id]
        let restored = try await fixture.restore(from: fixture.second.store)
        for system in [fixture, restored] {
            for peer in [system.first, system.second] {
                let conflict = try #require(try peer.store.bookingStates().first)
                #expect(try peer.store.clientGroups().isEmpty)
                #expect(conflict.id == visit.id)
                #expect(conflict.phase == .conflict)
                #expect(conflict.headIDs == heads)
                #expect(conflict.heldTimes.sorted { $0.start < $1.start } == [original, movedTime])
                #expect(try peer.store.bookingHistory(appointmentID: visit.id).contains(cancelled))
            }
            try await system.checkCaughtUp()
        }
        try restored.second.store.resolveBookingConflict(appointmentID: visit.id, expectedHeads: heads, choosing: cancelled.id)
        let pending = try await restored.pending(restored.second)
        let choice = try PracticeBookingSyncWire.booking(try #require(pending.first))
        #expect(pending.count == 1)
        #expect(choice.kind == .resolveCancellation)
        #expect(choice.predecessors == heads)
        #expect(choice.chosenOperationID == cancelled.id)
        let local = try restored.restoreLocal(from: restored.second.store)
        #expect(try local.bookingStates().first?.phase == .cancelled)
        #expect(try local.prepareBackupExport().summary.pending == 1)
        #expect(try await restored.upload(restored.second) == pending)
        try await restored.fetch([choice.id], on: restored.first)
        #expect(try restored.first.store.bookingStates().first?.phase == .cancelled)
        #expect(try restored.first.store.bookingHistory(appointmentID: visit.id).contains(moved))
        try await restored.checkCaughtUp()
    }

    private func time(_ date: String, minute: Int) throws -> AppointmentTime {
        try AppointmentTime(civilDate: date, minuteOfDay: minute, zone: .gmt, duration: 60)
    }
}
