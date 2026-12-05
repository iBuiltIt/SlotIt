import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
import Testing

@MainActor
struct DevelopmentGroupBuyAndApplyCompetingPaymentSyncTests {
    @Test(arguments: [false, true], [(false, false), (false, true), (true, false), (true, true)])
    func eitherPeerCanKeepTheOtherApplicationAndPreserveThePurchase(useUpgrade: Bool, scenario: (keepPurchase: Bool, reverse: Bool)) async throws {
        try await compare(initiallyUnpaid: false, firstBuys: true, rivalUpgrades: useUpgrade,
                          keepFirst: scenario.keepPurchase, reverse: scenario.reverse)
    }

    @Test(arguments: [false, true], [(false, false), (false, true), (true, false), (true, true)])
    func eitherPeerCanKeepEitherInitiallyUnpaidBuyAndApplyAlternative(useUpgrade: Bool, scenario: (keepPurchase: Bool, reverse: Bool)) async throws {
        try await compare(initiallyUnpaid: true, firstBuys: true, rivalUpgrades: useUpgrade,
                          keepFirst: scenario.keepPurchase, reverse: scenario.reverse)
    }

    @Test(arguments: [false, true], [false, true])
    func eitherPeerCanKeepTheOtherInitiallyUnpaidUpgradeOrNoCharge(keepUpgrade: Bool, reverse: Bool) async throws {
        try await compare(initiallyUnpaid: true, firstBuys: false, rivalUpgrades: false, keepFirst: keepUpgrade, reverse: reverse)
    }

