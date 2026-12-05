import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
import Testing

@MainActor
struct DevelopmentMissedVisitPolicySyncTests {
    enum Path: CaseIterable, Equatable, Sendable {
        case noShow, connectedNoShow, lateCancellation
    }

    @Test(arguments: Path.allCases, [false, true])
    func firstMissedVisitKeepsItsPolicyAndExactDebitThroughRecovery(path: Path, charged: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let lateCancellation = path == .lateCancellation
        let isConnectedNoShow = path == .connectedNoShow
        let binding = isConnectedNoShow ? fixture.binding : nil
        let author = charged ? fixture.first : fixture.second
        let receiver = charged ? fixture.second : fixture.first
        let fundingID = UUID()
        let funding = SessionPurchase(date: "2026-11-30", sessions: 3, amount: 24_000)
        _ = try author.store.recordPurchase(funding, clientID: fixture.clientID, id: fundingID)
        let refund = try author.store.refundPurchase(fundingID, on: "2026-12-01", sessions: 1, amount: 8_000)
        let policy = PracticeBilling(visitRate: 8_500, allowsLateCancellationCharge: true, allowsNoShowCharge: true)
        try author.store.setPracticeBilling(policy)
        let time = try AppointmentTime(civilDate: "2026-12-02", minuteOfDay: 540, zone: .gmt, duration: 60)
        let visit = try author.store.book(clientID: fixture.clientID, at: time)
        let setup = try await fixture.upload(author)
        #expect(setup.count == 4)
        let booking = try #require(setup.first { $0.operation.recordType == PracticeBookingSyncWire.recordType })
        #expect(try PracticeBookingSyncWire.booking(booking).appointmentID == visit.id)
        let bookingID = booking.operation.id
        let policyRecord = try #require(setup.first {
            $0.operation.id != fundingID && $0.operation.id != refund && $0.operation.id != bookingID
        })
        let policyID = policyRecord.operation.id
        #expect(try PracticeLedgerSyncWire.decode(policyRecord).entry.fact == .billing(.init(change: .practice(policy))))
        try await fixture.fetch([bookingID], on: receiver)

        let kind: AttendanceKind = lateCancellation ? .lateCancellation : .noShow
        let reported = lateCancellation ? time.start.addingTimeInterval(-900) : nil
        let input = AttendanceInput(kind, reportedCancellation: reported, chargeMissedVisit: charged)
        let proposal = try author.store.previewAttendance(input, appointmentID: visit.id, cancellingBooking: lateCancellation,
            soloAttendanceTrialBinding: binding, includesFirstSoloPrepaidAttendance: isConnectedNoShow,
            allowsOrdinaryNoShow: isConnectedNoShow)
        let expected = AttendanceDecision(input: input, scheduled: time, regularValue: 8_500,
            guestValue: 0, guestUsage: .none, policyRevision: policyID)
        #expect(proposal.proposed == expected)
        #expect(expected.quarterUnits == (charged ? 4 : 0) && expected.value == (charged ? 8_500 : 0))
        let outcomeID = UUID()
        if lateCancellation {
            try author.store.cancelBookingRecordingOutcome(appointmentID: visit.id, reason: "Client called",
                outcome: input, expectedBookingHeads: [bookingID], expectedDecision: expected, id: outcomeID)
        } else {
            if let binding {
                let scopedError = charged ? AttendanceError.invalidEntry : AttendanceError.outcomeChanged
                #expect(throws: scopedError) {
                    try author.store.previewAttendance(input, appointmentID: visit.id, soloAttendanceTrialBinding: binding,
                                                       includesFirstSoloPrepaidAttendance: true)
                }
                let wrongAccount = PracticeSyncAccount(containerIdentifier: binding.account.containerIdentifier,
                    environment: binding.account.environment, userRecordName: "DifferentFakeAccount")
                let wrongBinding = PracticeSyncBinding(account: wrongAccount, practiceID: binding.practiceID,
                                                       generation: binding.generation)
                #expect(throws: PracticeSyncError.self) {
                    try author.store.recordAttendance(input, appointmentID: visit.id, expectedBookingHeads: [bookingID],
                        expectedDecision: expected, soloAttendanceTrialBinding: wrongBinding,
                        includesFirstSoloPrepaidAttendance: true, allowsOrdinaryNoShow: true, id: outcomeID)
                }
                let staleHead = UUID()
                #expect(throws: BookingError.appointmentChanged) {
                    try author.store.recordAttendance(input, appointmentID: visit.id, expectedBookingHeads: [staleHead],
                        expectedDecision: expected, soloAttendanceTrialBinding: binding,
                        includesFirstSoloPrepaidAttendance: true, allowsOrdinaryNoShow: true, id: outcomeID)
                }
                #expect(try await fixture.pending(author).isEmpty)
            }
            try author.store.recordAttendance(input, appointmentID: visit.id, expectedBookingHeads: [bookingID],
                expectedDecision: expected, soloAttendanceTrialBinding: binding,
                includesFirstSoloPrepaidAttendance: isConnectedNoShow, allowsOrdinaryNoShow: isConnectedNoShow, id: outcomeID)
            try author.store.recordAttendance(input, appointmentID: visit.id, expectedBookingHeads: [bookingID],
                expectedDecision: expected, soloAttendanceTrialBinding: binding,
                includesFirstSoloPrepaidAttendance: isConnectedNoShow, allowsOrdinaryNoShow: isConnectedNoShow, id: outcomeID)
        }
        let pending = try await fixture.pending(author)
        #expect(pending.count == (lateCancellation ? 2 : 1))
        let envelope = try #require(pending.first { $0.operation.id == outcomeID })
        #expect(envelope.operation.recordType == PracticeLedgerSyncWire.ordinaryRecordType)
        let entry = try PracticeLedgerSyncWire.decode(envelope).entry
        let witness = charged ? OutcomeOperation.RefundContext(purchases: [fundingID], appliedRefunds: [refund]) : nil
        let expectedOperation = OutcomeOperation(appointmentID: visit.id, decision: expected,
            refundContext: witness, observedBookingHeads: lateCancellation ? nil : [bookingID])
        #expect(entry.clientID == fixture.clientID && entry.fact == .outcome(expectedOperation))
        let cancelID: UUID?
        if lateCancellation {
            let cancellation = try #require(pending.first { $0.operation.id != outcomeID })
            let saved = try PracticeBookingSyncWire.booking(cancellation)
            #expect(saved.kind == .cancel && saved.time == time && saved.reason == "Client called")
            #expect(saved.appointmentID == visit.id && saved.clientID == fixture.clientID && saved.predecessors == [bookingID])
            cancelID = saved.id
        } else {
            cancelID = nil
        }

        let remaining = Decimal(charged ? 3 : 4)
        let pendingStore = try fixture.restoreLocal(from: author.store, expectedRemainingSessions: remaining)
        #expect(try queuedLedgerIDs(on: pendingStore) == [outcomeID])
        if let cancelID {
            let hasPendingCancellation = try await pendingStore.db.read { db in
                try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM appointment_outbox WHERE op_id = ?)", arguments: [cancelID])
            }
            #expect(hasPendingCancellation == true)
        }
        try check(on: pendingStore, visit: visit, phase: lateCancellation ? .cancelled : .scheduled, head: outcomeID,
                  decision: expected, debit: charged)

        #expect(try await fixture.upload(author, acknowledge: false) == pending)
        try await fixture.fetch([outcomeID, outcomeID] + [cancelID].compactMap { $0 }, on: receiver)
        #expect(try receiver.store.ledgerHistory().allSatisfy { $0.id != outcomeID })
        try await fixture.fetch([refund, fundingID], on: receiver)
        #expect(try receiver.store.ledgerHistory().allSatisfy { $0.id != outcomeID })
        try await fixture.fetch([policyID], on: receiver)
        #expect(try await fixture.upload(author) == pending)
        for peer in [author, receiver] {
            try check(on: peer.store, visit: visit, phase: lateCancellation ? .cancelled : .scheduled, head: outcomeID,
                      decision: expected, debit: charged)
            try fixture.checkRetained([envelope], on: peer)
        }
        try await fixture.checkCaughtUp()

        let restored = try await fixture.restore(from: receiver.store, expectedRemainingSessions: remaining)
        for peer in [restored.first, restored.second] {
            try check(on: peer.store, visit: visit, phase: lateCancellation ? .cancelled : .scheduled, head: outcomeID,
                      decision: expected, debit: charged)
        }
        let editor = restored.second
        let bookingHeads: Set<UUID> = [cancelID ?? bookingID]
        let clear = try editor.store.previewAttendanceCorrection(appointmentID: visit.id, expectedHeads: [outcomeID], replacement: nil)
        #expect(clear.previous == expected && clear.proposed == nil && clear.balanceChangeInQuarterUnits == (charged ? 4 : 0))
        let clearID = UUID()
        let note = lateCancellation ? "Cleared the cancellation outcome" : "Cleared attendance"
        try editor.store.correctAttendance(appointmentID: visit.id, expectedHeads: [outcomeID], replacement: nil,
            note: note, expectedBookingHeads: bookingHeads, expectedImpact: clear, id: clearID)
        let correcting = try await restored.pending(editor)
        #expect(correcting.map(\.operation.id) == [clearID])
        let correction = try #require(correcting.first)
        #expect(try PracticeLedgerSyncWire.decode(correction).entry.fact == .outcome(.init(appointmentID: visit.id,
            decision: nil, predecessors: [outcomeID], note: note)))
        let pendingCorrection = try restored.restoreLocal(from: editor.store, expectedRemainingSessions: 4)
        #expect(try queuedLedgerIDs(on: pendingCorrection) == [clearID])
        try check(on: pendingCorrection, visit: visit, phase: lateCancellation ? .cancelled : .scheduled, head: clearID,
                  decision: nil, debit: false)
        #expect(try await restored.upload(editor) == correcting)
        try await restored.fetch([clearID], on: restored.first)
        for peer in [restored.first, restored.second] {
            try check(on: peer.store, visit: visit, phase: lateCancellation ? .cancelled : .scheduled, head: clearID,
                      decision: nil, debit: false)
        }
        try await restored.checkCaughtUp()
    }

    @Test func enablingConnectedNoShowStillQueuesAnExactZeroNoShow() async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let author = fixture.first, receiver = fixture.second
        let time = try AppointmentTime(civilDate: "2026-12-02", minuteOfDay: 540, zone: .gmt, duration: 60)
        let visit = try author.store.book(clientID: fixture.clientID, at: time)
        let booking = try #require(try await fixture.upload(author).first)
        try await fixture.fetch([booking.operation.id], on: receiver)
        let input = AttendanceInput(.noShow)
        let decision = try #require(try author.store.previewAttendance(input, appointmentID: visit.id,
            soloAttendanceTrialBinding: fixture.binding, includesFirstSoloPrepaidAttendance: true,
            allowsOrdinaryNoShow: true).proposed)
        #expect(PracticeSoloAttendanceSyncWire.isZeroEffect(decision))
        let id = UUID()
        try author.store.recordAttendance(input, appointmentID: visit.id, expectedBookingHeads: [booking.operation.id],
            expectedDecision: decision, soloAttendanceTrialBinding: fixture.binding,
            includesFirstSoloPrepaidAttendance: true, allowsOrdinaryNoShow: true, id: id)
        let pending = try await fixture.pending(author)
        #expect(pending.map(\.operation.id) == [id])
        let envelope = try #require(pending.first)
        #expect(envelope.operation.recordType == PracticeSoloAttendanceSyncWire.recordType)
        #expect(try PracticeSoloAttendanceSyncWire.decode(envelope).decision == decision)
        #expect(try await fixture.upload(author) == pending)
        try await fixture.fetch([id], on: receiver)
        #expect(try receiver.store.attendanceReview(appointmentID: visit.id).decision == decision)
        try await fixture.checkCaughtUp()
    }

    private func queuedLedgerIDs(on store: PracticeStore) throws -> Set<UUID> {
        try store.db.read { db in try Set(UUID.fetchAll(db, sql: "SELECT op_id FROM ledger_outbox")) }
    }

    private func check(on store: PracticeStore, visit: Appointment, phase: BookingState.Phase, head: UUID,
                       decision: AttendanceDecision?, debit: Bool) throws {
        let booking = try #require(try store.bookingStates().first { $0.id == visit.id })
        #expect(booking.phase == phase)
        let review = try store.attendanceReview(appointmentID: visit.id)
        #expect(review.headIDs == [head] && review.decision == decision)
        #expect(!review.hasLedgerConflict && !review.hasPendingOutcome && !review.hasActiveCancellation)
        let balance = try store.sessionBalance(for: visit.client.id)
        #expect(balance.usedQuarterUnits == (debit ? 4 : 0) && balance.remainingQuarterUnits == (debit ? 4 : 8))
        #expect(try store.soloPackages(clientID: visit.client.id).balances[DevelopmentProfileCloudFixture.package] == 2)
        #expect(try store.dailyValue(on: visit.time.civilDate).recorded == (debit ? 8_500 : 0))
    }
}
