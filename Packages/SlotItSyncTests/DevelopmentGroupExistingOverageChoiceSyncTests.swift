import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
import Testing

@MainActor
struct DevelopmentGroupExistingOverageChoiceSyncTests {
    @Test(arguments: [false, true], [false, true])
    func eitherPeerCanKeepTheOtherApplyPrepaidOrWaiveDecision(applyOnSecond: Bool, keepApplication: Bool) async throws {
        try await compare(.applyAndWaive, firstOnSecond: applyOnSecond, keepFirst: keepApplication)
    }

    @Test(arguments: [false, true], [false, true])
    func eitherPeerCanKeepTheOtherApplyPrepaidOrUpgradeDecision(applyOnSecond: Bool, keepApplication: Bool) async throws {
        try await compare(.applyAndUpgrade, firstOnSecond: applyOnSecond, keepFirst: keepApplication)
    }

    @Test(arguments: [false, true], [false, true])
    func eitherPeerCanKeepTheOtherWaiveOrNoChargeDecision(waiveOnSecond: Bool, keepWaiver: Bool) async throws {
        try await compare(.waiveAndNoCharge, firstOnSecond: waiveOnSecond, keepFirst: keepWaiver)
    }

    @Test(arguments: [false, true], [false, true])
    func eitherPeerCanKeepTheOtherApplyPrepaidOrNoChargeDecision(applyOnSecond: Bool, keepApplication: Bool) async throws {
        try await compare(.applyAndNoCharge, firstOnSecond: applyOnSecond, keepFirst: keepApplication)
    }

    @Test(arguments: [false, true], [false, true])
    func eitherPeerCanKeepTheOtherWaiveOrUpgradeDecision(waiveOnSecond: Bool, keepWaiver: Bool) async throws {
        try await compare(.waiveAndUpgrade, firstOnSecond: waiveOnSecond, keepFirst: keepWaiver)
    }

    @Test(arguments: [false, true], [false, true])
    func eitherPeerCanKeepTheOtherApplyPrepaidOrBuyAndApplyDecision(applyOnSecond: Bool, keepExistingApplication: Bool) async throws {
        try await compare(.applyAndPurchase, firstOnSecond: applyOnSecond, keepFirst: keepExistingApplication)
    }

    @Test(arguments: [false, true], [false, true])
    func eitherPeerCanKeepTheOtherWaiveOrBuyAndApplyDecision(waiveOnSecond: Bool, keepWaiver: Bool) async throws {
        try await compare(.waiveAndPurchase, firstOnSecond: waiveOnSecond, keepFirst: keepWaiver)
    }

    private enum PaymentPair {
        case applyAndWaive, applyAndUpgrade, applyAndNoCharge, applyAndPurchase
        case waiveAndNoCharge, waiveAndUpgrade, waiveAndPurchase

        var appliesExistingCredit: Bool {
            switch self {
            case .applyAndWaive, .applyAndUpgrade, .applyAndNoCharge, .applyAndPurchase: true
            case .waiveAndNoCharge, .waiveAndUpgrade, .waiveAndPurchase: false
            }
        }
        var rivalDropInResolution: DropInPaymentResolution? {
            switch self {
            case .applyAndWaive: nil
            case .applyAndUpgrade, .waiveAndUpgrade: .upgrade
            case .applyAndNoCharge, .waiveAndNoCharge: .noCharge
            case .applyAndPurchase, .waiveAndPurchase: .purchase
            }
        }
    }

