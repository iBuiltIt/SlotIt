import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
import Testing

@MainActor
struct DevelopmentPurchaseConflictSyncTests {
    enum Account: CaseIterable, Sendable {
        case personal, groupBuyer, group

        var people: Int { self == .personal ? 1 : 2 }
    }

    @Test(arguments: Account.allCases, [false, true])
    func competingPricesPreserveADateAndDiscountFromAnotherPeer(account: Account, firstKeepsOther: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture(maximumPeople: account.people)
        let (id, root) = try await recordReceipt(in: fixture, for: account)
        let other = try await fixture.anotherPeer()
        let base = GroupPurchaseVersion(purchase: root, headIDs: [id])
        let firstPrice = root.sessionPrice + 500
        let secondPrice = root.sessionPrice + 1_000
        let first = try corrected(root, price: firstPrice)
        let second = try corrected(root, price: secondPrice)
        let independent = try corrected(root, date: "2026-12-02", discount: 300)
        let firstID = UUID(), secondID = UUID(), independentID = UUID()
        let firstDelivery = try await upload(first, id: firstID, for: id, from: base, on: fixture.first, in: fixture)
        let secondDelivery = try await upload(second, id: secondID, for: id, from: base, on: fixture.second, in: fixture)
        let independentDelivery = try await upload(independent, id: independentID, for: id, from: base, on: other, in: fixture)
        let independentReceiptID = fixture.purchaseID
        let unrelatedBase = try fixture.first.store.packagePurchaseVersion(id: independentReceiptID)
        let unrelatedReceipt = try #require(unrelatedBase.purchase)
        let unrelatedFirstID = UUID(), unrelatedSecondID = UUID()
        _ = try await upload(corrected(unrelatedReceipt, price: unrelatedReceipt.sessionPrice + 100), id: unrelatedFirstID,
                             for: independentReceiptID, from: unrelatedBase, on: fixture.first, in: fixture)
        _ = try await upload(corrected(unrelatedReceipt, price: unrelatedReceipt.sessionPrice + 200), id: unrelatedSecondID,
                             for: independentReceiptID, from: unrelatedBase, on: fixture.second, in: fixture)
        try await fixture.fetch(firstKeepsOther ? [secondID, independentID] : [independentID, secondID], on: fixture.first)
        try await fixture.fetch(firstKeepsOther ? [independentID, firstID] : [firstID, independentID], on: fixture.second)
        try await fixture.fetch([unrelatedSecondID], on: fixture.first)
        try await fixture.fetch([unrelatedFirstID], on: fixture.second)
        let heads: Set<UUID> = [firstID, secondID, independentID]
        let held = GroupPurchaseVersion(purchase: independent, headIDs: heads, needsReview: true)
        let expectedOptions = [firstID: try corrected(independent, price: firstPrice), secondID: try corrected(independent, price: secondPrice)]
        let review = try #require(try fixture.first.store.reviewPackagePurchaseConflict(id: id))
        let unrelatedReview = try #require(try fixture.first.store.reviewPackagePurchaseConflict(id: independentReceiptID))
        for peer in [fixture.first, fixture.second] {
            #expect(try peer.store.packagePurchaseVersion(id: id) == held)
            #expect(try peer.store.reviewPackagePurchaseConflict(id: id) == review)
            #expect(try peer.store.reviewPackagePurchaseConflict(id: independentReceiptID) == unrelatedReview)
            #expect(try peer.store.dailyValue(on: independent.date).paymentsCollected == independent.charge)
        }
        #expect(review.options.count == 2)
        for option in review.options {
            #expect(option.canKeep)
            #expect(option.purchase == expectedOptions[option.id])
        }
        try fixture.checkRetained([secondDelivery, independentDelivery], on: fixture.first)
        try fixture.checkRetained([firstDelivery, independentDelivery], on: fixture.second)
        let resolver = firstKeepsOther ? fixture.first : fixture.second
        let rival = firstKeepsOther ? fixture.second : fixture.first
        let selectedID = firstKeepsOther ? secondID : firstID
        let selected = try #require(expectedOptions[selectedID])
        #expect(selected.date == independent.date && selected.discount == 300 && selected.charge == selected.sessionPrice * 2 - 300)
        let recovered = try fixture.restoreLocal(from: resolver.store, expectedRemainingSessions: 4)
        #expect(try recovered.reviewPackagePurchaseConflict(id: id) == review)
        #expect(try recovered.reviewPackagePurchaseConflict(id: independentReceiptID) == unrelatedReview)
        let saved = try await settle(review, keeping: selectedID, purchase: selected, on: resolver, in: fixture, remaining: 4)
        let decisionID = try #require(saved.headIDs.first)
        try await fixture.fetch([decisionID], on: other)
        #expect(try other.store.packagePurchaseVersion(id: id) == .init(purchase: independent, headIDs: [independentID]))
        try await fixture.fetch([secondID, firstID], on: other)
        #expect(try other.store.packagePurchaseVersion(id: id) == saved)
        #expect(try await fixture.pendingInventory(other).isEmpty)
        try await fixture.fetch([decisionID, decisionID], on: rival)
        #expect(try rival.store.packagePurchaseVersion(id: id) == saved)
        #expect(try rival.store.reviewPackagePurchaseConflict(id: id) == nil)
        #expect(try rival.store.reviewPackagePurchaseConflict(id: independentReceiptID) == unrelatedReview)
        try await fixture.checkCaughtUp()

        let restored = try await fixture.restore(from: rival.store, expectedRemainingSessions: 4)
        let further = try corrected(selected, date: "2026-12-03")
        let furtherID = UUID()
        _ = try await upload(further, id: furtherID, for: id, from: saved, on: restored.second, in: restored)
        try await restored.fetch([furtherID], on: restored.first)
        #expect(try restored.first.store.packagePurchaseVersion(id: id) == .init(purchase: further, headIDs: [furtherID]))
        #expect(try restored.first.store.reviewPackagePurchaseConflict(id: independentReceiptID) == unrelatedReview)
        #expect(try restored.first.store.dailyValue(on: further.date).paymentsCollected == selected.charge)
        try await restored.checkCaughtUp()
    }

