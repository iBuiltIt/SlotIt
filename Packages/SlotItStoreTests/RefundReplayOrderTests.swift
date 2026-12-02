import Foundation
import SlotItDomain
import SlotItStore
import Testing

private func checkRefund(_ state: LedgerProjection.RefundState, applied: Set<UUID>, disputed: Bool,
                         pending: Bool, heads: Set<UUID>, order: [String]) throws {
    try #require(Set(state.applied.keys) == applied, "Delivery: \(order)")
    try #require(state.needsResolution == disputed, "Delivery: \(order)")
    try #require(state.hasPendingOperations == pending, "Delivery: \(order)")
    try #require(state.headIDs == heads, "Delivery: \(order)")
}

// The two receipts and booking are shared before the peers go offline.
// Different refund amounts make the owner's choice observable in the cash report.
private struct RefundPeers {
    let baseline: LedgerPractice
    let client: UUID
    let visit: UUID
    let receipts: [UUID]
    let refunds: [UUID]
    let left: PracticeStore
    let right: PracticeStore
    let leftHome: LedgerPractice
    let rightHome: LedgerPractice

    init(alreadyAttended: Bool) throws {
        baseline = LedgerPractice()
        let initial = try baseline.open()
        client = try initial.addClient(name: "Robin Example").id
        let purchase = SessionPurchase(date: baseline.date, sessions: 1, amount: 8_000)
        receipts = try [initial.recordPurchase(purchase, clientID: client), initial.recordPurchase(purchase, clientID: client)]
        visit = try initial.book(clientID: client, at: baseline.time(540)).id
        if alreadyAttended { try initial.recordAttendance(.init(.attended), appointmentID: visit) }
        leftHome = try baseline.peer()
        rightHome = try baseline.peer()
        left = try leftHome.open()
        right = try rightHome.open()
        refunds = try [left.refundPurchase(receipts[0], on: baseline.date, sessions: 1, amount: 6_000),
                       right.refundPurchase(receipts[1], on: baseline.date, sessions: 1, amount: 7_000)]
    }

    func check(_ store: PracticeStore, kept: Set<UUID>, disputed: Bool, pending: Bool,
               purchased: Int, attended: Bool, heads: Set<UUID>, order: [String]) throws {
        let balance = try store.sessionBalance(for: client)
        let cash = try store.dailyValue(on: baseline.date).paymentsCollected
        let expectedCash = purchased * 8_000 - (kept.contains(refunds[0]) ? 6_000 : 0) - (kept.contains(refunds[1]) ? 7_000 : 0)
        try #require(balance == SessionBalance(purchased: purchased, refunded: kept.count, usedQuarterUnits: attended ? 4 : 0),
                     "Delivery: \(order), balance: \(balance)")
        try #require(cash == expectedCash, "Delivery: \(order), cash: \(cash)")
        for (receipt, claim) in zip(receipts, refunds) {
            let state = try store.refundState(purchaseID: receipt)
            try checkRefund(state, applied: kept.intersection([claim]), disputed: disputed,
                            pending: pending, heads: heads, order: order)
        }
    }
}

