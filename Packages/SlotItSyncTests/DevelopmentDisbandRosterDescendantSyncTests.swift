import Foundation
import SlotItDomain
@testable import SlotItStore
import Testing

@MainActor
struct DevelopmentDisbandRosterDescendantSyncTests {
    @Test func backupRetainsAReaddedMemberAtTheSamePositionDuringReview() async throws {
        let fixture = try await DevelopmentProfileCloudFixture(maximumPeople: 2)
        let disbander = fixture.first, editor = fixture.second
        let group = try disbander.store.createClientGroup(memberIDs: [fixture.clientID, fixture.recipientID],
                                                           defaults: .init(duration: 60))
        let setup = try await fixture.upload(disbander)
        try await fixture.fetch(setup.map(\.operation.id), on: editor)
        let closure = UUID()
        try disbander.store.disbandGroup(disbander.store.previewGroupDisband(groupID: group.id), id: closure)
        let removed = try editor.store.updateGroupDefaults(groupID: group.id, expectedRevisionID: group.revisionID,
            defaults: group.defaults, removing: fixture.recipientID)
        let readded = try editor.store.updateGroupDefaults(groupID: group.id, expectedRevisionID: removed.revisionID,
            defaults: group.defaults, adding: [fixture.recipientID])
        #expect(readded.members == group.members)
        let closeReceipts = try await fixture.upload(disbander)
        let rosterReceipts = try await fixture.upload(editor)
        try await fixture.fetch([readded.revisionID, removed.revisionID], on: disbander)
        try await fixture.fetch([closure], on: editor)
        let review = try #require(try editor.store.reviewGroupMetadata(for: group.id))
        let field = try #require(review.fields.first)
        #expect(Set(field.options.map(\.id)) == [closure, readded.revisionID])
        for peer in [disbander, editor] {
            try fixture.checkRetained(closeReceipts + rosterReceipts, on: peer)
            let backup = try fixture.restoreLocal(from: peer.store)
            #expect(try backup.reviewGroupMetadata(for: group.id) == review)
            #expect(try backup.clientGroups().first?.members == group.members)
        }
        try await fixture.checkCaughtUp()
    }

