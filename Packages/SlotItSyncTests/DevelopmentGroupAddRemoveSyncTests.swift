import Foundation
import SlotItDomain
@testable import SlotItStore
import Testing

@MainActor
struct DevelopmentGroupAddRemoveSyncTests {
    private typealias Fixture = DevelopmentProfileCloudFixture

    @Test(arguments: [false, true])
    func disjointAddAndRemoveMergeWithoutChangingTheBookedRosterOrPayer(removalArrivesFirst: Bool) async throws {
        let fixture = try await Fixture(withThirdClient: true, maximumPeople: 4)
        let base = try await prepare(fixture)
        let edits = try await editRoster(base, on: fixture, removalCapacity: 3)
        let merging = removalArrivesFirst ? fixture.first : fixture.second
        let other = removalArrivesFirst ? fixture.second : fixture.first
        let incoming = removalArrivesFirst ? edits.removal : edits.addition
        let missing = removalArrivesFirst ? edits.addition : edits.removal
        try await fixture.fetch([incoming.revisionID], on: merging)
        let outbound = try await fixture.pending(merging)
        let receipt = try #require(outbound.first)
        let combined = try PracticeGroupSync.Revision.decode(receipt, zone: .gmt)
        let expected = [fixture.clientID, base.survivor, base.newMember]
        #expect(outbound.count == 1 && combined.parents == [edits.addition.revisionID, edits.removal.revisionID])
        #expect(combined.rosterEvidence == .init(kind: .merge, pricingRevisionID: edits.removalPricing, maximumPeople: 3))
        #expect(combined.members.map(\.clientID) == expected && combined.members.map(\.position) == [0, 2, 3])
        #expect(combined.ownerID == base.group.ownerID && combined.defaults == base.group.defaults)
        let pending = try fixture.restoreLocal(from: merging.store, expectedRemainingSessions: 1)
        #expect(try pending.prepareBackupExport().summary.pending == 1)
        #expect(try await fixture.upload(merging) == outbound)
        try await fixture.fetch([receipt.operation.id], on: other)
        #expect(try other.store.clientGroups().first?.revisionID == incoming.revisionID)
        try await fixture.fetch([missing.revisionID, receipt.operation.id], on: other)

        func check(_ store: PracticeStore) throws {
            let current = try #require(try store.clientGroups().first)
            #expect(current.revisionID == receipt.operation.id && current.members.map(\.id) == expected)
            #expect(current.ownerID == base.group.ownerID && current.defaults == base.group.defaults)
            #expect(try store.reviewGroupMetadata(for: base.group.id) == nil)
            try checkPaid(base, in: store, fixture: fixture)
        }
        for peer in [merging, other] {
            try check(peer.store)
            try fixture.checkRetained(edits.entries + outbound, on: peer)
        }
        try check(pending)
        try check(fixture.restoreLocal(from: other.store, expectedRemainingSessions: 1))
        try await fixture.checkCaughtUp()

        let recovered = try await fixture.restore(from: pending, expectedRemainingSessions: 1)
        let future = try recovered.second.store.book(groupID: base.group.id, expectedRevisionID: receipt.operation.id,
                                                       at: time("2026-12-17"))
        let sent = try await recovered.upload(recovered.second)
        let booked = try PracticeBookingSyncWire.booking(#require(sent.first))
        #expect(sent.count == 1 && booked.appointmentID == future.id)
        #expect(booked.group?.members.map(\.id) == expected)
        try await recovered.fetch([booked.id], on: recovered.first)
        #expect(try recovered.first.store.appointments() == [base.visit, future])
        try check(recovered.first.store)
        try await recovered.checkCaughtUp()
    }

    @Test(arguments: [false, true])
    func aLowerRemovalCapacityRequiresEitherPeerToChooseAnExactRoster(keepAddition: Bool) async throws {
        let fixture = try await Fixture(withThirdClient: true, maximumPeople: 4)
        let base = try await prepare(fixture)
        let edits = try await editRoster(base, on: fixture, removalCapacity: 2)
        let add = fixture.first, remove = fixture.second
        try await fixture.fetch([edits.addition.revisionID], on: remove)
        try await fixture.fetch([edits.removal.revisionID], on: add)
        let review = try #require(try add.store.reviewGroupMetadata(for: base.group.id))
        let field = try #require(review.fields.first)
        #expect(field.field == .members && field.observedHeads == [edits.addition.revisionID, edits.removal.revisionID])
        #expect(field.options.first { $0.id == edits.addition.revisionID }?.value == .members(edits.addition.members.map(\.id)))
        #expect(field.options.first { $0.id == edits.removal.revisionID }?.value == .members(edits.removal.members.map(\.id)))
        for peer in [add, remove] {
            #expect(try peer.store.reviewGroupMetadata(for: base.group.id) == review)
            #expect(try peer.store.clientGroups().first?.members == base.group.members)
            let open = try fixture.restoreLocal(from: peer.store, expectedRemainingSessions: 1)
            #expect(try open.reviewGroupMetadata(for: base.group.id) == review)
            try checkPaid(base, in: open, fixture: fixture)
        }
        let chooser = keepAddition ? remove : add
        let receiver = keepAddition ? add : remove
        let picked = keepAddition ? edits.addition : edits.removal
        let id = UUID()
        try chooser.store.resolveGroupMetadata(base.group.id, choosing: picked.revisionID, in: field, id: id)
        let submitted = try await fixture.pending(chooser)
        let selected = try PracticeGroupSync.Revision.decode(#require(submitted.first), zone: .gmt)
        #expect(submitted.map(\.operation.id) == [id] && selected.parents == field.observedHeads)
        #expect(selected.metadataChoice?.source == picked.revisionID && selected.members.map(\.clientID) == picked.members.map(\.id))
        let pending = try fixture.restoreLocal(from: chooser.store, expectedRemainingSessions: 1)
        #expect(try pending.prepareBackupExport().summary.pending == 1)
        #expect(try await fixture.upload(chooser) == submitted)
        try await fixture.fetch([id, id], on: receiver)
        for store in [chooser.store, receiver.store, pending] {
            #expect(try store.clientGroups().first?.members == picked.members)
            #expect(try store.clientGroups().first?.ownerID == base.group.ownerID)
            #expect(try store.reviewGroupMetadata(for: base.group.id) == nil)
            try checkPaid(base, in: store, fixture: fixture)
        }
        try await fixture.checkCaughtUp()
    }

    @Test(arguments: [false, true])
    func removingAProposedOwnerRequiresAnExactChoiceAboutMembersAndOwner(keepTransfer: Bool) async throws {
        let fixture = try await Fixture(withThirdClient: true, maximumPeople: 4)
        let base = try await prepare(fixture)
        let removalPeer = fixture.first, transferPeer = fixture.second
        let removed = try removalPeer.store.updateGroupDefaults(groupID: base.group.id, expectedRevisionID: base.group.revisionID,
                                                                defaults: base.group.defaults, removing: fixture.recipientID)
        let transferred = try transferPeer.store.transferGroupOwnership(groupID: base.group.id, expectedRevisionID: base.group.revisionID,
                                                                         to: fixture.recipientID)
        let renamed = try transferPeer.store.updateGroupDefaults(groupID: base.group.id, expectedRevisionID: transferred.revisionID,
            defaults: .init(duration: 60, name: "Independently renamed example team"))
        let removals = try await fixture.upload(removalPeer), transfers = try await fixture.upload(transferPeer)
        #expect(removals.map(\.operation.id) == [removed.revisionID] && Set(transfers.map(\.operation.id)) == [transferred.revisionID, renamed.revisionID])
        try await fixture.fetch([renamed.revisionID, transferred.revisionID], on: removalPeer)
        try await fixture.fetch([removed.revisionID], on: transferPeer)
        let review = try #require(try removalPeer.store.reviewGroupMetadata(for: base.group.id))
        let field = try #require(review.fields.first)
        #expect(review.fields.count == 1 && field.field == .members && review.defaults == renamed.defaults)
        #expect(field.observedHeads == [removed.revisionID, renamed.revisionID])
        #expect(field.options.allSatisfy { $0.disbandDetails == nil })
        #expect(field.options.first { $0.id == removed.revisionID }?.value ==
            .groupDisposition(members: removed.members.map(\.id), ownerID: base.group.ownerID))
        #expect(field.options.first { $0.id == transferred.revisionID }?.value ==
            .groupDisposition(members: base.group.members.map(\.id), ownerID: fixture.recipientID))
        for peer in [removalPeer, transferPeer] {
            #expect(try peer.store.reviewGroupMetadata(for: base.group.id) == review)
            let visible = try #require(try peer.store.clientGroups().first)
            #expect(visible.members == base.group.members && visible.ownerID == base.group.ownerID)
            #expect(throws: ClientGroupError.groupChanged) {
                try peer.store.book(groupID: base.group.id, expectedRevisionID: visible.revisionID, at: time("2026-12-17"))
            }
            let open = try fixture.restoreLocal(from: peer.store, expectedRemainingSessions: 1)
            #expect(try open.reviewGroupMetadata(for: base.group.id) == review)
            try checkPaid(base, in: open, fixture: fixture)
        }