    @Test(arguments: Account.allCases, [false, true])
    func eitherPeerCanKeepTheOtherReceiptCorrectionOrDeletion(account: Account, keepDeletion: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture(maximumPeople: account.people)
        let (id, root) = try await recordReceipt(in: fixture, for: account)
        let base = GroupPurchaseVersion(purchase: root, headIDs: [id])
        let correction = try corrected(root, date: "2026-12-02", price: root.sessionPrice + 100)
        let voidID = UUID(), correctionID = UUID()
        _ = try await upload(nil, id: voidID, for: id, from: base, on: fixture.first, in: fixture)
        _ = try await upload(correction, id: correctionID, for: id, from: base, on: fixture.second, in: fixture)
        if keepDeletion {
            try await fixture.fetch([voidID], on: fixture.second)
            try await fixture.fetch([correctionID], on: fixture.first)
        } else {
            try await fixture.fetch([correctionID], on: fixture.first)
            try await fixture.fetch([voidID], on: fixture.second)
        }
        let review = try #require(try fixture.first.store.reviewPackagePurchaseConflict(id: id))
        #expect(try fixture.second.store.reviewPackagePurchaseConflict(id: id) == review)
        #expect(review.options.count == 2)
        let void = try #require(review.options.first { $0.id == voidID })
        let keep = try #require(review.options.first { $0.id == correctionID })
        #expect(void.purchase == nil && void.canKeep)
        #expect(keep.purchase == correction && keep.canKeep)
        for peer in [fixture.first, fixture.second] {
            let held = try peer.store.packagePurchaseVersion(id: id)
            #expect(held.purchase == root && held.needsReview && held.headIDs == [voidID, correctionID])
        }
        let resolver = keepDeletion ? fixture.second : fixture.first
        let rival = keepDeletion ? fixture.first : fixture.second
        let openRestore = try fixture.restoreLocal(from: resolver.store, expectedRemainingSessions: 4)
        #expect(try openRestore.reviewPackagePurchaseConflict(id: id) == review)
        let selected = keepDeletion ? void : keep
        let remaining: Decimal = keepDeletion ? 2 : 4
        let saved = try await settle(review, keeping: selected.id, purchase: selected.purchase, on: resolver, in: fixture, remaining: remaining)
        let decisionID = try #require(saved.headIDs.first)
        try await fixture.fetch([decisionID], on: rival)
        #expect(try rival.store.packagePurchaseVersion(id: id) == saved)
        #expect(try rival.store.dailyValue(on: correction.date).paymentsCollected == (keepDeletion ? 0 : correction.charge))
        try await fixture.checkCaughtUp()

        let restored = try await fixture.restore(from: rival.store, expectedRemainingSessions: remaining)
        let further = try corrected(correction, date: "2026-12-03")
        let furtherID = UUID()
        _ = try await upload(further, id: furtherID, for: id, from: saved, on: restored.second, in: restored)
        try await restored.fetch([furtherID], on: restored.first)
        #expect(try restored.first.store.packagePurchaseVersion(id: id) == .init(purchase: further, headIDs: [furtherID]))
        #expect(try restored.first.store.dailyValue(on: further.date).paymentsCollected == correction.charge)
        try await restored.checkCaughtUp()
    }

