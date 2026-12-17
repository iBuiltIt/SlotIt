import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
import Testing

@MainActor
struct DevelopmentDirectPrepaidChoiceSyncTests {
    @Test(arguments: [false, true])
    func eitherPeerKeepsTheOtherPeersDirectDebit(afterOpenRestore: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture(initialBalance: 1)
        let left = try await claim(on: fixture.first, minute: 540, fixture: fixture)
        let right = try await claim(on: fixture.second, minute: 660, fixture: fixture)
        try await fixture.fetch([right.attendanceID], on: fixture.first)
        try await fixture.fetch([right.bookingID], on: fixture.first)
        try await fixture.fetch([left.bookingID, left.attendanceID], on: fixture.second)
        try await fixture.checkCaughtUp()
        let firstReview = try #require(try fixture.first.store.reviewOrdinaryDirectPrepaidConflict(for: left.visitID,
            expectedBookingHeads: [left.bookingID], binding: fixture.binding))
        #expect(try fixture.second.store.reviewOrdinaryDirectPrepaidConflict(for: right.visitID, binding: fixture.binding) == firstReview)
        #expect(firstReview.claims.map(\.attendanceID) == [left.attendanceID, right.attendanceID])
        #expect(firstReview.purchaseID == fixture.purchaseID)

        let open = try await fixture.restore(from: fixture.first.store, expectedRemainingSessions: 0)
        let copiedReview = try #require(try open.second.store.reviewOrdinaryDirectPrepaidConflict(for: right.visitID, binding: open.binding))
        #expect(copiedReview.claims.map(\.decision) == firstReview.claims.map(\.decision))
        #expect(copiedReview.claims.map(\.bookingCreateID) == firstReview.claims.map(\.bookingCreateID))
        #expect(copiedReview.claims.map(\.attendanceID) == firstReview.claims.map(\.attendanceID))
        #expect(copiedReview.claims.allSatisfy { $0.attendanceReceipt.isBaseline })

        let active = afterOpenRestore ? open : fixture
        let chooser = afterOpenRestore ? active.first : active.second
        let receiver = afterOpenRestore ? active.second : active.first
        let keep = afterOpenRestore ? right : left
        let release = afterOpenRestore ? left : right
        let review = try #require(try chooser.store.reviewOrdinaryDirectPrepaidConflict(for: keep.visitID, binding: active.binding))
        let id = UUID()
        let choice = try chooser.store.settleSyncableDirectPrepaidConflict(review, keeping: keep.visitID, id: id)
        #expect(try chooser.store.settleSyncableDirectPrepaidConflict(review, keeping: keep.visitID, id: id) == choice)
        #expect(choice.usesOrdinaryDelivery && choice.kept.attendanceID == keep.attendanceID
                && choice.released.attendanceID == release.attendanceID)
        let pending = try await active.pending(chooser)
        #expect(Set(pending.map(\.operation.id)) == [id, choice.releaseID])
        #expect(pending.allSatisfy { $0.operation.recordType == PracticeLedgerSyncWire.ordinaryRecordType })
        let byID = Dictionary(uniqueKeysWithValues: try pending.map { try PracticeLedgerSyncWire.decode($0).entry }.map { ($0.id, $0) })
        #expect(byID[id]?.fact == .settleDirectPrepaid(choice))
        #expect(byID[choice.releaseID]?.fact == .outcome(choice.releasedPayment(from: release.decision, settlementID: id)))

        let recoveredPending = try active.restoreLocal(from: chooser.store, expectedRemainingSessions: 0)
        #expect(try pendingIDs(recoveredPending) == [id, choice.releaseID])
        try check(recoveredPending, choiceID: id, choice: choice, keep: keep, release: release)
        #expect(try await active.upload(chooser, acknowledge: false) == pending)
        let first = afterOpenRestore ? id : choice.releaseID
        let second = afterOpenRestore ? choice.releaseID : id
        try await active.fetch([first, first], on: receiver)
        #expect(try receiver.store.ledgerHistory().allSatisfy { $0.id != id && $0.id != choice.releaseID })
        #expect(try receiver.store.attendanceReview(appointmentID: keep.visitID).hasLedgerConflict)
        #expect(try receiver.store.attendanceReview(appointmentID: release.visitID).hasLedgerConflict)
        try await active.fetch([second], on: receiver)
        #expect(try await active.upload(chooser) == pending)
        for peer in [chooser, receiver] {
            try check(peer.store, choiceID: id, choice: choice, keep: keep, release: release)
            let unpaid = try #require(try peer.store.appointments().first { $0.id == release.visitID })
            #expect(try peer.store.reviewVisitPayment(for: unpaid).first?.canRecordPurchase == true)
            try active.checkRetained(pending, on: peer)
            #expect(try pendingIDs(peer.store).isEmpty)
        }
        try await active.checkCaughtUp()

        let restored = try await active.restore(from: receiver.store, expectedRemainingSessions: 0)
        try check(restored.second.store, choiceID: id, choice: choice, keep: keep, release: release)
        let account = PackagePurchaseAccount.personal(restored.clientID)
        let quote = try #require(try restored.second.store.packagePurchaseOffer(for: account).quote(
            DevelopmentProfileCloudFixture.package, sessions: 1, date: "2026-12-03", planID: restored.originalPlan.id))
        let visit = try #require(try restored.second.store.appointments().first { $0.id == release.visitID })
        let due = try #require(try restored.second.store.reviewVisitPayment(for: visit).first)
        #expect(due.canRecordPurchase)
        let newPurchase = UUID()
        for _ in 0..<2 {
            #expect(try restored.second.store.recordPackagePurchase(quote, for: account, id: newPurchase, forVisit: due) == .recorded)
        }
        #expect(throws: VisitDropInPaymentError.reviewChanged) {
            try restored.second.store.recordPackagePurchase(quote, for: account, id: UUID(), forVisit: due)
        }
        #expect(try await restored.upload(restored.second).map(\.operation.id) == [newPurchase])
        try await restored.fetch([newPurchase], on: restored.first)
        #expect(try restored.first.store.ledgerHistory().first { $0.id == newPurchase }?.fact == .groupPurchase(quote))
        try check(restored.first.store, choiceID: id, choice: choice, keep: keep, release: release, expectedBalance: 1)
        try await restored.checkCaughtUp()

        let line = try #require(try restored.first.store.reviewVisitPayment(for: visit).first)
        guard case .solo(let preview) = line.settlement else {
            Issue.record("The released visit should accept the replacement session.")
            return
        }
        let application = UUID()
        for _ in 0..<2 {
            try restored.first.store.correctAttendance(appointmentID: visit.id, expectedHeads: preview.outcomeHeads,
                replacement: preview.replacement, note: "Applied prepaid session", expectedBookingHeads: preview.bookingHeads,
                expectedImpact: preview.impact, id: application)
        }
        #expect(try await restored.upload(restored.first).map(\.operation.id) == [application])
        try await restored.fetch([application, application], on: restored.second)
        try await restored.checkCaughtUp()
        let copy = try restored.restoreLocal(from: restored.second.store, expectedRemainingSessions: 0)
        for store in [restored.first.store, restored.second.store, copy] {
            #expect(try store.attendanceReview(appointmentID: keep.visitID).decision == keep.decision)
            #expect(try store.attendanceReview(appointmentID: release.visitID).decision?.packagePayment == .prepaid(newPurchase))
            #expect(try store.reviewVisitPayment(for: visit).first?.status == .covered)
            #expect(try store.ledgerHistory().filter { $0.id == application }.count == 1)
        }
    }

    @Test(arguments: [false, true], [false, true])
    func simultaneousOrdinaryChoicesKeepOneDebit(keepSame: Bool, firstResolves: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture(initialBalance: 1)
        let left = try await claim(on: fixture.first, minute: 540, fixture: fixture)
        let right = try await claim(on: fixture.second, minute: 660, fixture: fixture)
        let independentID = try await purchaseSessions(2, on: fixture.first, fixture: fixture)
        try await fixture.fetch([independentID], on: fixture.second)
        let independent = try await claim(on: fixture.first, minute: 780, fixture: fixture, purchaseID: independentID)
        try await fixture.fetch([independent.attendanceID, independent.bookingID], on: fixture.second)
        try await fixture.fetch([right.bookingID, right.attendanceID], on: fixture.first)
        try await fixture.fetch([left.bookingID, left.attendanceID], on: fixture.second)
        let review = try #require(try fixture.first.store.reviewOrdinaryDirectPrepaidConflict(for: left.visitID, binding: fixture.binding))
        #expect(try fixture.second.store.reviewOrdinaryDirectPrepaidConflict(for: right.visitID, binding: fixture.binding) == review)

        let firstID = UUID(), secondID = UUID()
        let first = try fixture.first.store.settleSyncableDirectPrepaidConflict(review, keeping: left.visitID, id: firstID)
        let second = try fixture.second.store.settleSyncableDirectPrepaidConflict(review, keeping: keepSame ? left.visitID : right.visitID,
                                                                                  id: secondID)
        let firstSent = try await fixture.upload(fixture.first, acknowledge: false)
        let secondSent = try await fixture.upload(fixture.second, acknowledge: false)
        #expect(Set(firstSent.map(\.operation.id)) == [firstID, first.releaseID])
        #expect(Set(secondSent.map(\.operation.id)) == [secondID, second.releaseID])
        let deliveries = [(fixture.first, [secondID, second.releaseID]), (fixture.second, [first.releaseID, firstID])]
        for (peer, ids) in firstResolves ? deliveries : Array(deliveries.reversed()) {
            try await fixture.fetch([ids[0], ids[0]], on: peer)
            #expect(try peer.store.ledgerHistory().allSatisfy { !ids.contains($0.id) })
            try await fixture.fetch([ids[1]], on: peer)
            let history = try peer.store.ledgerHistory()
            #expect(history.contains { $0.id == firstID && $0.fact == .settleDirectPrepaid(first) })
            #expect(history.contains { $0.id == secondID && $0.fact == .settleDirectPrepaid(second) })
            try fixture.checkRetained(firstSent + secondSent, on: peer)
            try checkCredit(peer.store, client: fixture.clientID, receiptID: fixture.purchaseID, independent: independent)
            #expect(try peer.store.attendanceReview(appointmentID: left.visitID).hasLedgerConflict == !keepSame)
            #expect(try peer.store.attendanceReview(appointmentID: right.visitID).hasLedgerConflict == !keepSame)
            let reopened = try peer.store.reviewOrdinaryDirectPrepaidConflict(for: right.visitID, binding: fixture.binding)
            #expect((reopened != nil) == !keepSame)
            if keepSame {
                #expect(try peer.store.attendanceReview(appointmentID: right.visitID).headIDs == [first.releaseID, second.releaseID])
            }
            if let reopened {
                #expect(reopened.comparedChoiceIDs == [firstID, secondID])
                #expect(reopened.claims.map(\.attendanceID) == [left.attendanceID, right.attendanceID])
                let attendance = try peer.store.attendanceReview(appointmentID: left.visitID)
                #expect(throws: AttendanceError.outcomeNeedsReview) {
                    try peer.store.previewAttendanceCorrection(appointmentID: left.visitID, expectedHeads: attendance.headIDs, replacement: nil)
                }
            }
        }
        #expect(try fixture.first.store.attendanceReview(appointmentID: left.visitID) == fixture.second.store.attendanceReview(appointmentID: left.visitID))
        #expect(try fixture.first.store.attendanceReview(appointmentID: right.visitID) == fixture.second.store.attendanceReview(appointmentID: right.visitID))
        #expect(try await fixture.upload(fixture.first) == firstSent)
        #expect(try await fixture.upload(fixture.second) == secondSent)
        try await fixture.checkCaughtUp()

        let restored: DevelopmentProfileCloudFixture
        let winner: Claim
        if keepSame {
            winner = left
            restored = try await fixture.restore(from: fixture.first.store, expectedRemainingSessions: 1)
            #expect(try restored.second.store.reviewOrdinaryDirectPrepaidConflict(for: right.visitID, binding: restored.binding) == nil)
            let cleared = UUID()
            try restored.second.store.correctAttendance(appointmentID: right.visitID, expectedHeads: [first.releaseID, second.releaseID],
                replacement: nil, note: "Cleared the unpaid visit", expectedBookingHeads: [right.bookingID], id: cleared)
            #expect(try await restored.upload(restored.second).map(\.operation.id) == [cleared])
            try await restored.fetch([cleared], on: restored.first)
            let attendance = try restored.first.store.attendanceReview(appointmentID: right.visitID)
            #expect(attendance.decision == nil && attendance.headIDs == [cleared] && !attendance.hasPendingOutcome)
        } else {
            let saver = firstResolves ? fixture.first : fixture.second
            let open = try await fixture.restore(from: saver.store, expectedRemainingSessions: 1)
            let chooser = firstResolves ? open.first : open.second
            let receiver = firstResolves ? open.second : open.first
            winner = firstResolves ? right : left
            let loser = firstResolves ? left : right
            let comparison = try #require(try chooser.store.reviewOrdinaryDirectPrepaidConflict(for: winner.visitID, binding: open.binding))
            #expect(comparison.comparedChoiceIDs == [firstID, secondID])
            #expect(comparison.claims.map(\.decision) == review.claims.map(\.decision))
            #expect(comparison.claims.allSatisfy { $0.attendanceReceipt.isBaseline })
            try checkCredit(chooser.store, client: fixture.clientID, receiptID: fixture.purchaseID, independent: independent)
            let id = UUID()
            let choice = try chooser.store.settleSyncableDirectPrepaidConflict(comparison, keeping: winner.visitID, id: id)
            #expect(try chooser.store.settleSyncableDirectPrepaidConflict(comparison, keeping: winner.visitID, id: id) == choice)
            #expect(choice.predecessors == comparison.comparedChoiceIDs && choice.kept.attendanceID == winner.attendanceID)
            let pending = try await open.pending(chooser)
            let facts = Dictionary(uniqueKeysWithValues: try pending.map { ($0.operation.id, try PracticeLedgerSyncWire.decode($0).entry.fact) })
            #expect(facts == [id: .settleDirectPrepaid(choice), choice.releaseID: .outcome(choice.releasedPayment(from: loser.decision, settlementID: id))])
            let recovered = try open.restoreLocal(from: chooser.store, expectedRemainingSessions: 1)
            #expect(try pendingIDs(recovered) == [id, choice.releaseID])
            try checkCredit(recovered, client: fixture.clientID, receiptID: fixture.purchaseID, independent: independent, keeps: winner)
            #expect(try await open.upload(chooser, acknowledge: false) == pending)
            let deliveries = firstResolves ? [id, choice.releaseID] : [choice.releaseID, id]
            try await open.fetch([deliveries[0]], on: receiver)
            #expect(try receiver.store.attendanceReview(appointmentID: winner.visitID).hasLedgerConflict)
            try await open.fetch([deliveries[1]], on: receiver)
            #expect(try receiver.store.reviewOrdinaryDirectPrepaidConflict(for: winner.visitID, binding: open.binding) == nil)
            #expect(try receiver.store.attendanceReview(appointmentID: loser.visitID).headIDs == [choice.releaseID])
            try checkCredit(receiver.store, client: fixture.clientID, receiptID: fixture.purchaseID, independent: independent, keeps: winner)
            #expect(try await open.upload(chooser) == pending)
            try await open.checkCaughtUp()
            restored = try await open.restore(from: receiver.store, expectedRemainingSessions: 1)
        }
        let further = try await purchaseSessions(1, on: restored.second, fixture: restored)
        try await restored.fetch([further], on: restored.first)
        try checkCredit(restored.first.store, client: fixture.clientID, receiptID: fixture.purchaseID,
                        independent: independent, keeps: winner, expectedBalance: 2)
        try await restored.checkCaughtUp()
    }

    private func checkCredit(_ store: PracticeStore, client: UUID, receiptID: UUID, independent: Claim,
                             keeps winner: Claim? = nil, expectedBalance: Int = 1) throws {
        let payments = try store.sessionLog(for: client, includingCharges: true).filter { entry in
            if case .sessionCharge(_, _, .prepaid(receiptID), _) = entry.activity { return true }
            return false
        }
        #expect(payments.count == 1)
        if let winner { #expect(payments.first?.id == .payment(winner.visitID, isGroupPayer: false)) }
        let attendance = try store.attendanceReview(appointmentID: independent.visitID)
        #expect(attendance.decision == independent.decision && attendance.headIDs == [independent.attendanceID])
        #expect(!attendance.hasLedgerConflict && !attendance.hasPendingOutcome)
        let independentID = try #require(independent.decision.packagePayment?.purchaseID)
        try store.db.read { db in
            let snapshot = try store.ledgerSnapshot(db)
            let contested = try #require(snapshot.credits.records[receiptID])
            let untouched = try #require(snapshot.credits.records[independentID])
            #expect(snapshot.remainingSoloSessions(in: contested) == 0)
            #expect(snapshot.remainingSoloSessions(in: untouched) == 1)
        }
        #expect(try store.soloPackages(clientID: client).balances[DevelopmentProfileCloudFixture.package, default: 0] == expectedBalance)
    }

    private func purchaseSessions(_ sessions: Int, on peer: DevelopmentProfileCloudFixture.Peer,
                                  fixture: DevelopmentProfileCloudFixture) async throws -> UUID {
        let account = PackagePurchaseAccount.personal(fixture.clientID)
        let receipt = try #require(try peer.store.packagePurchaseOffer(for: account).quote(DevelopmentProfileCloudFixture.package,
            sessions: sessions, date: "2026-12-01", planID: fixture.originalPlan.id))
        let id = UUID()
        #expect(try peer.store.recordPackagePurchase(receipt, for: account, id: id) == .recorded)
        #expect(try await fixture.upload(peer).map(\.operation.id) == [id])
        return id
    }

    private struct Claim {
        let visitID: UUID
        let bookingID: UUID
        let attendanceID: UUID
        let decision: AttendanceDecision
    }

    private func claim(on peer: DevelopmentProfileCloudFixture.Peer, minute: Int, fixture: DevelopmentProfileCloudFixture,
                       purchaseID: UUID? = nil)
        async throws -> Claim {
        let booked = try peer.store.book(clientID: fixture.clientID,
            at: .init(civilDate: "2026-12-02", minuteOfDay: minute, zone: .gmt, duration: 60))
        let booking = try #require(try await fixture.upload(peer).first)
        let input = AttendanceInput(.attended)
        let decision = try #require(try peer.store.previewAttendance(input, appointmentID: booked.id).proposed)
        #expect(decision.packagePayment == .prepaid(purchaseID ?? fixture.purchaseID))
        let id = UUID()
        try peer.store.recordAttendance(input, appointmentID: booked.id, expectedBookingHeads: [booking.operation.id],
                                        expectedDecision: decision, id: id)
        let attendance = try await fixture.upload(peer)
        #expect(attendance.map(\.operation.id) == [id])
        #expect(attendance.map(\.operation.recordType) == [PracticeLedgerSyncWire.ordinaryRecordType])
        return Claim(visitID: booked.id, bookingID: booking.operation.id, attendanceID: id, decision: decision)
    }

    private func check(_ store: PracticeStore, choiceID: UUID, choice: DirectPrepaidSettlement, keep: Claim, release: Claim,
                       expectedBalance: Int = 0) throws {
        let history = try store.ledgerHistory()
        #expect(history.first { $0.id == choiceID }?.fact == .settleDirectPrepaid(choice))
        #expect(history.first { $0.id == choice.releaseID }?.fact == .outcome(choice.releasedPayment(from: release.decision, settlementID: choiceID)))
        let paid = try store.attendanceReview(appointmentID: keep.visitID)
        let unpaid = try store.attendanceReview(appointmentID: release.visitID)
        #expect(paid.decision == keep.decision && paid.headIDs == [keep.attendanceID])
        #expect(unpaid.decision?.kind == .attended && unpaid.decision?.packagePayment == .needsPayment)
        #expect(unpaid.headIDs == [choice.releaseID])
        #expect(!paid.hasLedgerConflict && !paid.hasPendingOutcome && !unpaid.hasLedgerConflict && !unpaid.hasPendingOutcome)
        let client = try #require(history.first { $0.id == choiceID }?.clientID)
        let payments = try store.sessionLog(for: client, includingCharges: true).filter { entry in
            if case .sessionCharge(_, _, .prepaid, _) = entry.activity { return true }
            return false
        }
        #expect(payments.map(\.id) == [.payment(keep.visitID, isGroupPayer: false)])
        #expect(try store.soloPackages(clientID: client).balances[DevelopmentProfileCloudFixture.package, default: 0] == expectedBalance)
    }

    private func pendingIDs(_ store: PracticeStore) throws -> Set<UUID> {
        try store.db.read { db in try Set(UUID.fetchAll(db, sql: "SELECT op_id FROM ledger_outbox")) }
    }
}
