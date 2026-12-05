import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
import Testing

@MainActor
struct DevelopmentAttendanceMoveChoiceSyncTests {
    enum Visit: CaseIterable, Sendable {
        case datedDirect, datedTransferred, standingDirect, standingTransferred

        var standing: Bool { self == .standingDirect || self == .standingTransferred }
        var transferred: Bool { self == .datedTransferred || self == .standingTransferred }
    }

    enum UnpaidOrMissed: CaseIterable, Sendable {
        case datedNoShow, standingChargedNoShow, datedNoCharge, standingNeedsPayment

        var standing: Bool { self == .standingChargedNoShow || self == .standingNeedsPayment }
        var charged: Bool { self == .standingChargedNoShow }
        var attendance: AttendanceKind { self == .datedNoShow || charged ? .noShow : .attended }
    }

    @Test(arguments: UnpaidOrMissed.allCases, [false, true])
    func aMovedUnpaidOrMissedVisitKeepsItsExactOutcomeOrClearsIt(outcome: UnpaidOrMissed, keep: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let recording = keep ? fixture.first : fixture.second
        let moving = keep ? fixture.second : fixture.first
        let clientID = outcome == .standingNeedsPayment ? fixture.recipientID : fixture.clientID
        if outcome == .datedNoCharge {
            let profile = try fixture.edit(recording) { $0.noCharge = true }
            #expect(try await fixture.upload(recording).map(\.operation.id) == [profile])
            try await fixture.fetch([profile], on: moving)
        }
        let fundingID = UUID()
        _ = try recording.store.recordPurchase(.init(date: "2026-12-01", sessions: 2, amount: 17_000), clientID: fixture.clientID, id: fundingID)
        try recording.store.setPracticeBilling(.init(visitRate: 8_500, allowsNoShowCharge: true))
        let financial = try await fixture.upload(recording)
        let settings = try #require(financial.first { $0.operation.id != fundingID })
        #expect(financial.count == 2)
        try await fixture.fetch(financial.map(\.operation.id), on: moving)

        let originalTime = try time(540)
        let original: Appointment
        if outcome.standing {
            let slot = try recording.store.addStandingSlot(clientID: clientID, startingAt: originalTime)
            let root = try await fixture.upload(recording)
            #expect(root.count == 1)
            try await fixture.fetch(root.map(\.operation.id), on: moving)
            original = try recording.store.bookStandingVisit(slotID: slot.id, on: originalTime.start)
        } else {
            original = try recording.store.book(clientID: clientID, at: originalTime)
        }
        let booking = try #require(try await fixture.upload(recording).first).operation.id
        try await fixture.fetch([booking], on: moving)
        let move = try moving.store.previewBookingMove(appointmentID: original.id, to: time(660))
        let moved = try #require(try moving.store.saveBookingMove(move).first)
        let change = try #require(try await fixture.upload(moving).first).operation.id
        let input = AttendanceInput(outcome.attendance, chargeMissedVisit: outcome.charged)
        let expected = try #require(try recording.store.previewAttendance(input, appointmentID: original.id).proposed)
        #expect(expected.policyRevision == (outcome == .datedNoCharge ? nil : settings.operation.id))
        #expect(expected.value == (outcome.charged || outcome == .standingNeedsPayment ? 8_500 : 0))
        #expect(expected.quarterUnits == (outcome.charged ? 4 : 0))
        #expect(expected.packagePayment == (outcome == .standingNeedsPayment ? .needsPayment : nil))
        if outcome == .datedNoCharge { #expect(expected.noCharge == true) }
        let outcomeID = UUID()
        try recording.store.recordAttendance(input, appointmentID: original.id, expectedBookingHeads: [booking],
                                              expectedDecision: expected, id: outcomeID)
        let payment = try #require(try await fixture.upload(recording).first)
        guard case .outcome(let originalOutcome) = try PracticeLedgerSyncWire.decode(payment).entry.fact else {
            throw AttendanceError.invalidEntry
        }
        let firstType = outcome == .datedNoCharge ? PracticeLedgerSyncWire.recordType : PracticeLedgerSyncWire.ordinaryRecordType
        #expect(payment.operation.id == outcomeID && payment.operation.recordType == firstType)
        #expect(originalOutcome.observedBookingHeads == [booking])
        #expect(originalOutcome.refundContext == (outcome.charged ? .init(purchases: [fundingID], appliedRefunds: []) : nil))
        try await fixture.fetch([change], on: recording)
        try await fixture.fetch([outcomeID], on: moving)
        let review = try #require(try moving.store.attendanceMoveReview(appointmentID: original.id))
        #expect(try recording.store.attendanceMoveReview(appointmentID: original.id) == review)
        #expect(review.outcomeHeads == [outcomeID] && review.bookingHeads == [change] && review.recordedAttendance == expected)
        #expect(try moving.store.canSettleAttendanceAfterMove(review))
        let recoveredOpen = try fixture.restoreLocal(from: moving.store, expectedRemainingSessions: outcome.charged ? 3 : 4)
        #expect(try recoveredOpen.attendanceMoveReview(appointmentID: original.id) == review)

        let settledID = UUID()
        try moving.store.settleAttendanceAfterMove(review, keepingAttendance: keep, note: keep ? nil : "Cleared the recorded attendance", id: settledID)
        let receipt = try await fixture.pending(moving)
        #expect(receipt.map(\.operation.id) == [settledID])
        guard case .outcome(let choice) = try PracticeLedgerSyncWire.decode(#require(receipt.first)).entry.fact else {
            throw AttendanceError.invalidEntry
        }
        #expect(choice.predecessors == [outcomeID] && choice.decision == (keep ? expected : nil))
        #expect(receipt.map(\.operation.recordType) == [PracticeLedgerSyncWire.ordinaryRecordType])
        #expect(choice.reviewedPaidMove?.keepsAttendance == keep)
        #expect(choice.reviewedPaidMove?.comparison.bookingHeads == [change])
        #expect(choice.reviewedPaidMove?.comparison.competingMoveIDs == [change])
        #expect(choice.refundContext == (keep ? originalOutcome.refundContext : nil))
        let remaining: Decimal = keep && outcome.charged ? 3 : 4
        let pending = try fixture.restoreLocal(from: moving.store, expectedRemainingSessions: remaining)
        #expect(try pending.attendanceReview(appointmentID: original.id).headIDs == [settledID])
        #expect(try await fixture.upload(moving) == receipt)
        try await fixture.fetch([settledID, settledID], on: recording)
        for peer in [moving, recording] {
            #expect(try peer.store.attendanceReview(appointmentID: original.id).decision == choice.decision)
            #expect(try peer.store.attendanceMoveReview(appointmentID: original.id) == nil)
            #expect(try peer.store.appointments().first?.time == moved.time)
            #expect(try peer.store.ledgerHistory().filter { $0.id == outcomeID }.map(\.fact) == [.outcome(originalOutcome)])
            let debit = try debitOrigins(in: peer.store, visitID: original.id)
            let expectedDebit: [Set<UUID>] = keep && outcome.charged ? Array(repeating: [outcomeID], count: 4) : []
            #expect(debit == expectedDebit)
        }
        try await fixture.checkCaughtUp()
        let restored = try await fixture.restore(from: pending, expectedRemainingSessions: remaining)
        let note = "Fake later note on the moved visit"
        try restored.second.store.saveSessionNote(note, for: original.id, expectedRevisionID: nil)
        let later = try await restored.upload(restored.second)
        #expect(later.count == 1)
        try await restored.fetch(later.map(\.operation.id), on: restored.first)
        #expect(try restored.first.store.calendarSessionNotes(for: [moved], proposals: []).current[original.id]?.text == note)
        try await restored.checkCaughtUp()
    }

    @Test(arguments: [false, true], [false, true])
    func matchingPaidAttendanceReceiptsShareOneMovedVisitReview(keep: Bool, chooseOnFirst: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let first = fixture.first, second = fixture.second
        let chooser = chooseOnFirst ? first : second
        let receiver = chooseOnFirst ? second : first
        let client = fixture.clientID
        let original = try first.store.book(clientID: client, at: time(540))
        let booking = try #require(try await fixture.upload(first).first).operation.id
        try await fixture.fetch([booking], on: second)
        let moving = try await fixture.anotherPeer()
        let late = try await fixture.anotherPeer()
        let move = try moving.store.previewBookingMove(appointmentID: original.id, to: time(660))
        let moved = try #require(try moving.store.saveBookingMove(move).first)
        let change = try #require(try await fixture.upload(moving).first).operation.id

        let input = AttendanceInput(.attended)
        let decision = try #require(try first.store.previewAttendance(input, appointmentID: original.id).proposed)
        #expect(decision.packagePayment == .prepaid(fixture.purchaseID))
        let firstDebit = UUID(), secondDebit = UUID()
        var paid: [PracticeSyncStoredOperation] = []
        for (peer, id) in [(first, firstDebit), (second, secondDebit)] {
            try peer.store.recordAttendance(input, appointmentID: original.id, expectedBookingHeads: [booking], expectedDecision: decision, id: id)
            let envelope = try #require(try await fixture.upload(peer).first)
            #expect(envelope.operation.id == id && envelope.operation.recordType == PracticeLedgerSyncWire.ordinaryRecordType)
            paid.append(envelope)
        }
        #expect(try PracticeLedgerSyncWire.decode(paid[0]).entry.fact == PracticeLedgerSyncWire.decode(paid[1]).entry.fact)
        try await fixture.fetch([change, secondDebit], on: first)
        try await fixture.fetch([firstDebit, change], on: second)
        let review = try #require(try chooser.store.attendanceMoveReview(appointmentID: original.id))
        #expect(try receiver.store.attendanceMoveReview(appointmentID: original.id) == review)
        #expect(review.outcomeHeads == [firstDebit, secondDebit] && review.competingMoveIDs == [change])
        #expect(try chooser.store.canSettleAttendanceAfterMove(review))
        let open = try fixture.restoreLocal(from: chooser.store, expectedRemainingSessions: 1)
        #expect(try open.attendanceMoveReview(appointmentID: original.id) == review)

        let choiceID = UUID()
        try chooser.store.settleAttendanceAfterMove(review, keepingAttendance: keep,
            note: keep ? nil : "Cleared matching attendance on the moved visit", id: choiceID)
        let pending = try await fixture.pending(chooser)
        #expect(pending.map(\.operation.id) == [choiceID])
        guard case .outcome(let selected) = try PracticeLedgerSyncWire.decode(#require(pending.first)).entry.fact else {
            throw AttendanceError.invalidEntry
        }
        #expect(selected.predecessors == [firstDebit, secondDebit] && selected.decision == (keep ? decision : nil))
        let remaining = keep ? 1 : 2
        let restoredPending = try fixture.restoreLocal(from: chooser.store, expectedRemainingSessions: Decimal(remaining))
        try check(restoredPending, moved: moved, decision: selected.decision, headID: choiceID, fundingID: fixture.purchaseID, remaining: remaining)
        #expect(try await fixture.upload(chooser) == pending)
        try await fixture.fetch([choiceID], on: receiver)
        try await fixture.fetch([choiceID, secondDebit, change], on: late)
        #expect(try late.store.ledgerHistory().allSatisfy { $0.id != choiceID })
        try await fixture.fetch([firstDebit, choiceID], on: late)
        for peer in [chooser, receiver, late] {
            try check(peer.store, moved: moved, decision: selected.decision, headID: choiceID, fundingID: fixture.purchaseID, remaining: remaining)
            try fixture.checkRetained(paid + pending, on: peer)
        }
        try await fixture.checkCaughtUp()
        let restored = try await fixture.restore(from: restoredPending, expectedRemainingSessions: Decimal(remaining))
        let note = "Fake follow-up after settling matching attendance"
        try restored.second.store.saveSessionNote(note, for: original.id, expectedRevisionID: nil)
        let edit = try await restored.upload(restored.second)
        #expect(edit.count == 1)
        try await restored.fetch(edit.map(\.operation.id), on: restored.first)
        #expect(try restored.first.store.calendarSessionNotes(for: [moved], proposals: []).current[original.id]?.text == note)
        try await restored.checkCaughtUp()
    }

    @Test(arguments: [false, true], Visit.allCases)
    func reviewedPaidMoveRetainsOrReturnsTheExactDebit(keep: Bool, visit: Visit) async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let attendee = fixture.first, mover = fixture.second
        let cold = try await fixture.anotherPeer()
        let transferred = visit.transferred
        let clientID = transferred ? fixture.recipientID : fixture.clientID
        let fundingID: UUID
        if transferred {
            fundingID = UUID()
            try attendee.store.movePackageCredit(from: .personal(fixture.clientID), to: clientID,
                package: DevelopmentProfileCloudFixture.package, sessions: 1, expectedBalance: 2, id: fundingID)
            #expect(try await fixture.upload(attendee).map(\.operation.id) == [fundingID])
            try await fixture.fetch([fundingID], on: mover)
            try await fixture.fetch([fundingID], on: cold)
        } else {
            fundingID = fixture.purchaseID
        }
        let original: Appointment
        let standingSlot: StandingSlot?
        if visit.standing {
            let time = try time(540)
            let slot = try attendee.store.addStandingSlot(clientID: clientID, startingAt: time)
            let roots = try await fixture.upload(attendee)
            #expect(roots.count == 1)
            for peer in [mover, cold] {
                try await fixture.fetch(roots.map(\.operation.id), on: peer)
            }
            original = try attendee.store.bookStandingVisit(slotID: slot.id, on: time.start)
            standingSlot = slot
        } else {
            original = try attendee.store.book(clientID: clientID, at: time(540))
            standingSlot = nil
        }
        let bookingID = try #require(try await fixture.upload(attendee).first).operation.id
        try await fixture.fetch([bookingID], on: mover)
        let pendingMove = try mover.store.previewBookingMove(appointmentID: original.id, to: time(600))
        let moved = try #require(try mover.store.saveBookingMove(pendingMove).first)
        let move = try #require(try await fixture.upload(mover).first)
        let moveID = move.operation.id
        let movedBooking = try PracticeBookingSyncWire.booking(move)
        #expect(movedBooking.observedOutcomeHeads == [])
        #expect(movedBooking.standingSlotID == standingSlot?.id)
        #expect(movedBooking.occurrenceDate == (visit.standing ? original.time.civilDate : nil))

        let input = AttendanceInput(.attended)
        let payment = try #require(try attendee.store.previewAttendance(input, appointmentID: original.id).proposed)
        #expect(payment.packagePayment == .prepaid(fundingID))
        let debitID = UUID()
        try attendee.store.recordAttendance(input, appointmentID: original.id, expectedBookingHeads: [bookingID],
                                            expectedDecision: payment, id: debitID)
        let outgoing = try await fixture.upload(attendee)
        #expect(outgoing.map(\.operation.id) == [debitID])
        guard case .outcome(let originalDebit) = try PracticeLedgerSyncWire.decode(#require(outgoing.first)).entry.fact else {
            throw PracticeSyncImportError.unsupportedPayload
        }
        #expect(originalDebit.observedBookingHeads == [bookingID])
        try await fixture.fetch([debitID], on: mover)
        try await fixture.fetch([moveID], on: attendee)
        let reviewer = transferred ? mover : attendee
        let receiver = transferred ? attendee : mover
        let review = try #require(try reviewer.store.attendanceMoveReview(appointmentID: original.id))
        #expect(try receiver.store.attendanceMoveReview(appointmentID: original.id) == review)
        #expect(try reviewer.store.canSettleAttendanceAfterMove(review))
        if visit.standing {
            #expect(throws: AttendanceError.outcomeChanged) {
                try reviewer.store.keepRecordedAttendanceAfterMove(review)
            }
        }
        #expect(review.bookingHeads == [moveID] && review.outcomeHeads == [debitID] && review.competingMoveIDs == [moveID])
        #expect(review.bookingTime == moved.time && review.recordedAttendance == payment)
        let open = try await fixture.restore(from: reviewer.store, expectedRemainingSessions: 1)
        #expect(try open.second.store.attendanceMoveReview(appointmentID: original.id) == review)
        #expect(try open.second.store.canSettleAttendanceAfterMove(review))