    @Test(arguments: [false, true])
    func neitherPeerCanKeepADeletionThatWouldDiscardAnAppliedTransfer(firstResolves: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let (id, root) = try await recordReceipt(in: fixture, for: .personal)
        let base = GroupPurchaseVersion(purchase: root, headIDs: [id])
        let correction = try corrected(root, price: root.sessionPrice + 100)
        let voidID = UUID(), correctionID = UUID(), moveID = UUID()
        _ = try await upload(nil, id: voidID, for: id, from: base, on: fixture.first, in: fixture)
        _ = try await upload(correction, id: correctionID, for: id, from: base, on: fixture.second, in: fixture)
        try fixture.second.store.movePackageCredit(from: .personal(root.groupID), to: fixture.clientID,
            package: root.package, sessions: 1, expectedBalance: 2, id: moveID)
        let sent = try await fixture.upload(fixture.second)
        #expect(sent.map(\.operation.id) == [moveID])
        let payload = try #require(sent.first)
        guard case .packageCreditMove(let transfer) = try PracticeLedgerSyncWire.decode(payload).entry.fact
        else { Issue.record("The normal transfer did not enqueue its exact ledger fact."); return }
        #expect(transfer.allocations == [id: 1])
        try await fixture.fetch([moveID, correctionID], on: fixture.first)
        try await fixture.fetch([voidID], on: fixture.second)
        let review = try #require(try fixture.first.store.reviewPackagePurchaseConflict(id: id))
        #expect(try fixture.second.store.reviewPackagePurchaseConflict(id: id) == review)
        let void = try #require(review.options.first { $0.id == voidID })
        #expect(void.purchase == nil && !void.canKeep)
        for peer in [fixture.first, fixture.second] {
            #expect(throws: GroupPurchaseEditError.sessionsInUse) {
                try peer.store.resolvePackagePurchaseConflict(review, keeping: voidID)
            }
            #expect(try await fixture.pendingInventory(peer).isEmpty)
            try checkTransfer(peer.store, from: root.groupID, to: fixture.clientID, package: root.package, id: moveID)
        }
        let resolver = firstResolves ? fixture.first : fixture.second
        let rival = firstResolves ? fixture.second : fixture.first
        let openRestore = try fixture.restoreLocal(from: resolver.store, expectedRemainingSessions: 4)
        #expect(try openRestore.reviewPackagePurchaseConflict(id: id) == review)
        try checkTransfer(openRestore, from: root.groupID, to: fixture.clientID, package: root.package, id: moveID)
        let saved = try await settle(review, keeping: correctionID, purchase: correction, on: resolver, in: fixture, remaining: 4)
        try await fixture.fetch(Array(saved.headIDs), on: rival)
        #expect(try rival.store.packagePurchaseVersion(id: id) == saved)
        try checkTransfer(rival.store, from: root.groupID, to: fixture.clientID, package: root.package, id: moveID)
        try await fixture.checkCaughtUp()

