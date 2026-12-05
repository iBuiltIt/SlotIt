import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
import Testing

@MainActor
struct DevelopmentBuyAndApplyOverageSyncTests {
    @Test(arguments: [false, true])
    func buyingOverageReturnsTheOriginalDebitAndPreservesTheSelfPayingDropIn(applicationFirst: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture(withThirdClient: true, maximumPeople: 3)
        let author = applicationFirst ? fixture.second : fixture.first
        let receiver = applicationFirst ? fixture.first : fixture.second
        let selfPayer = try #require(fixture.thirdClientID)
        let members = [fixture.clientID, fixture.recipientID]
        let group = try author.store.createClientGroup(memberIDs: members, defaults: .init(duration: 60, name: "Example pair"))
        #expect(try await fixture.upload(author).map(\.operation.id) == [group.revisionID])
        try await fixture.fetch([group.revisionID], on: receiver)

        let smaller = GroupPackage(duration: 60, people: 2)
        let required = GroupPackage(duration: 60, people: 3)
        let hostAccount = PackagePurchaseAccount.groupBuyer(groupID: group.id, clientID: fixture.clientID)
        let personalAccount = PackagePurchaseAccount.personal(selfPayer)
        let oldPurchase = UUID(), personalPurchase = UUID()
        let smallerQuote = try #require(try author.store.packagePurchaseOffer(for: hostAccount)
            .quote(smaller, sessions: 2, date: "2026-12-01", planID: fixture.originalPlan.id))
        let personalQuote = try #require(try author.store.packagePurchaseOffer(for: personalAccount)
            .quote(DevelopmentProfileCloudFixture.package, sessions: 2, date: "2026-12-01", planID: fixture.originalPlan.id))
        #expect(try author.store.recordPackagePurchase(smallerQuote, for: hostAccount, id: oldPurchase) == .recorded)
        #expect(try author.store.recordPackagePurchase(personalQuote, for: personalAccount, id: personalPurchase) == .recorded)
        let initialPurchases = try await fixture.upload(author).map(\.operation.id)
        #expect(Set(initialPurchases) == [oldPurchase, personalPurchase])
        try await fixture.fetch(Array(initialPurchases.reversed()), on: receiver)

        let visit = try author.store.book(groupID: group.id, expectedRevisionID: group.revisionID, at: time(540))
        let nextVisit = try author.store.book(groupID: group.id, expectedRevisionID: group.revisionID, at: time(660))
        let bookings = try await fixture.upload(author)
        #expect(bookings.count == 2)
        try await fixture.fetch(bookings.map(\.operation.id), on: receiver)
        let attendance = Set(members).union([selfPayer])
        let session = try author.store.groupAttendanceSession(for: visit)
        let preview = try author.store.previewGroupAttendance(attendance, guestCount: 1, useSmallerPackage: true,
                                                              additionalOwnSessions: [selfPayer], in: session)
        let overageID = UUID()
        let overage = try #require(preview.operation.decision)
        #expect(overage.purchaseID == oldPurchase && overage.overage == .open(coveredPeople: 2))
        #expect(overage.attendeePayments == [selfPayer: .prepaid(personalPurchase)])
        _ = try author.store.saveGroupAttendance(preview, in: session, id: overageID)
        #expect(try await fixture.upload(author).map(\.operation.id) == [overageID])
        try await fixture.fetch([overageID], on: receiver)
        try checkCharges(on: receiver.store, visit: visit, host: fixture.clientID, hostReceipt: oldPurchase,
                         to: selfPayer, personalReceipt: personalPurchase)

        let lines = try author.store.reviewVisitPayment(for: visit)
        let host = try #require(lines.first { $0.isHost })
        let payment = try #require(host.dropInPayment)
        #expect(host.status == .overage && host.account == .personal(fixture.clientID))
        #expect(payment.used == smaller && payment.required == required && payment.billableGuests == 1)
        #expect(lines.first { !$0.isHost }?.status == .covered)
        let quote = try #require(payment.offer.quote(required, sessions: 2, date: "2026-12-03", planID: payment.pricingPlanID))
        let id = UUID()
        let purchaseID = ScheduleIdentity.version5(namespace: id, name: "visit-payment-purchase")
        try author.store.saveDropInPayment(.purchase(quote), from: payment, id: id)
        try author.store.saveDropInPayment(.purchase(quote), from: payment, id: id)
        let pending = try await fixture.pending(author)
        #expect(Set(pending.map(\.operation.id)) == [id, purchaseID])
        #expect(pending.allSatisfy { $0.operation.recordType == PracticeLedgerSyncWire.ordinaryRecordType })
        let entries = try pending.map { try PracticeLedgerSyncWire.decode($0).entry }
        let purchased = try #require(entries.first { $0.id == purchaseID })
        let application = try #require(entries.first { $0.id == id })
        #expect(purchased.fact == .groupPurchase(quote))
        #expect(purchased.clientID == fixture.clientID && purchased.paymentApplicationID == id)
        #expect(purchased.matchesPaymentApplication(application))
        guard case .groupAttendance(let applied) = application.fact else { throw AttendanceError.invalidEntry }
        #expect(applied.predecessors == [overageID] && applied.bookingHeads == session.bookingHeads)
        #expect(applied.dropInPaymentResolution == .purchase)
        #expect(applied.decision?.payerID == fixture.clientID && applied.decision?.purchaseID == purchaseID)
        #expect(applied.decision?.overage == nil && applied.decision?.attendeePayments == overage.attendeePayments)
        #expect(applied.decision?.attendeeIDs == attendance && applied.decision?.guestCount == 1)

        let localRestore = try fixture.restoreLocal(from: author.store, expectedRemainingSessions: 6)
        #expect(try pendingLedgerIDs(localRestore) == [id, purchaseID])
        try checkSettled(on: localRestore, fixture: fixture, visit: visit, id: id, decision: applied.decision,
                         smaller: smaller, original: oldPurchase, replacement: purchaseID, selfPayer: selfPayer,
                         personalReceipt: personalPurchase)
        #expect(try await fixture.upload(author, acknowledge: false) == pending)
        let first = applicationFirst ? id : purchaseID
        let last = applicationFirst ? purchaseID : id
        try await fixture.fetch([first, first], on: receiver)
        #expect(try receiver.store.groupAttendanceReviews()[visit.id]?.headIDs == [overageID])
        #expect(try receiver.store.ledgerHistory().allSatisfy { $0.id != id && $0.id != purchaseID })
        try checkCharges(on: receiver.store, visit: visit, host: fixture.clientID, hostReceipt: oldPurchase,
                         to: selfPayer, personalReceipt: personalPurchase)
        try await fixture.fetch([last], on: receiver)
        #expect(try await fixture.upload(author) == pending)
        for peer in [author, receiver] {
            try checkSettled(on: peer.store, fixture: fixture, visit: visit, id: id, decision: applied.decision,
                             smaller: smaller, original: oldPurchase, replacement: purchaseID, selfPayer: selfPayer,
                             personalReceipt: personalPurchase)
            #expect(try pendingLedgerIDs(peer.store).isEmpty)
            try fixture.checkRetained(pending, on: peer)
        }
        try await fixture.checkCaughtUp()

        let restored = try await fixture.restore(from: receiver.store, expectedRemainingSessions: 6)
        for peer in [restored.first, restored.second] {
            try checkSettled(on: peer.store, fixture: restored, visit: visit, id: id, decision: applied.decision,
                             smaller: smaller, original: oldPurchase, replacement: purchaseID, selfPayer: selfPayer,
                             personalReceipt: personalPurchase)
        }
        let nextSession = try restored.second.store.groupAttendanceSession(for: nextVisit)
        let next = try restored.second.store.previewGroupAttendance(attendance, guestCount: 1,
                                                                     additionalOwnSessions: [selfPayer], in: nextSession)
        #expect(next.operation.decision == applied.decision)
        let nextID = UUID()
        _ = try restored.second.store.saveGroupAttendance(next, in: nextSession, id: nextID)
        let sent = try await restored.upload(restored.second)
        #expect(sent.map(\.operation.id) == [nextID])
        #expect(try sent.first.map { try PracticeLedgerSyncWire.decode($0).entry.fact } == .groupAttendance(next.operation))
        try await restored.fetch([nextID], on: restored.first)
        for peer in [restored.first, restored.second] {
            #expect(try peer.store.groupAttendanceReviews()[nextVisit.id]?.headIDs == [nextID])
            try checkCharges(on: peer.store, visit: nextVisit, host: fixture.clientID, hostReceipt: purchaseID,
                             to: selfPayer, personalReceipt: personalPurchase)
            try checkCharges(on: peer.store, visit: visit, host: fixture.clientID, hostReceipt: purchaseID,
                             to: selfPayer, personalReceipt: personalPurchase)
            #expect(try balance(of: purchaseID, on: peer.store, for: fixture.clientID) == 0)
            #expect(try balance(of: oldPurchase, on: peer.store, for: fixture.clientID) == 2)
            #expect(try balance(of: personalPurchase, on: peer.store, for: selfPayer) == 0)
            #expect(try peer.store.ledgerHistory().filter { $0.paymentApplicationID == id }.map(\.id) == [purchaseID])
        }
        try await restored.checkCaughtUp()
    }

    private func checkSettled(on store: PracticeStore, fixture: DevelopmentProfileCloudFixture, visit: Appointment,
                              id: UUID, decision: GroupAttendanceDecision?, smaller: GroupPackage, original: UUID,
                              replacement: UUID, selfPayer: UUID, personalReceipt: UUID) throws {
        let review = try #require(try store.groupAttendanceReviews()[visit.id])
        #expect(review.headIDs == [id] && review.decision == decision && !review.needsReview)
        #expect(try balance(of: original, on: store, for: fixture.clientID) == 2)
        #expect(try balance(of: replacement, on: store, for: fixture.clientID) == 1)
        #expect(try balance(of: personalReceipt, on: store, for: selfPayer) == 1)
        #expect(try store.soloPackages(clientID: fixture.clientID).balances[smaller] == 2)
        #expect(try store.ledgerHistory().filter { $0.paymentApplicationID == id }.map(\.id) == [replacement])
        try checkCharges(on: store, visit: visit, host: fixture.clientID, hostReceipt: replacement,
                         to: selfPayer, personalReceipt: personalReceipt)
    }

    private func checkCharges(on store: PracticeStore, visit: Appointment, host: UUID, hostReceipt: UUID,
                              to selfPayer: UUID, personalReceipt: UUID) throws {
        let hostRows = try store.sessionLog(for: host, includingCharges: true)
            .filter { $0.id == .payment(visit.id, isGroupPayer: true) }
        let payerRows = try store.sessionLog(for: selfPayer, includingCharges: true)
            .filter { $0.id == .payment(visit.id, isGroupPayer: false) }
        #expect(hostRows.count == 1 && payerRows.count == 1)
        if case .sessionCharge(_, _, .prepaid(let receipt), _)? = hostRows.first?.activity {
            #expect(receipt == hostReceipt)
        } else {
            Issue.record("Expected the exact group payer's debit")
        }
        if case .sessionCharge(_, _, .prepaid(let receipt), _)? = payerRows.first?.activity {
            #expect(receipt == personalReceipt)
        } else {
            Issue.record("Expected the exact self-paying drop-in's debit")
        }
    }

    private func balance(of purchaseID: UUID, on store: PracticeStore, for clientID: UUID) throws -> Int {
        try store.db.read { db in
            let snapshot = try store.ledgerSnapshot(db)
            let purchase = try #require(snapshot.soloPurchases[clientID]?.first { $0.id == purchaseID })
            return snapshot.remainingCredit(in: purchase)
        }
    }

    private func pendingLedgerIDs(_ store: PracticeStore) throws -> Set<UUID> {
        try store.db.read { db in try Set(UUID.fetchAll(db, sql: "SELECT op_id FROM ledger_outbox")) }
    }

    private func time(_ minute: Int) throws -> AppointmentTime {
        try .init(civilDate: "2026-12-02", minuteOfDay: minute, zone: .gmt, duration: 60)
    }
}