    private func compare(_ pair: PaymentPair, firstOnSecond: Bool, keepFirst: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture(withThirdClient: true, maximumPeople: 3)
        let firstPeer = firstOnSecond ? fixture.second : fixture.first
        let rivalPeer = firstOnSecond ? fixture.first : fixture.second
        let host = fixture.clientID
        let selfPayer = try #require(fixture.thirdClientID)
        let members = [host, fixture.recipientID]
        let group = try firstPeer.store.createClientGroup(memberIDs: members, defaults: .init(duration: 60, name: "Example pair"))
        let smaller = GroupPackage(duration: 60, people: 2)
        let required = GroupPackage(duration: 60, people: 3)
        let smallID = UUID(), separateID = UUID(), replacementID = UUID()
        let buysCredit = pair.rivalDropInResolution == .purchase
        let existingFullSessions = buysCredit ? 1 : 2
        let baseBalance = 4 + existingFullSessions
        let finalBalance = baseBalance + (buysCredit ? 1 : 0)
        let existingPayments = 26_000 + 11_000 * existingFullSessions
        let hostAccount = PackagePurchaseAccount.groupBuyer(groupID: group.id, clientID: host)
        let personalAccount = PackagePurchaseAccount.personal(selfPayer)
        try record(smaller, account: hostAccount, id: smallID, fixture: fixture, on: firstPeer.store)
        try record(DevelopmentProfileCloudFixture.package, account: personalAccount, id: separateID, fixture: fixture, on: firstPeer.store)
        let setup = try await fixture.upload(firstPeer).map(\.operation.id)
        #expect(Set(setup) == [group.revisionID, smallID, separateID])
        try await fixture.fetch(Array(setup.reversed()), on: rivalPeer)
        let time = try AppointmentTime(civilDate: "2026-12-02", minuteOfDay: 540, zone: .gmt, duration: 60)
        let visit = try firstPeer.store.book(groupID: group.id, expectedRevisionID: group.revisionID, at: time)
        let laterTime = try AppointmentTime(civilDate: "2026-12-02", minuteOfDay: 660, zone: .gmt, duration: 60)
        let laterVisit = try firstPeer.store.book(groupID: group.id, expectedRevisionID: group.revisionID, at: laterTime)
        let booking = try await fixture.upload(firstPeer).map(\.operation.id)
        #expect(booking.count == 2)
        try await fixture.fetch(booking, on: rivalPeer)

        let session = try firstPeer.store.groupAttendanceSession(for: visit)
        let attendees = Set(members).union([selfPayer])
        let preview = try firstPeer.store.previewGroupAttendance(attendees, guestCount: 1, useSmallerPackage: true,
                                                                 additionalOwnSessions: [selfPayer], in: session)
        let originalDecision = try #require(preview.operation.decision)
        let separateCharges = [selfPayer: GroupAttendeePayment.prepaid(separateID)]
        #expect(originalDecision.purchaseID == smallID && originalDecision.overage == .open(coveredPeople: 2))
        #expect(originalDecision.attendeePayments == separateCharges)
        let paidID = UUID()
        _ = try firstPeer.store.saveGroupAttendance(preview, in: session, id: paidID)
        #expect(try await fixture.upload(firstPeer).map(\.operation.id) == [paidID])
        try await fixture.fetch([paidID], on: rivalPeer)
        try record(required, sessions: existingFullSessions, account: hostAccount, id: replacementID, fixture: fixture, on: rivalPeer.store)
        #expect(try await fixture.upload(rivalPeer).map(\.operation.id) == [replacementID])
        try await fixture.fetch([replacementID], on: firstPeer)

        let firstLine = try #require(try firstPeer.store.reviewVisitPayment(for: visit).first { $0.isHost })
        let rivalLine = try #require(try rivalPeer.store.reviewVisitPayment(for: visit).first { $0.isHost })
        guard case .overage(let applyPreview)? = firstLine.settlement else { throw AttendanceError.invalidEntry }
        let firstPreview = pair.appliesExistingCredit ? applyPreview : try #require(firstLine.waiver)
        #expect(firstLine.status == .overage && rivalLine.status == .overage)
        #expect(firstLine.used == smaller && firstLine.available == required && firstLine.account == .personal(host))
        #expect(firstPreview.resolvedIDs == [visit.id])
        try firstPeer.store.saveGroupOverages(firstPreview)
        try firstPeer.store.saveGroupOverages(firstPreview)
        let rivalCommandID = UUID()
        var quotedUpgrade: VisitSessionUpgrade?
        var quotedPurchase: GroupPackagePurchase?
        if let dropIn = pair.rivalDropInResolution {
            let review = try #require(rivalLine.dropInPayment)
            let choice: VisitDropInPayment.Choice
            switch dropIn {
            case .upgrade:
                let upgrade = try #require(review.upgrade)
                #expect(upgrade.quote.charge == 3_000)
                quotedUpgrade = upgrade
                choice = .upgrade
            case .noCharge:
                choice = .noCharge(clients: [], guests: 1)
            case .purchase:
                let quote = try #require(review.offer.quote(required, sessions: 1, date: "2026-11-30", planID: review.pricingPlanID))
                #expect(quote.charge == 11_000)
                quotedPurchase = quote
                choice = .purchase(quote)
            }
            try rivalPeer.store.saveDropInPayment(choice, from: review, id: rivalCommandID)
            try rivalPeer.store.saveDropInPayment(choice, from: review, id: rivalCommandID)
        } else {
            let waivePreview = try #require(rivalLine.waiver)
            #expect(waivePreview.resolvedIDs == [visit.id])
            try rivalPeer.store.saveGroupOverages(waivePreview)
            try rivalPeer.store.saveGroupOverages(waivePreview)
        }
        for (peer, remaining) in [(firstPeer, baseBalance), (rivalPeer, finalBalance)] {
            let pending = try await fixture.pending(peer)
            let local = try fixture.restoreLocal(from: peer.store, expectedRemainingSessions: Decimal(remaining))
            #expect(try await pendingIDs(local) == Set(pending.map(\.operation.id)))
        }
        let firstSent = try await fixture.upload(firstPeer)
        let rivalSent = try await fixture.upload(rivalPeer)
        #expect(firstSent.count == 1 && rivalSent.count == (buysCredit ? 2 : 1))
        let firstEnvelope = try #require(firstSent.first)
        let rivalEnvelope = try #require(rivalSent.first { !buysCredit || $0.operation.id == rivalCommandID })
        let firstID = firstEnvelope.operation.id, rivalID = rivalEnvelope.operation.id
        let purchasedReceipt = try quotedPurchase.map { quote in
            let envelope = try #require(rivalSent.first { $0.operation.id != rivalID })
            #expect(envelope.operation.recordType == PracticeLedgerSyncWire.ordinaryRecordType)
            let receipt = try PracticeLedgerSyncWire.decode(envelope).entry
            #expect(receipt.id == ScheduleIdentity.version5(namespace: rivalID, name: "visit-payment-purchase"))
            #expect(receipt.clientID == host && receipt.fact == .groupPurchase(quote))
            #expect(try receipt.matchesPaymentApplication(PracticeLedgerSyncWire.decode(rivalEnvelope).entry))
            return receipt
        }
        let firstOperation = try operation(firstEnvelope)
        let rivalOperation = try operation(rivalEnvelope)
        #expect(firstOperation.overageResolution == (pair.appliesExistingCredit ? .applyPrepaidSession : .waive))
        #expect(firstOperation.decision?.purchaseID == (pair.appliesExistingCredit ? replacementID : smallID))
        #expect(firstOperation.decision?.overage == (pair.appliesExistingCredit ? nil : .waived(coveredPeople: 2)))
        #expect(rivalOperation.dropInPaymentResolution == pair.rivalDropInResolution)
        #expect(rivalOperation.overageResolution == (pair == .applyAndWaive ? .waive : nil))
        #expect(rivalOperation.decision?.purchaseID == (purchasedReceipt?.id ?? smallID))
        #expect(rivalOperation.decision?.overage == (pair == .applyAndWaive ? .waived(coveredPeople: 2) : nil))
        #expect(rivalOperation.decision?.upgrade == quotedUpgrade)
        #expect(rivalOperation.decision?.noChargeGuestCount == (pair.rivalDropInResolution == .noCharge ? 1 : 0))
        if pair == .waiveAndNoCharge {
            #expect(firstOperation.decision?.billedHeadcount == 3 && rivalOperation.decision?.billedHeadcount == 2)
        }
        for change in [firstOperation, rivalOperation] {
            #expect(change.predecessors == [paidID] && change.bookingHeads == session.bookingHeads)
            #expect(change.decision?.payerID == host && change.decision?.attendeePayments == separateCharges)
        }
        if firstOnSecond { try await fixture.fetch([firstID, firstID], on: rivalPeer) }
        if let purchasedReceipt {
            let order = firstOnSecond ? [purchasedReceipt.id, rivalID] : [rivalID, purchasedReceipt.id]
            try await fixture.fetch([order[0], order[0]], on: firstPeer)
            #expect(try firstPeer.store.groupAttendanceReviews()[visit.id]?.headIDs == [firstID])
            #expect(try firstPeer.store.ledgerHistory().allSatisfy { $0.id != purchasedReceipt.id && $0.id != rivalID })
            try await fixture.fetch([order[1], order[1]], on: firstPeer)
        } else {
            try await fixture.fetch([rivalID, rivalID], on: firstPeer)
        }
        if !firstOnSecond { try await fixture.fetch([firstID, firstID], on: rivalPeer) }
        let rivals: Set<UUID> = [firstID, rivalID]
        var originalChoices: [UUID: LedgerEntry.Fact] = [firstID: .groupAttendance(firstOperation), rivalID: .groupAttendance(rivalOperation)]
        if let purchasedReceipt { originalChoices[purchasedReceipt.id] = purchasedReceipt.fact }
        let availableExisting = existingFullSessions - (pair.appliesExistingCredit ? 1 : 0)
        for peer in [firstPeer, rivalPeer] {
            let review = try #require(try peer.store.groupAttendanceReviews()[visit.id])
            #expect(review.headIDs == rivals && review.needsReview && review.decision == originalDecision)
            #expect(Set(review.recordedChoices.map(\.id)) == rivals)
            let firstChoice = try #require(review.recordedChoices.first { $0.id == firstID })
            let rivalChoice = try #require(review.recordedChoices.first { $0.id == rivalID })
            #expect(firstChoice.isPaymentChoice && firstChoice.overageResolution == firstOperation.overageResolution)
            #expect(rivalChoice.isPaymentChoice && rivalChoice.overageResolution == rivalOperation.overageResolution)
            #expect(rivalChoice.dropInPaymentResolution == rivalOperation.dropInPaymentResolution)
            #expect(firstChoice.purchase == nil && rivalChoice.purchase == quotedPurchase)
            #expect(firstChoice.decision == firstOperation.decision && rivalChoice.decision == rivalOperation.decision)
            #expect(try peer.store.groupOverageSummary(groupID: group.id).history.isEmpty)
            #expect(try peer.store.soloPackages(clientID: host).balances[required, default: 0] == availableExisting)
            #expect(try remainingCredit(peer.store, purchaseID: replacementID) == availableExisting)
            if let purchasedReceipt { #expect(try remainingCredit(peer.store, purchaseID: purchasedReceipt.id) == 0) }
            try checkMoney(peer.store, host: host, existingPayments: existingPayments, purchase: quotedPurchase,
                           upgrade: quotedUpgrade, appliedUpgradeID: nil)
            try checkDebit(peer.store, visit: visit, client: host, isHost: true, receipt: smallID)
            try checkDebit(peer.store, visit: visit, client: selfPayer, isHost: false, receipt: separateID)
            try fixture.checkRetained(firstSent + rivalSent, on: peer)
        }
        try await fixture.checkCaughtUp()

        let restored = try await fixture.restore(from: firstPeer.store, expectedRemainingSessions: Decimal(4 + availableExisting))
        let chooserIsFirst = firstOnSecond == keepFirst
        let chooser = chooserIsFirst ? restored.first : restored.second
        let receiver = chooserIsFirst ? restored.second : restored.first
        let keptID = keepFirst ? firstID : rivalID
        let keptDecision = keepFirst ? firstOperation.decision : rivalOperation.decision
        let keepApplication = keepFirst && pair.appliesExistingCredit
        let keepPurchasedApplication = buysCredit && !keepFirst
        let keptReceipt = try #require(keptDecision?.purchaseID)
        let appliedUpgradeID = pair.rivalDropInResolution == .upgrade && !keepFirst ? rivalID : nil
        let existingAfterChoice = existingFullSessions - (keepApplication ? 1 : 0)
        let purchasedAfterChoice = buysCredit && keepFirst ? 1 : 0
        let choiceSession = try chooser.store.groupAttendanceSession(for: visit)
        #expect(choiceSession.review?.headIDs == rivals)
        #expect(try chooser.store.soloPackages(clientID: host).balances[required, default: 0] == availableExisting)
        var heldReceipts: [UUID] = pair.appliesExistingCredit ? [replacementID] : []
        if let purchasedReceipt { heldReceipts.append(purchasedReceipt.id) }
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
        #expect(choice.operation.decision == keptDecision)
        let choiceID = UUID()
        _ = try chooser.store.saveGroupAttendance(choice, in: choiceSession, id: choiceID)
        let pending = try await restored.pending(chooser)
        #expect(pending.map(\.operation.id) == [choiceID])
        #expect(try operation(try #require(pending.first)) == choice.operation)
        let pendingRestore = try restored.restoreLocal(from: chooser.store, expectedRemainingSessions: Decimal(finalBalance))
        #expect(try await pendingIDs(pendingRestore) == [choiceID])
        #expect(try pendingRestore.groupAttendanceReviews()[visit.id]?.decision == keptDecision)
        try checkOriginalChoices(pendingRestore, expected: originalChoices)
        #expect(try await restored.upload(chooser, acknowledge: false) == pending)
        try await restored.fetch([choiceID, choiceID], on: receiver)
        #expect(try await restored.upload(chooser) == pending)
        for peer in [chooser, receiver] {
            let review = try #require(try peer.store.groupAttendanceReviews()[visit.id])
            #expect(review.headIDs == [choiceID] && !review.needsReview && review.decision == keptDecision)
            let summary = try peer.store.groupOverageSummary(groupID: group.id)
            let keptOverage = keepFirst ? firstOperation.overageResolution : rivalOperation.overageResolution
            #expect(summary.openCount == 0 && summary.history.map(\.id) == (keptOverage == nil ? [] : [keptID]))
            #expect(summary.history.first?.chargedPackage == (keptOverage == nil ? nil : smaller))
            #expect(summary.history.first?.replacement == (keepApplication ? required : nil))
            try checkMoney(peer.store, host: host, existingPayments: existingPayments, purchase: quotedPurchase,
                           upgrade: quotedUpgrade, appliedUpgradeID: appliedUpgradeID)
            #expect(try peer.store.soloPackages(clientID: host).balances[smaller] == (keepApplication || keepPurchasedApplication ? 2 : 1))
            #expect(try remainingCredit(peer.store, purchaseID: replacementID) == existingAfterChoice)
            if let purchasedReceipt { #expect(try remainingCredit(peer.store, purchaseID: purchasedReceipt.id) == purchasedAfterChoice) }
            try checkDebit(peer.store, visit: visit, client: host, isHost: true, receipt: keptReceipt)
            try checkDebit(peer.store, visit: visit, client: selfPayer, isHost: false, receipt: separateID)
            try checkOriginalChoices(peer.store, expected: originalChoices)
            try restored.checkRetained(pending, on: peer)
        }
        try await restored.checkCaughtUp()

        let settled = try await restored.restore(from: receiver.store, expectedRemainingSessions: Decimal(finalBalance))
        let laterSession = try settled.second.store.groupAttendanceSession(for: laterVisit)
        let later = try settled.second.store.previewGroupAttendance(attendees, guestCount: 1,
                                                                     additionalOwnSessions: [selfPayer], in: laterSession)
        let laterReceiptID = keepFirst ? (purchasedReceipt?.id ?? replacementID) : replacementID
        #expect(later.operation.decision?.purchaseID == laterReceiptID && later.operation.decision?.attendeePayments == separateCharges)
        let laterID = UUID()
        _ = try settled.second.store.saveGroupAttendance(later, in: laterSession, id: laterID)
        let sent = try await settled.upload(settled.second)
        #expect(sent.map(\.operation.id) == [laterID])
        #expect(try operation(try #require(sent.first)) == later.operation)
        try await settled.fetch([laterID], on: settled.first)
        for peer in [settled.first, settled.second] {
            try checkDebit(peer.store, visit: visit, client: host, isHost: true, receipt: keptReceipt)
            try checkDebit(peer.store, visit: laterVisit, client: host, isHost: true, receipt: laterReceiptID)
            try checkDebit(peer.store, visit: laterVisit, client: selfPayer, isHost: false, receipt: separateID)
            #expect(try peer.store.soloPackages(clientID: host).balances[required, default: 0] == existingAfterChoice + purchasedAfterChoice - 1)
            try checkMoney(peer.store, host: host, existingPayments: existingPayments, purchase: quotedPurchase,
                           upgrade: quotedUpgrade, appliedUpgradeID: appliedUpgradeID)
            try checkOriginalChoices(peer.store, expected: originalChoices)
        }
        try await settled.checkCaughtUp()
    }

    private func checkOriginalChoices(_ store: PracticeStore, expected: [UUID: LedgerEntry.Fact]) throws {
        let retained = try store.ledgerHistory().filter { expected[$0.id] != nil }
        #expect(Dictionary(uniqueKeysWithValues: retained.map { ($0.id, $0.fact) }) == expected)
    }

    private func checkMoney(_ store: PracticeStore, host: UUID, existingPayments: Int, purchase: GroupPackagePurchase?,
                            upgrade: VisitSessionUpgrade?, appliedUpgradeID: UUID?) throws {
        #expect(try store.dailyValue(on: "2026-12-01").paymentsCollected == existingPayments)
        if let purchase {
            #expect(try store.dailyValue(on: purchase.date).paymentsCollected == purchase.charge)
        }
        if let upgrade {
            #expect(try store.dailyValue(on: upgrade.quote.date).paymentsCollected == (appliedUpgradeID == nil ? 0 : upgrade.quote.charge))
        }
        let entries = try store.sessionLog(for: host, includingCharges: true)
        let upgrades = entries.filter { if case .sessionUpgrade = $0.activity { true } else { false } }
        #expect(upgrades.map(\.id) == (appliedUpgradeID.map { [.transaction($0)] } ?? []))
    }

    private func record(_ package: GroupPackage, sessions: Int = 2, account: PackagePurchaseAccount, id: UUID,
                        fixture: DevelopmentProfileCloudFixture, on store: PracticeStore) throws {
        let offer = try store.packagePurchaseOffer(for: account)
        let quote = try #require(offer.quote(package, sessions: sessions, date: "2026-12-01", planID: fixture.originalPlan.id))
        #expect(try store.recordPackagePurchase(quote, for: account, id: id) == .recorded)
    }

    private func remainingCredit(_ store: PracticeStore, purchaseID: UUID) throws -> Int {
        try store.db.read { db in
            let ledger = try store.ledgerSnapshot(db)
            let record = try #require(ledger.credits.records[purchaseID])
            return ledger.remainingCredit(in: record)
        }
    }

    private func operation(_ envelope: PracticeSyncStoredOperation) throws -> GroupAttendanceOperation {
        #expect(envelope.operation.recordType == PracticeLedgerSyncWire.ordinaryRecordType)
        guard case .groupAttendance(let change) = try PracticeLedgerSyncWire.decode(envelope).entry.fact else {
            throw AttendanceError.invalidEntry
        }
        return change
    }

    private func checkDebit(_ store: PracticeStore, visit: Appointment, client: UUID, isHost: Bool, receipt: UUID) throws {
        let debits = try store.sessionLog(for: client, includingCharges: true).filter { $0.id == .payment(visit.id, isGroupPayer: isHost) }
        #expect(debits.count == 1)
        guard case .sessionCharge(_, _, .prepaid(let actual), _)? = debits.first?.activity else { throw AttendanceError.invalidEntry }
        #expect(actual == receipt)
    }

    private func pendingIDs(_ store: PracticeStore) async throws -> Set<UUID> {
        try await store.db.read { db in try Set(UUID.fetchAll(db, sql: "SELECT op_id FROM ledger_outbox")) }
    }
}
