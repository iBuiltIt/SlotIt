import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
import Testing

@MainActor
struct DevelopmentStandingAttendanceSyncTests {
    enum Outcome: CaseIterable, Sendable { case attended, noShow, groupWithGuest }

    @Test(arguments: Outcome.allCases, [false, true])
    func recordingOnAStandingProposalQueuesItsExactBookingAndOutcome(outcome: Outcome, outcomeArrivesFirst: Bool) async throws {
        let groupOutcome = outcome == .groupWithGuest
        let fixture = try await DevelopmentProfileCloudFixture(maximumPeople: groupOutcome ? 3 : 1)
        let author = outcomeArrivesFirst ? fixture.first : fixture.second
        let peer = outcomeArrivesFirst ? fixture.second : fixture.first
        let time = try AppointmentTime(civilDate: "2026-12-02", minuteOfDay: 540, zone: .gmt, duration: 60)
        let members: Set<UUID> = [fixture.clientID, fixture.recipientID]
        let package = GroupPackage(duration: 60, people: groupOutcome ? 3 : 1)
        let fundingID: UUID
        let slot: StandingSlot
        if groupOutcome {
            let group = try author.store.createClientGroup(memberIDs: [fixture.clientID, fixture.recipientID],
                defaults: .init(duration: 60, name: "Example attendance group"))
            let root = try await fixture.upload(author)
            try await fixture.fetch(root.map(\.operation.id), on: peer)
            let payer = try #require(group.ownerID)
            let account = PackagePurchaseAccount.groupBuyer(groupID: group.id, clientID: payer)
            let quote = try #require(try author.store.packagePurchaseOffer(for: account)
                .quote(package, sessions: 2, date: "2026-12-01", planID: fixture.originalPlan.id))
            fundingID = UUID()
            #expect(try author.store.recordPackagePurchase(quote, for: account, id: fundingID) == .recorded)
            slot = try author.store.addGroupStandingSlot(groupID: group.id, expectedRevisionID: group.revisionID, startingAt: time)
        } else {
            fundingID = fixture.purchaseID
            slot = try author.store.addStandingSlot(clientID: fixture.clientID, startingAt: time)
        }
        let setup = try await fixture.upload(author)
        try await fixture.fetch(setup.map(\.operation.id), on: peer)
        let proposal = try #require(slot.visit(on: time.start))
        let outcomeID = UUID()
        let actual = try AppointmentTime(civilDate: time.civilDate, minuteOfDay: 550, zone: .gmt, duration: 50)
        let visit: Appointment
        if groupOutcome {
            let review = try author.store.groupAttendanceSession(for: proposal)
            let preview = try author.store.previewGroupAttendance(members, guestCount: 1, in: review)
            guard case .recorded = try author.store.saveGroupAttendance(preview, in: review, id: outcomeID) else {
                Issue.record("The group proposal attendance stayed in preview")
                return
            }
            visit = review.appointment
        } else {
            let input = outcome == .attended ? AttendanceInput(.attended, actual: actual) : AttendanceInput(.noShow)
            visit = try author.store.saveStandingAttendance(input, for: proposal, id: outcomeID).appointment
        }
        #expect(visit.id == proposal.id)
        let queuedBooking = try await fixture.pending(author)
        let booking = try PracticeBookingSyncWire.booking(#require(queuedBooking.first))
        #expect(queuedBooking.count == 1 && booking.kind == .create && booking.predecessors.isEmpty)
        #expect(booking.standingSlotID == slot.id && booking.occurrenceDate == time.civilDate)
        #expect(booking.appointmentID == visit.id && booking.time == time && booking.group == slot.group?.roster)
        let remainder: Decimal = groupOutcome ? 3 : outcome == .attended ? 1 : 2
        let backup = try fixture.restoreLocal(from: author.store, expectedRemainingSessions: remainder)
        let pending = try await backup.db.read { db in
            try (UUID.fetchAll(db, sql: "SELECT op_id FROM appointment_outbox"),
                 UUID.fetchAll(db, sql: "SELECT op_id FROM ledger_outbox"))
        }
        #expect(pending.0 == [booking.id] && pending.1 == [outcomeID])
        #expect(try backup.appointments() == [visit])
        #expect(try await fixture.upload(author) == queuedBooking)
        let queuedOutcome = try await fixture.pending(author)
        let entry = try #require(queuedOutcome.first)
        #expect(queuedOutcome.map(\.operation.id) == [outcomeID])
        let recordType = outcome == .noShow ? PracticeLedgerSyncWire.recordType : PracticeLedgerSyncWire.ordinaryRecordType
        #expect(entry.operation.recordType == recordType)
        let fact = try PracticeLedgerSyncWire.decode(entry).entry.fact
        switch fact {
        case .groupAttendance(let record) where groupOutcome:
            #expect(record.appointmentID == visit.id && record.scheduled == time && record.roster == slot.group?.roster)
            #expect(record.bookingHeads == [booking.id] && record.predecessors.isEmpty)
            #expect(record.decision?.attendeeIDs == members && record.decision?.guestCount == 1)
            #expect(record.decision?.payerID == slot.group?.ownerID && record.decision?.purchaseID == fundingID)
        case .outcome(let record) where !groupOutcome:
            #expect(record.appointmentID == visit.id && record.predecessors.isEmpty)
            #expect(record.observedBookingHeads == [booking.id])
            #expect(record.decision?.kind == (outcome == .attended ? .attended : .noShow) && record.decision?.scheduled == time)
            #expect(record.decision?.actual == (outcome == .attended ? actual : nil))
            #expect(record.decision?.packagePayment?.purchaseID == (outcome == .attended ? fundingID : nil))
        default:
            Issue.record("Expected an exact ordinary standing attendance operation")
        }
        #expect(try await fixture.upload(author) == queuedOutcome)
        if outcomeArrivesFirst {
            try await fixture.fetch([outcomeID], on: peer)
            #expect(try peer.store.appointments().isEmpty)
            #expect(try !peer.store.ledgerHistory().contains { $0.id == outcomeID })
            try await fixture.fetch([booking.id], on: peer)
        } else {
            try await fixture.fetch([booking.id, outcomeID], on: peer)
        }
        for copy in [author.store, peer.store, backup] {
            #expect(try copy.appointments() == [visit])
            #expect(try copy.ledgerHistory().filter { $0.id == outcomeID }.map(\.fact) == [fact])
            #expect(try copy.soloPackages(clientID: fixture.clientID).balances[package] == (outcome == .noShow ? 2 : 1))
            if groupOutcome {
                let review = try copy.groupAttendanceReviews()[visit.id]
                #expect(review?.headIDs == [outcomeID] && review?.needsReview == false)
            } else {
                let review = try copy.attendanceReview(appointmentID: visit.id)
                #expect(review.headIDs == [outcomeID] && !review.hasLedgerConflict && !review.hasPendingOutcome)
            }
        }
        try await fixture.checkCaughtUp()

        let restored = try await fixture.restore(from: backup, expectedRemainingSessions: remainder)
        let note = "Fake follow-up to the standing attendance"
        try restored.second.store.saveSessionNote(note, for: visit.id, expectedRevisionID: nil)
        let further = try await restored.upload(restored.second)
        let noteEntry = try #require(further.first)
        let savedNote = try PracticeSessionNoteSyncWire.decode(noteEntry)
        #expect(further.count == 1 && savedNote.visitID == visit.id && savedNote.body == note)
        try await restored.fetch([noteEntry.operation.id], on: restored.first)
        #expect(try restored.first.store.calendarSessionNotes(for: [visit], proposals: []).current[visit.id]?.text == note)
        #expect(try restored.first.store.ledgerHistory().filter { $0.id == outcomeID }.map(\.fact) == [fact])
        try await restored.checkCaughtUp()
    }
}
