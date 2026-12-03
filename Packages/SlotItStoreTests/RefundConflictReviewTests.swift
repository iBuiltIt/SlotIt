import Foundation
import GRDB
import SlotItDomain
import SlotItStore
import Testing

@Test func reviewedRefundChoicesKeepAppliedRefundsAcrossReceiptsAndRecheckFunding() throws {
    let practice = LedgerPractice(), store = try practice.open()
    let client = try store.addClient(name: "Robin Example")
    let purchase = try store.recordPurchase(.init(date: practice.date, sessions: 10, amount: 90_000), clientID: client.id)
    let otherPurchase = try store.recordPurchase(.init(date: practice.date, sessions: 2, amount: 16_000), clientID: client.id)
    let applied = try store.refundPurchase(otherPurchase, on: practice.date, sessions: 1, amount: 8_000)
    let peer = try practice.peer(), replica = try peer.open()
    let a = try store.refundPurchase(purchase, on: practice.date, sessions: 6, amount: 54_000)
    let b = try replica.refundPurchase(purchase, on: practice.date, sessions: 7, amount: 63_000)
    try store.replayLedgerEntries(replica.ledgerHistory().reversed())

    let stale = try store.reviewRefundConflict(purchaseID: purchase)
    #expect(stale.needsResolution && !stale.hasPendingOperations)
    #expect(stale.headIDs == [a, b])
    #expect(stale.appliedIDs == [applied])
    #expect(Set(stale.choices.map(\.id)) == [applied, a, b])
    #expect(stale.choices.first(where: { $0.id == applied })?.refund.purchaseID == otherPurchase)
    #expect(throws: AttendanceError.invalidEntry) { try store.resolveRefunds(stale, keeping: [a]) }

    try store.recordPurchase(.init(date: practice.date, sessions: 1, amount: 8_000), clientID: client.id)
    let beforeFundingCheck = try practice.ledgerCounts()
    let funded = try store.reviewRefundConflict(purchaseID: purchase)
    #expect(funded.headIDs == stale.headIDs)
    #expect(funded.remainingQuarterUnits == stale.remainingQuarterUnits + 4)
    #expect(throws: AttendanceError.outcomeChanged) { try store.resolveRefunds(stale, keeping: [applied, a]) }
    #expect(try practice.ledgerCounts() == beforeFundingCheck)

    let visit = try store.book(clientID: client.id, at: practice.time(540))
    try store.recordAttendance(.init(.noShow), appointmentID: visit.id)
    let current = try store.reviewRefundConflict(purchaseID: purchase)
    #expect(current.headIDs == funded.headIDs)
    #expect(current.remainingQuarterUnits == funded.remainingQuarterUnits)
    let before = try practice.ledgerCounts()
    #expect(throws: AttendanceError.outcomeChanged) { try store.resolveRefunds(funded, keeping: [applied, a]) }
    #expect(try practice.ledgerCounts() == before)

    let db = try DatabaseQueue(path: practice.database.path)
    try db.write { try $0.execute(sql: """
        CREATE TRIGGER interrupt_refund_review BEFORE INSERT ON ledger_outbox
        BEGIN SELECT RAISE(ABORT, 'test interruption'); END;
        """) }
    #expect(throws: DatabaseError.self) { try store.resolveRefunds(current, keeping: [applied, a]) }
    #expect(try practice.ledgerCounts() == before)
    #expect(try store.reviewRefundConflict(purchaseID: purchase) == current)
    try db.write { try $0.execute(sql: "DROP TRIGGER interrupt_refund_review") }
    try store.resolveRefunds(current, keeping: [applied, a])
    try store.resolveRefunds(current, keeping: [applied, a])
    #expect(try practice.ledgerCounts() == before.map { $0 + 1 })
    #expect(try store.reviewRefundConflict(purchaseID: purchase).appliedIDs == [applied, a])

    let newPeer = try practice.peer(), newReplica = try newPeer.open()
    let c = try store.refundPurchase(purchase, on: practice.date, sessions: 3, amount: 27_000)
    let d = try newReplica.refundPurchase(purchase, on: practice.date, sessions: 4, amount: 36_000)
    try store.replayLedgerEntries(newReplica.ledgerHistory().reversed())
    let next = try store.reviewRefundConflict(purchaseID: purchase)
    #expect(next.appliedIDs == [applied, a])
    #expect(Set(next.choices.map(\.id)) == [applied, a, c, d])
    #expect(throws: AttendanceError.invalidEntry) { try store.resolveRefunds(next, keeping: [applied, a, b]) }
    try store.resolveRefunds(next, keeping: [applied, a, c])
    #expect(try store.sessionBalance(for: client.id).refunded == 10)
}

@Test func refundReviewShowsBothChoicesAfterCompetingExplicitResolutions() throws {
    let practice = LedgerPractice(), store = try practice.open()
    let client = try store.addClient(name: "Avery Example")
    let purchase = try store.recordPurchase(.init(date: practice.date, sessions: 1, amount: 8_000), clientID: client.id)
    let peer = try practice.peer(), other = try peer.open()
    let a = try store.refundPurchase(purchase, on: practice.date, sessions: 1, amount: 7_000)
    let b = try other.refundPurchase(purchase, on: practice.date, sessions: 1, amount: 8_000)
    try store.replayLedgerEntries(other.ledgerHistory())
    try other.replayLedgerEntries(store.ledgerHistory())
    let first = try store.reviewRefundConflict(purchaseID: purchase)
    try store.resolveRefunds(first, keeping: [a])
    try other.resolveRefunds(first, keeping: [b])
    try store.replayLedgerEntries(other.ledgerHistory().reversed())

    let reopened = try store.reviewRefundConflict(purchaseID: purchase)
    #expect(reopened.needsResolution)
    #expect(reopened.headIDs.isDisjoint(with: [a, b]))
    #expect(reopened.appliedIDs.isEmpty)
    #expect(Set(reopened.choices.map(\.id)) == [a, b])
    try store.resolveRefunds(reopened, keeping: [b])
    try other.replayLedgerEntries(store.ledgerHistory().reversed())
    #expect(try other.reviewRefundConflict(purchaseID: purchase).appliedIDs == [b])
}

@Test func refundReviewWaitsForAnUnreceivedFundingReceipt() throws {
    let practice = LedgerPractice(), store = try practice.open()
    let client = try store.addClient(name: "Casey Example")
    let receipt = SessionPurchase(date: practice.date, sessions: 1, amount: 8_000)
    let purchase = try store.recordPurchase(receipt, clientID: client.id)
    let peer = try practice.peer(), other = try peer.open()
    try store.recordPurchase(receipt, clientID: client.id)
    let refund = try store.refundPurchase(purchase, on: practice.date, sessions: 1, amount: 8_000)
    try other.replayLedgerEntries(store.ledgerHistory().filter { $0.id == refund })

    let pending = try other.reviewRefundConflict(purchaseID: purchase)
    #expect(pending.hasPendingOperations)
    #expect(pending.headIDs == [refund])
    #expect(pending.choices.isEmpty)
    #expect(throws: AttendanceError.outcomeNeedsReview) { try other.resolveRefunds(pending, keeping: []) }

    try other.replayLedgerEntries(store.ledgerHistory().reversed())
    let current = try other.reviewRefundConflict(purchaseID: purchase)
    #expect(!current.hasPendingOperations)
    #expect(!current.needsResolution)
    #expect(current.appliedIDs == [refund])
}
