import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
import Testing

@MainActor
struct DevelopmentPaidGroupOverlapSyncTests {
    @Test(arguments: [false, true], [false, true])
    func eitherPeerCanClearOnePaidOverlapAndPreserveTheOtherExactCharge(firstChooses: Bool, cancels: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture(withThirdClient: true, maximumPeople: 2)
        let first = fixture.first, second = fixture.second
        let third = try #require(fixture.thirdClientID)
        let fourth = try first.store.addClientProfile(name: "Morgan Example").client.id
        let people = try await fixture.upload(first)
        try await fixture.fetch(people.map(\.operation.id), on: second)
        let groupA = try first.store.createClientGroup(memberIDs: [fixture.clientID, fixture.recipientID],
            defaults: .init(duration: 60, name: "First fake group"))
        let groupB = try first.store.createClientGroup(memberIDs: [third, fourth],
            defaults: .init(duration: 60, name: "Second fake group"))
        let package = GroupPackage(duration: 60, people: 2)
        var receipts: [UUID] = []
        for (group, buyer) in [(groupA, fixture.clientID), (groupB, third)] {
            let account = PackagePurchaseAccount.groupBuyer(groupID: group.id, clientID: buyer)
            let offer = try first.store.packagePurchaseOffer(for: account)
            let quote = try #require(offer.quote(package, sessions: 1, date: "2026-12-01", planID: fixture.originalPlan.id))
            let receipt = UUID()
            try first.store.recordPackagePurchase(quote, for: account, id: receipt)
            receipts.append(receipt)
        }
        let setup = try await fixture.upload(first)
        #expect(Set(setup.map(\.operation.id)) == Set([groupA.revisionID, groupB.revisionID] + receipts))
        try await fixture.fetch(setup.map(\.operation.id), on: second)

        let shared = try AppointmentTime(civilDate: "2026-12-02", minuteOfDay: 540, zone: .gmt, duration: 60)
        let target = try AppointmentTime(civilDate: shared.civilDate, minuteOfDay: 660, zone: .gmt, duration: 60)
        let recorded = try await [
            record(groupA, funding: receipts[0], at: shared, on: first, in: fixture),
            record(groupB, funding: receipts[1], at: shared, on: second, in: fixture),
        ]
        for (receiver, incoming) in [(first, recorded[1]), (second, recorded[0])] {
            try await fixture.fetch([incoming.bookingID], on: receiver)
            #expect(throws: AttendanceError.appointmentNotEligible) {
                try receiver.store.groupAttendanceSession(for: incoming.visit)
            }
            try await fixture.fetch([incoming.attendance.id], on: receiver)
        }
        for (author, own) in [(first, recorded[0]), (second, recorded[1])] {
            #expect(throws: AttendanceError.outcomeChanged) {
                try author.store.saveGroupAttendance(own.cachedNonClear, in: own.beforeOverlap)
            }
        }
        let chooser = firstChooses ? first : second
        let receiver = firstChooses ? second : first
        let clearing = recorded[firstChooses ? 1 : 0]
        let keeping = recorded[firstChooses ? 0 : 1]

        for store in [first.store, second.store, try fixture.restoreLocal(from: chooser.store, expectedRemainingSessions: 2)] {
            let review = try #require(try store.reviewOverlappingBookings(around: clearing.visit.id))
            #expect(Set(review.bookings.map(\.id)) == [clearing.visit.id, keeping.visit.id])
            #expect(review.bookings.allSatisfy { $0.hasAttendance })
            let history = try store.ledgerHistory()
            for visit in recorded {
                #expect(history.contains(visit.attendance))
                #expect(try store.groupAttendanceReviews()[visit.visit.id]?.settled == visit.outcome)
                #expect(throws: BookingError.visitHasRecordedOutcome) {
                    try store.previewOverlappingBookingMove(appointmentID: visit.visit.id, to: target, in: review)
                }
                #expect(throws: BookingError.visitHasRecordedOutcome) {
                    try store.resolveOverlappingBookingCancellation(appointmentID: visit.visit.id,
                                                                    reason: "Duplicate fake booking", in: review)
                }
                let session = try store.groupAttendanceSession(for: visit.visit)
                #expect(session.requiresClearingOverlappingBooking)
                #expect(throws: AttendanceError.appointmentNotEligible) {
                    try store.previewGroupAttendance(Set(session.roster.members.map(\.id)), in: session)
                }
            }
        }
        try await fixture.checkCaughtUp()

        let session = try chooser.store.groupAttendanceSession(for: clearing.visit)
        let clear = try chooser.store.previewGroupAttendance(nil, in: session)
        #expect(clear.operation.decision == nil && clear.operation.predecessors == [clearing.attendance.id])
        let clearID = UUID()
        _ = try chooser.store.saveGroupAttendance(clear, in: session, id: clearID)
        let pendingClear = try await fixture.pending(chooser)
        let clearRecord = try PracticeLedgerSyncWire.decode(#require(pendingClear.first)).entry
        #expect(pendingClear.map(\.operation.id) == [clearID])
        guard case .groupAttendance(let savedClear) = clearRecord.fact else { throw AttendanceError.invalidEntry }
        #expect(savedClear.appointmentID == clearing.visit.id && savedClear.roster == clearing.outcome.roster)
        #expect(savedClear.decision == nil && savedClear.predecessors == [clearing.attendance.id])
        #expect(savedClear.bookingHeads == [clearing.bookingID] && savedClear.scheduled == clearing.outcome.scheduled)
        let copy = try fixture.restoreLocal(from: chooser.store, expectedRemainingSessions: 3)
        let clearOutbox = try await copy.db.read { try UUID.fetchAll($0, sql: "SELECT op_id FROM ledger_outbox") }
        #expect(clearOutbox == [clearID])
        try checkDebits(on: copy, clearing: clearing, keeping: keeping, clearID: clearID)

        let updated = try #require(try chooser.store.reviewOverlappingBookings(around: clearing.visit.id))
        #expect(updated.bookings.first { $0.id == clearing.visit.id }?.hasAttendance == false)
        #expect(updated.bookings.first { $0.id == keeping.visit.id }?.hasAttendance == true)
        let reason = "Fake duplicate visit cleared before cancelling"
        if cancels {
            try chooser.store.resolveOverlappingBookingCancellation(appointmentID: clearing.visit.id, reason: reason, in: updated)
        } else {
            let move = try chooser.store.previewOverlappingBookingMove(appointmentID: clearing.visit.id, to: target, in: updated)
            _ = try chooser.store.resolveOverlappingBookingMove(move)
        }
        let local = try #require(try chooser.store.bookingHistory(appointmentID: clearing.visit.id)
            .first { $0.kind == (cancels ? .cancel : .move) })
        let held = try await fixture.pending(chooser)
        #expect(held == pendingClear)
        let bothPending = try fixture.restoreLocal(from: chooser.store, expectedRemainingSessions: 3)
        let queuedIDs = try await bothPending.db.read { db in
            try Set(UUID.fetchAll(db, sql: "SELECT op_id FROM ledger_outbox UNION ALL SELECT op_id FROM appointment_outbox"))
        }
        #expect(queuedIDs == [clearID, local.id])
        #expect(try bothPending.bookingHistory(appointmentID: clearing.visit.id).contains(local))
        try checkDebits(on: bothPending, clearing: clearing, keeping: keeping, clearID: clearID)
        #expect(try await fixture.upload(chooser) == pendingClear)
        let pendingBooking = try await fixture.pending(chooser)
        let resolved = try PracticeBookingSyncWire.booking(#require(pendingBooking.first))
        #expect(resolved == local)
        #expect(pendingBooking.count == 1 && resolved.appointmentID == clearing.visit.id && resolved.predecessors == [clearing.bookingID])
        #expect(resolved.group == clearing.visit.group)
        #expect(resolved.kind == (cancels ? .cancel : .move) && resolved.time == (cancels ? shared : target))
        #expect(resolved.reason == (cancels ? reason : nil))
        let pending = try fixture.restoreLocal(from: chooser.store, expectedRemainingSessions: 3)
        let bookingOutbox = try await pending.db.read { try UUID.fetchAll($0, sql: "SELECT op_id FROM appointment_outbox") }
        #expect(bookingOutbox == [resolved.id])
        #expect(try pending.reviewOverlappingBookings(around: clearing.visit.id) == nil)
        try checkDebits(on: pending, clearing: clearing, keeping: keeping, clearID: clearID)
        #expect(try await fixture.upload(chooser) == pendingBooking)
        #expect(resolved.observesSharedAttendanceClear && resolved.observedOutcomeHeads == [clearID])
        try await fixture.fetch([resolved.id], on: receiver)
        #expect(try receiver.store.reviewOverlappingBookings(around: clearing.visit.id) != nil)
        #expect(try receiver.store.bookingHistory(appointmentID: clearing.visit.id).map(\.id) == [clearing.bookingID])
        #expect(try receiver.store.groupAttendanceReviews()[clearing.visit.id]?.settled == clearing.outcome)
        try await fixture.fetch([clearID], on: receiver)
        for device in [chooser, receiver] {
            #expect(try device.store.reviewOverlappingBookings(around: keeping.visit.id) == nil)
            #expect(try device.store.bookingHistory(appointmentID: keeping.visit.id).map(\.id) == [keeping.bookingID])
            #expect(try device.store.bookingStates().first { $0.id == clearing.visit.id }?.phase == (cancels ? .cancelled : .scheduled))
            try checkDebits(on: device.store, clearing: clearing, keeping: keeping, clearID: clearID)
            try fixture.checkRetained(pendingClear + pendingBooking, on: device)
        }
        try await fixture.checkCaughtUp()

        let restored = try await fixture.restore(from: receiver.store, expectedRemainingSessions: 3)
        try restored.second.store.saveSessionNote("Independent note for the retained fake visit.", for: keeping.visit.id,
                                                   expectedRevisionID: nil)
        let further = try await restored.upload(restored.second)
        #expect(further.count == 1)
        try await restored.fetch(further.map(\.operation.id), on: restored.first)
        #expect(try restored.first.store.calendarSessionNotes(for: [keeping.visit], proposals: []).current[keeping.visit.id]?.text ==
                "Independent note for the retained fake visit.")
        try checkDebits(on: restored.first.store, clearing: clearing, keeping: keeping, clearID: clearID)
        try await restored.checkCaughtUp()
    }

    private func checkDebits(on store: PracticeStore, clearing: Recorded, keeping: Recorded, clearID: UUID) throws {
        let snapshot = try store.db.read { try store.ledgerSnapshot($0) }
        #expect(snapshot.byID[clearing.attendance.id] == clearing.attendance)
        #expect(snapshot.byID[keeping.attendance.id] == keeping.attendance)
        let reviews = snapshot.groupAttendance.reviews
        #expect(reviews[clearing.visit.id]?.headIDs == [clearID] && reviews[clearing.visit.id]?.decision == nil)
        #expect(reviews[keeping.visit.id]?.headIDs == [keeping.attendance.id] && reviews[keeping.visit.id]?.settled == keeping.outcome)
        let released = try #require(snapshot.credits.records[clearing.funding])
        let retained = try #require(snapshot.credits.records[keeping.funding])
        #expect(snapshot.remainingCredit(in: released) == 1)
        #expect(snapshot.remainingCredit(in: retained) == 0)
    }

    private struct Recorded {
        let visit: Appointment
        let bookingID: UUID
        let funding: UUID
        let attendance: LedgerEntry
        let outcome: GroupAttendanceOperation
        let beforeOverlap: GroupAttendanceSession
        let cachedNonClear: GroupAttendancePreview
    }

    private func record(_ group: ClientGroup, funding: UUID, at time: AppointmentTime,
                        on peer: DevelopmentProfileCloudFixture.Peer, in fixture: DevelopmentProfileCloudFixture) async throws -> Recorded {
        let visit = try peer.store.book(groupID: group.id, expectedRevisionID: group.revisionID, at: time)
        let book = try await fixture.upload(peer)
        let booking = try #require(book.first)
        #expect(book.count == 1)
        let session = try peer.store.groupAttendanceSession(for: visit)
        let preview = try peer.store.previewGroupAttendance(Set(group.members.map(\.id)), in: session)
        #expect(preview.operation.decision?.purchaseID == funding)
        let id = UUID()
        _ = try peer.store.saveGroupAttendance(preview, in: session, id: id)
        let sent = try await fixture.upload(peer)
        #expect(sent.map(\.operation.id) == [id])
        let exact = try PracticeLedgerSyncWire.decode(#require(sent.first)).entry
        guard case .groupAttendance(let outcome) = exact.fact else { throw AttendanceError.invalidEntry }
        #expect(outcome.decision?.purchaseID == funding)
        let beforeOverlap = try peer.store.groupAttendanceSession(for: visit)
        let firstMember = try #require(beforeOverlap.roster.members.first?.id)
        let cached = try peer.store.previewGroupAttendance([firstMember], in: beforeOverlap)
        #expect(cached.operation.decision != nil && cached.operation.decision != outcome.decision)
        return .init(visit: visit, bookingID: booking.operation.id, funding: funding, attendance: exact, outcome: outcome,
                     beforeOverlap: beforeOverlap, cachedNonClear: cached)
    }
}