        let id = UUID()
        let note = keep ? nil : "Reviewed the moved visit"
        try reviewer.store.settleAttendanceAfterMove(review, keepingAttendance: keep, note: note, id: id)
        try reviewer.store.settleAttendanceAfterMove(review, keepingAttendance: keep, note: note, id: id)
        let queued = try await fixture.pending(reviewer)
        #expect(queued.map(\.operation.id) == [id])
        let choice = try #require(queued.first)
        #expect(choice.operation.recordType == PracticeLedgerSyncWire.ordinaryRecordType)
        let fact = try PracticeLedgerSyncWire.decode(choice).entry.fact
        guard case .outcome(let operation) = fact else { throw PracticeSyncImportError.unsupportedPayload }
        #expect(operation.predecessors == [debitID])
        #expect(operation.decision == (keep ? payment : nil))
        #expect(operation.note == note)
        #expect(operation.reviewedPaidMove == .init(keepsAttendance: keep,
            comparison: .init(bookingHeads: [moveID], bookingTime: moved.time, competingMoveIDs: [moveID])))

        let pending = try fixture.restoreLocal(from: reviewer.store, expectedRemainingSessions: keep ? 1 : 2)
        try check(pending, moved: moved, decision: keep ? payment : nil, headID: id, fundingID: fundingID,
                  remaining: transferred ? (keep ? 0 : 1) : (keep ? 1 : 2))
        #expect(try pendingIDs(pending) == [id])
        #expect(try await fixture.upload(reviewer, acknowledge: false) == queued)
        #expect(try await fixture.pending(reviewer) == queued)
        try await fixture.fetch([id, id], on: receiver)
        try await fixture.fetch([id], on: cold)
        #expect(try cold.store.ledgerHistory().allSatisfy { $0.id != id })
        try await fixture.fetch([debitID, moveID, bookingID], on: cold)
        #expect(try await fixture.upload(reviewer) == queued)
        for peer in [reviewer, receiver, cold] {
            try check(peer.store, moved: moved, decision: keep ? payment : nil, headID: id, fundingID: fundingID,
                      remaining: transferred ? (keep ? 0 : 1) : (keep ? 1 : 2))
            #expect(try pendingIDs(peer.store).isEmpty)
            try fixture.checkRetained(queued, on: peer)
        }
        try await fixture.checkCaughtUp()

        let restored = try await fixture.restore(from: receiver.store, expectedRemainingSessions: keep ? 1 : 2)
        try check(restored.second.store, moved: moved, decision: keep ? payment : nil, headID: id, fundingID: fundingID,
                  remaining: transferred ? (keep ? 0 : 1) : (keep ? 1 : 2))
        let afterRestore = UUID()
        let actual = AttendanceInput(.attended, actual: try time(615))
        let next: AttendanceDecision
        if keep {
            let correction = try restored.second.store.previewAttendanceCorrection(appointmentID: moved.id, expectedHeads: [id],
                                                                                      replacement: actual)
            next = try #require(correction.proposed)
            try restored.second.store.correctAttendance(appointmentID: moved.id, expectedHeads: [id], replacement: actual,
                                                        note: "Added actual time", expectedImpact: correction, id: afterRestore)
        } else {
            next = try #require(try restored.second.store.previewAttendance(actual, appointmentID: moved.id).proposed)
            try restored.second.store.recordAttendance(actual, appointmentID: moved.id, expectedDecision: next, id: afterRestore)
        }
        #expect(next.packagePayment == .prepaid(fundingID))
        #expect(try await restored.upload(restored.second).map(\.operation.id) == [afterRestore])
        try await restored.fetch([afterRestore], on: restored.first)
        for peer in [restored.first, restored.second] {
            try check(peer.store, moved: moved, decision: next, headID: afterRestore, fundingID: fundingID,
                      remaining: transferred ? 0 : 1)
        }
        try await restored.checkCaughtUp()
    }

    private func time(_ minutes: Int) throws -> AppointmentTime {
        try .init(civilDate: "2026-12-02", minuteOfDay: minutes, zone: .gmt, duration: 60)
    }

    private func debitOrigins(in store: PracticeStore, visitID: UUID) throws -> [Set<UUID>]? {
        try store.db.read { try store.ledgerSnapshot($0).outcomes[visitID]?.debitOrigins }
    }

    private func pendingIDs(_ store: PracticeStore) throws -> Set<UUID> {
        try store.db.read { db in try Set(UUID.fetchAll(db, sql: "SELECT op_id FROM ledger_outbox")) }
    }

    private func check(_ store: PracticeStore, moved: Appointment, decision: AttendanceDecision?, headID: UUID, fundingID: UUID,
                       remaining: Int) throws {
        #expect(try store.appointments() == [moved])
        #expect(try store.attendanceMoveReview(appointmentID: moved.id) == nil)
        #expect(try store.terminalAttendanceClearReview(appointmentID: moved.id) == nil)
        let attendance = try store.attendanceReview(appointmentID: moved.id)
        #expect(attendance.headIDs == [headID] && attendance.decision == decision)
        #expect(!attendance.hasLedgerConflict && !attendance.hasPendingOutcome)
        let sessions = try store.db.read { db -> Int? in
            let snapshot = try store.ledgerSnapshot(db)
            return snapshot.soloPurchases[moved.client.id, default: []].first { $0.id == fundingID }
                .map { snapshot.remainingSoloSessions(in: $0) }
        }
        #expect(sessions == remaining)
        let payments = try store.sessionLog(for: moved.client.id, includingCharges: true)
            .filter { $0.id == .payment(moved.id, isGroupPayer: false) }
        if decision != nil {
            #expect(payments.count == 1)
            guard case .sessionCharge(_, _, .prepaid(fundingID), needsReview: false)? = payments.first?.activity else {
                Issue.record("Expected exactly one debit against the original funding")
                return
            }
        } else {
            #expect(payments.isEmpty)
        }
    }
}
