import Foundation
import SlotItDomain
@testable import SlotItStore
import Testing

@MainActor
struct DevelopmentGroupRosterMergeSyncTests {
    private typealias Fixture = DevelopmentProfileCloudFixture

    @Test(arguments: [false, true])
    func twoPureSiblingAdditionsProduceTheSameBookableRosterAndKeepBothAuthoredOrders(reverse: Bool) async throws {
        let fixture = try await Fixture(maximumPeople: 6)
        let original = try fixture.first.store.createClientGroup(memberIDs: [fixture.clientID, fixture.recipientID],
                                                                  defaults: .init(duration: 60, name: "Example team"))
        let leftIDs = try makeClients(["Cameron Example", "Morgan Example"], in: fixture.first.store)
        let rightIDs = try makeClients(["Sidney Example", "Leslie Example"], in: fixture.first.store)
        let current = try time("2026-12-10")
        let booked = try fixture.first.store.book(groupID: original.id, expectedRevisionID: original.revisionID, at: current)
        let setup = try await fixture.upload(fixture.first)
        try await fixture.fetch(setup.map(\.operation.id), on: fixture.second)
        let oldHistory = try fixture.first.store.bookingHistory(appointmentID: booked.id)
        let pricing = try #require(try fixture.first.store.sessionPricing().revisionID)
        let left = try append(leftIDs, to: original, on: fixture.first.store)
        let right = try append(rightIDs, to: original, on: fixture.second.store)
        let leftEntries = try await fixture.upload(fixture.first)
        let rightEntries = try await fixture.upload(fixture.second)
        let leftEntry = try #require(leftEntries.first)
        let rightEntry = try #require(rightEntries.first)
        #expect(leftEntries.map(\.operation.id) == [left.revisionID])
        #expect(rightEntries.map(\.operation.id) == [right.revisionID])
        let baseIDs = original.members.map(\.id)
        for (entry, ids) in [(leftEntry, leftIDs), (rightEntry, rightIDs)] {
            let author = try PracticeGroupSync.Revision.decode(entry, zone: .gmt)
            #expect(author.parents == [original.revisionID])
            #expect(author.rosterEvidence == .init(kind: .addition, pricingRevisionID: pricing, maximumPeople: 6))
            #expect(author.members.map(\.clientID) == baseIDs + ids)
            #expect(author.members.map(\.position) == [0, 1, 2, 3])
        }

        let earlier = reverse ? fixture.second : fixture.first
        let later = reverse ? fixture.first : fixture.second
        try await fixture.fetch([reverse ? left.revisionID : right.revisionID], on: earlier)
        let pending = try await fixture.pending(earlier)
        let sentMerge = try #require(pending.first)
        let mergeID = sentMerge.operation.id
        #expect(pending.count == 1)
        let merge = try PracticeGroupSync.Revision.decode(sentMerge, zone: .gmt)
        let additions = GroupMetadataHistory.less(left.revisionID, right.revisionID) ? leftIDs + rightIDs : rightIDs + leftIDs
        #expect(merge.parents == [left.revisionID, right.revisionID])
        #expect(merge.rosterEvidence == .init(kind: .merge, pricingRevisionID: pricing, maximumPeople: 6))
        #expect(merge.members.map(\.position) == Array(0..<6))
        #expect(merge.members.map(\.clientID) == baseIDs + additions)
        #expect(merge.ownerID == original.ownerID)
        #expect(merge.defaults == original.defaults)
        let local = try fixture.restoreLocal(from: earlier.store)
        #expect(try local.prepareBackupExport().summary.pending == 1)
        #expect(try local.clientGroups().first?.revisionID == mergeID)
        #expect(try local.clientGroups().first?.members.map(\.id) == baseIDs + additions)

        if reverse {
            try await fixture.fetch([right.revisionID], on: later)
            #expect(try await fixture.pending(later) == pending)
        }
        #expect(try await fixture.upload(earlier) == pending)
        if reverse { #expect(try await fixture.upload(later) == pending) }
        try await fixture.fetch([mergeID, reverse ? right.revisionID : left.revisionID, mergeID], on: later)
        for peer in [earlier, later] {
            let group = try #require(try peer.store.clientGroups().first)
            #expect(group.revisionID == mergeID)
            #expect(group.members.map(\.id) == baseIDs + additions)
            #expect(group.ownerID == original.ownerID)
            #expect(try peer.store.reviewGroupMetadata(for: group.id) == nil)
            #expect(try peer.store.bookingHistory(appointmentID: booked.id) == oldHistory)
            try fixture.checkRetained(leftEntries + rightEntries + pending, on: peer)
        }
        try await fixture.checkCaughtUp()

        let recovered = try await fixture.restore(from: local)
        let group = try #require(try recovered.second.store.clientGroups().first)
        let further = try recovered.second.store.book(groupID: original.id, expectedRevisionID: group.revisionID,
                                                       at: time("2026-12-11"))
        let operations = try await recovered.upload(recovered.second)
        #expect(operations.count == 1)
        #expect(try PracticeBookingSyncWire.booking(try #require(operations.first)).group == group.roster)
        try await recovered.fetch(operations.map(\.operation.id), on: recovered.first)
        #expect(try recovered.first.store.appointments() == [booked, further])
        #expect(try recovered.first.store.bookingHistory(appointmentID: booked.id) == oldHistory)
        let bookedRestore = try recovered.restoreLocal(from: recovered.first.store)
        #expect(try bookedRestore.appointments() == [booked, further])
        try await recovered.checkCaughtUp()
    }

    @Test(arguments: [false, true])
    func disjointAdditionsMergeAcrossDifferentPricingWhileAnExistingDebitKeepsItsRoster(equalCapacity: Bool) async throws {
        let fixture = try await Fixture(maximumPeople: 4)
        let first = fixture.first, second = fixture.second
        let ids = try makeClients(["Cameron Example", "Morgan Example"], in: first.store)
        let group = try first.store.createClientGroup(memberIDs: [fixture.clientID, fixture.recipientID],
                                                      defaults: .init(duration: 60, name: "Example team"))
        let booked = try first.store.book(groupID: group.id, expectedRevisionID: group.revisionID, at: time("2026-12-02"))
        try first.store.setBookingConfirmation(true, for: booked)
        let setup = try await fixture.upload(first)
        try await fixture.fetch(setup.map(\.operation.id), on: second)
        let session = try first.store.groupAttendanceSession(for: booked)
        let attendance = try first.store.previewGroupAttendance([fixture.clientID], in: session)
        let debitID = UUID()
        _ = try first.store.saveGroupAttendance(attendance, in: session, id: debitID)
        let attended = try await fixture.upload(first)
        #expect(attended.map(\.operation.id) == [debitID])
        try await fixture.fetch([debitID], on: second)
        let debit = try PracticeLedgerSyncWire.decode(#require(attended.first)).entry
        let history = try first.store.bookingHistory(appointmentID: booked.id)
        let oldPricing = try #require(try first.store.sessionPricing().revisionID)
        let left = try append([ids[0]], to: group, on: first.store)

        let capacity = equalCapacity ? 4 : 5
        let current = try second.store.sessionPricing()
        let rate = SessionPricing.Plan(id: fixture.originalPlan.id, name: "Edited fake pricing plan", prices: fixture.originalPlan.prices)
        let newPricing = try second.store.saveSessionPricing(.init(durations: [60], maximumPeople: capacity, plans: [rate]),
                                                             expectedRevisionID: current.revisionID)
        #expect(oldPricing != newPricing)
        let right = try append([ids[1]], to: group, on: second.store)
        #expect(try await fixture.pending(second).map(\.operation.id) == [newPricing])
        let priceBatch = try await fixture.upload(second)
        let leftBatch = try await fixture.upload(first), rightBatch = try await fixture.upload(second)
        #expect(leftBatch.map(\.operation.id) == [left.revisionID] && rightBatch.map(\.operation.id) == [right.revisionID])
        let leftProof = try PracticeGroupSync.Revision.decode(#require(leftBatch.first), zone: .gmt)
        let rightProof = try PracticeGroupSync.Revision.decode(#require(rightBatch.first), zone: .gmt)
        #expect(leftProof.rosterEvidence == .init(kind: .addition, pricingRevisionID: oldPricing, maximumPeople: 4))
        #expect(rightProof.rosterEvidence == .init(kind: .addition, pricingRevisionID: newPricing, maximumPeople: capacity))

        try await fixture.fetch([right.revisionID], on: first)
        #expect(try first.store.clientGroups() == [left])
        #expect(throws: PracticeBackupError.groupChangesHeld) { try first.store.prepareBackupExport() }
        try fixture.checkRetained(rightBatch, on: first)
        try await fixture.fetch([left.revisionID], on: second)
        let queue = try await fixture.pending(second)
        let mergeReceipt = try #require(queue.first)
        let merge = try PracticeGroupSync.Revision.decode(mergeReceipt, zone: .gmt)
        let proofID = equalCapacity && GroupMetadataHistory.less(newPricing, oldPricing) ? newPricing : oldPricing
        let additions = GroupMetadataHistory.less(left.revisionID, right.revisionID) ? ids : Array(ids.reversed())
        let combined = group.members.map(\.id) + additions
        #expect(queue.count == 1 && merge.parents == [left.revisionID, right.revisionID])
        #expect(merge.rosterEvidence == .init(kind: .merge, pricingRevisionID: proofID, maximumPeople: 4))
        #expect(merge.members.map(\.clientID) == combined && merge.members.map(\.position) == [0, 1, 2, 3])
        #expect(merge.ownerID == group.ownerID && merge.defaults == group.defaults)
        let pending = try fixture.restoreLocal(from: second.store, expectedRemainingSessions: 1)
        #expect(try pending.prepareBackupExport().summary.pending == 1)
        #expect(try await fixture.upload(second) == queue)
        try await fixture.fetch([mergeReceipt.operation.id], on: first)
        #expect(try first.store.clientGroups() == [left])
        try await fixture.fetch(priceBatch.map(\.operation.id), on: first)

        func check(_ store: PracticeStore) throws {
            let current = try #require(try store.clientGroups().first)
            #expect(current.members.map(\.id) == combined && current.ownerID == group.ownerID)
            #expect(current.revisionID == mergeReceipt.operation.id && current.defaults == group.defaults)
            #expect(try store.reviewGroupMetadata(for: group.id) == nil)
            #expect(try store.bookingHistory(appointmentID: booked.id) == history)
            #expect(try store.bookingStates().first { $0.id == booked.id }?.phase == .confirmed)
            #expect(try store.bookingStates().first { $0.id == booked.id }?.group == group.roster)
            let payment = try store.groupAttendanceReviews()[booked.id]
            #expect(payment?.headIDs == [debitID] && payment?.decision == attendance.operation.decision)
            #expect(payment?.decision?.payerID == fixture.clientID && payment?.decision?.purchaseID == fixture.purchaseID)
            #expect(try store.ledgerHistory().filter { $0.id == debitID } == [debit])
            #expect(try store.soloPackages(clientID: fixture.clientID).balances[Fixture.package] == 1)
        }
        for peer in [first, second] {
            try check(peer.store)
            try fixture.checkRetained(leftBatch + rightBatch + queue + priceBatch, on: peer)
        }
        try check(pending)
        try check(fixture.restoreLocal(from: first.store, expectedRemainingSessions: 1))
        try await fixture.checkCaughtUp()

        let recovered = try await fixture.restore(from: pending, expectedRemainingSessions: 1)
        let currentGroup = try #require(try recovered.second.store.clientGroups().first)
        let further = try recovered.second.store.book(groupID: group.id, expectedRevisionID: currentGroup.revisionID,
                                                       at: time("2026-12-17"))
        let batch = try await recovered.upload(recovered.second)
        let operation = try PracticeBookingSyncWire.booking(#require(batch.first))
        #expect(batch.count == 1 && operation.appointmentID == further.id && operation.group?.members.map(\.id) == combined)
        try await recovered.fetch([operation.id], on: recovered.first)
        #expect(try recovered.first.store.appointments() == [booked, further])
        try check(recovered.first.store)
        try await recovered.checkCaughtUp()
    }

    @Test func additionsWithAKnownDescendantStayHeld() async throws {
        let fixture = try await Fixture(maximumPeople: 4)
        let ids = try makeClients(["Cameron Example", "Morgan Example", "Sidney Example"], in: fixture.first.store)
        let group = try fixture.first.store.createClientGroup(memberIDs: [fixture.clientID, fixture.recipientID],
                                                               defaults: .init(duration: 60))
        let setup = try await fixture.upload(fixture.first)
        try await fixture.fetch(setup.map(\.operation.id), on: fixture.second)
        let left = try append([ids[0]], to: group, on: fixture.first.store)
        let leftHead = try append([ids[2]], to: left, on: fixture.first.store)
        let right = try append([ids[1]], to: group, on: fixture.second.store)
        let firstEntries = try await fixture.upload(fixture.first)
        let secondEntries = try await fixture.upload(fixture.second)
        #expect(Set(firstEntries.map(\.operation.id)) == Set([left.revisionID, leftHead.revisionID]))
        #expect(secondEntries.map(\.operation.id) == [right.revisionID])
        try await fixture.fetch([right.revisionID], on: fixture.first)
        try await fixture.fetch(firstEntries.map(\.operation.id), on: fixture.second)
        #expect(try fixture.first.store.clientGroups() == [leftHead])
        #expect(try fixture.second.store.clientGroups() == [right])
        for (peer, expected) in [(fixture.first, [right.revisionID]), (fixture.second, firstEntries.map(\.operation.id))] {
            #expect(try await fixture.pendingInventory(peer).isEmpty)
            try fixture.checkRetained(firstEntries + secondEntries, on: peer)
            let staged = try await peer.store.db.read { try PracticeBookingSyncEngineState.stagedReceipts(for: fixture.binding, in: $0) }
            let ids = try staged.map { try JSONDecoder().decode(PracticeSyncStoredOperation.self, from: $0).operation.id }
            #expect(Set(ids) == Set(expected))
        }
    }

    @Test(arguments: [false, true])
    func eitherPeerCanChooseTheOtherRosterWhenSiblingAdditionsExceedCapacity(chooseOnFirst: Bool) async throws {
        let fixture = try await Fixture(withThirdClient: true, maximumPeople: 3)
        let third = try #require(fixture.thirdClientID)
        let fourth = try #require(try makeClients(["Morgan Example"], in: fixture.first.store).first)
        let group = try fixture.first.store.createClientGroup(memberIDs: [fixture.clientID, fixture.recipientID],
                                                               defaults: .init(duration: 60))
        let setup = try await fixture.upload(fixture.first)
        try await fixture.fetch(setup.map(\.operation.id), on: fixture.second)
        let left = try append([third], to: group, on: fixture.first.store)
        let right = try append([fourth], to: group, on: fixture.second.store)
        let renamed = try fixture.first.store.updateGroupDefaults(groupID: group.id, expectedRevisionID: left.revisionID,
            defaults: .init(duration: 60, name: "Example renamed group"))
        let booked = try fixture.first.store.book(groupID: group.id, expectedRevisionID: renamed.revisionID, at: time("2026-12-10"))
        try fixture.first.store.setBookingConfirmation(true, for: booked)
        let bookedHistory = try fixture.first.store.bookingHistory(appointmentID: booked.id)
        let firstEntries = try await fixture.upload(fixture.first)
        let secondEntries = try await fixture.upload(fixture.second)
        try await fixture.fetch(Array(firstEntries.map(\.operation.id).reversed()), on: fixture.second)
        try await fixture.fetch([right.revisionID], on: fixture.first)
        let review = try #require(try fixture.first.store.reviewGroupMetadata(for: group.id))
        let field = try #require(review.fields.first)
        #expect(field.field == .members && review.fields.count == 1)
        #expect(field.observedHeads == [renamed.revisionID, right.revisionID])
        #expect(Set(field.options.map(\.id)) == [left.revisionID, right.revisionID])
        #expect(field.options.first { $0.id == left.revisionID }?.value == .members(left.members.map(\.id)))
        #expect(field.options.first { $0.id == right.revisionID }?.value == .members(right.members.map(\.id)))
        for peer in [fixture.first, fixture.second] {
            let current = try #require(try peer.store.clientGroups().first)
            #expect(current.members.map(\.id) == group.members.map(\.id))
            #expect(current.defaults.name == "Example renamed group")
            #expect(try peer.store.reviewGroupMetadata(for: group.id) == review)
            #expect(try peer.store.bookingHistory(appointmentID: booked.id) == bookedHistory)
            #expect(try peer.store.bookingStates().first?.phase == .confirmed)
            try fixture.checkRetained(firstEntries + secondEntries, on: peer)
            #expect(throws: ClientGroupError.groupChanged) {
                try peer.store.book(groupID: group.id, expectedRevisionID: current.revisionID, at: time("2026-12-17"))
            }
        }
        try await fixture.checkCaughtUp()
        let open = try fixture.restoreLocal(from: fixture.first.store)
        #expect(try open.reviewGroupMetadata(for: group.id) == review)
        #expect(try open.bookingHistory(appointmentID: booked.id) == bookedHistory)

        let chooser = chooseOnFirst ? fixture.first : fixture.second
        let receiver = chooseOnFirst ? fixture.second : fixture.first
        let picked = chooseOnFirst ? right : left
        let choiceID = UUID()
        try chooser.store.resolveGroupMetadata(group.id, choosing: picked.revisionID, in: field, id: choiceID)
        let submitted = try await fixture.pending(chooser)
        let choice = try PracticeGroupSync.Revision.decode(#require(submitted.first), zone: .gmt)
        #expect(submitted.map(\.operation.id) == [choiceID])
        #expect(choice.parents == field.observedHeads)
        #expect(choice.metadataChoice?.field == .members && choice.metadataChoice?.source == picked.revisionID)
        #expect(Set(choice.metadataChoice?.reviewed ?? []) == [left.revisionID, right.revisionID])
        #expect(choice.members.map(\.clientID) == picked.members.map(\.id))
        #expect(choice.defaults.name == "Example renamed group" && choice.ownerID == group.ownerID)
        let pending = try fixture.restoreLocal(from: chooser.store)
        #expect(try pending.prepareBackupExport().summary.pending == 1)
        #expect(try pending.clientGroups().first?.revisionID == choiceID)
        #expect(try pending.reviewGroupMetadata(for: group.id) == nil)
        #expect(try await fixture.upload(chooser) == submitted)
        try await fixture.fetch([choiceID], on: receiver)
        for peer in [chooser, receiver] {
            let settled = try #require(try peer.store.clientGroups().first)
            #expect(settled.members.map(\.id) == picked.members.map(\.id))
            #expect(settled.defaults.name == "Example renamed group" && settled.ownerID == group.ownerID)
            #expect(try peer.store.reviewGroupMetadata(for: group.id) == nil)
            #expect(try peer.store.bookingHistory(appointmentID: booked.id) == bookedHistory)
        }
        try await fixture.checkCaughtUp()

        let restored = try await fixture.restore(from: pending)
        let after = try #require(try restored.second.store.clientGroups().first)
        let next = try restored.second.store.book(groupID: after.id, expectedRevisionID: after.revisionID, at: time("2026-12-17"))
        let updates = try await restored.upload(restored.second)
        let recorded = try PracticeBookingSyncWire.booking(#require(updates.first))
        #expect(updates.count == 1 && recorded.group?.members.map(\.id) == picked.members.map(\.id))
        try await restored.fetch([recorded.id], on: restored.first)
        #expect(try restored.first.store.appointments() == [booked, next])
        #expect(try restored.first.store.bookingHistory(appointmentID: booked.id) == bookedHistory)
        try await restored.checkCaughtUp()
    }

    @Test(arguments: [false, true])
    func opposingRosterChoicesReopenWhileTheIndependentNameReviewRemainsOpen(differentPricing: Bool) async throws {
        let fixture = try await Fixture(withThirdClient: true, maximumPeople: 3)
        let third = try #require(fixture.thirdClientID)
        let fourth = try #require(try makeClients(["Morgan Example"], in: fixture.first.store).first)
        let group = try fixture.first.store.createClientGroup(memberIDs: [fixture.clientID, fixture.recipientID], defaults: .init(duration: 60))
        let setup = try await fixture.upload(fixture.first)
        try await fixture.fetch(setup.map(\.operation.id), on: fixture.second)
        let left = try append([third], to: group, on: fixture.first.store)
        if differentPricing {
            let current = try fixture.second.store.sessionPricing()
            _ = try fixture.second.store.editSessionPricing(.init(durations: [60], maximumPeople: 4, plans: [fixture.originalPlan]),
                                                             expectedRevisionID: current.revisionID)
            let pricing = try await fixture.upload(fixture.second)
            try await fixture.fetch(pricing.map(\.operation.id), on: fixture.first)
        }
        let right = try append([fourth], to: group, on: fixture.second.store)
        _ = try fixture.first.store.updateGroupDefaults(groupID: group.id, expectedRevisionID: left.revisionID,
            defaults: .init(duration: 60, name: "Example morning group"))
        _ = try fixture.second.store.updateGroupDefaults(groupID: group.id, expectedRevisionID: right.revisionID,
            defaults: .init(duration: 60, name: "Example evening group"))
        let first = try await fixture.upload(fixture.first)
        let second = try await fixture.upload(fixture.second)
        let leftEvidence = try PracticeGroupSync.Revision.decode(#require(first.first { $0.operation.id == left.revisionID }), zone: .gmt)
        let rightEvidence = try PracticeGroupSync.Revision.decode(#require(second.first { $0.operation.id == right.revisionID }), zone: .gmt)
        #expect(leftEvidence.rosterEvidence?.maximumPeople == 3)
        #expect(rightEvidence.rosterEvidence?.maximumPeople == (differentPricing ? 4 : 3))
        try await fixture.fetch(first.map(\.operation.id), on: fixture.second)
        try await fixture.fetch(second.map(\.operation.id), on: fixture.first)
        let initial = try #require(try fixture.first.store.reviewGroupMetadata(for: group.id))
        let roster = try #require(initial.fields.first { $0.field == .members })
        let name = try #require(initial.fields.first { $0.field == .name })
        let open = try fixture.restoreLocal(from: fixture.first.store)
        #expect(try open.reviewGroupMetadata(for: group.id) == initial)
        let choiceFromFirst = UUID()
        let choiceFromSecond = UUID()
        try fixture.first.store.resolveGroupMetadata(group.id, choosing: right.revisionID, in: roster, id: choiceFromFirst)
        try fixture.second.store.resolveGroupMetadata(group.id, choosing: left.revisionID, in: roster, id: choiceFromSecond)
        let pending = try fixture.restoreLocal(from: fixture.first.store)
        #expect(try pending.prepareBackupExport().summary.pending == 1)
        #expect(try pending.clientGroups().first?.members == right.members)
        #expect(try pending.reviewGroupMetadata(for: group.id)?.fields.map(\.id) == [.name])
        _ = try await fixture.upload(fixture.first)
        _ = try await fixture.upload(fixture.second)
        try await fixture.fetch([choiceFromFirst], on: fixture.second)
        try await fixture.fetch([choiceFromSecond], on: fixture.first)
        let reopened = try #require(try fixture.first.store.reviewGroupMetadata(for: group.id))
        let reopenedRoster = try #require(reopened.fields.first { $0.field == .members })
        #expect(Set(reopenedRoster.options.map(\.id)) == [choiceFromFirst, choiceFromSecond])
        #expect(reopened.fields.first { $0.field == .name }?.options == name.options)
        #expect(try fixture.second.store.reviewGroupMetadata(for: group.id) == reopened)
        #expect(try fixture.first.store.clientGroups().first?.members == group.members)
        #expect(try fixture.second.store.clientGroups().first?.members == group.members)
        try await fixture.checkCaughtUp()

        let finalID = UUID()
        try fixture.first.store.resolveGroupMetadata(group.id, choosing: choiceFromSecond, in: reopenedRoster, id: finalID)
        let outbound = try await fixture.upload(fixture.first)
        #expect(outbound.map(\.operation.id) == [finalID])
        try await fixture.fetch([finalID], on: fixture.second)
        for peer in [fixture.first, fixture.second] {
            #expect(try peer.store.clientGroups().first?.members == left.members)
            let remaining = try #require(try peer.store.reviewGroupMetadata(for: group.id))
            #expect(remaining.fields.map(\.field) == [.name])
            #expect(remaining.fields.first?.options == name.options)
        }
        try await fixture.checkCaughtUp()
    }

    private func makeClients(_ names: [String], in store: PracticeStore) throws -> [UUID] {
        try names.map { try store.addClientProfile(name: $0).client.id }
    }

    private func append(_ members: [UUID], to group: ClientGroup, on store: PracticeStore) throws -> ClientGroup {
        try store.updateGroupDefaults(groupID: group.id, expectedRevisionID: group.revisionID,
                                      defaults: group.defaults, adding: members)
    }

    private func time(_ date: String) throws -> AppointmentTime {
        try AppointmentTime(civilDate: date, minuteOfDay: 540, zone: .gmt, duration: 60)
    }
}
