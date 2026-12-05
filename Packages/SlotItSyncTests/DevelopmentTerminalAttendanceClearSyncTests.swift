import Foundation
import GRDB
@testable import SlotItStore
import SlotItDomain
import Testing

@MainActor
struct DevelopmentTerminalAttendanceClearSyncTests {
    enum Source: CaseIterable, Sendable {
        case prepaid, noChargeAttended, noChargeNoShow, chargedNoShow, selectedPrepaidClear

        var hasPackageDebit: Bool { self == .prepaid || self == .selectedPrepaidClear }
        var hasNoShow: Bool { self == .noChargeNoShow || self == .chargedNoShow }
        var restoredBalance: Decimal { self == .chargedNoShow ? 4 : 2 }
    }

    @Test(arguments: [false, true], Source.allCases)
    func eitherPeerCanKeepTheExactAttendanceClearedAfterALateMove(chooseOnMovingPeer: Bool, source: Source) async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let recording = fixture.first, moving = fixture.second
        let cold = try await fixture.anotherPeer()
        let rival = source == .selectedPrepaidClear ? try await fixture.anotherPeer() : nil
        if source == .noChargeAttended {
            let free = try fixture.edit(recording) { $0.noCharge = true }
            #expect(try await fixture.upload(recording).map(\.operation.id) == [free])
            try await fixture.fetch([free], on: moving)
            try await fixture.fetch([free], on: cold)
        }
        var legacyFundingID: UUID?
        if source.hasNoShow {
            if source == .chargedNoShow {
                let id = UUID()
                _ = try recording.store.recordPurchase(.init(date: "2026-12-01", sessions: 2, amount: 17_000),
                                                      clientID: fixture.clientID, id: id)
                legacyFundingID = id
            }
            try recording.store.setPracticeBilling(.init(visitRate: 8_500, allowsNoShowCharge: true))
            let posted = try await fixture.upload(recording).map(\.operation.id)
            try await fixture.fetch(posted, on: moving)
            try await fixture.fetch(posted, on: cold)
        }
        let original = try recording.store.book(clientID: fixture.clientID, at: time(540))
        let root = try #require(try await fixture.upload(recording).first).operation.id
        try await fixture.fetch([root], on: moving)

        let input = source.hasNoShow ? AttendanceInput(.noShow, chargeMissedVisit: source == .chargedNoShow) : .init(.attended)
        let originalDecision = try #require(try recording.store.previewAttendance(input, appointmentID: original.id).proposed)
        let originalPayment: SoloPackagePayment? = source.hasPackageDebit ? .prepaid(fixture.purchaseID) : nil
        #expect(originalDecision.packagePayment == originalPayment)
        #expect((originalDecision.noCharge == true) == (source == .noChargeAttended))
        #expect(originalDecision.chargedMissedVisit == (source == .chargedNoShow))
        let originalDebit = UUID()
        try recording.store.recordAttendance(input, appointmentID: original.id, expectedBookingHeads: [root],
                                             expectedDecision: originalDecision, id: originalDebit)
        let debit = try #require(try await fixture.upload(recording).first)
        #expect(debit.operation.id == originalDebit)
        guard case .outcome(let originalOutcome) = try PracticeLedgerSyncWire.decode(debit).entry.fact
        else { throw AttendanceError.invalidEntry }
        #expect(originalOutcome.refundContext == legacyFundingID.map { .init(purchases: [$0], appliedRefunds: []) })
        try checkBalance(recording.store, purchaseID: fixture.purchaseID, clientID: fixture.clientID,
                         remaining: source.hasPackageDebit ? 1 : 2)
        #expect(try recording.store.sessionBalance(for: fixture.clientID).usedQuarterUnits == (source == .chargedNoShow ? 4 : 0))