private extension LedgerPractice {
    // Each order starts with its own copy of the common practice. Deliver the next
    // operation in a separate transaction so children really can arrive before parents.
    func replayEveryOrder(_ events: [(String, UUID)], from writer: PracticeStore, expectedOrders: Int,
                          checkPrefix: (PracticeStore, Set<UUID>, Set<UUID>, [String]) throws -> Void) throws {
        let history = try writer.ledgerHistory()
        let operations = try events.map { name, id in (name, try #require(history.first { $0.id == id })) }
        let initialCounts = try ledgerCounts()
        var orders = 0
        func permute(_ order: [Int], remaining: [Int]) throws {
            if !remaining.isEmpty {
                for next in remaining { try permute(order + [next], remaining: remaining.filter { $0 != next }) }
                return
            }
            let copy = try peer()
            let store = try copy.open()
            var seen: Set<UUID> = [], refundIDs: Set<UUID> = [], referenced: Set<UUID> = []
            var names: [String] = []
            // Intermediate checkpoints include unresolved, funded and waiting-for-parent states.
            for index in order {
                let (name, entry) = operations[index]
                try store.replayLedgerEntries([entry, entry])
                names.append(name)
                seen.insert(entry.id)
                switch entry.fact {
                case .refund(let refund):
                    refundIDs.insert(entry.id)
                    referenced.formUnion(refund.predecessors)
                case .resolveRefunds(let choice):
                    refundIDs.insert(entry.id)
                    referenced.formUnion(choice.predecessors)
                default: break
                }
                try checkPrefix(store, seen, refundIDs.subtracting(referenced), names)
            }
            let reopened = try copy.open()
            try checkPrefix(reopened, seen, refundIDs.subtracting(referenced), names)
            let delivered = order.map { operations[$0].1 }
            try reopened.replayLedgerEntries(delivered.reversed())
            let persisted = try reopened.ledgerHistory().filter { seen.contains($0.id) }
            try #require(Set(persisted.map(\.id)) == seen && persisted.allSatisfy(delivered.contains))
            try #require(try copy.ledgerCounts() == [initialCounts[0] + order.count, initialCounts[1]])
            try checkPrefix(reopened, seen, refundIDs.subtracting(referenced), names)
            if order == Array(operations.indices.reversed()) {
                // A cold receiver can also receive the choice and all its evidence in one transaction.
                let batchHome = try peer(), batchReceiver = try batchHome.open()
                try batchReceiver.replayLedgerEntries(delivered)
                try checkPrefix(batchReceiver, seen, refundIDs.subtracting(referenced), names)
                try #require(try batchHome.ledgerCounts() == [initialCounts[0] + order.count, initialCounts[1]])
            }
            orders += 1
        }
        try permute([], remaining: Array(operations.indices))
        #expect(orders == expectedOrders)
    }
}

@Test func replayEveryOrderOfIndependentAttendanceRefundsAndFunding() throws {
    let peers = try RefundPeers(alreadyAttended: false)
    let attendancePeer = try peers.baseline.peer()
    let attendance = try attendancePeer.open()
    let debit = UUID()
    try attendance.recordAttendance(.init(.attended), appointmentID: peers.visit, id: debit)
    let store = peers.left
    try store.replayLedgerEntries(peers.right.ledgerHistory() + attendance.ledgerHistory())
    let topUp = try store.recordPurchase(.init(date: peers.baseline.date, sessions: 1, amount: 8_000), clientID: peers.client)
    let claims = Set(peers.refunds)
    try store.resolveRefunds(purchaseID: peers.receipts[0], expectedHeads: claims, keeping: claims)
    let history = try store.ledgerHistory()
    let choice = try #require(history.first { if case .resolveRefunds = $0.fact { true } else { false } })
    let events = [("refund A", peers.refunds[0]), ("refund B", peers.refunds[1]), ("attended", debit),
                  ("third receipt", topUp), ("keep both", choice.id)]
    try peers.baseline.replayEveryOrder(events, from: peers.left, expectedOrders: 120) { replica, seen, heads, order in
        let arrived = claims.intersection(seen)
        let attended = seen.contains(debit)
        let purchased = seen.contains(topUp) ? 3 : 2
        let fundedChoice = seen.contains(choice.id) && arrived == claims && attended && purchased == 3
        // Only one of the original two credits remains after attendance. A later
        // purchase can fund both refunds once the owner's decision takes effect.
        let disputed = arrived == claims && attended && !fundedChoice
        try peers.check(replica, kept: disputed ? [] : arrived, disputed: disputed,
                        pending: seen.contains(choice.id) && !fundedChoice,
                        purchased: purchased, attended: attended, heads: heads, order: order)
    }
}

@Test(arguments: [nil, 0, 1] as [Int?]) func replayEveryOrderOfConflictingOwnerChoices(finalReceipt: Int?) throws {
    let peers = try RefundPeers(alreadyAttended: true)
    let claims = Set(peers.refunds)
    let writers = [peers.left, peers.right]
    try peers.left.replayLedgerEntries(peers.right.ledgerHistory())
    try peers.right.replayLedgerEntries(peers.left.ledgerHistory())
    let choices = try writers.enumerated().map { index, writer in
        try writer.resolveRefunds(purchaseID: peers.receipts[index], expectedHeads: claims, keeping: [peers.refunds[index]])
        return try #require(writer.ledgerHistory().first { if case .resolveRefunds = $0.fact { true } else { false } })
    }
    try peers.left.replayLedgerEntries(choices)
    let finalSelection = Set(finalReceipt.map { [peers.refunds[$0]] } ?? [])
    try peers.left.resolveRefunds(purchaseID: peers.receipts[0], expectedHeads: Set(choices.map(\.id)),
                                  keeping: finalSelection)
    let history = try peers.left.ledgerHistory()
    let final = try #require(history.first {
        if case .resolveRefunds(let decision) = $0.fact { decision.predecessors == Set(choices.map(\.id)) } else { false }
    })
    let events = [("refund A", peers.refunds[0]), ("refund B", peers.refunds[1]), ("keep A", choices[0].id),
                  ("keep B", choices[1].id), ("final choice", final.id)]
    try peers.baseline.replayEveryOrder(events, from: peers.left, expectedOrders: 120) { replica, seen, heads, order in
        let arrived = seen.intersection(claims)
        let receivedChoices = choices.indices.filter { seen.contains(choices[$0].id) }
        let finalReady = arrived == claims && receivedChoices.count == 2 && seen.contains(final.id)
        let kept: Set<UUID>
        if finalReady { kept = finalSelection }
        else if arrived != claims { kept = arrived }
        else if receivedChoices.count == 1 { kept = [peers.refunds[receivedChoices[0]]] }
        else { kept = [] }
        let pending = (arrived != claims && !receivedChoices.isEmpty) || (seen.contains(final.id) && !finalReady)
        try peers.check(replica, kept: kept, disputed: arrived == claims && !finalReady && receivedChoices.count != 1, pending: pending,
                        purchased: 2, attended: true, heads: heads, order: order)
    }
}

