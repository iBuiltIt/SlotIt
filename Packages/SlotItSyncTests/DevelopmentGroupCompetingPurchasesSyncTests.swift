import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
import Testing

@MainActor
struct DevelopmentGroupCompetingPurchasesSyncTests {
    @Test(arguments: [false, true], [false, true])
    func bothPaidReceiptsSurviveEitherPeersChoiceOfWhichToApply(firstChooses: Bool, matchingTerms: Bool) async throws {
        try await comparePurchases(initiallyUnpaid: false, firstChooses: firstChooses, matchingTerms: matchingTerms)
    }

    @Test(arguments: [false, true], [false, true])
    func bothReceiptsSurviveAnInitiallyUnpaidBuyAndApplyRace(firstChooses: Bool, matchingTerms: Bool) async throws {
        try await comparePurchases(initiallyUnpaid: true, firstChooses: firstChooses, matchingTerms: matchingTerms)
    }

    private func comparePurchases(initiallyUnpaid: Bool, firstChooses: Bool, matchingTerms: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture(withThirdClient: true, maximumPeople: 3)
        let host = fixture.clientID
        let separatePayer = try #require(fixture.thirdClientID)
        let members = [host, fixture.recipientID]
        let group = try fixture.first.store.createClientGroup(memberIDs: members, defaults: .init(duration: 60, name: "Example pair"))
        let smaller = GroupPackage(duration: 60, people: 2)
        let required = GroupPackage(duration: 60, people: 3)
        let smallID = UUID(), separateID = UUID()
        let groupBuyer = PackagePurchaseAccount.groupBuyer(groupID: group.id, clientID: host)
        for (account, shape, id) in [(groupBuyer, smaller, smallID),
                                     (.personal(separatePayer), DevelopmentProfileCloudFixture.package, separateID)] {
            let offer = try fixture.first.store.packagePurchaseOffer(for: account)
            let quote = try #require(offer.quote(shape, sessions: 2, date: "2026-12-01", planID: fixture.originalPlan.id))
            #expect(try fixture.first.store.recordPackagePurchase(quote, for: account, id: id) == .recorded)
        }
        let setup = try await fixture.upload(fixture.first).map(\.operation.id)
        #expect(Set(setup) == [group.revisionID, smallID, separateID])
        try await fixture.fetch(Array(setup.reversed()), on: fixture.second)
        let visit = try fixture.first.store.book(groupID: group.id, expectedRevisionID: group.revisionID, at: time(540))
        let later = try fixture.first.store.book(groupID: group.id, expectedRevisionID: group.revisionID, at: time(660))
        let bookings = try await fixture.upload(fixture.first).map(\.operation.id)
        #expect(bookings.count == 2)
        try await fixture.fetch(bookings, on: fixture.second)
        let attendance = Set(members).union([separatePayer])
        let session = try fixture.first.store.groupAttendanceSession(for: visit)
        let open = try fixture.first.store.previewGroupAttendance(attendance, guestCount: 1, useSmallerPackage: !initiallyUnpaid,
                                                                  additionalOwnSessions: [separatePayer], in: session)
        let separateCharges = [separatePayer: GroupAttendeePayment.prepaid(separateID)]
        let originalReceipt = initiallyUnpaid ? nil : smallID
        #expect(open.operation.decision?.purchaseID == originalReceipt)
        #expect(open.operation.decision?.overage == (initiallyUnpaid ? nil : .open(coveredPeople: 2)))
        #expect(open.operation.decision?.attendeePayments == separateCharges)
        let openID = UUID()
        _ = try fixture.first.store.saveGroupAttendance(open, in: session, id: openID)
        #expect(try await fixture.upload(fixture.first).map(\.operation.id) == [openID])
        try await fixture.fetch([openID], on: fixture.second)

        let firstPayment = try hostPayment(fixture.first.store, visit: visit, initiallyUnpaid: initiallyUnpaid)
        let secondPayment = try hostPayment(fixture.second.store, visit: visit, initiallyUnpaid: initiallyUnpaid)
        #expect(firstPayment == secondPayment && firstPayment.required == required)
        #expect(firstPayment.used == (initiallyUnpaid ? nil : smaller))
        #expect(firstPayment.base == smaller && firstPayment.upgrade?.quote.charge == 3_000 && firstPayment.complimentaryPlaces == 1)
        let firstQuote = try #require(firstPayment.offer.quote(required, sessions: 1, date: "2026-12-02", planID: firstPayment.pricingPlanID))
        let secondQuote = if matchingTerms { firstQuote } else {
            try #require(secondPayment.offer.quote(required, sessions: 2, date: "2026-12-03", planID: secondPayment.pricingPlanID,
                                                  overrides: .init(sessionPrice: 12_500)))
        }
        #expect(firstQuote.charge == 11_000 && secondQuote.charge == (matchingTerms ? 11_000 : 25_000))
        let totalPurchased = firstQuote.sessions + secondQuote.sessions
        let firstApplicationID = UUID(), secondApplicationID = UUID()
        let firstReceiptID = receiptID(for: firstApplicationID), secondReceiptID = receiptID(for: secondApplicationID)
        let rivals: Set<UUID> = [firstApplicationID, secondApplicationID]
        var exactReceipts: Set<UUID> = []
        for (peer, review, quote, id) in [(fixture.first, firstPayment, firstQuote, firstApplicationID),
                                         (fixture.second, secondPayment, secondQuote, secondApplicationID)] {
            let receiptID = receiptID(for: id)
            try peer.store.saveDropInPayment(.purchase(quote), from: review, id: id)
            try peer.store.saveDropInPayment(.purchase(quote), from: review, id: id)
            let pending = try await fixture.pending(peer)
            #expect(Set(pending.map(\.operation.id)) == [receiptID, id])
            let pendingRestore = try fixture.restoreLocal(from: peer.store, expectedRemainingSessions: Decimal(4 + quote.sessions))
            #expect(try await pendingIDs(pendingRestore) == [receiptID, id])
            let receipt = try entry(receiptID, from: pending)
            let application = try entry(id, from: pending)
            #expect(receipt.fact == .groupPurchase(quote) && receipt.clientID == host && receipt.matchesPaymentApplication(application))
            guard case .groupAttendance(let applied) = application.fact else { throw AttendanceError.invalidEntry }
            #expect(applied.predecessors == [openID] && applied.bookingHeads == session.bookingHeads)
            #expect(applied.decision?.purchaseID == receiptID && applied.decision?.attendeePayments == separateCharges)
            #expect(try await fixture.upload(peer) == pending)
            exactReceipts.insert(receiptID)
        }

        let incoming = [(fixture.first, firstApplicationID, secondApplicationID, secondReceiptID),
                        (fixture.second, secondApplicationID, firstApplicationID, firstReceiptID)]
        for (index, (peer, localID, application, receipt)) in incoming.enumerated() {
            let applicationFirst = (index == 0) == firstChooses
            let order = applicationFirst ? [application, receipt] : [receipt, application]
            try await fixture.fetch([order[0], order[0]], on: peer)
            #expect(try peer.store.groupAttendanceReviews()[visit.id]?.headIDs == [localID])
            #expect(try peer.store.ledgerHistory().allSatisfy { $0.id != receipt && $0.id != application })
            try await fixture.fetch([order[1], order[1]], on: peer)
            let review = try #require(try peer.store.groupAttendanceReviews()[visit.id])
            #expect(review.headIDs == rivals && review.needsReview && review.decision == open.operation.decision)
            #expect(Set(review.recordedChoices.map(\.id)) == rivals)
            #expect(review.requiresPaymentChoice)
            try assertReceipts(peer.store, ids: exactReceipts, first: firstQuote, second: secondQuote)
            #expect(try peer.store.soloPackages(clientID: host).balances[required, default: 0] == totalPurchased - 2)
            #expect(try peer.store.soloPackages(clientID: host).balances[smaller] == (initiallyUnpaid ? 2 : 1))
            try assertAvailable(peer.store, expected: [firstReceiptID: firstQuote.sessions - 1, secondReceiptID: secondQuote.sessions - 1])
            try checkCharge(peer.store, visit: visit, payer: host, isHost: true, receipt: originalReceipt)
            try checkCharge(peer.store, visit: visit, payer: separatePayer, isHost: false, receipt: separateID)
        }
        try await fixture.checkCaughtUp()

        let balanceWhileOpen = (initiallyUnpaid ? 5 : 4) + totalPurchased - 2
        let restored = try await fixture.restore(from: fixture.second.store, expectedRemainingSessions: Decimal(balanceWhileOpen))
        let chooser = firstChooses ? restored.first : restored.second
        let receiver = firstChooses ? restored.second : restored.first
        let selectedApplication = firstChooses ? secondApplicationID : firstApplicationID
        let selectedReceipt = firstChooses ? secondReceiptID : firstReceiptID
        let unusedReceipt = firstChooses ? firstReceiptID : secondReceiptID
        let choiceSession = try chooser.store.groupAttendanceSession(for: visit)
        let options = try #require(choiceSession.review?.recordedChoices)
        #expect(options.first { $0.id == firstApplicationID }?.purchase == firstQuote)
        #expect(options.first { $0.id == secondApplicationID }?.purchase == secondQuote)
        let choice = try chooser.store.previewGroupAttendanceChoice(selectedApplication, in: choiceSession)
        #expect(choice.operation.predecessors == rivals && choice.operation.keptDropInPaymentID == selectedApplication)
        #expect(choice.operation.decision?.purchaseID == selectedReceipt && choice.operation.decision?.attendeePayments == separateCharges)
        let choiceID = UUID()
        _ = try chooser.store.saveGroupAttendance(choice, in: choiceSession, id: choiceID)
        let pending = try await restored.pending(chooser)
        #expect(pending.map(\.operation.id) == [choiceID])
        #expect(try entry(choiceID, from: pending).fact == .groupAttendance(choice.operation))
        let local = try restored.restoreLocal(from: chooser.store, expectedRemainingSessions: Decimal(4 + totalPurchased))
        #expect(try await pendingIDs(local) == [choiceID])
        try assertReceipts(local, ids: exactReceipts, first: firstQuote, second: secondQuote)
        try checkCharge(local, visit: visit, payer: host, isHost: true, receipt: selectedReceipt)
        try checkCharge(local, visit: visit, payer: separatePayer, isHost: false, receipt: separateID)
        #expect(try await restored.upload(chooser) == pending)
        try await restored.fetch([choiceID, choiceID], on: receiver)
        for peer in [chooser, receiver] {
            let review = try #require(try peer.store.groupAttendanceReviews()[visit.id])
            #expect(review.headIDs == [choiceID] && !review.needsReview && review.decision == choice.operation.decision)
            #expect(try peer.store.soloPackages(clientID: host).balances[smaller] == 2)
            #expect(try peer.store.soloPackages(clientID: host).balances[required] == totalPurchased - 1)
            try assertReceipts(peer.store, ids: exactReceipts, first: firstQuote, second: secondQuote)
            try checkCharge(peer.store, visit: visit, payer: host, isHost: true, receipt: selectedReceipt)
            try checkCharge(peer.store, visit: visit, payer: separatePayer, isHost: false, receipt: separateID)
        }
        try await restored.checkCaughtUp()

        let settled = try await restored.restore(from: receiver.store, expectedRemainingSessions: Decimal(4 + totalPurchased))
        let next = try settled.second.store.groupAttendanceSession(for: later)
        let preview = try settled.second.store.previewGroupAttendance(attendance, guestCount: 1,
                                                                       additionalOwnSessions: [separatePayer], in: next)
        #expect(preview.operation.decision?.purchaseID == unusedReceipt && preview.operation.decision?.attendeePayments == separateCharges)
        let laterID = UUID()
        _ = try settled.second.store.saveGroupAttendance(preview, in: next, id: laterID)
        let sent = try await settled.upload(settled.second)
        #expect(sent.map(\.operation.id) == [laterID])
        #expect(try entry(laterID, from: sent).fact == .groupAttendance(preview.operation))
        try await settled.fetch([laterID], on: settled.first)
        for peer in [settled.first, settled.second] {
            try checkCharge(peer.store, visit: visit, payer: host, isHost: true, receipt: selectedReceipt)
            try checkCharge(peer.store, visit: visit, payer: separatePayer, isHost: false, receipt: separateID)
            try checkCharge(peer.store, visit: later, payer: host, isHost: true, receipt: unusedReceipt)
            try checkCharge(peer.store, visit: later, payer: separatePayer, isHost: false, receipt: separateID)
            try assertReceipts(peer.store, ids: exactReceipts, first: firstQuote, second: secondQuote)
            #expect(try peer.store.soloPackages(clientID: host).balances[required, default: 0] == totalPurchased - 2)
        }
        try await settled.checkCaughtUp()
    }

    private func hostPayment(_ store: PracticeStore, visit: Appointment, initiallyUnpaid: Bool) throws -> VisitDropInPayment {
        let lines = try store.reviewVisitPayment(for: visit)
        let payer = try #require(lines.first { $0.isHost })
        #expect(payer.status == (initiallyUnpaid ? .needsPayment : .overage))
        #expect(lines.first { !$0.isHost }?.status == .covered)
        return try #require(payer.dropInPayment)
    }

    private func receiptID(for applicationID: UUID) -> UUID {
        ScheduleIdentity.version5(namespace: applicationID, name: "visit-payment-purchase")
    }

    private func entry(_ id: UUID, from envelopes: [PracticeSyncStoredOperation]) throws -> LedgerEntry {
        let envelope = try #require(envelopes.first { $0.operation.id == id })
        #expect(envelope.operation.recordType == PracticeLedgerSyncWire.ordinaryRecordType)
        return try PracticeLedgerSyncWire.decode(envelope).entry
    }

    private func assertReceipts(_ store: PracticeStore, ids: Set<UUID>, first: GroupPackagePurchase, second: GroupPackagePurchase) throws {
        let purchases = try store.ledgerHistory().filter { $0.paymentApplicationID != nil }
        #expect(Set(purchases.map(\.id)) == ids && purchases.count == 2)
        #expect(purchases.contains { $0.fact == .groupPurchase(first) })
        #expect(purchases.contains { $0.fact == .groupPurchase(second) })
        if first.date == second.date {
            #expect(try store.dailyValue(on: first.date).paymentsCollected == first.charge + second.charge)
        } else {
            #expect(try store.dailyValue(on: first.date).paymentsCollected == first.charge)
            #expect(try store.dailyValue(on: second.date).paymentsCollected == second.charge)
        }
    }

    private func assertAvailable(_ store: PracticeStore, expected: [UUID: Int]) throws {
        let available = try store.db.read { db in
            let snapshot = try store.ledgerSnapshot(db)
            return try expected.keys.map { id in
                let receipt = try #require(snapshot.credits.records[id])
                return (id, snapshot.remainingCredit(in: receipt))
            }
        }
        #expect(Dictionary(uniqueKeysWithValues: available) == expected)
    }

    private func checkCharge(_ store: PracticeStore, visit: Appointment, payer: UUID, isHost: Bool, receipt: UUID?) throws {
        let rows = try store.sessionLog(for: payer, includingCharges: true).filter { $0.id == .payment(visit.id, isGroupPayer: isHost) }
        #expect(rows.count == 1)
        guard case .sessionCharge(_, _, let actual, _)? = rows.first?.activity else { throw AttendanceError.invalidEntry }
        #expect(actual == (receipt.map(GroupAttendeePayment.prepaid) ?? .needsPayment))
    }

    private func pendingIDs(_ store: PracticeStore) async throws -> Set<UUID> {
        try await store.db.read { db in try Set(UUID.fetchAll(db, sql: "SELECT op_id FROM ledger_outbox")) }
    }

    private func time(_ minutes: Int) throws -> AppointmentTime {
        try .init(civilDate: "2026-12-02", minuteOfDay: minutes, zone: .gmt, duration: 60)
    }
}