        let chooser = keepTransfer ? removalPeer : transferPeer
        let receiver = keepTransfer ? transferPeer : removalPeer
        let picked = keepTransfer ? transferred : removed
        let choice = UUID()
        try chooser.store.resolveGroupMetadata(base.group.id, choosing: picked.revisionID, in: field, id: choice)
        let outbound = try await fixture.pending(chooser)
        let decision = try PracticeGroupSync.Revision.decode(#require(outbound.first), zone: .gmt)
        #expect(outbound.map(\.operation.id) == [choice] && decision.parents == field.observedHeads)
        #expect(decision.metadataChoice?.source == picked.revisionID && decision.ownerID == picked.ownerID)
        #expect(decision.members.map(\.clientID) == picked.members.map(\.id) && decision.defaults == renamed.defaults)
        let pending = try fixture.restoreLocal(from: chooser.store, expectedRemainingSessions: 1)
        #expect(try pending.prepareBackupExport().summary.pending == 1)
        #expect(try await fixture.upload(chooser) == outbound)
        try await fixture.fetch([choice, choice], on: receiver)
        for store in [chooser.store, receiver.store, pending] {
            let group = try #require(try store.clientGroups().first)
            #expect(group.members == picked.members && group.ownerID == picked.ownerID && group.defaults == renamed.defaults)
            #expect(try store.reviewGroupMetadata(for: base.group.id) == nil)
            try checkPaid(base, in: store, fixture: fixture)
        }
        try await fixture.checkCaughtUp()

        let recovered = try await fixture.restore(from: pending, expectedRemainingSessions: 1)
        let following = try recovered.second.store.book(groupID: base.group.id, expectedRevisionID: choice, at: time("2026-12-17"))
        let update = try await recovered.upload(recovered.second)
        let booking = try PracticeBookingSyncWire.booking(#require(update.first))
        #expect(update.count == 1 && booking.appointmentID == following.id && booking.group?.members.map(\.id) == picked.members.map(\.id))
        try await recovered.fetch([booking.id], on: recovered.first)
        #expect(try recovered.first.store.clientGroups().first?.ownerID == picked.ownerID)
        #expect(try recovered.first.store.appointments() == [base.visit, following])
        try checkPaid(base, in: recovered.first.store, fixture: fixture)
        try await recovered.checkCaughtUp()
    }

    private struct Base {
        let group: ClientGroup
        let survivor: UUID
        let newMember: UUID
        let visit: Appointment
        let history: [BookingOperation]
        let debit: LedgerEntry
    }

    private func prepare(_ fixture: Fixture) async throws -> Base {
        let first = fixture.first
        let survivor = try #require(fixture.thirdClientID)
        let newcomer = try first.store.addClientProfile(name: "Morgan Example").client.id
        let group = try first.store.createClientGroup(memberIDs: [fixture.clientID, fixture.recipientID, survivor],
                                                      defaults: .init(duration: 60, name: "Example team"))
        let visit = try first.store.book(groupID: group.id, expectedRevisionID: group.revisionID, at: time("2026-12-02"))
        try first.store.setBookingConfirmation(true, for: visit)
        let session = try first.store.groupAttendanceSession(for: visit)
        let attendance = try first.store.previewGroupAttendance([fixture.clientID], in: session)
        let id = UUID()
        _ = try first.store.saveGroupAttendance(attendance, in: session, id: id)
        let bookings = try await fixture.upload(first)
        try await fixture.fetch(bookings.map(\.operation.id), on: fixture.second)
        let payments = try await fixture.upload(first)
        try await fixture.fetch(payments.map(\.operation.id), on: fixture.second)
        let debit = try PracticeLedgerSyncWire.decode(#require(payments.first { $0.operation.id == id })).entry
        return .init(group: group, survivor: survivor, newMember: newcomer, visit: visit,
                     history: try first.store.bookingHistory(appointmentID: visit.id), debit: debit)
    }

    private func editRoster(_ base: Base, on fixture: Fixture, removalCapacity: Int) async throws
        -> (addition: ClientGroup, removal: ClientGroup, removalPricing: UUID, entries: [PracticeSyncStoredOperation]) {
        let first = fixture.first, second = fixture.second
        let oldPrice = try #require(try first.store.sessionPricing().revisionID)
        let original = base.group
        let add = try first.store.updateGroupDefaults(groupID: original.id, expectedRevisionID: original.revisionID,
                                                      defaults: original.defaults, adding: [base.newMember])
        let offer = try second.store.sessionPricing()
        let plan = fixture.originalPlan
        let narrowed = SessionPricing.Plan(id: plan.id, name: plan.name, prices: plan.prices.filter { $0.people <= removalCapacity })
        let price = try second.store.saveSessionPricing(.init(durations: [60], maximumPeople: removalCapacity, plans: [narrowed]),
                                                        expectedRevisionID: offer.revisionID)
        let remove = try second.store.updateGroupDefaults(groupID: original.id, expectedRevisionID: original.revisionID,
                                                          defaults: original.defaults, removing: fixture.recipientID)
        #expect(try await fixture.pending(second).map(\.operation.id) == [price])
        let pricing = try await fixture.upload(second)
        try await fixture.fetch(pricing.map(\.operation.id), on: first)
        let added = try await fixture.upload(first), removed = try await fixture.upload(second)
        #expect(added.map(\.operation.id) == [add.revisionID] && removed.map(\.operation.id) == [remove.revisionID])
        let addition = try PracticeGroupSync.Revision.decode(#require(added.first), zone: .gmt)
        let removal = try PracticeGroupSync.Revision.decode(#require(removed.first), zone: .gmt)
        #expect(addition.parents == [original.revisionID] && removal.parents == addition.parents)
        #expect(addition.rosterEvidence == .init(kind: .addition, pricingRevisionID: oldPrice, maximumPeople: 4))
        #expect(removal.rosterEvidence == .init(kind: .removal, pricingRevisionID: price, maximumPeople: removalCapacity))
        #expect(removal.members.map(\.clientID) == [fixture.clientID, base.survivor] && removal.members.map(\.position) == [0, 2])
        return (add, remove, price, added + removed)
    }

    private func checkPaid(_ base: Base, in store: PracticeStore, fixture: Fixture) throws {
        #expect(try store.bookingHistory(appointmentID: base.visit.id) == base.history)
        let booking = try #require(try store.bookingStates().first { $0.id == base.visit.id })
        #expect(booking.phase == .confirmed && booking.group == base.group.roster)
        let payment = try #require(try store.groupAttendanceReviews()[base.visit.id])
        #expect(payment.headIDs == [base.debit.id] && payment.decision?.payerID == fixture.clientID)
        #expect(payment.decision?.purchaseID == fixture.purchaseID)
        #expect(try store.ledgerHistory().filter { $0.id == base.debit.id } == [base.debit])
        #expect(try store.soloPackages(clientID: fixture.clientID).balances[Fixture.package] == 1)
    }

    private func time(_ date: String) throws -> AppointmentTime {
        try .init(civilDate: date, minuteOfDay: 540, zone: .gmt, duration: 60)
    }
}