@Test func replayEveryOrderFromAnEmptyLedgerPreservesAnIndependentRefund() throws {
    let baseline = LedgerPractice()
    let client = try baseline.open().addClient(name: "Devon Example").id
    let home = try baseline.peer(), writer = try home.open()
    let separate = try writer.recordPurchase(.init(date: home.date, sessions: 1, amount: 4_000), clientID: client)
    let independentHome = try home.peer(), independent = try independentHome.open()
    let uncontested = try independent.refundPurchase(separate, on: home.date, sessions: 1, amount: 4_000)
    let receipt = try writer.recordPurchase(.init(date: home.date, sessions: 1, amount: 8_000), clientID: client)
    let peer = try home.peer(), other = try peer.open()
    let first = try writer.refundPurchase(receipt, on: home.date, sessions: 1, amount: 5_000)
    let second = try other.refundPurchase(receipt, on: home.date, sessions: 1, amount: 6_500)
    try writer.replayLedgerEntries(other.ledgerHistory())
    try writer.resolveRefunds(purchaseID: receipt, expectedHeads: [first, second], keeping: [second])
    try writer.replayLedgerEntries(independent.ledgerHistory())
    let choice = try #require(writer.ledgerHistory().first { if case .resolveRefunds = $0.fact { true } else { false } })

    let events = [("independent purchase", separate), ("contested purchase", receipt), ("independent refund", uncontested),
                  ("first refund", first), ("second refund", second), ("keep second", choice.id)]
    try baseline.replayEveryOrder(events, from: writer, expectedOrders: 720) { replica, seen, heads, order in
        let purchases = seen.intersection([separate, receipt])
        let claims = seen.intersection([first, second])
        let funded = purchases.count == 2 // Both writers had seen both receipts.
        let choiceReady = seen.contains(choice.id) && funded && claims.count == 2
        let disputed = funded && claims.count == 2 && !choiceReady
        let kept: Set<UUID> = choiceReady ? [second] : (funded && !disputed ? claims : [])
        let paidSeparately = seen.contains(uncontested) && seen.contains(separate)
        let pending = (seen.contains(uncontested) && !paidSeparately) || (!claims.isEmpty && !funded) ||
            (seen.contains(choice.id) && !choiceReady)
        let cashIn = (seen.contains(separate) ? 4_000 : 0) + (seen.contains(receipt) ? 8_000 : 0)
        let cashOut = (paidSeparately ? 4_000 : 0) + (kept.contains(first) ? 5_000 : 0) + (kept.contains(second) ? 6_500 : 0)
        let balance = try replica.sessionBalance(for: client)
        try #require(balance == SessionBalance(purchased: purchases.count, refunded: kept.count + (paidSeparately ? 1 : 0),
                                               usedQuarterUnits: 0), "Delivery: \(order), balance: \(balance)")
        try #require(try replica.dailyValue(on: home.date).paymentsCollected == cashIn - cashOut, "Delivery: \(order)")
        for id in purchases {
            let state = try replica.refundState(purchaseID: id)
            let expected: Set<UUID> = id == receipt ? kept : (paidSeparately ? [uncontested] : [])
            try checkRefund(state, applied: expected, disputed: disputed, pending: pending, heads: heads, order: order)
        }
    }
}
