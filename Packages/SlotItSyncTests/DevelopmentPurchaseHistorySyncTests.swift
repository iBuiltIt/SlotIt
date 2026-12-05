import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
import Testing

@MainActor
struct DevelopmentPurchaseHistorySyncTests {
    enum EntryPoint: CaseIterable, Sendable {
        case history, groupAccount, needsAttention
    }

    enum ShapeDiscountChoice: CaseIterable, Sendable { case compatible, keepShape, keepDiscount }

    @Test(arguments: ShapeDiscountChoice.allCases, [false, true])
    func purchaseShapeUndoAndRedoPreserveDiscountChoicesAndRecordedUse(choice: ShapeDiscountChoice, shapeOnSecond: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture(maximumPeople: 2)
        let first = fixture.first
        let second = fixture.second
        let shapePeer = shapeOnSecond ? second : first
        let discountPeer = shapeOnSecond ? first : second
        let originalPlan = fixture.originalPlan
        let plan = SessionPricing.Plan(id: originalPlan.id, name: originalPlan.name, prices: [
            .init(duration: 45, people: 1, cents: 4_500), .init(duration: 60, people: 1, cents: 5_000),
            .init(duration: 60, people: 2, cents: 10_000)
        ])
        func pricing(tax: Int) -> SessionPricing {
            .init(durations: [45, 60], maximumPeople: 2, plans: [plan], defaultPlanID: plan.id,
                  taxBasisPoints: tax, taxIncludedInPrice: false)
        }
        let pricingID = try first.store.saveSessionPricing(pricing(tax: 500), expectedRevisionID: first.store.sessionPricing().revisionID)
        #expect(try await fixture.upload(first).map(\.operation.id) == [pricingID])
        try await fixture.fetch([pricingID], on: second)
        let paid = try first.store.book(clientID: fixture.clientID,
            at: .init(civilDate: "2026-12-02", minuteOfDay: 540, zone: .gmt, duration: 60))
        let booking = try #require(try await fixture.upload(first).first)
        try await fixture.fetch([booking.operation.id], on: second)
        let input = AttendanceInput(.attended)
        let decision = try #require(try first.store.previewAttendance(input, appointmentID: paid.id).proposed)
        #expect(decision.packagePayment == .prepaid(fixture.purchaseID))
        let debit = UUID()
        try first.store.recordAttendance(input, appointmentID: paid.id, expectedBookingHeads: [booking.operation.id],
                                         expectedDecision: decision, id: debit)
        #expect(try await fixture.upload(first).map(\.operation.id) == [debit])
        try await fixture.fetch([debit, debit], on: second)

        let resized = GroupPackage(duration: 45, people: 1)
        let originalShape = GroupPackage(duration: 60, people: 2)
        for peer in [first, second] {
            let spent = try peer.store.packagePurchaseVersion(id: fixture.purchaseID)
            let receipt = try #require(spent.purchase)
            let unsuitable = try #require(receipt.corrected(date: receipt.date, package: resized, sessions: receipt.sessions,
                planID: receipt.planID, planName: receipt.planName, suggestedPrice: 4_500, overrides: .init()))
            #expect(throws: GroupPurchaseEditError.sessionsInUse) {
                _ = try peer.store.revisePackagePurchase(id: fixture.purchaseID, to: unsuitable, ifCurrent: spent)
            }
            #expect(try await fixture.pending(peer).isEmpty)
        }
        let account = PackagePurchaseAccount.personal(fixture.recipientID)
        let offer = try shapePeer.store.packagePurchaseOffer(for: account)
        let bought = try #require(offer.quote(originalShape, sessions: 2, date: "2026-12-01", planID: plan.id))
        let receiptID = UUID()
        #expect(try shapePeer.store.recordPackagePurchase(bought, for: account, id: receiptID) == .recorded)
        let root = try #require(try await fixture.upload(shapePeer).first)
        #expect(root.operation.id == receiptID)
        #expect(try PracticeLedgerSyncWire.decode(root).entry.fact == .groupPurchase(bought))
        try await fixture.fetch([receiptID], on: discountPeer)
        let initial = GroupPurchaseVersion(purchase: bought, headIDs: [receiptID])
        let taxChange = GroupPurchaseOffer(soloClient: try shapePeer.store.clientProfile(id: fixture.recipientID).client,
                                           pricing: pricing(tax: 900), soloPricingPlanID: plan.id)
        let changedTax = try #require(taxChange.quote(originalShape, sessions: 2, date: bought.date, planID: plan.id))
        #expect(throws: AttendanceError.invalidEntry) {
            _ = try shapePeer.store.revisePackagePurchase(id: receiptID, to: changedTax, ifCurrent: initial)
        }
        let shaped = try #require(bought.corrected(date: bought.date, package: resized, sessions: bought.sessions,
            planID: plan.id, planName: plan.name, suggestedPrice: offer.suggestedSessionPrice(for: resized, planID: plan.id), overrides: .init()))
        #expect(shaped.package == resized && shaped.sessionPrice == 4_500 && shaped.charge == 9_450)
        let spendBalance = Decimal(DevelopmentProfileCloudFixture.originalBalance - 1 + bought.sessions)
        func submit(_ purchase: GroupPackagePurchase, from before: GroupPurchaseVersion,
                    on author: DevelopmentProfileCloudFixture.Peer, in fixture: DevelopmentProfileCloudFixture) async throws -> GroupPurchaseVersion {
            let id = UUID()
            let result = try author.store.revisePackagePurchase(id: receiptID, to: purchase, ifCurrent: before, operationID: id)
            #expect(result == .init(purchase: purchase, headIDs: [id]))
            let pending = try await fixture.pending(author)
            #expect(pending.map(\.operation.id) == [id])
            let wire = try PracticeLedgerSyncWire.decode(try #require(pending.first))
            #expect(wire.entry.fact == .reviseGroupPurchase(.init(purchaseID: receiptID, predecessors: before.headIDs, purchase: purchase)))
            let local = try fixture.restoreLocal(from: author.store, expectedRemainingSessions: spendBalance)
            #expect(try local.packagePurchaseVersion(id: receiptID) == result)
            #expect(try local.prepareBackupExport().summary.pending == 1)
            #expect(try local.attendanceReview(appointmentID: paid.id).decision == decision)
            #expect(try await fixture.upload(author) == pending)
            return result
        }

        let shapeEdit = try await submit(shaped, from: initial, on: shapePeer, in: fixture)
        try await fixture.fetch(Array(shapeEdit.headIDs), on: discountPeer)
        let undo = try await submit(bought, from: shapeEdit, on: shapePeer, in: fixture)
        try await fixture.fetch(Array(undo.headIDs), on: discountPeer)
        let fixed = choice == .compatible ? 2_000 : 12_000
        let date = "2026-12-03"
        let discounted = try #require(bought.corrected(date: date, package: originalShape, sessions: bought.sessions,
            planID: plan.id, planName: plan.name, suggestedPrice: nil, overrides: .init(discount: .amount(minorUnits: fixed))))
        let redo = try await submit(shaped, from: undo, on: shapePeer, in: fixture)
        let discount = try await submit(discounted, from: undo, on: discountPeer, in: fixture)
        try await fixture.fetch(Array(redo.headIDs), on: discountPeer)
        try await fixture.fetch(Array(discount.headIDs), on: shapePeer)
        let heads = redo.headIDs.union(discount.headIDs)

        let expected: GroupPackagePurchase
        if choice == .compatible {
            expected = try #require(discounted.corrected(date: date, package: resized, sessions: bought.sessions,
                planID: plan.id, planName: plan.name, suggestedPrice: 4_500, overrides: .init()))
            #expect(expected.charge == 7_350 && expected.discount == 2_000 && expected.includedTax == 350)
            for peer in [first, second] {
                #expect(try peer.store.packagePurchaseVersion(id: receiptID) == .init(purchase: expected, headIDs: heads))
                #expect(try peer.store.reviewPackagePurchaseConflict(id: receiptID) == nil)
            }
        } else {
            let shapedWithDate = try #require(shaped.withReceiptDate(date))
            for peer in [first, second] {
                let review = try #require(try peer.store.reviewPackagePurchaseConflict(id: receiptID))
                #expect(review.current.headIDs == heads)
                #expect(review.current.purchase == bought.withReceiptDate(date))
                #expect(Set(review.options.map(\.id)) == heads)
                #expect(review.options.count == 2 && review.options.allSatisfy(\.canKeep))
                #expect(review.options.contains { $0.purchase == shapedWithDate })
                #expect(review.options.contains { $0.purchase == discounted })
            }
            expected = choice == .keepShape ? shapedWithDate : discounted
            #expect(expected.charge == (choice == .keepShape ? 9_450 : 8_400))
            #expect(expected.discount == (choice == .keepShape ? 0 : 12_000))
            let chooser = choice == .keepShape ? discountPeer : shapePeer
            let receiver = choice == .keepShape ? shapePeer : discountPeer
            let kept = try #require((choice == .keepShape ? redo : discount).headIDs.first)
            let review = try #require(try chooser.store.reviewPackagePurchaseConflict(id: receiptID))
            let revision = UUID()
            let saved = try chooser.store.resolvePackagePurchaseConflict(review, keeping: kept, id: revision)
            #expect(saved == .init(purchase: expected, headIDs: [revision]))
            let pending = try await fixture.pending(chooser)
            #expect(pending.map(\.operation.id) == [revision])
            let wire = try PracticeLedgerSyncWire.decode(try #require(pending.first))
            #expect(wire.entry.fact == .reviseGroupPurchase(.init(purchaseID: receiptID, predecessors: heads,
                purchase: expected, keptRevisionID: kept)))
            let backup = try fixture.restoreLocal(from: chooser.store, expectedRemainingSessions: spendBalance)
            #expect(try backup.packagePurchaseVersion(id: receiptID) == saved)
            #expect(try backup.prepareBackupExport().summary.pending == 1)
            #expect(try await fixture.upload(chooser) == pending)
            try await fixture.fetch([revision, revision], on: receiver)
        }

        func check(_ store: PracticeStore, receipt: GroupPackagePurchase) throws {
            let version = try store.packagePurchaseVersion(id: receiptID)
            #expect(version.purchase == receipt && !version.needsReview)
            #expect(receipt.taxBasisPoints == 500 && !receipt.taxIncludedInPrice && receipt.currency == .canadianDollar)
            #expect(try store.dailyValue(on: receipt.date).paymentsCollected == receipt.charge)
            #expect(try store.soloPackages(clientID: fixture.recipientID).balances[receipt.package] == bought.sessions)
            let review = try store.attendanceReview(appointmentID: paid.id)
            #expect(review.headIDs == [debit] && review.decision == decision)
            let history = try store.ledgerHistory(for: fixture.clientID)
            let debits = history.filter { entry in
                guard case .outcome(let recorded) = entry.fact else { return false }
                return recorded.decision?.packagePayment == .prepaid(fixture.purchaseID)
            }
            #expect(debits.map(\.id) == [debit])
            #expect(try store.soloPackages(clientID: fixture.clientID).balances[.init(duration: 60, people: 1)] == 1)
        }
        try check(first.store, receipt: expected)
        try check(second.store, receipt: expected)
        try await fixture.checkCaughtUp()
        let recovered = try await fixture.restore(from: first.store, expectedRemainingSessions: spendBalance)
        let current = try recovered.second.store.packagePurchaseVersion(id: receiptID)
        let further = try #require(expected.withReceiptDate("2026-12-04"))
        let saved = try await submit(further, from: current, on: recovered.second, in: recovered)
        try await recovered.fetch(Array(saved.headIDs), on: recovered.first)
        try check(recovered.first.store, receipt: further)
        try await recovered.checkCaughtUp()
    }

    @Test(arguments: [false, true])
    func receiptShapeUndoAndRedoPreserveTheReceivedDate(authorOnSecond: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture(maximumPeople: 2)
        let author = authorOnSecond ? fixture.second : fixture.first
        let peer = authorOnSecond ? fixture.first : fixture.second
        let plan = SessionPricing.Plan(id: fixture.originalPlan.id, name: fixture.originalPlan.name,
            prices: [.init(duration: 60, people: 1, cents: 5_000), .init(duration: 60, people: 2, cents: 10_000)])
        let settings = SessionPricing(durations: [60], maximumPeople: 2, plans: [plan], defaultPlanID: plan.id,
                                      taxBasisPoints: 500, taxIncludedInPrice: false)
        let pricing = try author.store.saveSessionPricing(settings, expectedRevisionID: author.store.sessionPricing().revisionID)
        #expect(try await fixture.upload(author).map(\.operation.id) == [pricing])
        try await fixture.fetch([pricing], on: peer)
        let account = PackagePurchaseAccount.personal(fixture.clientID)
        let offer = try author.store.packagePurchaseOffer(for: account)
        let receiptID = UUID()
        let ownPackage = GroupPackage(duration: 60, people: 1)
        let largerPackage = GroupPackage(duration: 60, people: 2)
        let initial = try #require(offer.quote(ownPackage, sessions: 2, date: "2026-11-01", planID: plan.id))
        #expect(try author.store.recordPackagePurchase(initial, for: account, id: receiptID) == .recorded)
        #expect(try await fixture.upload(author).map(\.operation.id) == [receiptID])
        try await fixture.fetch([receiptID], on: peer)
        let booked = try author.store.book(clientID: fixture.clientID,
            at: .init(civilDate: "2026-12-02", minuteOfDay: 540, zone: .gmt, duration: 60))
        let booking = try #require(try await fixture.upload(author).first)
        try await fixture.fetch([booking.operation.id], on: peer)
        let attendance = AttendanceInput(.attended)
        let paid = try #require(try author.store.previewAttendance(attendance, appointmentID: booked.id).proposed)
        #expect(paid.packagePayment == .prepaid(receiptID))
        let debitID = UUID()
        try author.store.recordAttendance(attendance, appointmentID: booked.id, expectedBookingHeads: [booking.operation.id],
                                          expectedDecision: paid, id: debitID)
        #expect(try await fixture.upload(author).map(\.operation.id) == [debitID])
        try await fixture.fetch([debitID], on: peer)

        let before = try author.store.packagePurchaseVersion(id: receiptID)
        let larger = try #require(initial.corrected(date: initial.date, package: largerPackage, sessions: initial.sessions,
            planID: initial.planID, planName: initial.planName, suggestedPrice: 10_000, overrides: .init()))
        let shaped = try author.store.revisePackagePurchase(id: receiptID, to: larger, ifCurrent: before)
        let shapeOp = try #require(try await fixture.upload(author).first)
        #expect(shaped.headIDs == [shapeOp.operation.id])
        try await fixture.fetch([shapeOp.operation.id], on: peer)
        func syncDate(_ date: String, from expected: GroupPurchaseVersion) async throws -> GroupPurchaseVersion {
            let purchase = try #require(expected.purchase)
            let changed = try #require(purchase.withReceiptDate(date))
            let version = try peer.store.revisePackagePurchase(id: receiptID, to: changed, ifCurrent: expected)
            let entry = try #require(try await fixture.upload(peer).first)
            #expect(version.headIDs == [entry.operation.id])
            try await fixture.fetch([entry.operation.id], on: author)
            return version
        }
        let late = try await syncDate("2026-11-02", from: shaped)
        let undone = try author.store.restorePackagePurchaseEdit(id: receiptID, to: before, ifCurrent: shaped,
                                                                 originalEdit: (before, shaped))
        let undoEntry = try #require(try await fixture.upload(author).first)
        let undoQuote = try #require(initial.withReceiptDate("2026-11-02"))
        #expect(undone == .init(purchase: undoQuote, headIDs: [undoEntry.operation.id]))
        #expect(try PracticeLedgerSyncWire.decode(undoEntry).entry.fact == .reviseGroupPurchase(.init(
            purchaseID: receiptID, predecessors: late.headIDs, purchase: undoQuote)))
        try await fixture.fetch([undoEntry.operation.id], on: peer)
        let later = try await syncDate("2026-11-03", from: undone)
        let redone = try author.store.restorePackagePurchaseEdit(id: receiptID, to: shaped, ifCurrent: undone,
                                                                 originalEdit: (before, shaped))
        let redoQuote = try #require(larger.withReceiptDate("2026-11-03"))
        let pending = try await fixture.pending(author)
        let redo = try #require(pending.first)
        #expect(pending.count == 1 && redone == .init(purchase: redoQuote, headIDs: [redo.operation.id]))
        #expect(try PracticeLedgerSyncWire.decode(redo).entry.fact == .reviseGroupPurchase(.init(
            purchaseID: receiptID, predecessors: later.headIDs, purchase: redoQuote)))
        let sessions = Decimal(DevelopmentProfileCloudFixture.originalBalance + initial.sessions - 1)
        func check(_ store: PracticeStore, version: GroupPurchaseVersion) throws {
            #expect(try store.packagePurchaseVersion(id: receiptID) == version)
            #expect(try store.reviewPackagePurchaseConflict(id: receiptID) == nil)
            #expect(version.purchase?.taxBasisPoints == 500 && version.purchase?.currency == .canadianDollar)
            let recorded = try store.attendanceReview(appointmentID: booked.id)
            #expect(recorded.headIDs == [debitID] && recorded.decision == paid)
            #expect(try store.ledgerHistory().filter { $0.id == debitID }.count == 1)
            #expect(try store.soloPackages(clientID: fixture.clientID).balances[largerPackage] == 1)
        }
        let backup = try fixture.restoreLocal(from: author.store, expectedRemainingSessions: sessions)
        #expect(try backup.prepareBackupExport().summary.pending == 1)
        try check(backup, version: redone)
        #expect(try await fixture.upload(author) == pending)
        try await fixture.fetch([redo.operation.id, redo.operation.id], on: peer)
        for side in [author, peer] { try check(side.store, version: redone) }
        try await fixture.checkCaughtUp()

        let restored = try await fixture.restore(from: backup, expectedRemainingSessions: sessions)
        let price = try #require(redoQuote.corrected(date: redoQuote.date, package: redoQuote.package, sessions: redoQuote.sessions,
            planID: redoQuote.planID, planName: redoQuote.planName, suggestedPrice: nil, overrides: .init(sessionPrice: 11_000)))
        let edited = try restored.second.store.revisePackagePurchase(id: receiptID, to: price, ifCurrent: redone)
        let change = try #require(try await restored.upload(restored.second).first)
        try await restored.fetch([change.operation.id], on: restored.first)
        #expect(throws: GroupPurchaseEditError.changed) {
            try restored.first.store.restorePackagePurchaseEdit(id: receiptID, to: before, ifCurrent: redone,
                                                                 originalEdit: (before, shaped))
        }
        try check(restored.first.store, version: edited)
        try await restored.checkCaughtUp()
    }

    @Test(arguments: [false, true], [false, true])
    func aReceiptDateMergesWithAnIndependentCorrectionToItsTerms(groupOwned: Bool, dateFromFirst: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture(maximumPeople: groupOwned ? 2 : 1)
        let first = fixture.first
        let second = fixture.second
        let datePeer = dateFromFirst ? first : second
        let termsPeer = dateFromFirst ? second : first
        let account: PackagePurchaseAccount
        if groupOwned {
            let group = try first.store.createClientGroup(memberIDs: [fixture.clientID, fixture.recipientID],
                defaults: .init(duration: 60, name: "Example receipt group"))
            let groupRoot = try await fixture.upload(first)
            try await fixture.fetch(groupRoot.map(\.operation.id), on: second)
            account = .group(group.id)
        } else {
            account = .personal(fixture.recipientID)
        }
        let package = GroupPackage(duration: 60, people: groupOwned ? 2 : 1)
        let receipt = try #require(try first.store.packagePurchaseOffer(for: account)
            .quote(package, sessions: 2, date: "2026-12-01", planID: fixture.originalPlan.id))
        let purchaseID = UUID()
        #expect(try first.store.recordPackagePurchase(receipt, for: account, id: purchaseID) == .recorded)
        #expect(try await fixture.upload(first).map(\.operation.id) == [purchaseID])
        try await fixture.fetch([purchaseID], on: second)
        let original = GroupPurchaseVersion(purchase: receipt, headIDs: [purchaseID])
        let date = try #require(receipt.withReceiptDate("2026-12-02"))
        let price = groupOwned ? 8_800 : 5_800
        let terms = try #require(receipt.corrected(date: receipt.date, package: package, sessions: 3, planID: receipt.planID,
            planName: receipt.planName, suggestedPrice: nil, overrides: .init(sessionPrice: price, discount: .amount(minorUnits: 500))))
        let dateID = UUID(), termsID = UUID()
        _ = try datePeer.store.revisePackagePurchase(id: purchaseID, to: date, ifCurrent: original, operationID: dateID)
        _ = try termsPeer.store.revisePackagePurchase(id: purchaseID, to: terms, ifCurrent: original, operationID: termsID)
        for (peer, id, purchase) in [(datePeer, dateID, date), (termsPeer, termsID, terms)] {
            let pending = try await fixture.pending(peer)
            let entry = try #require(pending.first)
            #expect(pending.map(\.operation.id) == [id])
            #expect(try PracticeLedgerSyncWire.decode(entry).entry.fact == .reviseGroupPurchase(.init(purchaseID: purchaseID,
                predecessors: [purchaseID], purchase: purchase)))
            let copy = try fixture.restoreLocal(from: peer.store, expectedRemainingSessions: Decimal(2 + purchase.sessions))
            #expect(try copy.packagePurchaseVersion(id: purchaseID) == .init(purchase: purchase, headIDs: [id]))
            let copyPending = try await copy.db.read { try UUID.fetchAll($0, sql: "SELECT op_id FROM ledger_outbox") }
            #expect(copyPending == [id])
            #expect(try await fixture.upload(peer) == pending)
        }
        let deliveries = [(termsID, datePeer), (dateID, termsPeer)]
        for (id, peer) in dateFromFirst ? deliveries : Array(deliveries.reversed()) {
            try await fixture.fetch([id], on: peer)
        }
        let merged = try #require(terms.withReceiptDate(date.date))
        let version = GroupPurchaseVersion(purchase: merged, headIDs: [dateID, termsID])
        #expect(merged.sessions == 3 && merged.sessionPrice == price && merged.discount == 500 && merged.charge == 3 * price - 500)
        for peer in [first, second] {
            #expect(try peer.store.packagePurchaseVersion(id: purchaseID) == version)
        }
        try await fixture.checkCaughtUp()

        let restored = try await fixture.restore(from: datePeer.store, expectedRemainingSessions: 5)
        let furtherValue = try #require(merged.withReceiptDate("2026-12-03"))
        let furtherID = UUID()
        _ = try restored.second.store.revisePackagePurchase(id: purchaseID, to: furtherValue, ifCurrent: version, operationID: furtherID)
        let further = try await restored.upload(restored.second)
        let entry = try #require(further.first)
        #expect(further.map(\.operation.id) == [furtherID])
        #expect(try PracticeLedgerSyncWire.decode(entry).entry.fact == .reviseGroupPurchase(.init(purchaseID: purchaseID,
            predecessors: [dateID, termsID], purchase: furtherValue)))
        try await restored.fetch([furtherID], on: restored.first)
        #expect(try restored.first.store.packagePurchaseVersion(id: purchaseID) == .init(purchase: furtherValue, headIDs: [furtherID]))
        try await restored.checkCaughtUp()
    }

    @Test(arguments: EntryPoint.allCases)
    func purchaseAndItsRevisionsUndoRedoThroughSync(entryPoint: EntryPoint) async throws {
        let fixture = try await DevelopmentProfileCloudFixture(maximumPeople: 2)
        let author = entryPoint == .needsAttention ? fixture.second : fixture.first
        let receiver = entryPoint == .needsAttention ? fixture.first : fixture.second
        let group = try fixture.first.store.createClientGroup(memberIDs: [fixture.clientID, fixture.recipientID],
            defaults: .init(duration: 60, name: "Example pair"))
        #expect(try await fixture.upload(fixture.first).map(\.operation.id) == [group.revisionID])
        try await fixture.fetch([group.revisionID], on: fixture.second)

        let purchase: GroupPackagePurchase
        let account: PackagePurchaseAccount
        let visit: Appointment?
        switch entryPoint {
        case .history, .groupAccount:
            account = entryPoint == .groupAccount ? .group(group.id) : .groupBuyer(groupID: group.id, clientID: fixture.recipientID)
            let offer = try author.store.packagePurchaseOffer(for: account)
            purchase = try #require(offer.quote(.init(duration: 60, people: 2), sessions: 2, date: "2026-12-01",
                                                planID: fixture.originalPlan.id))
            visit = nil
        case .needsAttention:
            let booking = try author.store.book(groupID: group.id, expectedRevisionID: group.revisionID,
                at: .init(civilDate: "2026-12-02", minuteOfDay: 540, zone: .gmt, duration: 60))
            let bookings = try await fixture.upload(author)
            #expect(bookings.count == 1)
            try await fixture.fetch(bookings.map(\.operation.id), on: receiver)
            let session = try author.store.groupAttendanceSession(for: booking)
            let preview = try author.store.previewGroupAttendance(Set(group.members.map(\.id)), in: session)
            #expect(preview.operation.decision?.needsPayment == true)
            let attendanceID = UUID()
            _ = try author.store.saveGroupAttendance(preview, in: session, id: attendanceID)
            #expect(try await fixture.upload(author).map(\.operation.id) == [attendanceID])
            try await fixture.fetch([attendanceID], on: receiver)

            let line = try #require(try author.store.reviewVisitPayment(for: booking).first(where: \.isHost))
            #expect(line.status == .needsPayment && !line.requiresPayer && line.required.people == 2)
            account = line.account
            let offer = try author.store.packagePurchaseOffer(for: account)
            purchase = try #require(offer.quote(line.required, sessions: 2, date: "2026-12-01", planID: line.pricingPlanID))
            visit = booking
        }
        let id = UUID()
        #expect(try author.store.recordPackagePurchase(purchase, for: account, id: id) == .recorded)
        let purchased = try author.store.packagePurchaseVersion(id: id)
        #expect(purchased == .init(purchase: purchase, headIDs: [id]))
        let totals = DevelopmentProfileCloudFixture.originalBalance
        let rootReceipts = try await fixture.pending(author)
        #expect(rootReceipts.map(\.operation.id) == [id])
        let root = try #require(rootReceipts.first)
        #expect(try PracticeLedgerSyncWire.decode(root).entry.fact == .groupPurchase(purchase))
        #expect(root.operation.recordType == (entryPoint == .needsAttention
            ? PracticeLedgerSyncWire.personalPurchaseRecordType : PracticeLedgerSyncWire.ordinaryRecordType))
        try checkPending(author.store, fixture: fixture, expected: purchased, id: id, account: account,
                         pendingID: id, baseBalance: totals, visit: visit)
        #expect(try await fixture.upload(author) == rootReceipts)
        try await fixture.fetch([id], on: receiver)
        try check(receiver.store, expected: purchased, id: id, account: account, visit: visit)

        // Mac and iPhone history each restore the saved value against the current receipt version.
        let beforePurchase = GroupPurchaseVersion(purchase: nil, headIDs: [])
        let undone = try await edit(to: beforePurchase.purchase, from: purchased, receiptID: id, account: account,
                                    author: author, fixture: fixture, visit: visit)
        let redone = try await edit(to: purchased.purchase, from: undone.version, receiptID: id, account: account,
                                    author: author, fixture: fixture, visit: visit)
        try await fixture.fetch([redone.receipt.operation.id], on: receiver)
        try check(receiver.store, expected: purchased, id: id, account: account, visit: visit)
        try await fixture.fetch([undone.receipt.operation.id], on: receiver)
        try check(receiver.store, expected: redone.version, id: id, account: account, visit: visit)
        try fixture.checkRetained([undone.receipt, redone.receipt], on: receiver)
        #expect(throws: GroupPurchaseEditError.changed) {
            try receiver.store.revisePackagePurchase(id: id, to: nil, ifCurrent: undone.version)
        }

        let corrected = try #require(purchase.corrected(date: "2026-12-02", package: purchase.package, sessions: 3,
            planID: purchase.planID, planName: purchase.planName, suggestedPrice: purchase.sessionPrice,
            overrides: .init(sessionPrice: 7_250, discount: .amount(minorUnits: 500))))
        let amended = try await edit(to: corrected, from: redone.version, receiptID: id, account: account,
                                     author: author, fixture: fixture, visit: visit, receiver: receiver)
        let undoAmendment = try await edit(to: redone.version.purchase, from: amended.version, receiptID: id, account: account,
                                           author: author, fixture: fixture, visit: visit, receiver: receiver)
        let redoAmendment = try await edit(to: amended.version.purchase, from: undoAmendment.version, receiptID: id, account: account,
                                           author: author, fixture: fixture, visit: visit, receiver: receiver)
        let deleted = try await edit(to: nil, from: redoAmendment.version, receiptID: id, account: account,
                                     author: author, fixture: fixture, visit: visit, receiver: receiver)
        let undoDeletion = try await edit(to: redoAmendment.version.purchase, from: deleted.version, receiptID: id, account: account,
                                          author: author, fixture: fixture, visit: visit, receiver: receiver)
        let redoDeletion = try await edit(to: deleted.version.purchase, from: undoDeletion.version, receiptID: id, account: account,
                                          author: author, fixture: fixture, visit: visit, receiver: receiver)
        try await fixture.checkCaughtUp()

        let restored = try await fixture.restore(from: receiver.store)
        try check(restored.second.store, expected: redoDeletion.version, id: id, account: account, visit: visit)
        if entryPoint == .needsAttention {
            let lastRevisionID = redoDeletion.receipt.operation.id
            let binding = restored.binding
            try await restored.second.store.db.read { db in
                for dependency in [id, lastRevisionID] {
                    let exact = try #require(try PracticeLedgerSyncWire.stored(dependency, in: db))
                    let changed = PracticeLedgerSyncWire.Record(entry: exact.entry, payload: exact.payload + Data(" ".utf8))
                    #expect(try PracticeDirectPrepaidBaselineMembership.confirmsRevisionDependency(exact, for: binding, in: db))
                    #expect(try !PracticeDirectPrepaidBaselineMembership.confirmsRevisionDependency(changed, for: binding, in: db))
                    #expect(try !PracticeDirectPrepaidBaselineMembership.confirms(exact, for: binding, in: db))
                }
            }
        }
        let afterRestore = try await edit(to: undoDeletion.version.purchase, from: redoDeletion.version, receiptID: id,
            account: account, author: restored.second, fixture: restored, visit: visit, receiver: restored.first, restored: true)
        try check(restored.first.store, expected: afterRestore.version, id: id, account: account, visit: visit)
        try await restored.checkCaughtUp()
    }

    private struct Edit {
        let version: GroupPurchaseVersion
        let receipt: PracticeSyncStoredOperation
    }

    private func edit(to purchase: GroupPackagePurchase?, from current: GroupPurchaseVersion, receiptID: UUID,
                      account: PackagePurchaseAccount, author: DevelopmentProfileCloudFixture.Peer,
                      fixture: DevelopmentProfileCloudFixture, visit: Appointment?,
                      receiver: DevelopmentProfileCloudFixture.Peer? = nil, restored: Bool = false) async throws -> Edit {
        let operationID = UUID()
        let saved = try author.store.revisePackagePurchase(id: receiptID, to: purchase, ifCurrent: current, operationID: operationID)
        #expect(saved == .init(purchase: purchase, headIDs: [operationID]))
        let pending = try await fixture.pending(author)
        #expect(pending.map(\.operation.id) == [operationID], "A saved purchase revision stayed local. Restored practice: \(restored)")
        let receipt = try #require(pending.first)
        let decoded = try PracticeLedgerSyncWire.decode(receipt).entry
        #expect(decoded.fact == .reviseGroupPurchase(.init(purchaseID: receiptID, predecessors: current.headIDs, purchase: purchase)))
        #expect(decoded.clientID == (account == .group(account.id) ? nil : account.id))
        #expect(receipt.operation.recordType == (account == .personal(account.id)
            ? PracticeLedgerSyncWire.personalPurchaseRevisionType : PracticeLedgerSyncWire.ordinaryRecordType))
        try checkPending(author.store, fixture: fixture, expected: saved, id: receiptID, account: account,
                         pendingID: operationID, baseBalance: DevelopmentProfileCloudFixture.originalBalance, visit: visit)
        #expect(try await fixture.upload(author) == pending)
        if let receiver {
            try await fixture.fetch([operationID, operationID], on: receiver)
            try check(receiver.store, expected: saved, id: receiptID, account: account, visit: visit)
            try fixture.checkRetained([receipt], on: receiver)
        }
        return Edit(version: saved, receipt: receipt)
    }

    private func checkPending(_ store: PracticeStore, fixture: DevelopmentProfileCloudFixture, expected: GroupPurchaseVersion,
                              id: UUID, account: PackagePurchaseAccount, pendingID: UUID, baseBalance: Int, visit: Appointment?) throws {
        try check(store, expected: expected, id: id, account: account, visit: visit)
        let restored = try fixture.restoreLocal(from: store, expectedRemainingSessions: Decimal(baseBalance + (expected.purchase?.sessions ?? 0)))
        try check(restored, expected: expected, id: id, account: account, visit: visit)
        let pending = try restored.db.read { db in try UUID.fetchAll(db, sql: "SELECT op_id FROM ledger_outbox") }
        #expect(pending == [pendingID])
    }

    private func check(_ store: PracticeStore, expected: GroupPurchaseVersion, id: UUID,
                       account: PackagePurchaseAccount, visit: Appointment?) throws {
        #expect(try store.packagePurchaseVersion(id: id) == expected)
        let packages = try account == .group(account.id) ? store.groupPackages(groupID: account.id) : store.soloPackages(clientID: account.id)
        let history = packages.history.filter { $0.id == id }.map(\.purchase)
        #expect(history == [expected.purchase].compactMap { $0 })
        #expect(packages.balances[.init(duration: 60, people: 2), default: 0] == (expected.purchase?.sessions ?? 0))
        for date in ["2026-12-01", "2026-12-02"] {
            let charge = expected.purchase.flatMap { $0.date == date ? $0.charge : nil } ?? 0
            #expect(try store.dailyValue(on: date).paymentsCollected == charge)
        }
        if let visit {
            let line = try #require(try store.reviewVisitPayment(for: visit).first(where: \.isHost))
            #expect(line.status == .needsPayment)
            #expect(line.account == account)
        }
    }
}