    private func compare(initiallyUnpaid: Bool, firstBuys: Bool, rivalUpgrades: Bool, keepFirst: Bool, reverse: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture(withThirdClient: true, maximumPeople: 3)
        let first = reverse ? fixture.second : fixture.first
        let rival = reverse ? fixture.first : fixture.second
        let host = fixture.clientID
        let selfPayer = try #require(fixture.thirdClientID)
        let roster = [host, fixture.recipientID]
        let group = try first.store.createClientGroup(memberIDs: roster, defaults: .init(duration: 60, name: "Example pair"))
        let smaller = GroupPackage(duration: 60, people: 2)
        let full = GroupPackage(duration: 60, people: 3)
        let oldReceiptID = UUID(), personalReceiptID = UUID()
        let hostAccount = PackagePurchaseAccount.groupBuyer(groupID: group.id, clientID: host)
        let smallerUnits = initiallyUnpaid && firstBuys ? 1 : 2
        let boughtUnits = firstBuys ? (initiallyUnpaid ? 1 : 2) : 0
        let initialBalance = 3 + smallerUnits - (initiallyUnpaid ? 0 : 1)
        let rivalBalance = initialBalance - (initiallyUnpaid ? 1 : 0)
        let settledBalance = rivalBalance + boughtUnits
        let existingCash = smallerUnits * 8_000 + 10_000
        for (account, package, id, sessions) in [(hostAccount, smaller, oldReceiptID, smallerUnits),
                                                (.personal(selfPayer), DevelopmentProfileCloudFixture.package, personalReceiptID, 2)] {
            let offer = try first.store.packagePurchaseOffer(for: account)
            let quote = try #require(offer.quote(package, sessions: sessions, date: "2026-12-01", planID: fixture.originalPlan.id))
            #expect(try first.store.recordPackagePurchase(quote, for: account, id: id) == .recorded)
        }
        let setup = try await fixture.upload(first).map(\.operation.id)
        #expect(Set(setup) == [group.revisionID, oldReceiptID, personalReceiptID])
        try await fixture.fetch(Array(setup.reversed()), on: rival)
        let existingReceipts = try first.store.ledgerHistory().filter { [oldReceiptID, personalReceiptID].contains($0.id) }
        #expect(existingReceipts.count == 2)

        let time = try AppointmentTime(civilDate: "2026-12-02", minuteOfDay: 540, zone: .gmt, duration: 60)
        let visit = try first.store.book(groupID: group.id, expectedRevisionID: group.revisionID, at: time)
        let laterTime = try AppointmentTime(civilDate: "2026-12-02", minuteOfDay: 660, zone: .gmt, duration: 60)
        let laterVisit = try first.store.book(groupID: group.id, expectedRevisionID: group.revisionID, at: laterTime)
        let booked = try await fixture.upload(first)
        #expect(booked.count == 2)
        try await fixture.fetch(booked.map(\.operation.id), on: rival)
        let session = try first.store.groupAttendanceSession(for: visit)
        let people = Set(roster).union([selfPayer])
        let preview = try first.store.previewGroupAttendance(people, guestCount: 1, useSmallerPackage: !initiallyUnpaid,
                                                              additionalOwnSessions: [selfPayer], in: session)
        let baseDecision = try #require(preview.operation.decision)
        let separate = [selfPayer: GroupAttendeePayment.prepaid(personalReceiptID)]
        let originalHostDebit = initiallyUnpaid ? nil : oldReceiptID
        #expect(baseDecision.purchaseID == originalHostDebit && baseDecision.attendeePayments == separate)
        #expect(baseDecision.overage == (initiallyUnpaid ? nil : .open(coveredPeople: 2)))
        let base = UUID()
        _ = try first.store.saveGroupAttendance(preview, in: session, id: base)
        #expect(try await fixture.upload(first).map(\.operation.id) == [base])
        try await fixture.fetch([base], on: rival)

        let firstReview = try hostPayment(for: visit, on: first.store, initiallyUnpaid: initiallyUnpaid)
        let rivalReview = try hostPayment(for: visit, on: rival.store, initiallyUnpaid: initiallyUnpaid)
        #expect(firstReview == rivalReview && firstReview.required == full)
        let upgrade = try #require(firstReview.upgrade)
        #expect(upgrade.quote.charge == 3_000)
        let purchase: GroupPackagePurchase?
        if firstBuys {
            let quote = try #require(firstReview.offer.quote(full, sessions: boughtUnits, date: "2026-12-02", planID: firstReview.pricingPlanID))
            #expect(quote.charge == boughtUnits * 11_000)
            purchase = quote
        } else {
            purchase = nil
        }
        let firstID = UUID(), rivalID = UUID()
        let purchaseID = ScheduleIdentity.version5(namespace: firstID, name: "visit-payment-purchase")
        try first.store.saveDropInPayment(purchase.map(VisitDropInPayment.Choice.purchase) ?? .upgrade, from: firstReview, id: firstID)
        try rival.store.saveDropInPayment(rivalUpgrades ? .upgrade : .noCharge(clients: [], guests: 1), from: rivalReview, id: rivalID)
        let firstExpected: Set<UUID> = firstBuys ? [firstID, purchaseID] : [firstID]
        let firstPending = try await fixture.pending(first)
        let pendingLocal = try fixture.restoreLocal(from: first.store, expectedRemainingSessions: Decimal(settledBalance))
        #expect(try await localPendingIDs(pendingLocal) == firstExpected)
        let rivalLocal = try fixture.restoreLocal(from: rival.store, expectedRemainingSessions: Decimal(rivalBalance))
        #expect(try await localPendingIDs(rivalLocal) == [rivalID])

        let firstSent = try await fixture.upload(first)
        #expect(firstSent == firstPending && Set(firstSent.map(\.operation.id)) == firstExpected)
        let rivalSent = try await fixture.upload(rival)
        #expect(rivalSent.map(\.operation.id) == [rivalID])
        let exactFacts = try (firstSent + rivalSent).map { try PracticeLedgerSyncWire.decode($0).entry }
        let purchaseEntry: LedgerEntry? = if let purchase {
            try assertPurchase(id: purchaseID, applicationID: firstID, owner: host, quote: purchase, in: exactFacts)
        } else {
            nil
        }
        let firstResolution: DropInPaymentResolution = firstBuys ? .purchase : .upgrade
        let rivalResolution: DropInPaymentResolution = rivalUpgrades ? .upgrade : .noCharge
        let firstDebit = firstBuys ? purchaseID : oldReceiptID
        for entry in exactFacts where entry.id != purchaseID {
            guard case .groupAttendance(let operation) = entry.fact else { throw AttendanceError.invalidEntry }
            #expect(operation.predecessors == [base] && operation.bookingHeads == session.bookingHeads)
            #expect(operation.decision?.payerID == host && operation.decision?.attendeePayments == separate)
            #expect(operation.dropInPaymentResolution == (entry.id == firstID ? firstResolution : rivalResolution))
            #expect(operation.decision?.purchaseID == (entry.id == firstID ? firstDebit : oldReceiptID))
        }

        if reverse { try await fixture.fetch([rivalID], on: first) }
        if firstBuys {
            let bundle = reverse ? [firstID, purchaseID] : [purchaseID, firstID]
            try await fixture.fetch([bundle[0], bundle[0]], on: rival)
            #expect(try rival.store.groupAttendanceReviews()[visit.id]?.headIDs == [rivalID])
            #expect(try rival.store.ledgerHistory().allSatisfy { $0.id != purchaseID && $0.id != firstID })
            try await fixture.fetch([bundle[1], bundle[1]], on: rival)
        } else {
            try await fixture.fetch([firstID, firstID], on: rival)
        }
        if !reverse { try await fixture.fetch([rivalID], on: first) }

        let rivals: Set<UUID> = [firstID, rivalID]
        var heldReceipts: [UUID] = initiallyUnpaid ? [oldReceiptID] : []
        if firstBuys { heldReceipts.append(purchaseID) }
        for peer in [first, rival] {
            let store = peer.store
            let review = try #require(try store.groupAttendanceReviews()[visit.id])
            #expect(review.headIDs == rivals && review.needsReview && review.decision == baseDecision)
            let firstChoice = try #require(review.recordedChoices.first { $0.id == firstID })
            let rivalChoice = try #require(review.recordedChoices.first { $0.id == rivalID })
            #expect(firstChoice.purchase == purchase && firstChoice.dropInPaymentResolution == firstResolution)
            #expect(rivalChoice.purchase == nil && rivalChoice.dropInPaymentResolution == rivalResolution)
            #expect(firstChoice.reservesPrepaidSession == (firstBuys || initiallyUnpaid))
            #expect(rivalChoice.reservesPrepaidSession == initiallyUnpaid)
            try verifyPayments(on: store, host: host, receipts: existingReceipts, existingCash: existingCash,
                               purchaseEntry: purchaseEntry, purchase: purchase, upgrade: upgrade, keptUpgradeID: nil)
            try verifyCredit(on: store, receipt: oldReceiptID, remaining: smallerUnits - 1)
            if firstBuys { try verifyCredit(on: store, receipt: purchaseID, remaining: boughtUnits - 1) }
            try checkCharge(on: store, visit: visit, payer: host, isHost: true, receipt: originalHostDebit)
            try checkCharge(on: store, visit: visit, payer: selfPayer, isHost: false, receipt: personalReceiptID)
            try fixture.checkRetained(firstSent + rivalSent, on: peer)
        }
        try await fixture.checkCaughtUp()

        let restored = try await fixture.restore(from: rival.store,
                                                 expectedRemainingSessions: Decimal(initialBalance + boughtUnits - heldReceipts.count))
        for peer in [restored.first, restored.second] {
            let review = try #require(try peer.store.groupAttendanceReviews()[visit.id])
            #expect(review.headIDs == rivals && review.decision == baseDecision && review.needsReview)
            #expect(Set(review.recordedChoices.map(\.id)) == rivals)
            try verifyCredit(on: peer.store, receipt: oldReceiptID, remaining: smallerUnits - 1)
            if firstBuys { try verifyCredit(on: peer.store, receipt: purchaseID, remaining: boughtUnits - 1) }
        }
        let chooserIsFirst = keepFirst == reverse
        let chooser = chooserIsFirst ? restored.first : restored.second
        let receiver = chooserIsFirst ? restored.second : restored.first
        let keptID = keepFirst ? firstID : rivalID
        let keptResolution = keepFirst ? firstResolution : rivalResolution
        let selectedReceipt = keepFirst ? firstDebit : oldReceiptID
        let keptUpgradeID = keptResolution == .upgrade ? keptID : nil
        let choiceSession = try chooser.store.groupAttendanceSession(for: visit)
        for receipt in heldReceipts {
            let version = try chooser.store.packagePurchaseVersion(id: receipt)
            #expect(throws: GroupPurchaseEditError.sessionsInUse) {
                try chooser.store.revisePackagePurchase(id: receipt, to: nil, ifCurrent: version)
            }
        }
        #expect(throws: AttendanceError.outcomeNeedsReview) {
            try chooser.store.previewGroupAttendance(nil, in: choiceSession)
        }
        let choice = try chooser.store.previewGroupAttendanceChoice(keptID, in: choiceSession)
        #expect(choice.operation.predecessors == rivals && choice.operation.keptDropInPaymentID == keptID)
        #expect(choice.operation.decision?.purchaseID == selectedReceipt && choice.operation.decision?.attendeePayments == separate)
        let choiceID = UUID()
        _ = try chooser.store.saveGroupAttendance(choice, in: choiceSession, id: choiceID)
        let pending = try await restored.pending(chooser)
        #expect(pending.map(\.operation.id) == [choiceID])
        #expect(try pending.first.map { try PracticeLedgerSyncWire.decode($0).entry.fact } == .groupAttendance(choice.operation))
        let local = try restored.restoreLocal(from: chooser.store, expectedRemainingSessions: Decimal(settledBalance))
        #expect(try await localPendingIDs(local) == [choiceID])
        #expect(try local.groupAttendanceReviews()[visit.id]?.decision == choice.operation.decision)
        #expect(try await restored.upload(chooser) == pending)
        try await restored.fetch([choiceID, choiceID], on: receiver)
        let smallerAfterChoice = smallerUnits - (selectedReceipt == oldReceiptID ? 1 : 0)
        let fullAfterChoice = boughtUnits - (selectedReceipt == purchaseID ? 1 : 0)
        for peer in [chooser, receiver] {
            let review = try #require(try peer.store.groupAttendanceReviews()[visit.id])
            #expect(review.headIDs == [choiceID] && review.decision == choice.operation.decision && !review.needsReview)
            try verifyCredit(on: peer.store, receipt: oldReceiptID, remaining: smallerAfterChoice)
            if firstBuys { try verifyCredit(on: peer.store, receipt: purchaseID, remaining: fullAfterChoice) }
            try verifyPayments(on: peer.store, host: host, receipts: existingReceipts, existingCash: existingCash,
                               purchaseEntry: purchaseEntry, purchase: purchase, upgrade: upgrade, keptUpgradeID: keptUpgradeID)
            try checkCharge(on: peer.store, visit: visit, payer: host, isHost: true, receipt: selectedReceipt)
            try checkCharge(on: peer.store, visit: visit, payer: selfPayer, isHost: false, receipt: personalReceiptID)
            try restored.checkRetained(pending, on: peer)
        }
        try await restored.checkCaughtUp()

        let settled = try await restored.restore(from: chooser.store, expectedRemainingSessions: Decimal(settledBalance))
        let laterSession = try settled.second.store.groupAttendanceSession(for: laterVisit)
        let later = try settled.second.store.previewGroupAttendance(people, guestCount: 1, useSmallerPackage: fullAfterChoice == 0,
                                                                     additionalOwnSessions: [selfPayer], in: laterSession)
        let laterReceipt = fullAfterChoice == 0 ? oldReceiptID : purchaseID
        #expect(later.operation.decision?.purchaseID == laterReceipt && later.operation.decision?.attendeePayments == separate)
        let laterID = UUID()
        _ = try settled.second.store.saveGroupAttendance(later, in: laterSession, id: laterID)
        let upload = try await settled.upload(settled.second)
        #expect(upload.map(\.operation.id) == [laterID])
        #expect(try upload.first.map { try PracticeLedgerSyncWire.decode($0).entry.fact } == .groupAttendance(later.operation))
        try await settled.fetch([laterID], on: settled.first)
        for peer in [settled.first, settled.second] {
            #expect(try peer.store.groupAttendanceReviews()[laterVisit.id]?.headIDs == [laterID])
            try checkCharge(on: peer.store, visit: visit, payer: host, isHost: true, receipt: selectedReceipt)
            try checkCharge(on: peer.store, visit: visit, payer: selfPayer, isHost: false, receipt: personalReceiptID)
            try checkCharge(on: peer.store, visit: laterVisit, payer: host, isHost: true, receipt: laterReceipt)
            try checkCharge(on: peer.store, visit: laterVisit, payer: selfPayer, isHost: false, receipt: personalReceiptID)
            try verifyPayments(on: peer.store, host: host, receipts: existingReceipts, existingCash: existingCash,
                               purchaseEntry: purchaseEntry, purchase: purchase, upgrade: upgrade, keptUpgradeID: keptUpgradeID)
        }
        try await settled.checkCaughtUp()
    }

    private func hostPayment(for visit: Appointment, on store: PracticeStore, initiallyUnpaid: Bool) throws -> VisitDropInPayment {
        let lines = try store.reviewVisitPayment(for: visit)
        let host = try #require(lines.first { $0.isHost })
        #expect(host.status == (initiallyUnpaid ? .needsPayment : .overage) && lines.first { !$0.isHost }?.status == .covered)
        let payment = try #require(host.dropInPayment)
        #expect(payment.complimentaryPlaces == 1 && payment.billableGuests == 1)
        return payment
    }

    private func assertPurchase(id: UUID, applicationID: UUID, owner: UUID, quote: GroupPackagePurchase,
                                in entries: [LedgerEntry]) throws -> LedgerEntry {
        let receipt = try #require(entries.first { $0.id == id })
        let application = try #require(entries.first { $0.id == applicationID })
        #expect(receipt.fact == .groupPurchase(quote) && receipt.clientID == owner && receipt.paymentApplicationID == applicationID)
        #expect(receipt.matchesPaymentApplication(application))
        return receipt
    }

    private func checkCharge(on store: PracticeStore, visit: Appointment, payer: UUID, isHost: Bool, receipt: UUID?) throws {
        let rows = try store.sessionLog(for: payer, includingCharges: true).filter { $0.id == .payment(visit.id, isGroupPayer: isHost) }
        #expect(rows.count == 1)
        guard case .sessionCharge(_, _, let actual, _)? = rows.first?.activity else { throw AttendanceError.invalidEntry }
        #expect(actual == (receipt.map(GroupAttendeePayment.prepaid) ?? .needsPayment))
    }

    private func verifyPayments(on store: PracticeStore, host: UUID, receipts: [LedgerEntry], existingCash: Int,
                                purchaseEntry: LedgerEntry?, purchase: GroupPackagePurchase?, upgrade: VisitSessionUpgrade,
                                keptUpgradeID: UUID?) throws {
        let ledger = try store.ledgerHistory()
        #expect(receipts.allSatisfy(ledger.contains))
        #expect(ledger.filter { $0.paymentApplicationID != nil } == (purchaseEntry.map { [$0] } ?? []))
        #expect(try store.dailyValue(on: "2026-12-01").paymentsCollected == existingCash)
        if let purchase { #expect(try store.dailyValue(on: purchase.date).paymentsCollected == purchase.charge) }
        #expect(try store.dailyValue(on: upgrade.quote.date).paymentsCollected == (keptUpgradeID == nil ? 0 : upgrade.quote.charge))
        let rows = try store.sessionLog(for: host, includingCharges: true)
        let upgrades = rows.filter { if case .sessionUpgrade = $0.activity { true } else { false } }
        #expect(upgrades.map(\.id) == (keptUpgradeID.map { [.transaction($0)] } ?? []))
    }

    private func verifyCredit(on store: PracticeStore, receipt: UUID, remaining: Int) throws {
        let available = try store.db.read { db in
            let snapshot = try store.ledgerSnapshot(db)
            let record = try #require(snapshot.credits.records[receipt])
            return snapshot.remainingCredit(in: record)
        }
        #expect(available == remaining)
    }

    private func localPendingIDs(_ store: PracticeStore) async throws -> Set<UUID> {
        try await store.db.read { db in try Set(UUID.fetchAll(db, sql: "SELECT op_id FROM ledger_outbox")) }
    }
}
