import Foundation
import SlotItDomain
@testable import SlotItStore
import Testing

@MainActor
struct DevelopmentCancellationOutcomeRecoverySyncTests {
    private enum Cancellation: CaseIterable, Sendable {
        case onTime, professional, lateUncharged, lateCharged

        var kind: AttendanceKind {
            switch self {
            case .onTime: .onTimeCancellation
            case .professional: .professionalCancellation
            case .lateUncharged, .lateCharged: .lateCancellation
            }
        }
    }

    @Test(arguments: Cancellation.allCases, [false, true])
    private func eitherPeerClearsARecordedCancellationAfterTheOtherMoveWins(cancellation: Cancellation,
                                                                             clearOnMovingPeer: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let cancelling = fixture.first, moving = fixture.second
        let charged = cancellation == .lateCharged
        let client = fixture.clientID
        let funding = UUID()
        _ = try cancelling.store.recordPurchase(.init(date: "2026-12-01", sessions: 2, amount: 17_000), clientID: client, id: funding)
        try cancelling.store.setPracticeBilling(.init(visitRate: 8_500, allowsLateCancellationCharge: true))
        let originalTime = try AppointmentTime(civilDate: "2026-12-02", minuteOfDay: 540, zone: .gmt, duration: 60)
        let visit = try cancelling.store.book(clientID: client, at: originalTime)
        let setup = try await fixture.upload(cancelling)
        let booking = try PracticeBookingSyncWire.booking(#require(setup.first { $0.operation.recordType == PracticeBookingSyncWire.recordType }))
        #expect(setup.count == 3)
        try await fixture.fetch(setup.map(\.operation.id), on: moving)
        let movedTime = try AppointmentTime(civilDate: "2026-12-02", minuteOfDay: 660, zone: .gmt, duration: 60)
        _ = try moving.store.saveBookingMove(moving.store.previewBookingMove(appointmentID: visit.id, to: movedTime))
        let moveChanges = try await fixture.upload(moving)
        let move = try PracticeBookingSyncWire.booking(#require(moveChanges.first))
        #expect(moveChanges.count == 1 && move.predecessors == [booking.id])

        let reported: Date? = switch cancellation {
        case .onTime: originalTime.start.addingTimeInterval(-86_400)
        case .professional: nil
        case .lateUncharged, .lateCharged: originalTime.start.addingTimeInterval(-900)
        }
        let input = AttendanceInput(cancellation.kind, reportedCancellation: reported, chargeMissedVisit: charged)
        let decision = try #require(try cancelling.store.previewAttendance(input, appointmentID: visit.id, cancellingBooking: true).proposed)
        let cancellationOutcome = UUID()
        try cancelling.store.cancelBookingRecordingOutcome(appointmentID: visit.id, reason: "Fake late cancellation",
            outcome: input, expectedBookingHeads: [booking.id], expectedDecision: decision, id: cancellationOutcome)
        let cancellationReceipts = try await fixture.upload(cancelling)
        let cancel = try PracticeBookingSyncWire.booking(#require(cancellationReceipts.first { $0.operation.id != cancellationOutcome }))
        let outcome = try PracticeLedgerSyncWire.decode(#require(cancellationReceipts.first { $0.operation.id == cancellationOutcome })).entry
        #expect(cancellationReceipts.count == 2 && cancel.kind == .cancel && cancel.reason == "Fake late cancellation")
        guard case .outcome(let original) = outcome.fact else { throw AttendanceError.invalidEntry }
        #expect(original.decision == decision && decision.kind == cancellation.kind && decision.reportedCancellation == reported)
        #expect(decision.quarterUnits == (charged ? 4 : 0))
        #expect(original.refundContext == (charged ? .init(purchases: [funding], appliedRefunds: []) : nil))
        try await fixture.fetch([move.id], on: cancelling)
        try await fixture.fetch([cancellationOutcome, cancel.id], on: moving)

        let chooser = clearOnMovingPeer ? moving : cancelling
        let receiver = clearOnMovingPeer ? cancelling : moving
        let heads: Set<UUID> = [move.id, cancel.id]
        let conflicted = try #require(try chooser.store.bookingStates().first { $0.id == visit.id })
        #expect(conflicted.phase == .conflict && conflicted.headIDs == heads)
        try chooser.store.resolveBookingConflict(appointmentID: visit.id, expectedHeads: heads, choosing: move.id)
        let chosenSchedule = try await fixture.upload(chooser)
        let selected = try PracticeBookingSyncWire.booking(#require(chosenSchedule.first))
        #expect(chosenSchedule.count == 1 && selected.predecessors == heads && selected.chosenOperationID == move.id)
        try await fixture.fetch([selected.id], on: receiver)

        for peer in [chooser, receiver] {
            let review = try peer.store.attendanceReview(appointmentID: visit.id)
            #expect(review.hasActiveCancellation && review.decision == decision && review.headIDs == [cancellationOutcome])
            #expect(try peer.store.appointments().first?.time == movedTime)
            #expect(throws: AttendanceError.outcomeNeedsReview) {
                try peer.store.previewAttendance(.init(.attended), appointmentID: visit.id)
            }
        }
        let open = try fixture.restoreLocal(from: chooser.store, expectedRemainingSessions: charged ? 3 : 4)
        #expect(try open.attendanceReview(appointmentID: visit.id).hasActiveCancellation)
        let moved = try #require(try chooser.store.appointments().first { $0.id == visit.id })
        let clear = try #require(try chooser.store.previewAttendanceCorrections(for: moved, replacements: [nil]).first)
        let impact = try chooser.store.previewAttendanceCorrection(appointmentID: visit.id,
                                                                   expectedHeads: [cancellationOutcome], replacement: nil)
        #expect(clear.bookingHeads == [selected.id] && clear.outcomeHeads == [cancellationOutcome] && clear.impact == impact)
        #expect(impact.previous == decision && impact.proposed == nil && impact.balanceChangeInQuarterUnits == (charged ? 4 : 0))
        let clearID = UUID()
        try chooser.store.correctAttendance(appointmentID: visit.id, expectedHeads: clear.outcomeHeads,
            replacement: nil, note: "Cleared the cancellation outcome", expectedBookingHeads: clear.bookingHeads,
            expectedImpact: clear.impact, id: clearID)
        let clearing = try await fixture.pending(chooser)
        #expect(clearing.map(\.operation.id) == [clearID])
        guard case .outcome(let cleared) = try PracticeLedgerSyncWire.decode(#require(clearing.first)).entry.fact else {
            throw AttendanceError.invalidEntry
        }
        #expect(cleared.predecessors == [cancellationOutcome] && cleared.decision == nil)
        let pending = try fixture.restoreLocal(from: chooser.store, expectedRemainingSessions: 4)
        #expect(try pending.prepareBackupExport().summary.pending == 1)
        #expect(try await fixture.upload(chooser) == clearing)
        try await fixture.fetch([clearID, clearID], on: receiver)
        for peer in [chooser, receiver] {
            let review = try peer.store.attendanceReview(appointmentID: visit.id)
            #expect(!review.hasActiveCancellation && review.decision == nil && review.headIDs == [clearID])
            #expect(try peer.store.appointments().first?.time == movedTime)
            #expect(try peer.store.ledgerHistory().filter { $0.id == cancellationOutcome } == [outcome])
        }
        try await fixture.checkCaughtUp()

        let restored = try await fixture.restore(from: pending, expectedRemainingSessions: 4)
        let next = try #require(try restored.second.store.previewAttendance(.init(.attended), appointmentID: visit.id).proposed)
        #expect(next.packagePayment == .prepaid(fixture.purchaseID))
        let nextID = UUID()
        try restored.second.store.recordAttendance(.init(.attended), appointmentID: visit.id, expectedBookingHeads: [selected.id],
                                                    expectedDecision: next, id: nextID)
        #expect(try await restored.upload(restored.second).map(\.operation.id) == [nextID])
        try await restored.fetch([nextID], on: restored.first)
        #expect(try restored.first.store.attendanceReview(appointmentID: visit.id).decision == next)
        #expect(try restored.first.store.soloPackages(clientID: client).balances[DevelopmentProfileCloudFixture.package] == 1)
        try await restored.checkCaughtUp()
    }
}