        _ = try move(original, to: time(615), in: moving.store)
        let firstMove = try #require(try await fixture.upload(moving).first).operation.id
        let final = try move(original, to: time(690), in: moving.store)
        let laterEnvelope = try #require(try await fixture.upload(moving).first)
        let laterMove = try PracticeBookingSyncWire.booking(laterEnvelope)
        #expect(laterMove.predecessors == [firstMove] && laterMove.observedOutcomeHeads == [])

        try await fixture.fetch([firstMove], on: recording)
        let originalReview = try #require(try recording.store.attendanceMoveReview(appointmentID: original.id))
        #expect(originalReview.recordedAttendance == originalDecision && originalReview.competingMoveIDs == [firstMove])
        let clearID = UUID()
        try recording.store.settleAttendanceAfterMove(originalReview, keepingAttendance: false, note: "Cleared moved visit", id: clearID)
        let ordinaryClear = try #require(try await fixture.upload(recording).first)
        #expect(ordinaryClear.operation.id == clearID)
        try checkBalance(recording.store, purchaseID: fixture.purchaseID, clientID: fixture.clientID, remaining: 2)
        #expect(try recording.store.terminalAttendanceClearReview(appointmentID: original.id) == nil)

        var currentClear = clearID
        var choiceHistory: [UUID] = []
        var historicallyCharged: Set<UUID> = originalDecision.quarterUnits > 0 ? [originalDebit] : []
        if let rival {
            try await fixture.fetch([originalDebit, firstMove, root], on: rival)
            #expect(try rival.store.attendanceMoveReview(appointmentID: original.id) == originalReview)
            let rivalID = UUID()
            try rival.store.settleAttendanceAfterMove(originalReview, keepingAttendance: true, id: rivalID)
            #expect(try await fixture.upload(rival).map(\.operation.id) == [rivalID])
            try await fixture.fetch([rivalID], on: recording)
            let disputed = try recording.store.attendanceReview(appointmentID: original.id)
            #expect(disputed.hasLedgerConflict && disputed.headIDs == [rivalID, clearID])
            try recording.store.resolveAttendance(appointmentID: original.id, expectedHeads: disputed.headIDs, choosing: clearID)
            let resolution = try #require(try await fixture.upload(recording).first)
            currentClear = resolution.operation.id
            guard case .outcome(let selected) = try PracticeLedgerSyncWire.decode(resolution).entry.fact
            else { throw AttendanceError.invalidEntry }
            #expect(selected.decision == nil && selected.chosenOperationID == clearID && selected.predecessors == disputed.headIDs)
            choiceHistory = [currentClear, rivalID]
            historicallyCharged.insert(rivalID)
        }

