import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
import Testing

@MainActor
struct DevelopmentCrossReceiptRefundSyncTests {
    @Test(arguments: [false, true], [false, true])
    func concurrentMoneyOnlyRefundChoicesKeepTheIndependentRefund(agree: Bool, chooseOnFirst: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let first = fixture.first, second = fixture.second
        let client = fixture.recipientID
        let receipt = Receipt(date: "2026-11-28", total: 10_000)
        let independent = Receipt(date: "2026-11-29", total: 8_000)
        for source in [receipt, independent] {
            try first.store.recordPurchase(source.purchase, clientID: client, id: source.id)
        }
        let purchases = try await fixture.upload(first).map(\.operation.id)
        #expect(Set(purchases) == [receipt.id, independent.id])
        try await fixture.fetch(purchases, on: second)
        let prior = try first.store.refundPurchase(independent.id, on: "2026-12-01", sessions: 1, amount: 6_000)
        #expect(try await fixture.upload(first).map(\.operation.id) == [prior])
        try await fixture.fetch([prior], on: second)

        let left = UUID(), right = UUID()
        for (peer, id, amount) in [(first, left, 6_000), (second, right, 7_000)] {
            try peer.store.refundPurchase(receipt.id, on: "2026-12-02", sessions: 0, amount: amount, id: id)
            let queued = try await fixture.pending(peer)
            #expect(queued.map(\.operation.id) == [id])
            #expect(try PracticeLedgerSyncWire.decode(#require(queued.first)).entry.fact ==
                    .refund(.init(purchaseID: receipt.id, date: "2026-12-02", sessions: 0,
                                  amount: amount, predecessors: [prior])))
            #expect(try await fixture.upload(peer) == queued)
        }
        try await fixture.fetch([right], on: first)
        try await fixture.fetch([left], on: second)
        let review = try first.store.reviewRefundConflict(purchaseID: receipt.id)
        #expect(review.needsResolution && review.headIDs == [left, right])
        #expect(review.appliedIDs == [prior] && Set(review.choices.map(\.id)) == [prior, left, right])
        #expect(try second.store.reviewRefundConflict(purchaseID: receipt.id) == review)
        let chosen = chooseOnFirst ? right : left
        let resolver = chooseOnFirst ? first : second
        let receiver = chooseOnFirst ? second : first
        let alternative = agree ? chosen : (chooseOnFirst ? left : right)
        try resolver.store.resolveRefunds(review, keeping: [prior, chosen])
        try receiver.store.resolveRefunds(review, keeping: [prior, alternative])
        let ownPending = try await fixture.pending(resolver)
        let rivalPending = try await fixture.pending(receiver)
        let own = try #require(ownPending.first), rival = try #require(rivalPending.first)
        for (peer, envelope, keeping) in [(resolver, own, chosen), (receiver, rival, alternative)] {
            guard case .resolveRefunds(let decision) = try PracticeLedgerSyncWire.decode(envelope).entry.fact else {
                Issue.record("Expected a refund resolution")
                return
            }
            #expect(decision.predecessors == [left, right] && decision.keeping == [prior, keeping])
            let restored = try fixture.restoreLocal(from: peer.store, expectedRemainingSessions: 3)
            #expect(try pendingLedgerIDs(on: restored) == [envelope.operation.id])
            #expect(try restored.reviewRefundConflict(purchaseID: receipt.id).appliedIDs == [prior, keeping])
            #expect(try await fixture.upload(peer) == [envelope])
        }
        try await fixture.fetch([own.operation.id, own.operation.id], on: receiver)
        try await fixture.fetch([rival.operation.id], on: resolver)
        let converged = try resolver.store.reviewRefundConflict(purchaseID: receipt.id)
        #expect(try receiver.store.reviewRefundConflict(purchaseID: receipt.id) == converged)
        #expect(converged.headIDs == [own.operation.id, rival.operation.id])
        #expect(converged.needsResolution == !agree)
        #expect(converged.appliedIDs == (agree ? [prior, chosen] : [prior]))
        try await fixture.checkCaughtUp()
        let restored = try await fixture.restore(from: resolver.store, expectedRemainingSessions: 3)
        if !agree {
            let reopened = try restored.first.store.reviewRefundConflict(purchaseID: receipt.id)
            #expect(reopened == converged && Set(reopened.choices.map(\.id)) == [prior, left, right])
            try restored.first.store.resolveRefunds(reopened, keeping: [prior, chosen])
            let final = try await restored.upload(restored.first).map(\.operation.id)
            #expect(final.count == 1)
            try await restored.fetch(final, on: restored.second)
        }
        let adjustment = try restored.second.store.refundPurchase(independent.id, on: "2026-12-03", sessions: 0, amount: 500)
        #expect(try await restored.upload(restored.second).map(\.operation.id) == [adjustment])
        try await restored.fetch([adjustment], on: restored.first)
        for peer in [restored.first, restored.second] {
            let settled = try peer.store.refundState(purchaseID: receipt.id)
            #expect(!settled.needsResolution && !settled.hasPendingOperations)
            #expect(Set(settled.applied.keys) == [chosen] && settled.sessions == 0)
            #expect(settled.amount == (chosen == left ? 6_000 : 7_000))
            let other = try peer.store.refundState(purchaseID: independent.id)
            #expect(Set(other.applied.keys) == [prior, adjustment] && other.sessions == 1 && other.amount == 6_500)
            #expect(try peer.store.sessionBalance(for: client).remainingQuarterUnits == 4)
        }
        try await restored.checkCaughtUp()
    }

    @Test(arguments: [false, true])
    func compatibleSessionAndMoneyOnlyRefundsKeepBothExactPayments(sessionRefundOnFirst: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let sessionsPeer = sessionRefundOnFirst ? fixture.first : fixture.second
        let moneyPeer = sessionRefundOnFirst ? fixture.second : fixture.first
        let receipt = UUID(), sessionsID = UUID(), moneyID = UUID()
        let client = fixture.recipientID
        let purchase = SessionPurchase(date: "2026-11-29", sessions: 3, amount: 18_000, listedRate: 6_000, note: "Three sessions")
        try sessionsPeer.store.recordPurchase(purchase, clientID: client, id: receipt)
        #expect(try await fixture.upload(sessionsPeer).map(\.operation.id) == [receipt])
        try await fixture.fetch([receipt], on: moneyPeer)
        let returnedSession = SessionRefund(purchaseID: receipt, date: "2026-12-02", sessions: 1, amount: 4_500,
                                            note: "Returned a session", funding: .init(purchases: [receipt], charges: []))
        let adjustment = SessionRefund(purchaseID: receipt, date: "2026-12-03", sessions: 0, amount: 900,
                                        note: "Price adjustment")
        for (peer, id, refund, balance) in [(sessionsPeer, sessionsID, returnedSession, 4), (moneyPeer, moneyID, adjustment, 5)] {
            let preview = try peer.store.previewRefund(purchaseID: receipt, on: refund.date, sessions: refund.sessions, amount: refund.amount)
            #expect(preview.remainingQuarterUnits == (3 - refund.sessions) * 4 && preview.returnedAmount == refund.amount)
            try peer.store.refundPurchase(receipt, on: refund.date, sessions: refund.sessions, amount: refund.amount, note: refund.note, id: id)
            let pending = try await fixture.pending(peer)
            #expect(pending.map(\.operation.id) == [id])
            #expect(try PracticeLedgerSyncWire.decode(#require(pending.first)).entry.fact == .refund(refund))
            let restored = try fixture.restoreLocal(from: peer.store, expectedRemainingSessions: Decimal(balance))
            #expect(try pendingLedgerIDs(on: restored) == [id])
            #expect(try restored.refundState(purchaseID: receipt).applied == [id: refund])
            #expect(try await fixture.upload(peer, acknowledge: false) == pending)
        }
        let heads = Set([sessionsID, moneyID])
        try await fixture.fetch([moneyID, moneyID], on: sessionsPeer)
        try await fixture.fetch([sessionsID], on: moneyPeer)
        #expect(try await fixture.upload(sessionsPeer).map(\.operation.id) == [sessionsID])
        #expect(try await fixture.upload(moneyPeer).map(\.operation.id) == [moneyID])
        for peer in [sessionsPeer, moneyPeer] {
            let state = try peer.store.refundState(purchaseID: receipt)
            #expect(state.headIDs == heads && !state.needsResolution && !state.hasPendingOperations)
            #expect(state.applied == [sessionsID: returnedSession, moneyID: adjustment])
            #expect(try peer.store.sessionBalance(for: client).remainingQuarterUnits == 8)
        }
        try await fixture.checkCaughtUp()
        let recovered = try await fixture.restore(from: sessionsPeer.store, expectedRemainingSessions: 4)
        let following = UUID()
        try recovered.second.store.refundPurchase(receipt, on: "2026-12-04", sessions: 0, amount: 1_200,
                                                  note: "Later adjustment", id: following)
        let later = try #require(try await recovered.upload(recovered.second).first)
        #expect(later.operation.id == following)
        #expect(try PracticeLedgerSyncWire.decode(later).entry.fact == .refund(.init(purchaseID: receipt,
            date: "2026-12-04", sessions: 0, amount: 1_200, predecessors: heads, note: "Later adjustment")))
        try await recovered.fetch([following], on: recovered.first)
        let settled = try recovered.first.store.refundState(purchaseID: receipt)
        #expect(settled.headIDs == [following] && settled.sessions == 1 && settled.amount == 6_600 && !settled.needsResolution)
        #expect(try recovered.first.store.sessionBalance(for: client).remainingQuarterUnits == 8)
        try await recovered.checkCaughtUp()
    }

    @Test(arguments: [false, true])
    func eitherPeerCanKeepTheRivalRefundAgainstTheSharedBalance(chooseOnFirst: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let first = fixture.first, second = fixture.second
        let client = fixture.recipientID
        let left = Receipt(date: "2026-11-27", total: 8_400)
        let right = Receipt(date: "2026-11-28", total: 10_500)
        let independent = Receipt(date: "2026-11-29", total: 7_200)
        let receiptIDs: Set<UUID> = [left.id, right.id, independent.id]
        for receipt in [left, right, independent] {
            try first.store.recordPurchase(receipt.purchase, clientID: client, id: receipt.id)
        }
        let receipts = try await fixture.upload(first)
        #expect(Set(receipts.map(\.operation.id)) == receiptIDs)
        try await fixture.fetch(receipts.reversed().map(\.operation.id), on: second)

        let date = "2026-12-02"
        let previous = try first.store.refundPurchase(independent.id, on: date, sessions: 1, amount: 6_700,
                                                      note: "Earlier refund")
        let priorEnvelopes = try await fixture.upload(first)
        #expect(priorEnvelopes.map(\.operation.id) == [previous])
        #expect(try PracticeLedgerSyncWire.decode(#require(priorEnvelopes.first)).entry.fact ==
                .refund(.init(purchaseID: independent.id, date: date, sessions: 1, amount: 6_700,
                              note: "Earlier refund", funding: .init(purchases: receiptIDs, charges: []))))
        try await fixture.fetch([previous], on: second)
        let time = try AppointmentTime(civilDate: date, minuteOfDay: 540, zone: .gmt, duration: 60)
        let visit = try first.store.book(clientID: client, at: time)
        let booking = try #require(try await fixture.upload(first).first)
        try await fixture.fetch([booking.operation.id], on: second)
        let input = AttendanceInput(.attended)
        let attended = try #require(try first.store.previewAttendance(input, appointmentID: visit.id).proposed)
        #expect(attended.legacyQuarterUnits == 4)
        let debit = UUID()
        try first.store.recordAttendance(input, appointmentID: visit.id, expectedBookingHeads: [booking.operation.id],
                                         expectedDecision: attended, id: debit)
        #expect(try await fixture.upload(first).map(\.operation.id) == [debit])
        try await fixture.fetch([debit], on: second)

        let authoredFunding = SessionRefund.Funding(purchases: receiptIDs, charges: [debit])
        let leftRefund = SessionRefund(purchaseID: left.id, date: date, sessions: 1, amount: 8_100,
                                       predecessors: [previous], note: "First receipt", funding: authoredFunding)
        let rightRefund = SessionRefund(purchaseID: right.id, date: date, sessions: 1, amount: 9_950,
                                        predecessors: [previous], note: "Second receipt", funding: authoredFunding)
        let firstClaim = try await save(leftRefund, on: first, fixture: fixture)
        let secondClaim = try await save(rightRefund, on: second, fixture: fixture)
        try await fixture.fetch([firstClaim.operation.id], on: second)
        try await fixture.fetch([secondClaim.operation.id], on: first)

        let selected = chooseOnFirst ? left : right
        let rival = chooseOnFirst ? right : left
        let kept = chooseOnFirst ? secondClaim : firstClaim
        let keptRefund = chooseOnFirst ? rightRefund : leftRefund
        let heads: Set<UUID> = [firstClaim.operation.id, secondClaim.operation.id]
        let original = try first.store.reviewRefundConflict(purchaseID: selected.id)
        #expect(original.needsResolution && !original.hasPendingOperations && original.remainingQuarterUnits == 4)
        #expect(original.headIDs == heads && original.appliedIDs == [previous])
        #expect(original.choices.count == 3 && Set(original.choices.map(\.refund.purchaseID)) == receiptIDs)
        #expect(original.choices.first { $0.id == kept.operation.id }?.refund == keptRefund)
        #expect(original.choices.first { $0.id == kept.operation.id }?.receipt == rival.purchase)
        #expect(original.choices.first { $0.id == previous }?.receipt == independent.purchase)
        #expect(try second.store.reviewRefundConflict(purchaseID: selected.id) == original)
        try await fixture.checkCaughtUp()

        let open = try await fixture.restore(from: first.store, expectedRemainingSessions: 3)
        let resolver = chooseOnFirst ? open.first : open.second
        let receiver = chooseOnFirst ? open.second : open.first
        let current = try resolver.store.reviewRefundConflict(purchaseID: selected.id)
        #expect(current == original)
        #expect(try receiver.store.reviewRefundConflict(purchaseID: selected.id) == current)
        #expect(throws: AttendanceError.invalidEntry) {
            try resolver.store.resolveRefunds(current, keeping: [kept.operation.id])
        }
        #expect(try await open.pending(resolver).isEmpty)
        let keeping: Set<UUID> = [previous, kept.operation.id]
        try resolver.store.resolveRefunds(current, keeping: keeping)
        try resolver.store.resolveRefunds(current, keeping: keeping)
        let pending = try await open.pending(resolver)
        #expect(pending.count == 1)
        let choice = try #require(pending.first)
        let choiceID = choice.operation.id
        #expect(choice.operation.recordType == PracticeLedgerSyncWire.recordType)
        let resolutionEntry = try PracticeLedgerSyncWire.decode(choice).entry
        let expectedResolution = RefundResolution(purchaseID: selected.id, predecessors: heads, keeping: keeping,
                                                   funding: .init(credit: authoredFunding, outcomes: [debit]))
        #expect(resolutionEntry.fact == .resolveRefunds(expectedResolution) && resolutionEntry.clientID == client)
        let local = try open.restoreLocal(from: resolver.store)
        #expect(try pendingLedgerIDs(on: local) == [choiceID])
        try checkSettled(on: local, context: .init(client: client, independent: independent.id, previous: previous,
            kept: rival.id, keptID: kept.operation.id, keptAmount: keptRefund.amount, setAside: selected.id, head: choiceID))

        #expect(try await open.upload(resolver, acknowledge: false) == pending)
        try await open.fetch([choiceID, choiceID], on: receiver)
        #expect(try await open.upload(resolver) == pending)
        let resolved = Settled(client: client, independent: independent.id, previous: previous, kept: rival.id,
                               keptID: kept.operation.id, keptAmount: keptRefund.amount, setAside: selected.id, head: choiceID)
        for peer in [resolver, receiver] {
            try checkSettled(on: peer.store, context: resolved)
            try open.checkRetained(pending, on: peer)
            #expect(Set(try peer.store.ledgerHistory().map(\.id)).isSuperset(of: heads))
        }
        try await open.checkCaughtUp()

        let restored = try await open.restore(from: receiver.store)
        let editor = restored.second
        try checkSettled(on: editor.store, context: resolved)
        let laterRefund = SessionRefund(purchaseID: selected.id, date: "2026-12-03", sessions: 0, amount: 300,
                                        predecessors: [choiceID], note: "Adjustment after restore")
        let further = try await save(laterRefund, on: editor, fixture: restored)
        try await restored.fetch([further.operation.id], on: restored.first)
        var updated = resolved
        updated.head = further.operation.id
        for peer in [restored.first, restored.second] {
            try checkSettled(on: peer.store, context: updated, extra: further.operation.id)
        }
        try await restored.checkCaughtUp()
    }

    private struct Receipt {
        let id = UUID()
        let purchase: SessionPurchase

        init(date: String, total: Int) {
            purchase = .init(date: date, sessions: 1, amount: total, listedRate: total)
        }
    }

    private struct Settled {
        let client: UUID
        let independent: UUID
        let previous: UUID
        let kept: UUID
        let keptID: UUID
        let keptAmount: Int
        let setAside: UUID
        var head: UUID
    }

    private func save(_ refund: SessionRefund, on peer: DevelopmentProfileCloudFixture.Peer,
                      fixture: DevelopmentProfileCloudFixture) async throws -> PracticeSyncStoredOperation {
        let preview = try peer.store.previewRefund(purchaseID: refund.purchaseID, on: refund.date,
                                                  sessions: refund.sessions, amount: refund.amount)
        #expect(preview.remainingQuarterUnits == 0 && preview.returnedAmount == refund.amount)
        let id = try peer.store.refundPurchase(refund.purchaseID, on: refund.date, sessions: refund.sessions,
                                              amount: refund.amount, note: refund.note)
        let operations = try await fixture.upload(peer)
        #expect(operations.map(\.operation.id) == [id])
        let envelope = try #require(operations.first)
        #expect(envelope.operation.recordType == PracticeLedgerSyncWire.recordType)
        #expect(try PracticeLedgerSyncWire.decode(envelope).entry.fact == .refund(refund))
        return envelope
    }

    private func checkSettled(on store: PracticeStore, context: Settled, extra: UUID? = nil) throws {
        let kept = try store.refundState(purchaseID: context.kept)
        let independent = try store.refundState(purchaseID: context.independent)
        let setAside = try store.refundState(purchaseID: context.setAside)
        for state in [kept, independent, setAside] {
            #expect(state.headIDs == [context.head] && !state.needsResolution && !state.hasPendingOperations)
        }
        #expect(Set(kept.applied.keys) == [context.keptID] && kept.sessions == 1 && kept.amount == context.keptAmount)
        #expect(Set(independent.applied.keys) == [context.previous] && independent.sessions == 1 && independent.amount == 6_700)
        #expect(Set(setAside.applied.keys) == Set([extra].compactMap { $0 }))
        #expect(setAside.sessions == 0 && setAside.amount == (extra == nil ? 0 : 300))
        let balance = try store.sessionBalance(for: context.client)
        #expect(balance.purchased == 3 && balance.refunded == 2 && balance.usedQuarterUnits == 4)
        #expect(balance.remainingQuarterUnits == 0)
    }

    private func pendingLedgerIDs(on store: PracticeStore) throws -> Set<UUID> {
        try store.db.read { db in
            try Set(UUID.fetchAll(db, sql: "SELECT op_id FROM ledger_outbox UNION SELECT op_id FROM practice_sync_ledger_outbox"))
        }
    }
}
