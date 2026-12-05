import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
import Testing

@MainActor
struct DevelopmentParallelGroupDisbandSyncTests {
    enum Delivery: Sendable, Equatable, CaseIterable {
        case purchaseFirst, disbandsFirst, siblingAfterChoice
    }

    @Test(arguments: Delivery.allCases)
    func equivalentDisbandsKeepOneCreditReview(delivery: Delivery) async throws {
        let fixture = try await DevelopmentProfileCloudFixture(maximumPeople: 2)
        let first = fixture.first, second = fixture.second
        let group = try first.store.createClientGroup(memberIDs: [fixture.clientID, fixture.recipientID],
                                                      defaults: .init(duration: 60, name: "Example original name"))
        let time = try AppointmentTime(civilDate: "2026-12-10", minuteOfDay: 540, zone: .gmt, duration: 60)
        let series = try first.store.bookRepeatingAppointment(groupID: group.id, expectedRevisionID: group.revisionID,
                                                              startingAt: time, recurrence: .weekly)
        let visit = series.firstVisit
        let slotID = series.slot.id
        try first.store.setBookingConfirmation(true, for: visit)
        let setup = try await fixture.upload(first)
        try await fixture.fetch(setup.map(\.operation.id), on: second)
        let confirmed = try #require(try first.store.bookingStates().first { $0.id == visit.id })
        #expect(confirmed.phase == .confirmed)
        let buyer = try await fixture.anotherPeer()

        let a = try #require(UUID(uuidString: "10000000-0000-0000-0000-000000000001"))
        let b = try #require(UUID(uuidString: "20000000-0000-0000-0000-000000000001"))
        try first.store.disbandGroup(first.store.previewGroupDisband(groupID: group.id), id: a)
        try second.store.disbandGroup(second.store.previewGroupDisband(groupID: group.id), id: b)
        let firstBatch = try await fixture.upload(first)
        let secondBatch = try await fixture.upload(second)
        #expect(firstBatch.map(\.operation.id) == [a] && secondBatch.map(\.operation.id) == [b])
        let firstDisband = try PracticeGroupSync.Revision.decode(#require(firstBatch.first), zone: .gmt)
        let secondDisband = try PracticeGroupSync.Revision.decode(#require(secondBatch.first), zone: .gmt)
        let firstEffects = try #require(firstDisband.disband)
        let secondEffects = try #require(secondDisband.disband)
        #expect(try firstEffects.hasSameCalendarEffects(as: secondEffects))
        let firstCancellation = try PracticeBookingSyncWire.booking(#require(firstEffects.bookingReceipts.first))
        let secondCancellation = try PracticeBookingSyncWire.booking(#require(secondEffects.bookingReceipts.first))
        #expect(firstCancellation.id != secondCancellation.id)
        #expect(firstCancellation.predecessors == confirmed.headIDs && secondCancellation.predecessors == confirmed.headIDs)
        let endIDs = Set(firstEffects.ends.map(\.id) + secondEffects.ends.map(\.id))
        #expect(endIDs.count == 2)

        let renamed = try buyer.store.updateGroupDefaults(groupID: group.id, expectedRevisionID: group.revisionID,
            defaults: .init(duration: 60, name: "Independent example name"))
        let account = PackagePurchaseAccount.group(group.id)
        let package = GroupPackage(duration: 60, people: 2)
        let offer = try buyer.store.packagePurchaseOffer(for: account)
        let quote = try #require(offer.quote(package, sessions: 1, date: "2026-12-01"))
        let purchase = UUID()
        _ = try buyer.store.recordPackagePurchase(quote, for: account, id: purchase)
        let buyerBatch = try await fixture.upload(buyer)
        #expect(Set(buyerBatch.map(\.operation.id)) == [renamed.revisionID, purchase])

        let assignment = UUID()
        switch delivery {
        case .purchaseFirst:
            try await fixture.fetch([purchase], on: first)
            #expect(try first.store.reviewGroupMetadata(for: group.id)?.fields.first?.options.map(\.id).contains(a) == true)
            try await fixture.fetch([b, renamed.revisionID], on: first)
            try await fixture.fetch([a, renamed.revisionID, purchase], on: second)
        case .disbandsFirst:
            try await fixture.fetch([b], on: first)
            #expect(try first.store.disbandedClientGroups().map(\.id) == [group.id])
            #expect(try first.store.bookingStates().first?.phase == .cancelled)
            try await fixture.fetch([renamed.revisionID, purchase], on: first)
            try await fixture.fetch([purchase, a, renamed.revisionID], on: second)
        case .siblingAfterChoice:
            try await fixture.fetch([renamed.revisionID, purchase], on: first)
            let before = try #require(try first.store.reviewGroupMetadata(for: group.id)?.fields.first)
            try first.store.movePackageCredit(from: account, to: fixture.recipientID, package: package,
                                             sessions: 1, expectedBalance: 1, id: assignment)
            #expect(try await fixture.upload(first).map(\.operation.id) == [assignment])
            let earlier = UUID()
            try first.store.resolveGroupMetadata(group.id, choosing: a, in: before, id: earlier)
            let earlierBatch = try await fixture.upload(first)
            let earlierChoice = try PracticeGroupSync.Revision.decode(#require(earlierBatch.first), zone: .gmt)
            #expect(earlierChoice.metadataChoice?.disbandCredit?.observedDisbands == [a])
            #expect(try first.store.disbandedClientGroups().map(\.id) == [group.id])
            try await fixture.fetch([b], on: first)
            try await fixture.fetch([earlier, earlier], on: second)
            try fixture.checkRetained(earlierBatch, on: second)
            #expect(try second.store.reviewGroupMetadata(for: group.id) == nil)
            #expect(try second.store.bookingStates().first?.phase == .cancelled)
            try await fixture.fetch([assignment, purchase, a, renamed.revisionID], on: second)
        }

        let review = try #require(try first.store.reviewGroupMetadata(for: group.id))
        let field = try #require(review.fields.first)
        #expect(review.fields.count == 1 && review.defaults.name == renamed.defaults.name)
        #expect(Set(field.options.map(\.id)) == [a, group.revisionID])
        let closeOption = try #require(field.options.first { $0.id == a })
        #expect(closeOption.sourceIDs == [a, b])
        #expect(closeOption.value == .groupDisposition(members: [], ownerID: group.ownerID, cutoffs: 1, cancellations: 1))
        for peer in [first, second] {
            #expect(try peer.store.reviewGroupMetadata(for: group.id) == review)
            #expect(try peer.store.bookingStates().first?.phase == .confirmed)
            #expect(try peer.store.standingSlots().first?.endsBefore == nil)
            #expect(try peer.store.clientGroups().first?.defaults.name == renamed.defaults.name)
            try fixture.checkRetained(firstBatch + secondBatch + buyerBatch, on: peer)
        }
        try await fixture.checkCaughtUp()

        let copy = try fixture.restoreLocal(from: second.store, expectedRemainingSessions: 3)
        #expect(try copy.reviewGroupMetadata(for: group.id) == review)
        if delivery != .siblingAfterChoice {
            #expect(throws: ClientGroupError.groupDisbandNeedsReview) {
                try second.store.resolveGroupMetadata(group.id, choosing: a, in: field)
            }
            try second.store.movePackageCredit(from: account, to: fixture.recipientID, package: package,
                                              sessions: 1, expectedBalance: 1, id: assignment)
            #expect(try await fixture.upload(second).map(\.operation.id) == [assignment])
            try await fixture.fetch([assignment], on: first)
        }
        #expect(try second.store.reviewGroupMetadata(for: group.id) == review)
        let id = UUID()
        try second.store.resolveGroupMetadata(group.id, choosing: a, in: field, id: id)
        let pending = try fixture.restoreLocal(from: second.store, expectedRemainingSessions: 3)
        #expect(try pending.prepareBackupExport().summary.pending == 1)
        let sent = try await fixture.upload(second)
        let decision = try PracticeGroupSync.Revision.decode(#require(sent.first), zone: .gmt)
        #expect(sent.map(\.operation.id) == [id] && decision.parents == field.observedHeads)
        #expect(decision.metadataChoice?.reviewed == Set([a, b, group.revisionID]).sorted(by: GroupMetadataHistory.less))
        #expect(decision.metadataChoice?.source == a && decision.metadataChoice?.disbandCredit?.observedDisbands == [a, b])
        #expect(decision.metadataChoice?.disbandCredit?.credit.observedIDs == [purchase, assignment])
        try await fixture.fetch([id, id], on: first)
        for store in [first.store, second.store, pending] {
            #expect(try store.reviewGroupMetadata(for: group.id) == nil)
            #expect(try store.clientGroups().isEmpty)
            #expect(try store.disbandedClientGroups().map(\.defaults.name) == [renamed.defaults.name])
            #expect(try store.bookingStates().first { $0.id == visit.id }?.headIDs == [firstCancellation.id])
            let history = try store.bookingHistory(appointmentID: visit.id)
            #expect(history.contains(firstCancellation) && history.contains(secondCancellation))
            #expect(try store.standingSlots().first?.endsBefore == firstEffects.ends.first?.effectiveDate)
            let savedEnds = try await store.db.read { db in
                try Set(UUID.fetchAll(db, sql: "SELECT id FROM standing_slot_end WHERE standing_id = ?", arguments: [slotID]))
            }
            #expect(savedEnds == endIDs)
            #expect(try store.soloPackages(clientID: fixture.recipientID).balances[package] == 1)
        }
        try await fixture.checkCaughtUp()

        let recovered = try await fixture.restore(from: pending, expectedRemainingSessions: 3)
        let next = try recovered.edit(recovered.second) { $0.notes = "Example edit after disband recovery" }
        #expect(try await recovered.upload(recovered.second).map(\.operation.id) == [next])
        try await recovered.fetch([next], on: recovered.first)
        #expect(try recovered.first.store.reviewGroupMetadata(for: group.id) == nil)
        #expect(try recovered.first.store.bookingStates().first { $0.id == visit.id }?.headIDs == [firstCancellation.id])
        try await recovered.checkCaughtUp()
    }
}