        try await fixture.fetch(choiceHistory + [clearID, originalDebit], on: moving)
        try await fixture.fetch([laterMove.id], on: recording)
        let chooser = chooseOnMovingPeer ? moving : recording
        let receiver = chooseOnMovingPeer ? recording : moving
        let review = try #require(try chooser.store.terminalAttendanceClearReview(appointmentID: original.id))
        #expect(try receiver.store.terminalAttendanceClearReview(appointmentID: original.id) == review)
        #expect(review.canSettle && review.bookingTime == final.time && review.bookingHeads == [laterMove.id])
        #expect(review.outcomeHeads == [currentClear] && Set(review.clears.keys) == [clearID])
        #expect(review.clears[clearID]?.recordedAttendance == originalDecision)
        #expect(review.clears[clearID]?.reviewedBookingTime == originalReview.bookingTime)
        #expect(review.clears[clearID]?.competingMoveIDs == [laterMove.id])
        #expect(throws: AttendanceError.outcomeNeedsReview) {
            _ = try chooser.store.previewAttendance(input, appointmentID: original.id)
        }
        let restoredOpen = try fixture.restoreLocal(from: chooser.store, expectedRemainingSessions: source.restoredBalance)
        #expect(try restoredOpen.terminalAttendanceClearReview(appointmentID: original.id) == review)

        let keptID = UUID()
        try chooser.store.settleTerminalAttendanceClear(review, id: keptID)
        try chooser.store.settleTerminalAttendanceClear(review, id: keptID)
        let pending = try await fixture.pending(chooser)
        let envelope = try #require(pending.first)
        #expect(pending.map(\.operation.id) == [keptID])
        #expect(envelope.operation.recordType == PracticeLedgerSyncWire.ordinaryRecordType)
        let entry = try PracticeLedgerSyncWire.decode(envelope).entry
        guard case .outcome(let kept) = entry.fact else { throw AttendanceError.invalidEntry }
        #expect(kept.predecessors == [currentClear] && kept.decision == nil && kept.debitKey == nil)
        #expect(kept.terminalClearChoice == .init(clearIDs: [clearID],
            comparison: .init(bookingHeads: [laterMove.id], bookingTime: final.time, competingMoveIDs: [laterMove.id])))

        let restoredPending = try fixture.restoreLocal(from: chooser.store, expectedRemainingSessions: source.restoredBalance)
        let pendingIDs = try await restoredPending.db.read { try UUID.fetchAll($0, sql: "SELECT op_id FROM ledger_outbox") }
        #expect(pendingIDs == [keptID])
        try checkCleared(restoredPending, booking: final, keptID: keptID, original: originalOutcome, debitID: originalDebit,
                         clearID: clearID, historicallyCharged: historicallyCharged, fixture: fixture)

        #expect(try await fixture.upload(chooser, acknowledge: false) == pending)
        try await fixture.fetch([keptID], on: cold)
        #expect(try cold.store.ledgerHistory().allSatisfy { $0.id != keptID })
        let blockedBackup = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).slotitbackup")
        defer { try? FileManager.default.removeItem(at: blockedBackup) }
        #expect(throws: PracticeBackupError.attendanceChangesHeld) { try cold.store.exportBackup(to: blockedBackup) }
        try await fixture.fetch(choiceHistory + [clearID, originalDebit, firstMove, root], on: cold)
        #expect(try cold.store.ledgerHistory().allSatisfy { $0.id != keptID })
        try await fixture.fetch([keptID, laterMove.id], on: cold)
        try await fixture.fetch([keptID, keptID], on: receiver)
        #expect(try await fixture.upload(chooser) == pending)
        if let rival { try await fixture.fetch([keptID, currentClear, clearID, laterMove.id], on: rival) }
        let peers = [recording, moving, cold] + [rival].compactMap { $0 }
        for peer in peers {
            try checkCleared(peer.store, booking: final, keptID: keptID, original: originalOutcome, debitID: originalDebit,
                             clearID: clearID, historicallyCharged: historicallyCharged, fixture: fixture)
            try fixture.checkRetained(pending, on: peer)
            #expect(try await fixture.pendingInventory(peer).isEmpty)
        }
        try await fixture.checkCaughtUp()

        let rebuilt = try await fixture.restore(from: restoredPending, expectedRemainingSessions: source.restoredBalance)
        try checkCleared(rebuilt.second.store, booking: final, keptID: keptID, original: originalOutcome, debitID: originalDebit,
                         clearID: clearID, historicallyCharged: historicallyCharged, fixture: rebuilt)
        let attended = AttendanceInput(.attended)
        let next = try #require(try rebuilt.second.store.previewAttendance(attended, appointmentID: final.id).proposed)
        let freeAttendance = source == .noChargeAttended
        let nextPayment: SoloPackagePayment? = freeAttendance ? nil : .prepaid(fixture.purchaseID)
        #expect(next.packagePayment == nextPayment && (next.noCharge == true) == freeAttendance)
        let afterRestore = UUID()
        try rebuilt.second.store.recordAttendance(attended, appointmentID: final.id, expectedBookingHeads: [laterMove.id],
                                                  expectedDecision: next, id: afterRestore)
        let after = try #require(try await rebuilt.upload(rebuilt.second).first)
        #expect(after.operation.id == afterRestore)
        guard case .outcome(let nextOutcome) = try PracticeLedgerSyncWire.decode(after).entry.fact
        else { throw AttendanceError.invalidEntry }
        #expect(nextOutcome.predecessors == [keptID] && nextOutcome.decision == next)
        try await rebuilt.fetch([afterRestore], on: rebuilt.first)
        for peer in [rebuilt.first, rebuilt.second] {
            try checkBalance(peer.store, purchaseID: fixture.purchaseID, clientID: fixture.clientID, remaining: freeAttendance ? 2 : 1)
            #expect(try peer.store.sessionBalance(for: fixture.clientID).usedQuarterUnits == 0)
            let current = try peer.store.attendanceReview(appointmentID: final.id)
            #expect(current.headIDs == [afterRestore] && current.decision == next && !current.hasLedgerConflict)
            #expect(try peer.store.terminalAttendanceClearReview(appointmentID: final.id) == nil)
            let history = try peer.store.ledgerHistory(for: fixture.clientID)
            #expect(history.contains(entry))
            #expect(chargedOutcomeIDs(in: history) == historicallyCharged.union(freeAttendance ? [] : [afterRestore]))
        }
        try await rebuilt.checkCaughtUp()
    }

    private func time(_ minute: Int) throws -> AppointmentTime {
        try AppointmentTime(civilDate: "2026-12-02", minuteOfDay: minute, zone: .gmt, duration: 60)
    }

    private func move(_ visit: Appointment, to time: AppointmentTime, in store: PracticeStore) throws -> Appointment {
        let preview = try store.previewBookingMove(appointmentID: visit.id, to: time)
        return try #require(try store.saveBookingMove(preview).first)
    }

    private func checkCleared(_ store: PracticeStore, booking: Appointment, keptID: UUID, original: OutcomeOperation,
                              debitID: UUID, clearID: UUID, historicallyCharged: Set<UUID>, fixture: DevelopmentProfileCloudFixture) throws {
        #expect(try store.appointments() == [booking])
        let current = try store.attendanceReview(appointmentID: booking.id)
        #expect(current.headIDs == [keptID] && current.decision == nil)
        #expect(!current.hasLedgerConflict && !current.hasPendingOutcome)
        #expect(try store.terminalAttendanceClearReview(appointmentID: booking.id) == nil)
        #expect(try store.attendanceMoveReview(appointmentID: booking.id) == nil)
        let history = try store.ledgerHistory(for: fixture.clientID)
        let saved = try #require(history.first { $0.id == debitID })
        let clear = try #require(history.first { $0.id == clearID })
        #expect(saved.fact == .outcome(original))
        guard case .outcome(let cleared) = clear.fact else { throw AttendanceError.invalidEntry }
        #expect(cleared.predecessors == [debitID] && cleared.decision == nil)
        #expect(chargedOutcomeIDs(in: history) == historicallyCharged)
        try checkBalance(store, purchaseID: fixture.purchaseID, clientID: fixture.clientID, remaining: 2)
        let legacy = try store.sessionBalance(for: fixture.clientID)
        #expect(legacy.remainingQuarterUnits == (original.decision?.chargedMissedVisit == true ? 8 : 0))
    }

    private func chargedOutcomeIDs(in history: [LedgerEntry]) -> Set<UUID> {
        Set(history.compactMap { entry in
            guard case .outcome(let operation) = entry.fact, operation.debitKey != nil,
                  (operation.decision?.quarterUnits ?? 0) > 0 else { return nil }
            return entry.id
        })
    }

    private func checkBalance(_ store: PracticeStore, purchaseID: UUID, clientID: UUID, remaining: Int) throws {
        let sessions = try store.db.read { db -> Int? in
            let snapshot = try store.ledgerSnapshot(db)
            return snapshot.soloPurchases[clientID, default: []].first { $0.id == purchaseID }
                .map { snapshot.remainingSoloSessions(in: $0) }
        }
        #expect(sessions == remaining)
    }
}
