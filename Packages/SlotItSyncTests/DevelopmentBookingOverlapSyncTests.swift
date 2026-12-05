import Foundation
import SlotItDomain
@testable import SlotItStore
import Testing

@MainActor
struct DevelopmentBookingOverlapSyncTests {
    @Test(arguments: [false, true], [false, true])
    func settlingTheUnrecordedOverlapRetainsTheOtherVisitsExactDebit(paidOnSecond: Bool, cancel: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture(withThirdClient: true)
        let payer = paidOnSecond ? fixture.second : fixture.first
        let other = paidOnSecond ? fixture.first : fixture.second
        let third = try #require(fixture.thirdClientID)
        let date = "2026-12-03"
        let shared = try AppointmentTime(civilDate: date, minuteOfDay: 540, zone: .gmt, duration: 60)
        let movedTime = try AppointmentTime(civilDate: date, minuteOfDay: 660, zone: .gmt, duration: 60)
        let paid = try payer.store.book(clientID: fixture.clientID, at: shared)
        let unrecorded = try other.store.book(clientID: fixture.recipientID, at: shared)
        let authored = try await fixture.upload(payer)
        let rival = try await fixture.upload(other)
        let booked = try PracticeBookingSyncWire.booking(#require(authored.first))
        let disputed = try PracticeBookingSyncWire.booking(#require(rival.first))
        let input = AttendanceInput(.attended)
        let preview = try payer.store.previewAttendance(input, appointmentID: paid.id)
        let decision = try #require(preview.proposed)
        #expect(decision.packagePayment == .prepaid(fixture.purchaseID))
        let debitID = UUID()
        try payer.store.recordAttendance(input, appointmentID: paid.id, expectedBookingHeads: [booked.id],
                                         expectedDecision: decision, id: debitID)
        let charge = try await fixture.upload(payer)
        #expect(charge.map(\.operation.id) == [debitID])
        try await fixture.fetch([disputed.id], on: payer)
        try await fixture.fetch([booked.id, debitID], on: other)
        let review = try #require(try payer.store.reviewOverlappingBookings(around: paid.id))
        #expect(try other.store.reviewOverlappingBookings(around: paid.id) == review)
        #expect(Set(review.bookings.map(\.id)) == [paid.id, unrecorded.id])
        for peer in [payer, other] {
            #expect(throws: ScheduleError.self) { try peer.store.book(clientID: third, at: shared) }
        }

        let asOf = Date(timeIntervalSince1970: 1_796_300_000)
        let projected = try #require(try payer.store.sessionVisits(for: fixture.recipientID, projecting: [shared.start])
            .first { $0.id == unrecorded.id })
        let issue = try #require(projected.attentionIssues(at: asOf).first { $0.kind == .bookingConflict })
        let wake = try AppointmentTime(civilDate: "2026-12-05", minuteOfDay: 540, zone: .gmt, duration: 60)
        try payer.store.setSessionAttention(issue, for: fixture.recipientID, on: projected, sleepUntil: wake.start)
        let snooze = try await fixture.pending(payer)
        let reminder = try #require(snooze.first)
        let attention = try PracticeSessionAttentionSyncWire.decode(reminder, zone: .gmt)
        #expect(snooze.count == 1 && attention.parents.isEmpty && attention.wakeDate == wake.civilDate)
        #expect(try attention.key == issue.key && attention.context.contains(paid.id.uuidString))
        let reminderCopy = try fixture.restoreLocal(from: payer.store, expectedRemainingSessions: 1)
        let restoredRow = try #require(try reminderCopy.sessionVisits(for: fixture.recipientID, projecting: [shared.start])
            .first { $0.id == unrecorded.id })
        #expect(restoredRow.attentionIssues(at: asOf).contains { $0.revisionID == reminder.operation.id && $0.isSleeping(at: asOf) })
        #expect(try await fixture.upload(payer) == snooze)
        try await fixture.fetch([reminder.operation.id], on: other)
        let synced = try #require(try other.store.sessionVisits(for: fixture.recipientID, projecting: [shared.start])
            .first { $0.id == unrecorded.id })
        let sleeping = try #require(synced.attentionIssues(at: asOf).first { $0.revisionID == reminder.operation.id })
        #expect(sleeping.isSleeping(at: asOf))
        try other.store.setSessionAttention(sleeping, for: fixture.recipientID, on: synced, sleepUntil: nil)
        let wakePending = try await fixture.pending(other)
        let wakeReceipt = try #require(wakePending.first)
        let wakeWire = try PracticeSessionAttentionSyncWire.decode(wakeReceipt, zone: .gmt)
        #expect(wakePending.count == 1 && wakeWire.parents == [reminder.operation.id] && wakeWire.wakeDate == nil)
        let pendingWake = try fixture.restoreLocal(from: other.store, expectedRemainingSessions: 1)
        let copied = try #require(try pendingWake.sessionVisits(for: fixture.recipientID, projecting: [shared.start])
            .first { $0.id == unrecorded.id })
        #expect(copied.attentionIssues(at: asOf).contains { $0.revisionID == wakeReceipt.operation.id && !$0.isSleeping(at: asOf) })
        #expect(try await fixture.upload(other) == wakePending)
        try await fixture.fetch([wakeReceipt.operation.id], on: payer)
        #expect(try payer.store.reviewOverlappingBookings(around: paid.id) == review)

        let reason = "Fake booking overlapped the recorded visit"
        if cancel {
            try payer.store.resolveOverlappingBookingCancellation(appointmentID: unrecorded.id, reason: reason, in: review)
        } else {
            let move = try payer.store.previewOverlappingBookingMove(appointmentID: unrecorded.id, to: movedTime, in: review)
            _ = try payer.store.resolveOverlappingBookingMove(move)
        }
        let pending = try await fixture.pending(payer)
        let wire = try PracticeBookingSyncWire.booking(#require(pending.first))
        #expect(pending.count == 1 && wire.appointmentID == unrecorded.id && wire.predecessors == [disputed.id])
        #expect(wire.kind == (cancel ? .cancel : .move) && wire.time == (cancel ? shared : movedTime))
        #expect(wire.reason == (cancel ? reason : nil))
        let copy = try fixture.restoreLocal(from: payer.store, expectedRemainingSessions: 1)
        #expect(try copy.reviewOverlappingBookings(around: paid.id) == nil)
        #expect(try await fixture.upload(payer) == pending)
        try await fixture.fetch([wire.id, debitID], on: other)
        let entries = try payer.store.ledgerHistory().filter { $0.id == debitID }
        #expect(entries.count == 1)
        for peer in [payer, other] {
            #expect(try peer.store.reviewOverlappingBookings(around: paid.id) == nil)
            #expect(try peer.store.ledgerHistory().filter { $0.id == debitID } == entries)
            #expect(try peer.store.bookingHistory(appointmentID: paid.id) == [booked])
            #expect(try peer.store.bookingStates().first { $0.id == unrecorded.id }?.phase == (cancel ? .cancelled : .scheduled))
            try fixture.checkRetained(snooze + wakePending, on: peer)
        }
        try await fixture.checkCaughtUp()

        let restored = try await fixture.restore(from: other.store, expectedRemainingSessions: 1)
        try restored.second.store.saveSessionNote("Recorded fake arrival before the schedule review.", for: paid.id, expectedRevisionID: nil)
        let later = try await restored.upload(restored.second)
        #expect(later.count == 1)
        try await restored.fetch(later.map(\.operation.id), on: restored.first)
        #expect(try restored.first.store.ledgerHistory().filter { $0.id == debitID } == entries)
        #expect(try restored.first.store.calendarSessionNotes(for: [paid], proposals: []).current[paid.id]?.text != nil)
        try await restored.checkCaughtUp()
    }

    enum Overlap: CaseIterable, Sendable { case twoSoloVisits, groupWithAnotherClient, groupWithSharedMember }

    @Test(arguments: [false, true], Overlap.allCases)
    func eitherDeviceCanMoveOrCancelTheOtherBooking(cancel: Bool, overlap: Overlap) async throws {
        let fixture = try await DevelopmentProfileCloudFixture(withThirdClient: true, maximumPeople: overlap == .twoSoloVisits ? 1 : 2)
        let first = fixture.first
        let second = fixture.second
        let third = try #require(fixture.thirdClientID)
        let date = "2026-12-08"
        let shared = try AppointmentTime(civilDate: date, minuteOfDay: 540, zone: .gmt, duration: 60)
        let newTime = try AppointmentTime(civilDate: date, minuteOfDay: 660, zone: .gmt, duration: 60)
        let firstVisit: Appointment
        let secondVisit: Appointment
        let group: ClientGroup?
        if overlap != .twoSoloVisits {
            let team = cancel ? second : first
            let solo = cancel ? first : second
            let authoredGroup = try team.store.createClientGroup(memberIDs: [fixture.clientID, fixture.recipientID],
                                                                 defaults: .init(duration: 60, name: "Fake pair"))
            let authored = try await fixture.upload(team)
            #expect(authored.map(\.operation.id) == [authoredGroup.revisionID])
            try await fixture.fetch([authoredGroup.revisionID], on: solo)
            let bookedTeam = try team.store.book(groupID: authoredGroup.id, expectedRevisionID: authoredGroup.revisionID, at: shared)
            let bookedSolo = try solo.store.book(clientID: overlap == .groupWithSharedMember ? fixture.recipientID : third, at: shared)
            group = authoredGroup
            (firstVisit, secondVisit) = cancel ? (bookedSolo, bookedTeam) : (bookedTeam, bookedSolo)
        } else {
            group = nil
            firstVisit = try first.store.book(clientID: fixture.clientID, at: shared)
            secondVisit = try second.store.book(clientID: fixture.recipientID, at: shared)
        }
        let left = try await fixture.upload(first)
        let right = try await fixture.upload(second)
        let leftID = try #require(left.first?.operation.id)
        let rightID = try #require(right.first?.operation.id)
        try await fixture.fetch([rightID], on: first)
        try await fixture.fetch([leftID], on: second)

        let chooser = cancel ? first : second
        let other = cancel ? second : first
        let selected = cancel ? secondVisit : firstVisit
        let kept = cancel ? firstVisit : secondVisit
        let review = try #require(try chooser.store.reviewOverlappingBookings(around: kept.id))
        #expect(Set(review.bookings.map(\.id)) == [firstVisit.id, secondVisit.id])
        #expect(try other.store.reviewOverlappingBookings(around: kept.id) == review)
        for peer in [first, second] {
            let booked = try peer.store.bookingStates()
            #expect(booked.count == 2)
            #expect(booked.allSatisfy { $0.overlappingBookingIDs.count == 1 })
            #expect(throws: ScheduleError.self) { try peer.store.book(clientID: third, at: shared) }
        }

        let reason = "Fake scheduling overlap"
        if cancel {
            try chooser.store.resolveOverlappingBookingCancellation(appointmentID: selected.id, reason: reason, in: review)
        } else {
            let move = try chooser.store.previewOverlappingBookingMove(appointmentID: selected.id, to: newTime, in: review)
            _ = try chooser.store.resolveOverlappingBookingMove(move)
        }
        let pending = try await fixture.pending(chooser)
        #expect(pending.count == 1)
        let proof = try PracticeBookingSyncWire.booking(#require(pending.first))
        #expect(proof.appointmentID == selected.id)
        #expect(proof.predecessors == [cancel ? rightID : leftID])
        #expect(proof.kind == (cancel ? .cancel : .move))
        #expect(proof.reason == (cancel ? reason : nil))
        #expect(proof.time == (cancel ? shared : newTime))
        #expect(proof.group == group?.roster)
        let local = try fixture.restoreLocal(from: chooser.store)
        #expect(try local.reviewOverlappingBookings(around: kept.id) == nil)
        #expect(try local.bookingHistory(appointmentID: selected.id).contains(proof))

        #expect(try await fixture.upload(chooser) == pending)
        try await fixture.fetch([proof.id], on: other)
        #expect(try other.store.reviewOverlappingBookings(around: kept.id) == nil)
        #expect(try other.store.bookingHistory(appointmentID: selected.id).contains(proof))
        #expect(try other.store.appointments() == chooser.store.appointments())
        try await fixture.checkCaughtUp()

        let restored = try await fixture.restore(from: chooser.store)
        try restored.second.store.setBookingConfirmation(true, for: kept)
        let further = try await restored.upload(restored.second)
        #expect(further.count == 1)
        let confirmation = try PracticeBookingSyncWire.booking(#require(further.first))
        #expect(confirmation.kind == .confirm)
        try await restored.fetch([confirmation.id], on: restored.first)
        #expect(try restored.first.store.bookingStates().first { $0.id == kept.id }?.phase == .confirmed)
        try await restored.checkCaughtUp()
    }
}