        let restored = try await fixture.restore(from: rival.store, expectedRemainingSessions: 4)
        let dateChange = try corrected(correction, date: "2026-12-03")
        let furtherID = UUID()
        _ = try await upload(dateChange, id: furtherID, for: id, from: saved, on: restored.second, in: restored)
        try await restored.fetch([furtherID], on: restored.first)
        #expect(try restored.first.store.packagePurchaseVersion(id: id) == .init(purchase: dateChange, headIDs: [furtherID]))
        try checkTransfer(restored.first.store, from: root.groupID, to: fixture.clientID, package: root.package, id: moveID)
        try await restored.checkCaughtUp()
    }

    @Test func oppositePriceChoicesRetainTheTwoExactDecisionsForAnotherReview() async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let (id, root) = try await recordReceipt(in: fixture, for: .personal)
        let base = GroupPurchaseVersion(purchase: root, headIDs: [id])
        let first = try corrected(root, price: root.sessionPrice + 100)
        let second = try corrected(root, price: root.sessionPrice + 200)
        let firstID = UUID(), secondID = UUID()
        _ = try await upload(first, id: firstID, for: id, from: base, on: fixture.first, in: fixture)
        _ = try await upload(second, id: secondID, for: id, from: base, on: fixture.second, in: fixture)
        try await fixture.fetch([secondID], on: fixture.first)
        try await fixture.fetch([firstID], on: fixture.second)
        let comparison = try #require(try fixture.first.store.reviewPackagePurchaseConflict(id: id))
        let firstChoice = try await settle(comparison, keeping: secondID, purchase: second, on: fixture.first, in: fixture, remaining: 4)
        let secondChoice = try await settle(comparison, keeping: firstID, purchase: first, on: fixture.second, in: fixture, remaining: 4)
        try await fixture.fetch(Array(firstChoice.headIDs), on: fixture.second)
        try await fixture.fetch(Array(secondChoice.headIDs), on: fixture.first)
        let reviewedAgain = try #require(try fixture.first.store.reviewPackagePurchaseConflict(id: id))
        #expect(try fixture.second.store.reviewPackagePurchaseConflict(id: id) == reviewedAgain)
        #expect(Set(reviewedAgain.options.map(\.id)) == firstChoice.headIDs.union(secondChoice.headIDs))
        #expect(reviewedAgain.options.count == 2)
        let keep = try #require(firstChoice.headIDs.first)
        #expect(reviewedAgain.options.first { $0.id == keep }?.purchase == second)

        let restored = try await fixture.restore(from: fixture.second.store, expectedRemainingSessions: 4)
        #expect(try restored.first.store.reviewPackagePurchaseConflict(id: id) == reviewedAgain)
        #expect(try restored.second.store.reviewPackagePurchaseConflict(id: id) == reviewedAgain)
        let saved = try await settle(reviewedAgain, keeping: keep, purchase: second, on: restored.second, in: restored, remaining: 4)
        try await restored.fetch(Array(saved.headIDs), on: restored.first)
        #expect(try restored.first.store.packagePurchaseVersion(id: id) == saved)
        #expect(try restored.first.store.reviewPackagePurchaseConflict(id: id) == nil)
        try await restored.checkCaughtUp()
    }

    @Test(arguments: [false, true], [false, true])
    func receiptDateAndPriceCanBeSettledIndependently(firstKeepsOther: Bool, termsFirst: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let (id, root) = try await recordReceipt(in: fixture, for: .personal)
        let observer = try await fixture.anotherPeer()
        let base = GroupPurchaseVersion(purchase: root, headIDs: [id])
        let first = try corrected(root, date: "2026-12-02", price: root.sessionPrice + 100)
        let second = try corrected(root, date: "2026-12-03", price: root.sessionPrice + 200)
        let firstID = UUID(), secondID = UUID()
        _ = try await upload(first, id: firstID, for: id, from: base, on: fixture.first, in: fixture)
        _ = try await upload(second, id: secondID, for: id, from: base, on: fixture.second, in: fixture)
        try await fixture.fetch([secondID], on: fixture.first)
        try await fixture.fetch([firstID], on: fixture.second)
        let review = try #require(try fixture.first.store.reviewPackagePurchaseConflict(id: id))
        #expect(try fixture.second.store.reviewPackagePurchaseConflict(id: id) == review)
        let terms = review.options.filter { $0.scope == .terms }
        let dates = review.options.filter { $0.scope == .date }
        #expect(terms.count == 2 && dates.count == 2 && review.options.count == 4)
        let originals = [firstID: first, secondID: second]
        for option in terms {
            let rival = try #require(originals[option.id])
            let expected = try corrected(root, price: rival.sessionPrice)
            #expect(option.canKeep && option.purchase == expected)
        }
        for option in dates {
            let rival = try #require(originals[option.id])
            let expected = try corrected(root, date: rival.date)
            #expect(option.canKeep && option.purchase == expected)
        }
        #expect(try fixture.first.store.packagePurchaseVersion(id: id) == .init(purchase: root, headIDs: [firstID, secondID], needsReview: true))

        let firstResolver = firstKeepsOther ? fixture.first : fixture.second
        let secondResolver = firstKeepsOther ? fixture.second : fixture.first
        let firstChoice = firstKeepsOther ? secondID : firstID
        let secondChoice = firstKeepsOther ? firstID : secondID
        let firstRival = try #require(originals[firstChoice])
        let secondRival = try #require(originals[secondChoice])
        let firstScope: PackagePurchaseConflictReview.Scope = termsFirst ? .terms : .date
        let secondScope: PackagePurchaseConflictReview.Scope = termsFirst ? .date : .terms
        let partial = try termsFirst ? corrected(root, price: firstRival.sessionPrice) : corrected(root, date: firstRival.date)
        let final = try termsFirst ? corrected(partial, date: secondRival.date) : corrected(partial, price: secondRival.sessionPrice)
        let firstDecision = try await settle(review, keeping: firstChoice, purchase: partial, scope: firstScope,
            leavesOpenReview: true, on: firstResolver, in: fixture, remaining: 4)
        let partialID = try #require(firstDecision.headIDs.first)
        try await fixture.fetch([partialID], on: secondResolver)
        let remaining = try #require(try secondResolver.store.reviewPackagePurchaseConflict(id: id))
        #expect(try firstResolver.store.reviewPackagePurchaseConflict(id: id) == remaining)
        #expect(try secondResolver.store.packagePurchaseVersion(id: id) == firstDecision)
        #expect(remaining.options.count == 2 && remaining.options.allSatisfy { $0.scope == secondScope && $0.canKeep })
        #expect(Set(remaining.options.map(\.id)) == [firstID, secondID])
        #expect(remaining.options.first { $0.id == secondChoice }?.purchase == final)
        #expect(throws: GroupPurchaseEditError.changed) {
            try secondResolver.store.resolvePackagePurchaseConflict(review, keeping: secondChoice, scope: secondScope)
        }
        let open = try fixture.restoreLocal(from: secondResolver.store, expectedRemainingSessions: 4)
        #expect(try open.packagePurchaseVersion(id: id) == firstDecision)
        #expect(try open.reviewPackagePurchaseConflict(id: id) == remaining)

        let completed = try await settle(remaining, keeping: secondChoice, purchase: final, scope: secondScope,
            on: secondResolver, in: fixture, remaining: 4)
        let wholeID = try #require(completed.headIDs.first)
        try await fixture.fetch([wholeID], on: observer)
        #expect(try observer.store.packagePurchaseVersion(id: id) == base)
        try await fixture.fetch([secondID, firstID], on: observer)
        #expect(try observer.store.reviewPackagePurchaseConflict(id: id) == review)
        try await fixture.fetch([partialID], on: observer)
        #expect(try observer.store.packagePurchaseVersion(id: id) == completed)
        #expect(try await fixture.pendingInventory(observer).isEmpty)
        try await fixture.fetch([wholeID], on: firstResolver)
        #expect(try firstResolver.store.packagePurchaseVersion(id: id) == completed)
        #expect(try firstResolver.store.reviewPackagePurchaseConflict(id: id) == nil)
        #expect(try firstResolver.store.dailyValue(on: final.date).paymentsCollected == final.charge)
        try await fixture.checkCaughtUp()

        let restored = try await fixture.restore(from: firstResolver.store, expectedRemainingSessions: 4)
        let further = try corrected(final, date: "2026-12-04")
        let furtherID = UUID()
        _ = try await upload(further, id: furtherID, for: id, from: completed, on: restored.second, in: restored)
        try await restored.fetch([furtherID], on: restored.first)
        #expect(try restored.first.store.packagePurchaseVersion(id: id) == .init(purchase: further, headIDs: [furtherID]))
        #expect(try restored.first.store.dailyValue(on: further.date).paymentsCollected == final.charge)
        try await restored.checkCaughtUp()
    }

    @Test(arguments: [false, true], [false, true])
    func receiptDateAndIncompatibleSubtotalCanBeSettledIndependently(firstKeepsOther: Bool, termsFirst: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture(maximumPeople: 2)
        let plan = SessionPricing.Plan(id: fixture.originalPlan.id, name: fixture.originalPlan.name, prices: [
            .init(duration: 45, people: 2, cents: 4_500), .init(duration: 60, people: 1, cents: 10_000)
        ])
        let pricing = SessionPricing(durations: [45, 60], maximumPeople: 2, plans: [plan],
                                     defaultPlanID: plan.id, taxBasisPoints: 500, taxIncludedInPrice: false)
        let pricingID = try fixture.first.store.saveSessionPricing(pricing,
            expectedRevisionID: fixture.first.store.sessionPricing().revisionID)
        #expect(try await fixture.upload(fixture.first).map(\.operation.id) == [pricingID])
        try await fixture.fetch([pricingID], on: fixture.second)
        let (id, purchased) = try await recordReceipt(in: fixture, for: .personal)
        let root = try corrected(purchased, price: 11_000)
        let priorID = UUID()
        _ = try await upload(root, id: priorID, for: id, from: .init(purchase: purchased, headIDs: [id]),
                             on: fixture.first, in: fixture)
        try await fixture.fetch([priorID], on: fixture.second)
        let base = GroupPurchaseVersion(purchase: root, headIDs: [priorID])
        let shorter = GroupPackage(duration: 45, people: 2)
        let first = try #require(root.corrected(date: "2026-12-02", package: shorter, sessions: root.sessions,
            planID: root.planID, planName: root.planName, suggestedPrice: 4_500, overrides: .init()))
        let second = try corrected(root, date: "2026-12-03", discount: 12_000)
        #expect(first.subtotal == 9_000 && first.charge == 9_450)
        #expect(second.subtotal == 22_000 && second.discount == 12_000 && second.charge == 10_500)
        let firstID = UUID(), secondID = UUID()
        _ = try await upload(first, id: firstID, for: id, from: base, on: fixture.first, in: fixture)
        _ = try await upload(second, id: secondID, for: id, from: base, on: fixture.second, in: fixture)
        try await fixture.fetch([secondID, secondID], on: fixture.first)
        try await fixture.fetch([firstID, firstID], on: fixture.second)
        let review = try #require(try fixture.first.store.reviewPackagePurchaseConflict(id: id))
        #expect(try fixture.second.store.reviewPackagePurchaseConflict(id: id) == review)
        #expect(review.current == .init(purchase: root, headIDs: [firstID, secondID], needsReview: true))
        let originals = [firstID: first, secondID: second]
        #expect(review.options.count == 4)
        for (source, authored) in originals {
            let terms = try #require(review.options.first { $0.id == source && $0.scope == .terms })
            let date = try #require(review.options.first { $0.id == source && $0.scope == .date })
            #expect(terms.canKeep && terms.purchase == authored.withReceiptDate(root.date))
            #expect(date.canKeep && date.purchase == root.withReceiptDate(authored.date))
        }
        let firstResolver = firstKeepsOther ? fixture.first : fixture.second
        let secondResolver = firstKeepsOther ? fixture.second : fixture.first
        let firstChoice = firstKeepsOther ? secondID : firstID
        let secondChoice = firstKeepsOther ? firstID : secondID
        let firstRival = try #require(originals[firstChoice])
        let secondRival = try #require(originals[secondChoice])
        let firstScope: PackagePurchaseConflictReview.Scope = termsFirst ? .terms : .date
        let secondScope: PackagePurchaseConflictReview.Scope = termsFirst ? .date : .terms
        let partial = try #require(termsFirst ? firstRival.withReceiptDate(root.date) : root.withReceiptDate(firstRival.date))
        let final = try #require(termsFirst ? firstRival.withReceiptDate(secondRival.date) : secondRival.withReceiptDate(firstRival.date))
        let open = try fixture.restoreLocal(from: firstResolver.store, expectedRemainingSessions: 4)
        #expect(try open.reviewPackagePurchaseConflict(id: id) == review)
        let firstDecision = try await settle(review, keeping: firstChoice, purchase: partial, scope: firstScope,
            leavesOpenReview: true, on: firstResolver, in: fixture, remaining: 4)
        try await fixture.fetch(Array(firstDecision.headIDs), on: secondResolver)
        let remaining = try #require(try secondResolver.store.reviewPackagePurchaseConflict(id: id))
        #expect(try firstResolver.store.reviewPackagePurchaseConflict(id: id) == remaining)
        #expect(remaining.options.count == 2 && remaining.options.allSatisfy { $0.scope == secondScope && $0.canKeep })
        #expect(Set(remaining.options.map(\.id)) == [firstID, secondID])
        #expect(remaining.options.first { $0.id == secondChoice }?.purchase == final)
        let recovered = try await fixture.restore(from: secondResolver.store, expectedRemainingSessions: 4)
        let savedReview = try #require(try recovered.second.store.reviewPackagePurchaseConflict(id: id))
        #expect(savedReview == remaining)
        let completed = try await settle(savedReview, keeping: secondChoice, purchase: final, scope: secondScope,
            on: recovered.second, in: recovered, remaining: 4)
        try await recovered.fetch(Array(completed.headIDs), on: recovered.first)
        for peer in [recovered.first, recovered.second] {
            #expect(try peer.store.packagePurchaseVersion(id: id) == completed)
            #expect(try peer.store.reviewPackagePurchaseConflict(id: id) == nil)
            #expect(try peer.store.dailyValue(on: final.date).paymentsCollected == final.charge)
        }
        let further = try #require(final.withReceiptDate("2026-12-04"))
        let furtherID = UUID()
        _ = try await upload(further, id: furtherID, for: id, from: completed, on: recovered.first, in: recovered)
        try await recovered.fetch([furtherID], on: recovered.second)
        #expect(try recovered.second.store.packagePurchaseVersion(id: id) == .init(purchase: further, headIDs: [furtherID]))
        #expect(try recovered.second.store.dailyValue(on: further.date).paymentsCollected == final.charge)
        try await recovered.checkCaughtUp()
        try await fixture.checkCaughtUp()
    }

    @Test func simultaneousDateAndPriceChoicesMerge() async throws {
        let fixture = try await DevelopmentProfileCloudFixture(maximumPeople: 2)
        let (id, root) = try await recordReceipt(in: fixture, for: .groupBuyer)
        let base = GroupPurchaseVersion(purchase: root, headIDs: [id])
        let first = try corrected(root, date: "2026-12-02", price: root.sessionPrice + 100)
        let second = try corrected(root, date: "2026-12-03", price: root.sessionPrice + 200)
        let firstID = UUID(), secondID = UUID()
        _ = try await upload(first, id: firstID, for: id, from: base, on: fixture.first, in: fixture)
        _ = try await upload(second, id: secondID, for: id, from: base, on: fixture.second, in: fixture)
        try await fixture.fetch([secondID], on: fixture.first)
        try await fixture.fetch([firstID], on: fixture.second)
        let review = try #require(try fixture.first.store.reviewPackagePurchaseConflict(id: id))
        let date = try await settle(review, keeping: secondID, purchase: corrected(root, date: second.date), scope: .date,
            leavesOpenReview: true, on: fixture.first, in: fixture, remaining: 4)
        let price = try await settle(review, keeping: firstID, purchase: corrected(root, price: first.sessionPrice), scope: .terms,
            leavesOpenReview: true, on: fixture.second, in: fixture, remaining: 4)
        try await fixture.fetch(Array(date.headIDs), on: fixture.second)
        try await fixture.fetch(Array(price.headIDs), on: fixture.first)
        let merged = try corrected(first, date: second.date)
        let combined = GroupPurchaseVersion(purchase: merged, headIDs: date.headIDs.union(price.headIDs))
        for peer in [fixture.first, fixture.second] {
            #expect(try peer.store.packagePurchaseVersion(id: id) == combined)
            #expect(try peer.store.reviewPackagePurchaseConflict(id: id) == nil)
            #expect(try peer.store.dailyValue(on: merged.date).paymentsCollected == first.charge)
        }
        try await fixture.checkCaughtUp()

        let restored = try await fixture.restore(from: fixture.second.store, expectedRemainingSessions: 4)
        let further = try corrected(merged, date: "2026-12-04")
        let furtherID = UUID()
        _ = try await upload(further, id: furtherID, for: id, from: combined, on: restored.second, in: restored)
        try await restored.fetch([furtherID], on: restored.first)
        #expect(try restored.first.store.packagePurchaseVersion(id: id) == .init(purchase: further, headIDs: [furtherID]))
        try await restored.checkCaughtUp()
    }

    @Test func disbandedGroupKeepsSettledAndDisputedReceiptsAfterAssignment() async throws {
        let fixture = try await DevelopmentProfileCloudFixture(maximumPeople: 2)
        let (id, root) = try await recordReceipt(in: fixture, for: .group)
        let groupID = root.groupID
        let store = fixture.first.store
        let otherID = UUID()
        let other = try corrected(root, date: "2026-12-02")
        try store.recordPackagePurchase(other, for: .group(groupID), id: otherID)
        func deliverToSecond() async throws {
            let batch = try await fixture.upload(fixture.first)
            try await fixture.fetch(batch.map(\.operation.id), on: fixture.second)
        }
        try await deliverToSecond()
        try store.movePackageCredit(from: .group(groupID), to: fixture.clientID, package: root.package,
                                    sessions: 4, expectedBalance: 4)
        try await deliverToSecond()
        try store.disbandGroup(store.previewGroupDisband(groupID: groupID))
        try await deliverToSecond()
        try await fixture.checkCaughtUp()
        let base = try store.packagePurchaseVersion(id: id)
        let first = try corrected(root, price: root.sessionPrice + 100)
        let second = try corrected(root, price: root.sessionPrice + 200)
        let firstID = UUID(), secondID = UUID()
        _ = try await upload(first, id: firstID, for: id, from: base, on: fixture.first, in: fixture)
        _ = try await upload(second, id: secondID, for: id, from: base, on: fixture.second, in: fixture)
        try await fixture.fetch([secondID], on: fixture.first)
        try await fixture.fetch([firstID], on: fixture.second)
        for peer in [fixture.first, fixture.second] {
            let finances = try peer.store.groupFinances(groupID: groupID)
            #expect(try peer.store.disbandedClientGroups().map(\.id) == [groupID])
            #expect(finances.balances[root.package] == 0)
            #expect(finances.purchases.map(\.id) == [.transaction(otherID), .transaction(id)])
            #expect(finances.purchases.first?.activity == .packagePurchase(other))
            #expect(finances.conflicts.map(\.purchaseID) == [id])
            guard case .packagePurchaseNeedsReview = finances.purchases.last?.activity else {
                Issue.record("The disputed receipt needs a review label")
                return
            }
        }
        let review = try #require(try store.groupFinances(groupID: groupID).conflicts.first)
        _ = try store.resolvePackagePurchaseConflict(review, keeping: secondID)
        let resolution = try await fixture.upload(fixture.first)
        try await fixture.fetch(resolution.map(\.operation.id), on: fixture.second)
        for peer in [fixture.first, fixture.second] {
            let finances = try peer.store.groupFinances(groupID: groupID)
            #expect(finances.conflicts.isEmpty)
            #expect(finances.purchases.last?.activity == .packagePurchase(second))
            #expect(finances.balances[root.package] == 0)
            #expect(try peer.store.soloPackages(clientID: fixture.clientID).balances[root.package] == 4)
        }
        try await fixture.checkCaughtUp()
    }

    @Test func choosingAGroupReceiptDateDoesNotCreateAnotherGroupCreditSource() async throws {
        let fixture = try await DevelopmentProfileCloudFixture(maximumPeople: 2)
        let (id, root) = try await recordReceipt(in: fixture, for: .group)
        let base = GroupPurchaseVersion(purchase: root, headIDs: [id])
        let first = try corrected(root, date: "2026-12-02", sessions: 3)
        let second = try corrected(root, date: "2026-12-03", sessions: 4)
        let firstID = UUID(), secondID = UUID()
        _ = try await upload(first, id: firstID, for: id, from: base, on: fixture.first, in: fixture)
        _ = try await upload(second, id: secondID, for: id, from: base, on: fixture.second, in: fixture)
        try await fixture.fetch([secondID], on: fixture.first)
        try await fixture.fetch([firstID], on: fixture.second)
        let review = try #require(try fixture.first.store.reviewPackagePurchaseConflict(id: id))
        let dateOnly = try corrected(root, date: second.date)
        let date = try await settle(review, keeping: secondID, purchase: dateOnly, scope: .date,
            leavesOpenReview: true, on: fixture.first, in: fixture, remaining: 4)
        try await fixture.fetch(Array(date.headIDs), on: fixture.second)
        let sources: Set<UUID> = [id, firstID, secondID]
        for peer in [fixture.first, fixture.second] {
            let credit = try GroupDisbandCredit.capture(groupID: root.groupID, entries: peer.store.ledgerHistory(), applied: [])
            #expect(Set(credit.sources) == sources)
            #expect(try peer.store.groupPackages(groupID: root.groupID).balances[root.package] == 2)
        }
        let remaining = try #require(try fixture.second.store.reviewPackagePurchaseConflict(id: id))
        let chosen = try corrected(dateOnly, sessions: first.sessions)
        let quantity = try await settle(remaining, keeping: firstID, purchase: chosen, scope: .terms,
            on: fixture.second, in: fixture, remaining: 5)
        try await fixture.fetch(Array(quantity.headIDs), on: fixture.first)
        for peer in [fixture.first, fixture.second] {
            let credit = try GroupDisbandCredit.capture(groupID: root.groupID, entries: peer.store.ledgerHistory(), applied: [])
            #expect(Set(credit.sources) == sources.union(quantity.headIDs))
            #expect(try peer.store.groupPackages(groupID: root.groupID).balances[root.package] == 3)
        }
        try await fixture.checkCaughtUp()

        let restored = try await fixture.restore(from: fixture.first.store, expectedRemainingSessions: 5)
        let further = try corrected(chosen, date: "2026-12-04")
        let furtherID = UUID()
        _ = try await upload(further, id: furtherID, for: id, from: quantity, on: restored.second, in: restored)
        try await restored.fetch([furtherID], on: restored.first)
        let restoredCredit = try GroupDisbandCredit.capture(groupID: root.groupID, entries: restored.first.store.ledgerHistory(), applied: [])
        #expect(Set(restoredCredit.sources) == sources.union(quantity.headIDs))
        #expect(try restored.first.store.packagePurchaseVersion(id: id) == .init(purchase: further, headIDs: [furtherID]))
        try await restored.checkCaughtUp()
    }

    private func checkTransfer(_ store: PracticeStore, from source: UUID, to recipient: UUID, package: GroupPackage,
                               id: UUID) throws {
        #expect(try store.soloPackages(clientID: source).balances == [package: 1])
        #expect(try store.soloPackages(clientID: recipient).balances == [package: 3])
        let transferID = SessionLogEntry.ID.transaction(id)
        let sourceLog = try store.sessionLog(for: source).filter { $0.id == transferID }
        let recipientLog = try store.sessionLog(for: recipient).filter { $0.id == transferID }
        #expect(sourceLog.count == 1 && sourceLog == recipientLog)
    }

    private func recordReceipt(in fixture: DevelopmentProfileCloudFixture, for ownership: Account) async throws -> (UUID, GroupPackagePurchase) {
        let account: PackagePurchaseAccount
        if ownership != .personal {
            let group = try fixture.first.store.createClientGroup(memberIDs: [fixture.clientID, fixture.recipientID],
                defaults: .init(duration: 60, name: "Example receipt group"))
            let records = try await fixture.upload(fixture.first)
            #expect(records.map(\.operation.id) == [group.revisionID])
            try await fixture.fetch([group.revisionID], on: fixture.second)
            account = ownership == .group ? .group(group.id) : .groupBuyer(groupID: group.id, clientID: fixture.recipientID)
        } else {
            account = .personal(fixture.recipientID)
        }
        let receipt = try #require(try fixture.first.store.packagePurchaseOffer(for: account)
            .quote(.init(duration: 60, people: ownership.people), sessions: 2, date: "2026-12-01", planID: fixture.originalPlan.id))
        let id = UUID()
        #expect(try fixture.first.store.recordPackagePurchase(receipt, for: account, id: id) == .recorded)
        #expect(try await fixture.upload(fixture.first).map(\.operation.id) == [id])
        try await fixture.fetch([id], on: fixture.second)
        return (id, receipt)
    }

    private func corrected(_ purchase: GroupPackagePurchase, date: String? = nil, price: Int? = nil,
                           discount: Int? = nil, sessions: Int? = nil) throws -> GroupPackagePurchase {
        try #require(purchase.corrected(date: date ?? purchase.date, package: purchase.package, sessions: sessions ?? purchase.sessions,
            planID: purchase.planID, planName: purchase.planName, suggestedPrice: nil,
            overrides: .init(sessionPrice: price, discount: discount.map { .amount(minorUnits: $0) })))
    }

    private func upload(_ purchase: GroupPackagePurchase?, id: UUID, for receiptID: UUID, from base: GroupPurchaseVersion,
                        on peer: DevelopmentProfileCloudFixture.Peer,
                        in fixture: DevelopmentProfileCloudFixture) async throws -> PracticeSyncStoredOperation {
        _ = try peer.store.revisePackagePurchase(id: receiptID, to: purchase, ifCurrent: base, operationID: id)
        let uploaded = try await fixture.upload(peer)
        #expect(uploaded.map(\.operation.id) == [id])
        let record = try #require(uploaded.first)
        #expect(try PracticeLedgerSyncWire.decode(record).entry.fact == .reviseGroupPurchase(.init(purchaseID: receiptID,
            predecessors: base.headIDs, purchase: purchase)))
        return record
    }

    private func settle(_ review: PackagePurchaseConflictReview, keeping optionID: UUID, purchase: GroupPackagePurchase?,
                        scope: PackagePurchaseConflictReview.Scope = .receipt, leavesOpenReview: Bool = false,
                        on peer: DevelopmentProfileCloudFixture.Peer, in fixture: DevelopmentProfileCloudFixture,
                        remaining: Decimal) async throws -> GroupPurchaseVersion {
        let decisionID = UUID()
        let version = try peer.store.resolvePackagePurchaseConflict(review, keeping: optionID, scope: scope, id: decisionID)
        #expect(version == .init(purchase: purchase, headIDs: [decisionID], needsReview: leavesOpenReview))
        #expect(try peer.store.resolvePackagePurchaseConflict(review, keeping: optionID, scope: scope, id: decisionID) == version)
        let nextReview = try peer.store.reviewPackagePurchaseConflict(id: review.purchaseID)
        #expect((nextReview != nil) == leavesOpenReview)
        let pending = try await fixture.pending(peer)
        let decision = try #require(pending.first)
        #expect(pending.map(\.operation.id) == [decisionID])
        #expect(try PracticeLedgerSyncWire.decode(decision).entry.fact == .reviseGroupPurchase(.init(purchaseID: review.purchaseID,
            predecessors: review.current.headIDs, purchase: purchase, keptRevisionID: optionID, keptScope: scope == .receipt ? nil : scope)))
        let restored = try fixture.restoreLocal(from: peer.store, expectedRemainingSessions: remaining)
        #expect(try restored.packagePurchaseVersion(id: review.purchaseID) == version)
        #expect(try restored.reviewPackagePurchaseConflict(id: review.purchaseID) == nextReview)
        let restoredPending = try await restored.db.read { try UUID.fetchAll($0, sql: "SELECT op_id FROM ledger_outbox") }
        #expect(restoredPending == [decisionID])
        let restoredPayload = try await restored.db.read { try PracticeLedgerSyncWire.stored(decisionID, in: $0)?.payload }
        #expect(restoredPayload == Data(decision.operation.payloadJSON.utf8))
        #expect(try await fixture.upload(peer, acknowledge: false) == pending)
        #expect(try await fixture.upload(peer) == pending)
        return version
    }
}
