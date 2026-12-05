import Foundation
import SlotItDomain
@testable import SlotItStore
import Testing

@MainActor
struct DevelopmentDivergentGroupDisbandSyncTests {
    @Test func coveringDisbandKeepsBothExactReceiptsAndCancelsTheAddedVisitAfterAssignment() async throws {
        let fixture = try await DevelopmentProfileCloudFixture(maximumPeople: 2)
        let first = fixture.first, second = fixture.second
        let group = try first.store.createClientGroup(memberIDs: [fixture.clientID, fixture.recipientID],
                                                      defaults: .init(duration: 60, name: "Original example group"))
        let series = try first.store.bookRepeatingAppointment(groupID: group.id, expectedRevisionID: group.revisionID,
            startingAt: Self.time("2026-12-10"), recurrence: .weekly)
        let original = series.firstVisit
        let initial = try await fixture.upload(first)
        try await fixture.fetch(initial.map(\.operation.id), on: second)
        let buyer = try await fixture.anotherPeer()
        let rename = try buyer.store.updateGroupDefaults(groupID: group.id, expectedRevisionID: group.revisionID,
            defaults: .init(duration: 60, name: "Independent example name"))

        let a = try #require(UUID(uuidString: "10000000-0000-0000-0000-000000000010"))
        let b = try #require(UUID(uuidString: "20000000-0000-0000-0000-000000000010"))
        try first.store.disbandGroup(first.store.previewGroupDisband(groupID: group.id), id: a)
        let added = try second.store.book(groupID: group.id, expectedRevisionID: group.revisionID, at: Self.time("2026-12-11"))
        try second.store.disbandGroup(second.store.previewGroupDisband(groupID: group.id), id: b)
        let assignedReceipt = try buyGroupSession(for: group.id, in: buyer)
        let firstBatch = try await fixture.upload(first)
        let bookingBatch = try await fixture.upload(second)
        let secondBatch = try await fixture.upload(second)
        let buyerBatch = try await fixture.upload(buyer)
        #expect(firstBatch.map(\.operation.id) == [a] && secondBatch.map(\.operation.id) == [b])
        #expect(Set(buyerBatch.map(\.operation.id)) == [rename.revisionID, assignedReceipt])
        let extraCreate = try PracticeBookingSyncWire.booking(#require(bookingBatch.first))
        #expect(bookingBatch.count == 1 && extraCreate.appointmentID == added.id)
        let smallRevision = try PracticeGroupSync.Revision.decode(#require(firstBatch.first), zone: .gmt)
        let fullRevision = try PracticeGroupSync.Revision.decode(#require(secondBatch.first), zone: .gmt)
        let small = try #require(smallRevision.disband)
        let full = try #require(fullRevision.disband)
        #expect(try full.includesCalendarEffects(of: small))
        #expect(try !small.includesCalendarEffects(of: full))
        let covered = try full.bookingReceipts.map(PracticeBookingSyncWire.booking)
        #expect(Set(covered.map(\.appointmentID)) == [original.id, added.id])

        try await fixture.fetch([b, assignedReceipt, rename.revisionID], on: first)
        #expect(try first.store.reviewGroupMetadata(for: group.id)?.fields.first?.options.first { $0.id == a } != nil)
        try await fixture.fetch([extraCreate.id], on: first)
        try await fixture.fetch([a, rename.revisionID, assignedReceipt], on: second)
        let review = try #require(try first.store.reviewGroupMetadata(for: group.id))
        let field = try #require(review.fields.first)
        let covering = try #require(field.options.first { $0.id == b })
        #expect(review.defaults.name == rename.defaults.name)
        #expect(Set(field.options.map(\.id)) == [b, group.revisionID] && covering.sourceIDs == [a, b])
        #expect(covering.disbandDetails?.cancellations.map(\.appointmentID) == [original.id, added.id])
        #expect(covering.disbandDetails?.cutoffs.map(\.effectiveDate) == ["2026-12-10"])
        for peer in [first, second] {
            #expect(try peer.store.reviewGroupMetadata(for: group.id) == review)
            #expect(try peer.store.appointments().map(\.id) == [original.id, added.id])
            #expect(try peer.store.standingSlots().first?.endsBefore == nil)
        }
        let assignment = try await assignGroupSession(group.id, fixture: fixture, from: first, to: second)
        #expect(try second.store.reviewGroupMetadata(for: group.id) == review)
        try second.store.resolveGroupMetadata(group.id, choosing: b, in: field)
        let pending = try fixture.restoreLocal(from: second.store, expectedRemainingSessions: 3)
        let choice = try await fixture.upload(second)
        let selected = try PracticeGroupSync.Revision.decode(#require(choice.first), zone: .gmt)
        #expect(selected.metadataChoice?.disbandCredit?.observedDisbands == [a, b])
        #expect(selected.metadataChoice?.disbandCredit?.credit.observedIDs == [assignedReceipt, assignment])
        #expect(selected.metadataChoice?.source == b)
        try await fixture.fetch(choice.map(\.operation.id), on: first)
        for store in [first.store, second.store, pending] {
            #expect(try store.reviewGroupMetadata(for: group.id) == nil)
            #expect(try store.disbandedClientGroups().map(\.defaults.name) == [rename.defaults.name])
            #expect(try store.appointments().isEmpty)
            #expect(try store.standingSlots().first?.endsBefore == "2026-12-10")
            for cancellation in covered {
                #expect(try store.bookingStates().first { $0.id == cancellation.appointmentID }?.headIDs == [cancellation.id])
            }
            let smallCancellation = try PracticeBookingSyncWire.booking(#require(small.bookingReceipts.first))
            #expect(try store.bookingHistory(appointmentID: original.id).contains(smallCancellation))
        }
        try await fixture.checkCaughtUp()
        let recovered = try await fixture.restore(from: pending, expectedRemainingSessions: 3)
        let edit = try recovered.edit(recovered.second) { $0.notes = "Updated after the covering disband" }
        #expect(try await recovered.upload(recovered.second).map(\.operation.id) == [edit])
        try await recovered.fetch([edit], on: recovered.first)
        #expect(try recovered.first.store.appointments().isEmpty)
        #expect(try recovered.first.store.standingSlots().first?.endsBefore == "2026-12-10")
        try await recovered.checkCaughtUp()
    }

    @Test(arguments: [false, true])
    func divergentCutoffsPreserveTheVisitAlreadyStartedAtTheLaterDisband(withCredit: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture(maximumPeople: 2)
        let early = fixture.first, buyer = fixture.second
        let group = try early.store.createClientGroup(memberIDs: [fixture.clientID, fixture.recipientID], defaults: .init(duration: 60))
        let time = try Self.time("2026-12-10")
        let series = try early.store.bookRepeatingAppointment(groupID: group.id, expectedRevisionID: group.revisionID,
                                                               startingAt: time, recurrence: .weekly)
        let booked = series.firstVisit
        try early.store.setBookingConfirmation(true, for: booked)
        let setup = try await fixture.upload(early)
        try await fixture.fetch(setup.map(\.operation.id), on: buyer)
        let late = try await fixture.anotherPeer(now: time.start.addingTimeInterval(withCredit ? 5_400 : 1_800))
        let namePeer = withCredit ? try await fixture.anotherPeer() : nil
        let confirmation = try #require(try late.store.bookingStates().first).confirmationIDs
        let debit = UUID()
        if withCredit {
            let session = try late.store.groupAttendanceSession(for: booked)
            let paid = try late.store.previewGroupAttendance([fixture.clientID], in: session)
            #expect(paid.operation.decision?.purchaseID == fixture.purchaseID)
            _ = try late.store.saveGroupAttendance(paid, in: session, id: debit)
        }
        let earlyPreview = try early.store.previewGroupDisband(groupID: group.id)
        let latePreview = try late.store.previewGroupDisband(groupID: group.id)
        #expect(earlyPreview.repeats.map(\.firstRemovedDate) == ["2026-12-10"] && latePreview.repeats.map(\.firstRemovedDate) == ["2026-12-17"])
        #expect(earlyPreview.visits.map(\.id) == [booked.id] && latePreview.visits.isEmpty)
        let a = UUID(), b = UUID()
        try early.store.disbandGroup(earlyPreview, id: a)
        try late.store.disbandGroup(latePreview, id: b)
        let firstBatch = try await fixture.upload(early)
        let secondBatch = try await fixture.upload(late)
        var extraIDs: [UUID] = []
        let retainedName = "Example group name to keep"
        let name: UUID?
        if let namePeer {
            name = try buyer.store.updateGroupDefaults(groupID: group.id, expectedRevisionID: group.revisionID,
                defaults: .init(duration: 60, name: retainedName)).revisionID
            let otherName = try namePeer.store.updateGroupDefaults(groupID: group.id, expectedRevisionID: group.revisionID,
                defaults: .init(duration: 60, name: "Other independent group name")).revisionID
            let credit = try buyGroupSession(for: group.id, in: buyer)
            extraIDs = [try #require(name), otherName, credit]
            _ = try await fixture.upload(buyer)
            _ = try await fixture.upload(namePeer)
        } else { name = nil }
        #expect(firstBatch.map(\.operation.id) == [a])
        #expect(Set(secondBatch.map(\.operation.id)) == (withCredit ? [b, debit] : [b]))
        try await fixture.fetch(extraIDs + secondBatch.map(\.operation.id), on: early)
        try await fixture.fetch(extraIDs + [a], on: late)
        if let name {
            let separate = try #require(try late.store.reviewGroupMetadata(for: group.id)?.fields.first { $0.field == .name })
            try late.store.resolveGroupMetadata(group.id, choosing: name, in: separate)
            let nameChoice = try await fixture.upload(late)
            let revision = try PracticeGroupSync.Revision.decode(#require(nameChoice.first), zone: .gmt)
            #expect(revision.metadataChoice?.field == .name && revision.members.isEmpty)
            try await fixture.fetch(nameChoice.map(\.operation.id), on: early)
        }

        let review = try #require(try early.store.reviewGroupMetadata(for: group.id))
        let field = try #require(review.fields.first)
        let earlier = try #require(field.options.first { $0.id == a }?.disbandDetails)
        let later = try #require(field.options.first { $0.id == b }?.disbandDetails)
        #expect(Set(field.options.map(\.id)) == [a, b, group.revisionID])
        #expect(earlier.cutoffs.map(\.effectiveDate) == ["2026-12-10"] && later.cutoffs.map(\.effectiveDate) == ["2026-12-17"])
        #expect(earlier.cancellations.map(\.appointmentID) == [booked.id] && earlier.hasStartedVisit)
        #expect(later.cancellations.isEmpty && !later.hasStartedVisit)
        for peer in [early, late] {
            #expect(try peer.store.reviewGroupMetadata(for: group.id) == review)
            #expect(try peer.store.bookingStates().first?.phase == .confirmed)
            #expect(try peer.store.standingSlots().first?.endsBefore == nil)
            #expect(throws: ClientGroupError.groupDisbandNeedsReview) {
                try peer.store.resolveGroupMetadata(group.id, choosing: a, in: field)
            }
        }

        if withCredit {
            #expect(throws: ClientGroupError.groupDisbandNeedsReview) {
                try late.store.resolveGroupMetadata(group.id, choosing: b, in: field)
            }
            _ = try await assignGroupSession(group.id, fixture: fixture, from: late, to: early)
        }
        #expect(try early.store.reviewGroupMetadata(for: group.id) == review)
        let chooser = withCredit ? late : early
        let receiver = withCredit ? early : late
        try chooser.store.resolveGroupMetadata(group.id, choosing: b, in: field)
        let pending = try fixture.restoreLocal(from: chooser.store)
        let outgoing = try await fixture.upload(chooser)
        let choice = try PracticeGroupSync.Revision.decode(#require(outgoing.first), zone: .gmt)
        #expect(choice.metadataChoice?.source == b && choice.metadataChoice?.disbandCredit?.observedDisbands == [a, b])
        try await fixture.fetch(outgoing.map(\.operation.id), on: receiver)
        for store in [early.store, late.store, pending] {
            #expect(try store.reviewGroupMetadata(for: group.id) == nil)
            #expect(try store.disbandedClientGroups().map(\.id) == [group.id])
            #expect(try store.standingSlots().first?.endsBefore == "2026-12-17")
            #expect(try store.bookingStates().first?.confirmationIDs == confirmation)
            #expect(try store.appointments() == [booked])
            #expect(try store.bookingHistory(appointmentID: booked.id).filter { $0.kind == .cancel }.count == 1)
            if withCredit {
                #expect(try store.disbandedClientGroups().first?.defaults.name == retainedName)
                let paid = try store.groupAttendanceReviews()[booked.id]
                #expect(paid?.headIDs == [debit] && paid?.decision?.purchaseID == fixture.purchaseID)
                #expect(try store.ledgerHistory().filter { $0.id == debit }.count == 1)
                #expect(try store.soloPackages(clientID: fixture.clientID).balances[DevelopmentProfileCloudFixture.package] == 1)
            }
        }
        #expect(try await fixture.pending(late).isEmpty)
        try await fixture.checkCaughtUp()
        let recovered = try await fixture.restore(from: pending)
        let edit = try recovered.edit(recovered.second) { $0.notes = "Updated after the reviewed cutoff" }
        #expect(try await recovered.upload(recovered.second).map(\.operation.id) == [edit])
        try await recovered.fetch([edit], on: recovered.first)
        #expect(try recovered.first.store.appointments() == [booked])
        #expect(try recovered.first.store.standingSlots().first?.endsBefore == "2026-12-17")
        try await recovered.checkCaughtUp()
    }

    @Test func keepGroupCanSettleAllStartedAlternativesBeforeAFreshDisband() async throws {
        let fixture = try await DevelopmentProfileCloudFixture(maximumPeople: 2)
        let first = fixture.first, second = fixture.second
        let group = try first.store.createClientGroup(memberIDs: [fixture.clientID, fixture.recipientID],
                                                      defaults: .init(duration: 60))
        let original = try first.store.book(groupID: group.id, expectedRevisionID: group.revisionID,
                                            at: Self.time("2026-12-10"))
        let movedTime = try AppointmentTime(civilDate: "2026-12-10", minuteOfDay: 660, zone: .gmt, duration: 60)
        let setup = try await fixture.upload(first)
        try await fixture.fetch(setup.map(\.operation.id), on: second)
        let reviewer = try await fixture.anotherPeer(now: movedTime.start.addingTimeInterval(4_200))
        let buyer = try await fixture.anotherPeer()

        let a = UUID(), b = UUID()
        try first.store.disbandGroup(first.store.previewGroupDisband(groupID: group.id), id: a)
        let move = try second.store.previewBookingMove(appointmentID: original.id, to: movedTime)
        _ = try second.store.saveBookingMove(move)
        try second.store.disbandGroup(second.store.previewGroupDisband(groupID: group.id), id: b)
        let credit = try buyGroupSession(for: group.id, in: buyer)
        let plain = try await fixture.upload(first)
        let movedBatch = try await fixture.upload(second)
        let amended = try await fixture.upload(second)
        let receipt = try await fixture.upload(buyer)
        let moved = try PracticeBookingSyncWire.booking(#require(movedBatch.first))
        #expect(plain.map(\.operation.id) == [a] && amended.map(\.operation.id) == [b])
        #expect(movedBatch.count == 1 && moved.kind == .move && receipt.map(\.operation.id) == [credit])
        try await fixture.fetch([b, credit, a], on: reviewer)
        try await fixture.fetch([moved.id], on: reviewer)
        try await fixture.fetch([b, credit, moved.id], on: first)
        try await fixture.fetch([a, credit], on: second)

        let review = try #require(try reviewer.store.reviewGroupMetadata(for: group.id)?.fields.first)
        let disbands = review.options.compactMap(\.disbandDetails)
        #expect(disbands.count == 2 && disbands.allSatisfy(\.hasStartedVisit))
        #expect(disbands.contains { $0.cancellations.map(\.time) == [original.time] })
        #expect(disbands.contains { $0.cancellations.map(\.time) == [movedTime] })
        for option in [a, b] {
            #expect(throws: ClientGroupError.groupDisbandNeedsReview) {
                try reviewer.store.resolveGroupMetadata(group.id, choosing: option, in: review)
            }
        }
        try reviewer.store.resolveGroupMetadata(group.id, choosing: group.revisionID, in: review)
        let kept = try await fixture.upload(reviewer)
        let decision = try PracticeGroupSync.Revision.decode(#require(kept.first), zone: .gmt)
        #expect(decision.metadataChoice?.source == group.revisionID)
        #expect(decision.metadataChoice?.disbandCredit?.observedDisbands == [a, b])
        #expect(decision.metadataChoice?.disbandCredit?.credit.observedIDs == [credit])
        try await fixture.fetch(kept.map(\.operation.id), on: first)
        try await fixture.fetch(kept.map(\.operation.id), on: second)
        let package = GroupPackage(duration: 60, people: 2)
        for endpoint in [first, second, reviewer] {
            #expect(try endpoint.store.reviewGroupMetadata(for: group.id) == nil)
            #expect(try endpoint.store.clientGroups().first?.members == group.members)
            #expect(try endpoint.store.appointments().first?.time == movedTime)
            #expect(try endpoint.store.groupPackages(groupID: group.id).balances[package] == 1)
        }
        let blocked = try reviewer.store.previewGroupDisband(groupID: group.id)
        #expect(blocked.visits.isEmpty && !blocked.canDisband)
        let assignment = try await assignGroupSession(group.id, fixture: fixture, from: reviewer, to: first)
        try await fixture.fetch([assignment], on: second)
        let fresh = try reviewer.store.previewGroupDisband(groupID: group.id)
        #expect(fresh.visits.isEmpty && fresh.canDisband)
        try reviewer.store.disbandGroup(fresh)
        let sent = try await fixture.upload(reviewer)
        let current = try PracticeGroupSync.Revision.decode(#require(sent.first), zone: .gmt)
        #expect(sent.count == 1 && current.disband?.bookingReceipts.isEmpty == true)
        try await fixture.fetch(sent.map(\.operation.id), on: first)
        try await fixture.fetch(sent.map(\.operation.id), on: second)
        for store in [first.store, second.store, reviewer.store] {
            #expect(try store.disbandedClientGroups().map(\.id) == [group.id])
            #expect(try store.appointments().first?.time == movedTime)
            #expect(try store.bookingStates().first?.headIDs == [moved.id])
            #expect(try store.bookingHistory(appointmentID: original.id).filter { $0.kind == .cancel }.count == 2)
            #expect(try store.reviewGroupMetadata(for: group.id) == nil)
        }
        #expect(try await fixture.pending(reviewer).isEmpty)
        try await fixture.checkCaughtUp()
    }

    private static func time(_ date: String) throws -> AppointmentTime {
        try .init(civilDate: date, minuteOfDay: 540, zone: .gmt, duration: 60)
    }

    private func buyGroupSession(for group: UUID, in buyer: DevelopmentProfileCloudFixture.Peer) throws -> UUID {
        let account = PackagePurchaseAccount.group(group)
        let package = GroupPackage(duration: 60, people: 2)
        let offer = try buyer.store.packagePurchaseOffer(for: account)
        let quote = try #require(offer.quote(package, sessions: 1, date: "2026-12-01"))
        let id = UUID()
        _ = try buyer.store.recordPackagePurchase(quote, for: account, id: id)
        return id
    }

    private func assignGroupSession(_ group: UUID, fixture: DevelopmentProfileCloudFixture,
                                    from sender: DevelopmentProfileCloudFixture.Peer,
                                    to receiver: DevelopmentProfileCloudFixture.Peer) async throws -> UUID {
        let id = UUID()
        let package = GroupPackage(duration: 60, people: 2)
        try sender.store.movePackageCredit(from: .group(group), to: fixture.recipientID, package: package,
                                           sessions: 1, expectedBalance: 1, id: id)
        #expect(try await fixture.upload(sender).map(\.operation.id) == [id])
        try await fixture.fetch([id], on: receiver)
        return id
    }
}