    @Test(arguments: [false, true])
    func disbandReviewKeepsExactClosureOrLatestActiveRoster(keepDisband: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture(withThirdClient: true, maximumPeople: 3)
        let disbander = fixture.first, editor = fixture.second
        let newOwner = try #require(fixture.thirdClientID)
        let group = try disbander.store.createClientGroup(memberIDs: [fixture.clientID, fixture.recipientID],
            defaults: .init(duration: 60, name: "Original example group"))
        let past = try disbander.store.book(groupID: group.id, expectedRevisionID: group.revisionID,
                                            at: Self.time("2026-12-01"))
        let session = try disbander.store.groupAttendanceSession(for: past)
        let paid = try disbander.store.previewGroupAttendance([fixture.clientID], in: session)
        let debit = UUID()
        _ = try disbander.store.saveGroupAttendance(paid, in: session, id: debit)
        let future = try disbander.store.bookRepeatingAppointment(groupID: group.id, expectedRevisionID: group.revisionID,
            startingAt: Self.time("2026-12-10"), recurrence: .weekly)
        try disbander.store.setBookingConfirmation(true, for: future.firstVisit)
        let roots = try await fixture.upload(disbander)
        try await fixture.fetch(roots.map(\.operation.id), on: editor)
        let ledger = try await fixture.upload(disbander)
        try await fixture.fetch(ledger.map(\.operation.id), on: editor)
        let originalVisit = try #require(try disbander.store.bookingStates().first { $0.id == future.firstVisit.id })

        let close = UUID()
        try disbander.store.disbandGroup(disbander.store.previewGroupDisband(groupID: group.id), id: close)
        let added = try editor.store.updateGroupDefaults(groupID: group.id, expectedRevisionID: group.revisionID,
            defaults: group.defaults, adding: [newOwner])
        let transferred = try editor.store.transferGroupOwnership(groupID: group.id, expectedRevisionID: added.revisionID,
                                                                   to: newOwner)
        let removed = try editor.store.updateGroupDefaults(groupID: group.id, expectedRevisionID: transferred.revisionID,
            defaults: group.defaults, removing: fixture.recipientID)
        let renamed = try editor.store.updateGroupDefaults(groupID: group.id, expectedRevisionID: removed.revisionID,
            defaults: .init(duration: 60, name: "Independent example name"))
        let closing = try await fixture.upload(disbander)
        let editing = try await fixture.upload(editor)
        #expect(closing.map(\.operation.id) == [close])
        let authored = [added, transferred, removed, renamed]
        #expect(Set(editing.map(\.operation.id)) == Set(authored.map(\.revisionID)))
        for (authored, parent) in zip(authored, [group, added, transferred, removed]) {
            let receipt = try #require(editing.first { $0.operation.id == authored.revisionID })
            let revision = try PracticeGroupSync.Revision.decode(receipt, zone: .gmt)
            #expect(revision.parents == [parent.revisionID])
            #expect(revision.members.map(\.clientID) == authored.members.map(\.id) && revision.ownerID == authored.ownerID)
            #expect(revision.defaults == authored.defaults)
        }
        let closure = try PracticeGroupSync.Revision.decode(#require(closing.first), zone: .gmt)
        let effects = try #require(closure.disband)
        let cancellation = try PracticeBookingSyncWire.booking(#require(effects.bookingReceipts.first))
        #expect(closure.parents == [group.revisionID] && closure.members.isEmpty)
        #expect(effects.ends.count == 1 && effects.ends.first?.standingID == future.slot.id)
        #expect(effects.ends.first?.effectiveDate == "2026-12-10")
        #expect(effects.bookingReceipts.count == 1 && cancellation.appointmentID == future.firstVisit.id)
        #expect(cancellation.predecessors == originalVisit.headIDs)
        let cancelledVisit = try #require(effects.cancellations.first)
        #expect(Set(cancelledVisit.confirmations) == originalVisit.confirmationIDs)

        let late = [renamed.revisionID, removed.revisionID, transferred.revisionID]
        if keepDisband {
            try await fixture.fetch([added.revisionID], on: disbander)
            let initial = try #require(try disbander.store.reviewGroupMetadata(for: group.id)?.fields.first)
            #expect(Set(initial.options.map(\.id)) == [close, added.revisionID])
            try await fixture.fetch(late, on: disbander)
        } else {
            try await fixture.fetch(late + [added.revisionID], on: disbander)
        }
        try await fixture.fetch([close], on: editor)
        let review = try #require(try disbander.store.reviewGroupMetadata(for: group.id))
        let field = try #require(review.fields.first)
        #expect(review.fields.count == 1 && review.defaults == renamed.defaults)
        #expect(field.observedHeads == [close, renamed.revisionID])
        #expect(Set(field.options.map(\.id)) == [close, removed.revisionID])
        #expect(field.options.first { $0.id == removed.revisionID }?.value ==
            .groupDisposition(members: removed.members.map(\.id), ownerID: newOwner, cutoffs: 0, cancellations: 0))
        #expect(field.options.first { $0.id == close }?.value ==
            .groupDisposition(members: [], ownerID: group.ownerID, cutoffs: 1, cancellations: 1))

        func checkHistory(_ store: PracticeStore, closed: Bool) throws {
            let bookings = try store.bookingStates()
            let visit = try #require(bookings.first { $0.id == future.firstVisit.id })
            #expect(visit.phase == (closed ? .cancelled : .confirmed))
            #expect(visit.headIDs == (closed ? [cancellation.id] : originalVisit.headIDs))
            #expect(try store.bookingHistory(appointmentID: visit.id).contains(cancellation))
            #expect(try store.standingSlots().first { $0.id == future.slot.id }?.endsBefore == (closed ? "2026-12-10" : nil))
            #expect(bookings.first { $0.id == past.id }?.group == past.group)
            let stored = try store.groupAttendanceReviews()[past.id]
            #expect(stored?.headIDs == [debit] && stored?.decision == paid.operation.decision)
            #expect(stored?.decision?.payerID == fixture.clientID && stored?.decision?.purchaseID == fixture.purchaseID)
            #expect(try store.ledgerHistory().filter { $0.id == debit }.count == 1)
            #expect(try store.soloPackages(clientID: fixture.clientID).balances[DevelopmentProfileCloudFixture.package] == 1)
        }

        for peer in [disbander, editor] {
            #expect(try peer.store.reviewGroupMetadata(for: group.id) == review)
            try fixture.checkRetained(closing + editing, on: peer)
            try checkHistory(peer.store, closed: false)
            let open = try fixture.restoreLocal(from: peer.store, expectedRemainingSessions: 1)
            #expect(try open.reviewGroupMetadata(for: group.id) == review)
            try checkHistory(open, closed: false)
        }
        try await fixture.checkCaughtUp()

        let chooser = keepDisband ? editor : disbander
        let receiver = keepDisband ? disbander : editor
        let selected = keepDisband ? close : removed.revisionID
        try chooser.store.resolveGroupMetadata(group.id, choosing: selected, in: field)
        let queued = try await fixture.pending(chooser)
        let choice = try #require(queued.first)
        let decision = try PracticeGroupSync.Revision.decode(choice, zone: .gmt)
        #expect(queued.count == 1 && decision.parents == field.observedHeads)
        #expect(decision.metadataChoice?.source == selected)
        #expect(decision.metadataChoice?.reviewed == field.options.map(\.id).sorted(by: GroupMetadataHistory.less))
        let pending = try fixture.restoreLocal(from: chooser.store, expectedRemainingSessions: 1)
        #expect(try pending.prepareBackupExport().summary.pending == 1)
        #expect(try await fixture.upload(chooser) == queued)
        try await fixture.fetch([choice.operation.id, choice.operation.id], on: receiver)

        func checkResolved(_ store: PracticeStore) throws {
            #expect(try store.reviewGroupMetadata(for: group.id) == nil)
            let active = try store.clientGroups()
            let former = try store.disbandedClientGroups()
            let displayed = try #require((keepDisband ? former : active).first { $0.id == group.id })
            #expect((keepDisband ? active : former).allSatisfy { $0.id != group.id })
            #expect(displayed.members == (keepDisband ? group.members : removed.members))
            #expect(displayed.ownerID == (keepDisband ? group.ownerID : newOwner))
            #expect(displayed.defaults == renamed.defaults)
            try checkHistory(store, closed: keepDisband)
        }
        for store in [chooser.store, receiver.store, pending] { try checkResolved(store) }
        try fixture.checkRetained(queued, on: receiver)
        try await fixture.checkCaughtUp()

        let recovered = try await fixture.restore(from: pending, expectedRemainingSessions: 1)
        if keepDisband {
            let edit = try recovered.edit(recovered.second) { $0.notes = "Saved after the disband review" }
            #expect(try await recovered.upload(recovered.second).map(\.operation.id) == [edit])
            try await recovered.fetch([edit], on: recovered.first)
            #expect(try recovered.first.store.clientProfile(id: fixture.clientID).details.notes == "Saved after the disband review")
        } else {
            let current = try #require(try recovered.second.store.clientGroups().first { $0.id == group.id })
            let booked = try recovered.second.store.book(groupID: group.id, expectedRevisionID: current.revisionID,
                                                         at: Self.time("2026-12-11"))
            let submitted = try await recovered.upload(recovered.second)
            let booking = try PracticeBookingSyncWire.booking(#require(submitted.first))
            #expect(submitted.count == 1 && booking.appointmentID == booked.id && booking.group == current.roster)
            try await recovered.fetch([booking.id], on: recovered.first)
            #expect(try recovered.first.store.appointments().contains(booked))
        }
        for peer in [recovered.first, recovered.second] {
            try checkResolved(peer.store)
        }
        try await recovered.checkCaughtUp()
    }

    private static func time(_ date: String) throws -> AppointmentTime {
        try .init(civilDate: date, minuteOfDay: 540, zone: .gmt, duration: 60)
    }
}
