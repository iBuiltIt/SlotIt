import Foundation
import SlotItDomain
@testable import SlotItStore
import Testing

@Suite @MainActor struct DevelopmentSessionPricingSyncTests {
    @Test(arguments: [false, true])
    func independentPlanNamePriceAndSettingsMergeAndKeepTheirObservedParents(reverseDelivery: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let current = try fixture.first.store.sessionPricing()
        let plan = fixture.originalPlan
        let renamed = SessionPricing.Plan(id: plan.id, name: "Updated fake plan", prices: plan.prices)
        let changedRates: [SessionPricing.Price] = [.init(duration: 45, people: 1, cents: 4_000),
                                                   .init(duration: 60, people: 1, cents: 5_500)]
        let changed = SessionPricing.Plan(id: plan.id, name: plan.name, prices: changedRates)
        let discount = [SessionPricing.DiscountBand(maximumSessions: 5, basisPoints: 0),
                        .init(maximumSessions: nil, basisPoints: 400)]
        let left = SessionPricing(durations: [60], plans: [renamed], taxBasisPoints: 700)
        let right = SessionPricing(durations: [45, 60], maximumPeople: 2, plans: [changed], discounts: discount)
        let first = try fixture.first.store.saveSessionPricing(left, expectedRevisionID: current.revisionID)
        let second = try fixture.second.store.saveSessionPricing(right, expectedRevisionID: current.revisionID)
        #expect(try await fixture.upload(fixture.first).map(\.operation.id) == [first])
        #expect(try await fixture.upload(fixture.second).map(\.operation.id) == [second])
        let order = reverseDelivery ? [second, first] : [first, second]
        try await fixture.fetch(order + [first], on: fixture.first)
        try await fixture.fetch(Array(order.reversed()) + [second], on: fixture.second)

        let mergedPlan = SessionPricing.Plan(id: plan.id, name: renamed.name, prices: changedRates)
        let expected = SessionPricing(durations: [45, 60], maximumPeople: 2, plans: [mergedPlan], defaultPlanID: plan.id,
                                      discounts: discount, taxBasisPoints: 700)
        let resolvedRevision = try #require(try fixture.first.store.sessionPricing().revisionID)
        #expect(![first, second].contains(resolvedRevision))
        let restored = try await fixture.restore(from: fixture.first.store)
        for system in [fixture, restored] {
            for peer in [system.first, system.second] {
                let projected = try peer.store.sessionPricing()
                #expect(projected.settings == expected && projected.revisionID == resolvedRevision)
                #expect(try peer.store.reviewSessionPricingConflict() == nil)
                #expect(try peer.store.prepareBackupExport().summary.pending == 0)
            }
            let next = SessionPricing(durations: [45, 60], maximumPeople: 2, plans: [mergedPlan], defaultPlanID: plan.id,
                                      discounts: discount, taxBasisPoints: 700, taxIncludedInPrice: false)
            let id = try system.second.store.saveSessionPricing(next, expectedRevisionID: resolvedRevision)
            let entries = try await system.upload(system.second)
            #expect(entries.map(\.operation.id) == [id])
            let envelope = try #require(entries.first)
            #expect(try PracticeSessionPricingSync.decode(envelope).predecessors == [first, second])
            try await system.fetch([id, id], on: system.first)
            #expect(try system.first.store.sessionPricing().settings == next)
            try await system.checkCaughtUp()
        }
    }

    @Test func currencyAndAnAmountAuthoredInTheOldCurrencyRequireReview() async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let current = try fixture.first.store.sessionPricing()
        let plan = fixture.originalPlan
        let currency = try #require(BillingCurrency(code: "USD"))
        let amounts = SessionPricing.Plan(id: plan.id, name: plan.name,
                                         prices: [.init(duration: 60, people: 1, cents: 5_300)])
        let left = SessionPricing(durations: [60], plans: [plan], currency: currency)
        let right = SessionPricing(durations: [60], plans: [amounts], taxBasisPoints: 600)
        let first = try fixture.first.store.saveSessionPricing(left, expectedRevisionID: current.revisionID)
        let second = try fixture.second.store.saveSessionPricing(right, expectedRevisionID: current.revisionID)
        #expect(try await fixture.upload(fixture.first).map(\.operation.id) == [first])
        #expect(try await fixture.upload(fixture.second).map(\.operation.id) == [second])
        try await fixture.fetch([second], on: fixture.first)
        try await fixture.fetch([first], on: fixture.second)
        for peer in [fixture.first, fixture.second] {
            #expect(throws: AttendanceError.billingTermsNeedReview) { try peer.store.sessionPricing() }
            let review = try #require(try peer.store.reviewSessionPricingConflict())
            #expect(Set(review.versions.map(\.id)) == [first, second])
            #expect(review.fields.map(\.field) == [.currencyTerms])
        }
        let restored = try await fixture.restore(from: fixture.first.store)
        let review = try #require(try restored.second.store.reviewSessionPricingConflict())
        #expect(Set(review.versions.map(\.id)) == [first, second])
        let kept = try restored.second.store.resolveSessionPricingConflict(keeping: first, expectedHeads: [first, second],
                                                                          for: restored.binding, field: .currencyTerms)
        let choice = try #require(kept.revisionID)
        #expect(try await restored.upload(restored.second).map(\.operation.id) == [choice])
        try await restored.fetch([choice], on: restored.first)
        let expected = SessionPricing(durations: [60], plans: [plan], defaultPlanID: plan.id, taxBasisPoints: 600, currency: currency)
        for peer in [restored.first, restored.second] {
            #expect(try peer.store.sessionPricing().settings == expected)
            #expect(try peer.store.reviewSessionPricingConflict() == nil)
        }
        try await fixture.checkCaughtUp()
        try await restored.checkCaughtUp()
    }

    @Test(arguments: [false, true], [false, true])
    func currencyChoiceKeepsUnrelatedTermsWhenAnotherPeerChangesAPricedDuration(removeLength: Bool, keepCAD: Bool) async throws {
        let alternate = SessionPricing.Plan(name: "Alternate Example", prices: [.init(duration: 60, people: 1, cents: 6_700)])
        let fixture = try await DevelopmentProfileCloudFixture(additionalPlans: [alternate], maximumPeople: 2)
        let plan = fixture.originalPlan
        let short = SessionPricing.Price(duration: 45, people: 1, cents: 4_000)
        let long = SessionPricing.Price(duration: 60, people: 1, cents: 5_000)
        let dollar = try #require(BillingCurrency(code: "USD"))
        let originalDurations = removeLength ? [45, 60] : [60]
        let editedDurations = removeLength ? [60] : [45, 60]
        let originalPlan = SessionPricing.Plan(id: plan.id, name: plan.name, prices: removeLength ? [short, long] : [long])
        let original = SessionPricing(durations: originalDurations, maximumPeople: 2, plans: [originalPlan, alternate], defaultPlanID: plan.id)
        let base = try fixture.first.store.saveSessionPricing(original, expectedRevisionID: fixture.first.store.sessionPricing().revisionID)
        #expect(try await fixture.upload(fixture.first).map(\.operation.id) == [base])
        try await fixture.fetch([base], on: fixture.second)

        let name = "Updated Example"
        let usdLong = SessionPricing.Price(duration: 60, people: 1, cents: 5_300)
        let cadLong = SessionPricing.Price(duration: 60, people: 1, cents: 5_200)
        let usdRates = removeLength ? [short, usdLong] : [usdLong]
        let cadRates = removeLength ? [cadLong] : [short, long]
        let changedCurrency = SessionPricing(durations: originalDurations, maximumPeople: 3,
            plans: [.init(id: plan.id, name: name, prices: usdRates), alternate], defaultPlanID: plan.id,
            taxBasisPoints: 400, currency: dollar)
        let changedDuration = SessionPricing(durations: editedDurations, maximumPeople: 2,
            plans: [.init(id: plan.id, name: plan.name, prices: cadRates), alternate], defaultPlanID: alternate.id,
            taxBasisPoints: 700)
        let first = try fixture.first.store.saveSessionPricing(changedCurrency, expectedRevisionID: base)
        let second = try fixture.second.store.saveSessionPricing(changedDuration, expectedRevisionID: base)
        try await exchangePricingEdits(fixture, operations: [(first, changedCurrency), (second, changedDuration)], parent: base)
        let affectedRates: Set<SessionPricingField> = [.price(plan.id, duration: 45, people: 1), .price(plan.id, duration: 60, people: 1),
                                                       .price(alternate.id, duration: 60, people: 1)]
        for peer in [fixture.first, fixture.second] {
            let review = try #require(try peer.store.reviewSessionPricingConflict())
            #expect(Set(review.fields.map(\.field)) == [.currencyTerms, .taxBasisPoints])
            let field = try #require(review.fields.first { $0.field == .currencyTerms })
            #expect(field.groupedRateDimensions == [.duration(45)])
            #expect(Set(field.dependentRates) == affectedRates)
            #expect(Set(field.alternatives.map(\.id)) == [first, second])
        }

        let chooser = keepCAD ? fixture.first : fixture.second
        let recipient = keepCAD ? fixture.second : fixture.first
        let selected = keepCAD ? second : first
        let resolution = try chooser.store.resolveSessionPricingConflict(keeping: selected, expectedHeads: [first, second],
            for: fixture.binding, field: .currencyTerms)
        let choice = try #require(resolution.revisionID)
        let rates = keepCAD ? cadRates : usdRates
        let durations = keepCAD ? editedDurations : originalDurations
        let currency: BillingCurrency = keepCAD ? .canadianDollar : dollar
        let plans = [SessionPricing.Plan(id: plan.id, name: name, prices: rates), alternate]
        let expected = SessionPricing(durations: durations, maximumPeople: 3, plans: plans, defaultPlanID: alternate.id, currency: currency)
        #expect(resolution.settings == expected)
        let pending = try await fixture.pending(chooser)
        #expect(pending.map(\.operation.id) == [choice])
        let proof = try PracticeSessionPricingChoiceSync.decode(try #require(pending.first))
        #expect(proof.heads == [first, second] && proof.selection == .init(field: .currencyTerms, source: selected))
        #expect(proof.settings == expected)
        let local = try fixture.restoreLocal(from: chooser.store)
        #expect(try local.prepareBackupExport().summary.pending == 1)
        let review = try #require(try local.reviewSessionPricingConflict())
        #expect(review.fields.map(\.field) == [.taxBasisPoints])
        #expect(try await fixture.upload(chooser) == pending)
        try await fixture.fetch([choice, choice], on: recipient)
        #expect(try recipient.store.reviewSessionPricingConflict() == review)
        try await fixture.checkCaughtUp()

        let recovered = try await fixture.restore(from: local)
        let tax = try recovered.second.store.resolveSessionPricingConflict(keeping: selected, expectedHeads: [choice],
            for: recovered.binding, field: .taxBasisPoints)
        let taxID = try #require(tax.revisionID)
        let expectedTax = keepCAD ? 700 : 400
        let expectedResolved = SessionPricing(durations: durations, maximumPeople: 3, plans: plans,
            defaultPlanID: alternate.id, taxBasisPoints: expectedTax, currency: currency)
        #expect(tax.settings == expectedResolved)
        #expect(try await recovered.upload(recovered.second).map(\.operation.id) == [taxID])
        try await recovered.fetch([taxID], on: recovered.first)
        let further = SessionPricing(durations: durations, maximumPeople: 3, plans: plans,
            defaultPlanID: alternate.id, taxBasisPoints: expectedTax, taxIncludedInPrice: false, currency: currency)
        let furtherID = try recovered.first.store.saveSessionPricing(further, expectedRevisionID: taxID)
        let sent = try await recovered.upload(recovered.first)
        #expect(sent.map(\.operation.id) == [furtherID])
        let next = try PracticeSessionPricingSync.decode(try #require(sent.first))
        #expect(next.predecessors == [taxID] && PracticeSessionPricingSync.pricingRevision(next.ledger.entry)?.settings == further)
        try await recovered.fetch([furtherID], on: recovered.second)
        #expect(try recovered.second.store.sessionPricing().settings == further)
        #expect(try recovered.second.store.reviewSessionPricingConflict() == nil)
        try await recovered.checkCaughtUp()
    }

    enum CurrencyPlanChange: CaseIterable, Sendable { case add, remove, addMultiple, removeMultiple, bothAdd }

    @Test(arguments: CurrencyPlanChange.allCases, [false, true])
    func currencyChoiceKeepsOnlyItsAuthoredPlanMembership(change: CurrencyPlanChange, keepCAD: Bool) async throws {
        let removePlan = change == .remove || change == .removeMultiple
        let multiple = change == .addMultiple || change == .removeMultiple || change == .bothAdd
        let other = SessionPricing.Plan(name: "Seasonal Example", prices: [.init(duration: 60, people: 1, cents: 6_700)])
        let secondOther = SessionPricing.Plan(name: "Alternate Example", prices: [.init(duration: 60, people: 1, cents: 6_800)])
        let free = SessionPricing.Plan(name: "Unpriced Example", prices: [])
        let changedPlans = multiple && change != .bothAdd ? [other, secondOther] : [other]
        let usdAdded = change == .bothAdd ? [SessionPricing.Plan(name: "Dollar Example", prices: [
            .init(duration: 60, people: 1, cents: 6_100)
        ])] : []
        let scopedPlans = changedPlans + usdAdded
        let unpricedPlans = multiple ? [free] : []
        let fixture = try await DevelopmentProfileCloudFixture(additionalPlans: (removePlan ? changedPlans : []) + unpricedPlans)
        let plan = fixture.originalPlan
        let base = try #require(try fixture.first.store.sessionPricing().revisionID)
        let dollar = try #require(BillingCurrency(code: "USD"))
        let renamed = "Updated Example"
        let usdRate = SessionPricing.Price(duration: 60, people: 1, cents: 5_300)
        let originalRate = try #require(plan.prices.first)
        let cadRate = removePlan ? SessionPricing.Price(duration: 60, people: 1, cents: 5_200) : originalRate
        let usdChangedPlans = changedPlans.enumerated().map { index, changed in
            SessionPricing.Plan(id: changed.id, name: changed.name,
                prices: [.init(duration: 60, people: 1, cents: 6_300 + index * 100)])
        }
        let usdPlans = [SessionPricing.Plan(id: plan.id, name: renamed, prices: [usdRate])]
            + (removePlan ? usdChangedPlans : []) + usdAdded + unpricedPlans
        let cadPlans = [SessionPricing.Plan(id: plan.id, name: plan.name, prices: [cadRate])] + (removePlan ? [] : changedPlans)
        let changedCurrency = SessionPricing(durations: [60], plans: usdPlans, defaultPlanID: plan.id,
            taxBasisPoints: 400, currency: dollar)
        let changedMembership = SessionPricing(durations: [60], plans: cadPlans,
            defaultPlanID: removePlan ? plan.id : other.id, taxBasisPoints: 700)
        let first = try fixture.first.store.saveSessionPricing(changedCurrency, expectedRevisionID: base)
        let second = try fixture.second.store.saveSessionPricing(changedMembership, expectedRevisionID: base)
        try await exchangePricingEdits(fixture, operations: [(first, changedCurrency), (second, changedMembership)], parent: base)
        let affectedRates = Set(([plan] + scopedPlans).map { SessionPricingField.price($0.id, duration: 60, people: 1) })
        for peer in [fixture.first, fixture.second] {
            let review = try #require(try peer.store.reviewSessionPricingConflict())
            #expect(Set(review.fields.map(\.field)) == [.currencyTerms, .taxBasisPoints])
            let currency = try #require(review.fields.first { $0.field == .currencyTerms })
            #expect(Set(currency.alternatives.map(\.id)) == [first, second])
            #expect(Set(currency.dependentRates) == affectedRates)
            #expect(Set(currency.currencyPlanMemberships) == Set(scopedPlans.map(\.id)))
            #expect(currency.includesDefaultPlan == !removePlan)
        }

        let chooser = keepCAD ? fixture.first : fixture.second
        let recipient = keepCAD ? fixture.second : fixture.first
        let selected = keepCAD ? second : first
        let selectedSettings = keepCAD ? changedMembership : changedCurrency
        let selectedPlans = [SessionPricing.Plan(id: plan.id, name: renamed, prices: keepCAD ? [cadRate] : [usdRate])]
            + selectedSettings.plans.filter { candidate in scopedPlans.contains { $0.id == candidate.id } }
        func expected(tax: Int = 0, taxIncluded: Bool = true) -> SessionPricing {
            .init(durations: [60], plans: selectedPlans, defaultPlanID: selectedSettings.defaultPlanID,
                  taxBasisPoints: tax, taxIncludedInPrice: taxIncluded, currency: selectedSettings.currency)
        }
        let result = try chooser.store.resolveSessionPricingConflict(keeping: selected, expectedHeads: [first, second],
            for: fixture.binding, field: .currencyTerms)
        let choice = try #require(result.revisionID)
        #expect(result.settings == expected())
        let pending = try await fixture.pending(chooser)
        #expect(pending.map(\.operation.id) == [choice])
        let proof = try PracticeSessionPricingChoiceSync.decode(try #require(pending.first))
        #expect(proof.heads == [first, second] && proof.selection == .init(field: .currencyTerms, source: selected))
        #expect(proof.settings == expected())
        let local = try fixture.restoreLocal(from: chooser.store)
        #expect(try local.prepareBackupExport().summary.pending == 1)
        let remaining = try #require(try local.reviewSessionPricingConflict())
        #expect(remaining.fields.map(\.field) == [.taxBasisPoints])
        #expect(Set(remaining.fields.flatMap(\.alternatives).map(\.id)) == [first, second])
        #expect(try await fixture.upload(chooser) == pending)
        try await fixture.fetch([choice, choice], on: recipient)
        #expect(try recipient.store.reviewSessionPricingConflict() == remaining)
        try await fixture.checkCaughtUp()

        let recovered = try await fixture.restore(from: local)
        let taxSource = keepCAD ? first : second
        let tax = keepCAD ? 400 : 700
        let taxed = try recovered.second.store.resolveSessionPricingConflict(keeping: taxSource, expectedHeads: [choice],
            for: recovered.binding, field: .taxBasisPoints)
        let taxedID = try #require(taxed.revisionID)
        #expect(taxed.settings == expected(tax: tax))
        #expect(try await recovered.upload(recovered.second).map(\.operation.id) == [taxedID])
        try await recovered.fetch([taxedID], on: recovered.first)
        let editSettings = expected(tax: tax, taxIncluded: false)
        let edit = try recovered.first.store.saveSessionPricing(editSettings, expectedRevisionID: taxedID)
        let sent = try await recovered.upload(recovered.first)
        #expect(sent.map(\.operation.id) == [edit])
        let wire = try PracticeSessionPricingSync.decode(try #require(sent.first))
        #expect(wire.predecessors == [taxedID] && PracticeSessionPricingSync.pricingRevision(wire.ledger.entry)?.settings == editSettings)
        try await recovered.fetch([edit], on: recovered.second)
        for peer in [recovered.first, recovered.second] {
            #expect(try peer.store.sessionPricing().settings == editSettings)
            #expect(try peer.store.reviewSessionPricingConflict() == nil)
        }
        try await recovered.checkCaughtUp()
    }

    @Test(arguments: [false, true])
    func deletingAPricedPlanLeavesAnIndependentCurrencyChange(keepPlan: Bool) async throws {
        let removed = SessionPricing.Plan(name: "Seasonal Example", prices: [.init(duration: 60, people: 1, cents: 6_700)])
        let fixture = try await DevelopmentProfileCloudFixture(additionalPlans: [removed])
        let plan = fixture.originalPlan
        let base = try #require(try fixture.first.store.sessionPricing().revisionID)
        let usd = try #require(BillingCurrency(code: "USD"))
        let renamed = SessionPricing.Plan(id: plan.id, name: "Updated Example", prices: plan.prices)
        func settings(keepingPlan: Bool, tax: Int = 0) -> SessionPricing {
            .init(durations: [60], plans: [renamed] + (keepingPlan ? [removed] : []), defaultPlanID: plan.id,
                  taxBasisPoints: tax, currency: usd)
        }
        let dollarSettings = settings(keepingPlan: true)
        let removalSettings = SessionPricing(durations: [60], plans: [plan], defaultPlanID: plan.id)
        let retained = try fixture.first.store.saveSessionPricing(dollarSettings, expectedRevisionID: base)
        let removal = try fixture.second.store.saveSessionPricing(removalSettings, expectedRevisionID: base)
        try await exchangePricingEdits(fixture, operations: [(retained, dollarSettings), (removal, removalSettings)], parent: base)
        let field = SessionPricingField.plan(removed.id)
        for peer in [fixture.first, fixture.second] {
            let review = try #require(try peer.store.reviewSessionPricingConflict())
            #expect(review.fields.map(\.field) == [field])
            #expect(Set(review.fields.flatMap(\.alternatives).map(\.id)) == [retained, removal])
        }
        let chooser = keepPlan ? fixture.second : fixture.first
        let recipient = keepPlan ? fixture.first : fixture.second
        let selected = keepPlan ? retained : removal
        let result = try chooser.store.resolveSessionPricingConflict(keeping: selected, expectedHeads: [retained, removal],
            for: fixture.binding, field: field)
        let id = try #require(result.revisionID)
        #expect(result.settings == settings(keepingPlan: keepPlan))
        let pending = try await fixture.pending(chooser)
        #expect(pending.map(\.operation.id) == [id])
        let proof = try PracticeSessionPricingChoiceSync.decode(try #require(pending.first))
        #expect(proof.heads == [retained, removal] && proof.selection == .init(field: field, source: selected))
        #expect(proof.settings == settings(keepingPlan: keepPlan))
        let backup = try fixture.restoreLocal(from: chooser.store)
        #expect(try backup.prepareBackupExport().summary.pending == 1)
        #expect(try backup.sessionPricing().settings == result.settings)
        #expect(try backup.reviewSessionPricingConflict() == nil)
        #expect(try await fixture.upload(chooser) == pending)
        try await fixture.fetch([id, id], on: recipient)
        #expect(try recipient.store.sessionPricing().settings == result.settings)
        #expect(try recipient.store.reviewSessionPricingConflict() == nil)
        try await fixture.checkCaughtUp()

        let recovered = try await fixture.restore(from: backup)
        let further = settings(keepingPlan: keepPlan, tax: 300)
        let edit = try recovered.second.store.saveSessionPricing(further, expectedRevisionID: id)
        let sent = try await recovered.upload(recovered.second)
        #expect(sent.map(\.operation.id) == [edit])
        let wire = try PracticeSessionPricingSync.decode(try #require(sent.first))
        #expect(wire.predecessors == [id] && PracticeSessionPricingSync.pricingRevision(wire.ledger.entry)?.settings == further)
        try await recovered.fetch([edit], on: recovered.first)
        #expect(try recovered.first.store.sessionPricing().settings == further)
        try await recovered.checkCaughtUp()
    }

    @Test(arguments: [false, true])
    func deletingAPricedDurationLeavesAnIndependentCurrencyChange(keepDuration: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let plan = fixture.originalPlan
        let short = SessionPricing.Price(duration: 45, people: 1, cents: 4_000)
        let long = try #require(plan.prices.first)
        let usd = try #require(BillingCurrency(code: "USD"))
        func settings(_ includesShort: Bool, in currency: BillingCurrency = .canadianDollar, tax: Int = 0) -> SessionPricing {
            let prices = includesShort ? [short, long] : [long]
            return .init(durations: includesShort ? [45, 60] : [60], plans: [.init(id: plan.id, name: plan.name, prices: prices)],
                         defaultPlanID: plan.id, taxBasisPoints: tax, currency: currency)
        }
        let base = try fixture.first.store.saveSessionPricing(settings(true), expectedRevisionID: fixture.first.store.sessionPricing().revisionID)
        #expect(try await fixture.upload(fixture.first).map(\.operation.id) == [base])
        try await fixture.fetch([base], on: fixture.second)
        let changed = settings(true, in: usd)
        let removed = settings(false)
        let first = try fixture.first.store.saveSessionPricing(changed, expectedRevisionID: base)
        let second = try fixture.second.store.saveSessionPricing(removed, expectedRevisionID: base)
        try await exchangePricingEdits(fixture, operations: [(first, changed), (second, removed)], parent: base)
        for peer in [fixture.first, fixture.second] {
            #expect(try peer.store.reviewSessionPricingConflict()?.fields.map(\.field) == [.duration(45)])
        }
        let chooser = keepDuration ? fixture.second : fixture.first
        let recipient = keepDuration ? fixture.first : fixture.second
        let selected = keepDuration ? first : second
        let choice = try chooser.store.resolveSessionPricingConflict(keeping: selected, expectedHeads: [first, second],
            for: fixture.binding, field: .duration(45))
        let id = try #require(choice.revisionID)
        let expected = settings(keepDuration, in: usd)
        #expect(choice.settings == expected)
        let pending = try await fixture.pending(chooser)
        #expect(pending.map(\.operation.id) == [id])
        let proof = try PracticeSessionPricingChoiceSync.decode(try #require(pending.first))
        #expect(proof.heads == [first, second] && proof.selection == .init(field: .duration(45), source: selected))
        #expect(proof.settings == expected)
        let recovered = try await fixture.restore(from: chooser.store)
        #expect(try await fixture.upload(chooser) == pending)
        try await fixture.fetch([id, id], on: recipient)
        #expect(try recipient.store.sessionPricing().settings == expected)
        let further = settings(keepDuration, in: usd, tax: 500)
        let furtherID = try recovered.first.store.saveSessionPricing(further, expectedRevisionID: id)
        #expect(try await recovered.upload(recovered.first).map(\.operation.id) == [furtherID])
        try await recovered.fetch([furtherID], on: recovered.second)
        #expect(try recovered.second.store.sessionPricing().settings == further)
        try await recovered.checkCaughtUp()
        try await fixture.checkCaughtUp()
    }

    @Test(arguments: [false, true])
    func choosingOtherPeersPricingFieldKeepsIndependentValuesAndTheRemainingDispute(chooseOnSecondPeer: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let planID = fixture.originalPlan.id
        let field = SessionPricingField.price(planID, duration: 60, people: 1)
        let discounts = [SessionPricing.DiscountBand(maximumSessions: nil, basisPoints: 400)]
        let left = pricing(planID, price: 6_300, name: "Renamed plan", tax: 500)
        let right = pricing(planID, price: 6_800, name: fixture.originalPlan.name, tax: 750, discounts: discounts)
        let initial = try fixture.first.store.sessionPricing().revisionID
        let first = try fixture.first.store.saveSessionPricing(left, expectedRevisionID: initial)
        let second = try fixture.second.store.saveSessionPricing(right, expectedRevisionID: initial)
        #expect(try await fixture.upload(fixture.first).map(\.operation.id) == [first])
        #expect(try await fixture.upload(fixture.second).map(\.operation.id) == [second])
        try await fixture.fetch([first, second], on: fixture.first)
        try await fixture.fetch([second, first], on: fixture.second)
        let authoredOn = chooseOnSecondPeer ? fixture.second : fixture.first
        let other = chooseOnSecondPeer ? fixture.first : fixture.second
        let selected = chooseOnSecondPeer ? first : second
        let selectedAmount = chooseOnSecondPeer ? 6_300 : 6_800
        let selectedTax = chooseOnSecondPeer ? 500 : 750

        for peer in [fixture.first, fixture.second] {
            let review = try #require(try peer.store.reviewSessionPricingConflict())
            #expect(review.fields.map(\.field) == [field, .taxBasisPoints])
            #expect(review.observedHeads == [first, second])
            #expect(review.fields.allSatisfy { Set($0.alternatives.map(\.id)) == [first, second] })
        }
        let amount = try authoredOn.store.resolveSessionPricingConflict(keeping: selected, expectedHeads: [first, second],
                                                                       for: fixture.binding, field: field)
        let amountID = try #require(amount.revisionID)
        #expect(amount.settings == pricing(planID, price: selectedAmount, name: "Renamed plan", tax: 0, discounts: discounts))
        #expect(throws: AttendanceError.billingTermsNeedReview) { try authoredOn.store.sessionPricing() }
        let partial = try #require(try authoredOn.store.reviewSessionPricingConflict())
        #expect(partial.observedHeads == [amountID] && partial.fields.map(\.field) == [.taxBasisPoints])
        #expect(throws: SessionPricingError.settingsChanged) {
            try authoredOn.store.resolveSessionPricingConflict(keeping: selected, expectedHeads: [first, second],
                                                             for: fixture.binding, field: .taxBasisPoints)
        }
        let receivedBackup = try fixture.restoreLocal(from: authoredOn.store)
        #expect(try receivedBackup.prepareBackupExport().summary.pending == 1)
        #expect(try receivedBackup.reviewSessionPricingConflict() == partial)
        let recovered = try await fixture.restore(from: authoredOn.store)

        // The next field can be saved while the earlier choice still waits for its exact acknowledgement.
        let tax = try authoredOn.store.resolveSessionPricingConflict(keeping: selected, expectedHeads: [amountID],
                                                                    for: fixture.binding, field: .taxBasisPoints)
        let taxID = try #require(tax.revisionID)
        let outgoingAmount = try await fixture.upload(authoredOn)
        #expect(outgoingAmount.map(\.operation.id) == [amountID])
        let amountProof = try PracticeSessionPricingChoiceSync.decode(try #require(outgoingAmount.first))
        #expect(amountProof.selection == .init(field: field, source: selected))
        let outgoingTax = try await fixture.upload(authoredOn)
        #expect(outgoingTax.map(\.operation.id) == [taxID])
        let taxProof = try PracticeSessionPricingChoiceSync.decode(try #require(outgoingTax.first))
        #expect(taxProof.heads == [amountID] && taxProof.selection == .init(field: .taxBasisPoints, source: selected))
        try await fixture.fetch([taxID, amountID, amountID], on: other)
        let expected = pricing(planID, price: selectedAmount, name: "Renamed plan", tax: selectedTax, discounts: discounts)
        for peer in [fixture.first, fixture.second] {
            #expect(try peer.store.reviewSessionPricingConflict() == nil)
            #expect(try peer.store.sessionPricing().settings == expected)
            #expect(try peer.store.prepareBackupExport().summary.pending == 0)
        }

        for peer in [recovered.first, recovered.second] {
            #expect(try peer.store.reviewSessionPricingConflict() == partial)
        }
        let restoredChoice = try recovered.second.store.resolveSessionPricingConflict(keeping: selected, expectedHeads: [amountID],
            for: recovered.binding, field: .taxBasisPoints)
        let restoredID = try #require(restoredChoice.revisionID)
        #expect(try await recovered.upload(recovered.second).map(\.operation.id) == [restoredID])
        try await recovered.fetch([restoredID], on: recovered.first)
        #expect(try recovered.first.store.sessionPricing().settings == expected)
        let further = pricing(planID, price: selectedAmount, name: "Renamed plan", tax: 900, discounts: discounts)
        let revision = try recovered.first.store.saveSessionPricing(further, expectedRevisionID: restoredID)
        #expect(try await recovered.upload(recovered.first).map(\.operation.id) == [revision])
        try await recovered.fetch([revision, revision], on: recovered.second)
        #expect(try recovered.second.store.sessionPricing().settings == further)
        try await fixture.checkCaughtUp()
        try await recovered.checkCaughtUp()
    }

    @Test(arguments: [false, true])
    func concurrentPricingFieldChoicesKeepEqualValuesOrReopenOneField(matching: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let id = fixture.originalPlan.id
        let name = fixture.originalPlan.name
        let field = SessionPricingField.price(id, duration: 60, people: 1)
        let discount = [SessionPricing.DiscountBand(maximumSessions: nil, basisPoints: 300)]
        let base = try fixture.first.store.sessionPricing().revisionID
        let left = try fixture.first.store.saveSessionPricing(pricing(id, price: 6_300, name: name, tax: 600), expectedRevisionID: base)
        let right = try fixture.second.store.saveSessionPricing(pricing(id, price: 6_800, name: name, tax: 0, discounts: discount),
                                                                expectedRevisionID: base)
        #expect(try await fixture.upload(fixture.first).map(\.operation.id) == [left])
        #expect(try await fixture.upload(fixture.second).map(\.operation.id) == [right])
        try await fixture.fetch([left], on: fixture.second)
        try await fixture.fetch([right], on: fixture.first)
        let heads: Set<UUID> = [left, right]
        let choiceOnFirst = try fixture.first.store.resolveSessionPricingConflict(keeping: matching ? left : right,
            expectedHeads: heads, for: fixture.binding, field: field)
        let choiceOnSecond = try fixture.second.store.resolveSessionPricingConflict(keeping: left,
            expectedHeads: heads, for: fixture.binding, field: field)
        let firstID = try #require(choiceOnFirst.revisionID)
        let secondID = try #require(choiceOnSecond.revisionID)
        #expect(try await fixture.upload(fixture.first).map(\.operation.id) == [firstID])
        #expect(try await fixture.upload(fixture.second).map(\.operation.id) == [secondID])
        try await fixture.fetch([secondID], on: fixture.first)
        try await fixture.fetch([firstID], on: fixture.second)
        let expected = pricing(id, price: 6_300, name: name, tax: 600, discounts: discount)
        if matching {
            for peer in [fixture.first, fixture.second] {
                #expect(try peer.store.reviewSessionPricingConflict() == nil)
                #expect(try peer.store.sessionPricing().settings == expected)
            }
        } else {
            let restored = try await fixture.restore(from: fixture.first.store)
            for system in [fixture, restored] {
                for peer in [system.first, system.second] {
                    let review = try #require(try peer.store.reviewSessionPricingConflict())
                    #expect(review.fields.map(\.field) == [field])
                    #expect(review.observedHeads == [firstID, secondID])
                    #expect(Set(review.fields.flatMap(\.alternatives).map(\.id)) == [firstID, secondID])
                }
                let choice = try system.first.store.resolveSessionPricingConflict(keeping: secondID,
                    expectedHeads: [firstID, secondID], for: system.binding, field: field)
                let resolution = try #require(choice.revisionID)
                #expect(try await system.upload(system.first).map(\.operation.id) == [resolution])
                try await system.fetch([resolution], on: system.second)
                #expect(try system.second.store.sessionPricing().settings == expected)
                #expect(try system.second.store.reviewSessionPricingConflict() == nil)
                try await system.checkCaughtUp()
            }
        }
        try await fixture.checkCaughtUp()
    }

    @Test(arguments: [false, true])
    func choosingAPlanRemovalOrEditKeepsAnotherPlansRate(keepEditedPlan: Bool) async throws {
        let extra = SessionPricing.Plan(name: "Extra fake plan", prices: [.init(duration: 60, people: 1, cents: 7_000)])
        let fixture = try await DevelopmentProfileCloudFixture(additionalPlans: [extra])
        let plan = fixture.originalPlan
        let changed = SessionPricing.Plan(id: plan.id, name: plan.name, prices: [.init(duration: 60, people: 1, cents: 5_500)])
        let renamed = SessionPricing.Plan(id: extra.id, name: "Renamed extra plan", prices: extra.prices)
        let first = SessionPricing(durations: [60], plans: [changed], defaultPlanID: plan.id)
        let second = SessionPricing(durations: [60], plans: [plan, renamed], defaultPlanID: plan.id, taxBasisPoints: 500)
        let base = try fixture.first.store.sessionPricing().revisionID
        let left = try fixture.first.store.saveSessionPricing(first, expectedRevisionID: base)
        let right = try fixture.second.store.saveSessionPricing(second, expectedRevisionID: base)
        #expect(try await fixture.upload(fixture.first).map(\.operation.id) == [left])
        #expect(try await fixture.upload(fixture.second).map(\.operation.id) == [right])
        try await fixture.fetch([left], on: fixture.second)
        try await fixture.fetch([right], on: fixture.first)
        let restored = try await fixture.restore(from: fixture.second.store)
        let field = SessionPricingField.plan(extra.id)
        for system in [fixture, restored] {
            for peer in [system.first, system.second] {
                let review = try #require(try peer.store.reviewSessionPricingConflict())
                #expect(review.fields.map(\.field) == [field])
                #expect(Set(review.fields.flatMap(\.alternatives).map(\.id)) == [left, right])
            }
            let authors = keepEditedPlan ? (system.first, system.second) : (system.second, system.first)
            let decision = try authors.0.store.resolveSessionPricingConflict(keeping: keepEditedPlan ? right : left,
                expectedHeads: [left, right], for: system.binding, field: field)
            let resolution = try #require(decision.revisionID)
            #expect(try await system.upload(authors.0).map(\.operation.id) == [resolution])
            try await system.fetch([resolution], on: authors.1)
            let settings = SessionPricing(durations: [60], plans: keepEditedPlan ? [changed, renamed] : [changed],
                                          defaultPlanID: plan.id, taxBasisPoints: 500)
            #expect(try authors.1.store.sessionPricing().settings == settings)
            #expect(try authors.1.store.reviewSessionPricingConflict() == nil)
            try await system.checkCaughtUp()
        }
    }

    @Test(arguments: [false, true])
    func choosingRemovalOrDefaultAssignmentKeepsOtherPlansAndTaxReview(keepAsDefault: Bool) async throws {
        let selectable = SessionPricing.Plan(name: "Selectable Example", prices: [.init(duration: 60, people: 1, cents: 6_000)])
        let independent = SessionPricing.Plan(name: "Independent Example", prices: [.init(duration: 60, people: 1, cents: 7_000)])
        let added = SessionPricing.Plan(name: "Added Example", prices: [.init(duration: 60, people: 1, cents: 9_000)])
        let fixture = try await DevelopmentProfileCloudFixture(additionalPlans: [selectable, independent])
        let original = fixture.originalPlan
        let renamed = SessionPricing.Plan(id: original.id, name: "Renamed Example", prices: original.prices)
        let repriced = SessionPricing.Plan(id: independent.id, name: independent.name,
                                           prices: [.init(duration: 60, people: 1, cents: 8_000)])
        let base = try #require(try fixture.first.store.sessionPricing().revisionID)
        let removed = SessionPricing(durations: [60], plans: [renamed, independent, added],
                                     defaultPlanID: original.id, taxBasisPoints: 400)
        let selected = SessionPricing(durations: [60], plans: [original, selectable, repriced],
                                      defaultPlanID: selectable.id, taxBasisPoints: 700)
        let left = try fixture.first.store.saveSessionPricing(removed, expectedRevisionID: base)
        let right = try fixture.second.store.saveSessionPricing(selected, expectedRevisionID: base)
        let removals = try await fixture.upload(fixture.first)
        let assignments = try await fixture.upload(fixture.second)
        #expect(removals.map(\.operation.id) == [left])
        #expect(assignments.map(\.operation.id) == [right])
        for (entries, authored) in [(removals, removed), (assignments, selected)] {
            let revision = try PracticeSessionPricingSync.decode(try #require(entries.first))
            #expect(revision.predecessors == [base])
            #expect(PracticeSessionPricingSync.pricingRevision(revision.ledger.entry)?.settings == authored)
        }
        try await fixture.fetch([left], on: fixture.second)
        try await fixture.fetch([right], on: fixture.first)

        let field = SessionPricingField.plan(selectable.id)
        for peer in [fixture.first, fixture.second] {
            let review = try #require(try peer.store.reviewSessionPricingConflict())
            #expect(Set(review.fields.map(\.field)) == [field, .taxBasisPoints])
            let plan = try #require(review.fields.first { $0.field == field })
            #expect(plan.includesDefaultPlan)
            #expect(Set(plan.alternatives.map(\.id)) == [left, right])
            #expect(review.fields.first { $0.field == .taxBasisPoints }?.includesDefaultPlan == false)
        }

        let chooser = keepAsDefault ? fixture.first : fixture.second
        let receiver = keepAsDefault ? fixture.second : fixture.first
        let selectedID = keepAsDefault ? right : left
        let choice = try chooser.store.resolveSessionPricingConflict(keeping: selectedID,
            expectedHeads: [left, right], for: fixture.binding, field: field)
        let choiceID = try #require(choice.revisionID)
        let keptPlans = keepAsDefault ? [renamed, selectable, repriced, added] : [renamed, repriced, added]
        let keptDefault = keepAsDefault ? selectable.id : original.id
        let expected = SessionPricing(durations: [60], plans: keptPlans, defaultPlanID: keptDefault)
        #expect(choice.settings == expected)

        let pending = try await fixture.pending(chooser)
        #expect(pending.map(\.operation.id) == [choiceID])
        let proof = try PracticeSessionPricingChoiceSync.decode(try #require(pending.first))
        #expect(proof.heads == [left, right])
        #expect(proof.selection == .init(field: field, source: selectedID))
        #expect(proof.settings == expected)
        let partial = try #require(try chooser.store.reviewSessionPricingConflict())
        #expect(partial.fields.map(\.field) == [.taxBasisPoints])
        let local = try fixture.restoreLocal(from: chooser.store)
        #expect(try local.prepareBackupExport().summary.pending == 1)
        #expect(try local.reviewSessionPricingConflict() == partial)
        #expect(try await fixture.upload(chooser) == pending)
        try await fixture.fetch([choiceID, choiceID], on: receiver)
        #expect(try receiver.store.reviewSessionPricingConflict() == partial)
        try await fixture.checkCaughtUp()

        let recovered = try await fixture.restore(from: local)
        let tax = try recovered.second.store.resolveSessionPricingConflict(keeping: selectedID,
            expectedHeads: [choiceID], for: recovered.binding, field: .taxBasisPoints)
        let taxID = try #require(tax.revisionID)
        let resolved = SessionPricing(durations: [60], plans: keptPlans, defaultPlanID: keptDefault,
                                      taxBasisPoints: keepAsDefault ? 700 : 400)
        #expect(tax.settings == resolved)
        #expect(try await recovered.upload(recovered.second).map(\.operation.id) == [taxID])
        try await recovered.fetch([taxID], on: recovered.first)
        let later = SessionPricing(durations: [60], plans: keptPlans, defaultPlanID: keptDefault, taxBasisPoints: 900)
        let nextID = try recovered.first.store.saveSessionPricing(later, expectedRevisionID: taxID)
        let further = try await recovered.upload(recovered.first)
        #expect(further.map(\.operation.id) == [nextID])
        let next = try PracticeSessionPricingSync.decode(try #require(further.first))
        #expect(next.predecessors == [taxID])
        #expect(PracticeSessionPricingSync.pricingRevision(next.ledger.entry)?.settings == later)
        try await recovered.fetch([nextID], on: recovered.second)
        #expect(try recovered.second.store.sessionPricing().settings == later)
        #expect(try recovered.second.store.reviewSessionPricingConflict() == nil)
        try await recovered.checkCaughtUp()
    }

    @Test func distinctPlanAdditionsMergeWithAnIndependentRemovalAndRateEdit() async throws {
        let removable = SessionPricing.Plan(name: "Removable Example", prices: [.init(duration: 60, people: 1, cents: 6_000)])
        let retained = SessionPricing.Plan(name: "Retained Example", prices: [.init(duration: 60, people: 1, cents: 7_000)])
        let firstPlan = SessionPricing.Plan(name: "First Addition", prices: [.init(duration: 60, people: 1, cents: 8_000)])
        let secondPlan = SessionPricing.Plan(name: "Second Addition", prices: [.init(duration: 60, people: 1, cents: 9_000)])
        let fixture = try await DevelopmentProfileCloudFixture(additionalPlans: [removable, retained])
        let original = fixture.originalPlan
        let changed = SessionPricing.Plan(id: retained.id, name: retained.name, prices: [.init(duration: 60, people: 1, cents: 7_500)])
        let base = try #require(try fixture.first.store.sessionPricing().revisionID)
        let first = SessionPricing(durations: [60], plans: [original, retained, firstPlan], defaultPlanID: original.id)
        let second = SessionPricing(durations: [60], plans: [original, removable, changed, secondPlan], defaultPlanID: original.id)
        let left = try fixture.first.store.saveSessionPricing(first, expectedRevisionID: base)
        let right = try fixture.second.store.saveSessionPricing(second, expectedRevisionID: base)
        let pending = try await fixture.pending(fixture.first)
        #expect(pending.map(\.operation.id) == [left])
        let leftOperation = try PracticeSessionPricingSync.decode(try #require(pending.first))
        #expect(PracticeSessionPricingSync.pricingRevision(leftOperation.ledger.entry)?.settings == first)
        #expect(leftOperation.predecessors == [base])
        let local = try fixture.restoreLocal(from: fixture.first.store)
        #expect(try local.prepareBackupExport().summary.pending == 1)
        #expect(try local.sessionPricing().settings == first)
        #expect(try await fixture.upload(fixture.first) == pending)
        let rightEntries = try await fixture.upload(fixture.second)
        #expect(rightEntries.map(\.operation.id) == [right])
        let rightOperation = try PracticeSessionPricingSync.decode(try #require(rightEntries.first))
        #expect(PracticeSessionPricingSync.pricingRevision(rightOperation.ledger.entry)?.settings == second)
        #expect(rightOperation.predecessors == [base])
        try await fixture.fetch([right], on: fixture.first)
        try await fixture.fetch([left], on: fixture.second)
        let combined = try fixture.second.store.sessionPricing()
        #expect(try fixture.first.store.sessionPricing().settings == combined.settings)
        #expect(combined.settings.defaultPlanID == original.id)
        #expect(Dictionary(uniqueKeysWithValues: combined.settings.plans.map { ($0.id, $0) }) ==
                [original.id: original, retained.id: changed, firstPlan.id: firstPlan, secondPlan.id: secondPlan])
        #expect(try fixture.second.store.reviewSessionPricingConflict() == nil)
        try await fixture.checkCaughtUp()

        let recovered = try await fixture.restore(from: fixture.second.store)
        #expect(try recovered.second.store.sessionPricing().settings == combined.settings)
        let final = SessionPricing(durations: [60], plans: combined.settings.plans, defaultPlanID: secondPlan.id)
        let edit = try recovered.second.store.saveSessionPricing(final, expectedRevisionID: combined.revisionID)
        let sent = try await recovered.upload(recovered.second)
        #expect(sent.map(\.operation.id) == [edit])
        let next = try PracticeSessionPricingSync.decode(try #require(sent.first))
        #expect(next.predecessors == [left, right])
        #expect(PracticeSessionPricingSync.pricingRevision(next.ledger.entry)?.settings == final)
        try await recovered.fetch([edit], on: recovered.first)
        #expect(try recovered.first.store.sessionPricing().settings == final)
        try await recovered.checkCaughtUp()
    }

    enum RemovedPriceDimensions: CaseIterable, Sendable {
        case duration, maximumPeople, both
    }

    enum RateChoice: CaseIterable, Sendable { case keepChanged, removeChanged, keepNew, removeNew }

    @Test(arguments: RemovedPriceDimensions.allCases, RateChoice.allCases)
    func choosingARemovedDimensionOrItsEditedRateKeepsIndependentPricing(removedDimensions: RemovedPriceDimensions,
                                                                         choice: RateChoice) async throws {
        let keepRate = choice == .keepChanged || choice == .keepNew
        let newRate = choice == .keepNew || choice == .removeNew
        let removeDuration = removedDimensions != .maximumPeople
        let reduceCapacity = removedDimensions != .duration
        let other = SessionPricing.Plan(name: "Independent Example", prices: [.init(duration: 60, people: 1, cents: 6_700)])
        let fixture = try await DevelopmentProfileCloudFixture(additionalPlans: [other], maximumPeople: 2)
        let original = fixture.originalPlan
        let short = SessionPricing.Price(duration: 45, people: 1, cents: 4_000)
        let solo = SessionPricing.Price(duration: 60, people: 1, cents: 5_000)
        let pair = SessionPricing.Price(duration: 60, people: 2, cents: 7_500)
        let otherShortPair = SessionPricing.Price(duration: 45, people: 2, cents: 6_900)
        let baselineRates = [short, solo, pair].filter {
            !newRate || !(removedDimensions == .duration && $0 == short || removedDimensions == .maximumPeople && $0 == pair)
        }
        let originalPlan = SessionPricing.Plan(id: original.id, name: original.name, prices: baselineRates)
        let otherPairs = newRate && removedDimensions == .both ? [] : [otherShortPair]
        let otherPlan = SessionPricing.Plan(id: other.id, name: other.name, prices: otherPairs + other.prices)
        let baseline = SessionPricing(durations: [45, 60], maximumPeople: 2, plans: [originalPlan, otherPlan], defaultPlanID: original.id)
        let base = try fixture.first.store.saveSessionPricing(baseline, expectedRevisionID: fixture.first.store.sessionPricing().revisionID)
        #expect(try await fixture.upload(fixture.first).map(\.operation.id) == [base])
        try await fixture.fetch([base], on: fixture.second)

        let renamed = "Renamed Example"
        let independentSolo = SessionPricing.Price(duration: 60, people: 1, cents: 5_300)
        let otherSolo = SessionPricing.Price(duration: 60, people: 1, cents: 7_100)
        let editedShort = removedDimensions == .duration ? SessionPricing.Price(duration: 45, people: 1, cents: 4_500) : short
        let editedPair = removedDimensions == .maximumPeople ? SessionPricing.Price(duration: 60, people: 2, cents: 7_800) : pair
        let editedOtherPair = removedDimensions == .both ? SessionPricing.Price(duration: 45, people: 2, cents: 7_200) : otherShortPair
        let removedDurations = removeDuration ? [60] : [45, 60]
        let reducedCapacity = reduceCapacity ? 1 : 2
        let removedPrices = [short, solo, pair].filter { removedDurations.contains($0.duration) && $0.people <= reducedCapacity }
        let removed = SessionPricing(durations: removedDurations, maximumPeople: reducedCapacity, plans: [
            .init(id: original.id, name: renamed, prices: removedPrices),
            .init(id: other.id, name: other.name, prices: [otherSolo]),
        ], defaultPlanID: original.id, taxBasisPoints: 400)
        let kept = SessionPricing(durations: [45, 60], maximumPeople: 2, plans: [
            .init(id: original.id, name: original.name, prices: [editedShort, independentSolo, editedPair]),
            .init(id: other.id, name: other.name, prices: [editedOtherPair] + other.prices),
        ], defaultPlanID: original.id, taxBasisPoints: 700)
        let left = try fixture.first.store.saveSessionPricing(removed, expectedRevisionID: base)
        let right = try fixture.second.store.saveSessionPricing(kept, expectedRevisionID: base)
        let first = try await fixture.upload(fixture.first)
        let second = try await fixture.upload(fixture.second)
        #expect(first.map(\.operation.id) == [left])
        #expect(second.map(\.operation.id) == [right])
        for (entries, authored) in [(first, removed), (second, kept)] {
            let revision = try PracticeSessionPricingSync.decode(try #require(entries.first))
            #expect(revision.predecessors == [base])
            #expect(PracticeSessionPricingSync.pricingRevision(revision.ledger.entry)?.settings == authored)
        }
        try await fixture.fetch([right], on: fixture.first)
        try await fixture.fetch([left], on: fixture.second)

        let dimension: SessionPricingField = switch removedDimensions {
        case .duration: .duration(45)
        case .maximumPeople: .maximumPeople
        case .both: .rateDimensions
        }
        var dependentRates: Set<SessionPricingField> = [.price(other.id, duration: 45, people: 2)]
        if removeDuration { dependentRates.insert(.price(original.id, duration: 45, people: 1)) }
        if reduceCapacity { dependentRates.insert(.price(original.id, duration: 60, people: 2)) }
        let grouped: Set<SessionPricingField> = removedDimensions == .both ? [.duration(45), .maximumPeople] : []
        for peer in [fixture.first, fixture.second] {
            let review = try #require(try peer.store.reviewSessionPricingConflict())
            #expect(Set(review.fields.map(\.field)) == [dimension, .taxBasisPoints])
            let field = try #require(review.fields.first { $0.field == dimension })
            #expect(Set(field.dependentRates) == dependentRates)
            #expect(Set(field.groupedRateDimensions) == grouped)
            #expect(Set(field.alternatives.map(\.id)) == [left, right])
        }

        let chooser = keepRate ? fixture.first : fixture.second
        let receiver = keepRate ? fixture.second : fixture.first
        let selected = keepRate ? right : left
        let chosen = try chooser.store.resolveSessionPricingConflict(keeping: selected,
            expectedHeads: [left, right], for: fixture.binding, field: dimension)
        let choiceID = try #require(chosen.revisionID)
        let retainedPrices = keepRate ? [editedShort, independentSolo, editedPair]
            : removedPrices.map { $0 == solo ? independentSolo : $0 }
        let retainedPlans = [SessionPricing.Plan(id: original.id, name: renamed, prices: retainedPrices),
            .init(id: other.id, name: other.name, prices: keepRate ? [editedOtherPair, otherSolo] : [otherSolo])]
        let durations = keepRate ? [45, 60] : removedDurations
        let capacity = keepRate ? 2 : reducedCapacity
        let expected = SessionPricing(durations: durations, maximumPeople: capacity, plans: retainedPlans, defaultPlanID: original.id)
        #expect(chosen.settings == expected)
        let pending = try await fixture.pending(chooser)
        #expect(pending.map(\.operation.id) == [choiceID])
        let proof = try PracticeSessionPricingChoiceSync.decode(try #require(pending.first))
        #expect(proof.heads == [left, right])
        #expect(proof.selection == .init(field: dimension, source: selected))
        #expect(proof.settings == expected)
        let remaining = try #require(try chooser.store.reviewSessionPricingConflict())
        #expect(remaining.fields.map(\.field) == [.taxBasisPoints])
        let local = try fixture.restoreLocal(from: chooser.store)
        #expect(try local.prepareBackupExport().summary.pending == 1)
        #expect(try local.reviewSessionPricingConflict() == remaining)
        #expect(try await fixture.upload(chooser) == pending)
        try await fixture.fetch([choiceID, choiceID], on: receiver)
        #expect(try receiver.store.reviewSessionPricingConflict() == remaining)
        try await fixture.checkCaughtUp()

        let recovered = try await fixture.restore(from: local)
        let tax = try recovered.second.store.resolveSessionPricingConflict(keeping: selected,
            expectedHeads: [choiceID], for: recovered.binding, field: .taxBasisPoints)
        let taxID = try #require(tax.revisionID)
        let selectedTax = keepRate ? 700 : 400
        let resolved = SessionPricing(durations: durations, maximumPeople: capacity, plans: retainedPlans,
                                      defaultPlanID: original.id, taxBasisPoints: selectedTax)
        #expect(tax.settings == resolved)
        #expect(try await recovered.upload(recovered.second).map(\.operation.id) == [taxID])
        try await recovered.fetch([taxID], on: recovered.first)
        let updatedRates = retainedPrices.map {
            $0 == independentSolo ? SessionPricing.Price(duration: 60, people: 1, cents: 5_600) : $0
        }
        let later = SessionPricing(durations: durations, maximumPeople: capacity,
            plans: [.init(id: original.id, name: renamed, prices: updatedRates), retainedPlans[1]],
            defaultPlanID: original.id, taxBasisPoints: selectedTax)
        let nextID = try recovered.first.store.saveSessionPricing(later, expectedRevisionID: taxID)
        let sent = try await recovered.upload(recovered.first)
        #expect(sent.map(\.operation.id) == [nextID])
        let next = try PracticeSessionPricingSync.decode(try #require(sent.first))
        #expect(next.predecessors == [taxID])
        #expect(PracticeSessionPricingSync.pricingRevision(next.ledger.entry)?.settings == later)
        try await recovered.fetch([nextID], on: recovered.second)
        #expect(try recovered.second.store.sessionPricing().settings == later)
        #expect(try recovered.second.store.reviewSessionPricingConflict() == nil)
        try await recovered.checkCaughtUp()
    }

    @Test(arguments: [false, true], [false, true])
    func overlappingPricingDimensionsStayTogetherAndDisjointLengthsStaySeparate(linked: Bool, keepFirst: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture(maximumPeople: 2)
        let plan = fixture.originalPlan
        let short = SessionPricing.Price(duration: 45, people: linked ? 2 : 1, cents: 4_000)
        let solo = SessionPricing.Price(duration: 60, people: 1, cents: 5_000)
        let long = SessionPricing.Price(duration: 75, people: linked ? 2 : 1, cents: 6_000)
        let updatedShort = SessionPricing.Price(duration: 45, people: linked ? 3 : 1, cents: 4_400)
        let updatedLong = SessionPricing.Price(duration: 75, people: linked ? 3 : 1, cents: 6_500)
        let renamed = "Updated Example"
        func settings(_ durations: [Int], maximum: Int, rates: [SessionPricing.Price], name: String, tax: Int = 0,
                      taxIncluded: Bool = true) -> SessionPricing {
            .init(durations: durations, maximumPeople: maximum, plans: [.init(id: plan.id, name: name, prices: rates)],
                  defaultPlanID: plan.id, taxBasisPoints: tax, taxIncludedInPrice: taxIncluded)
        }
        let original = settings([45, 60, 75], maximum: 2, rates: [short, solo, long], name: plan.name)
        let base = try fixture.first.store.saveSessionPricing(original, expectedRevisionID: fixture.first.store.sessionPricing().revisionID)
        #expect(try await fixture.upload(fixture.first).map(\.operation.id) == [base])
        try await fixture.fetch([base], on: fixture.second)
        let removal = settings([60], maximum: linked ? 1 : 2, rates: [solo], name: renamed, tax: 400)
        let editedRates = linked ? [short, updatedShort, solo, long, updatedLong] : [updatedShort, solo, updatedLong]
        let keep = settings([45, 60, 75], maximum: linked ? 3 : 2, rates: editedRates, name: plan.name, tax: 700)
        let removed = try fixture.first.store.saveSessionPricing(removal, expectedRevisionID: base)
        let edited = try fixture.second.store.saveSessionPricing(keep, expectedRevisionID: base)
        try await exchangePricingEdits(fixture, operations: [(removed, removal), (edited, keep)], parent: base)

        let firstField: SessionPricingField = linked ? .rateDimensions : .duration(45)
        let remainingFields: Set<SessionPricingField> = linked ? [.taxBasisPoints] : [.duration(75), .taxBasisPoints]
        for peer in [fixture.first, fixture.second] {
            let review = try #require(try peer.store.reviewSessionPricingConflict())
            #expect(Set(review.fields.map(\.field)) == remainingFields.union([firstField]))
            let field = try #require(review.fields.first { $0.field == firstField })
            let grouped: Set<SessionPricingField> = linked ? [.duration(45), .duration(75), .maximumPeople] : []
            let rates = linked ? [short, updatedShort, long, updatedLong] : [updatedShort]
            #expect(Set(field.groupedRateDimensions) == grouped)
            #expect(Set(field.dependentRates) == Set(rates.map { .price(plan.id, duration: $0.duration, people: $0.people) }))
            #expect(Set(field.alternatives.map(\.id)) == [removed, edited])
        }
        let chooser = keepFirst ? fixture.first : fixture.second
        let recipient = keepFirst ? fixture.second : fixture.first
        let selected = keepFirst ? edited : removed
        let saved = try chooser.store.resolveSessionPricingConflict(keeping: selected, expectedHeads: [removed, edited],
            for: fixture.binding, field: firstField)
        var head = try #require(saved.revisionID)
        #expect(saved.settings.plans.first?.name == renamed)
        #expect(saved.settings.durations.contains(45) == keepFirst)
        if linked {
            #expect(saved.settings == settings(keepFirst ? [45, 60, 75] : [60], maximum: keepFirst ? 3 : 1,
                                              rates: keepFirst ? editedRates : [solo], name: renamed))
        }
        let pending = try await fixture.pending(chooser)
        #expect(pending.map(\.operation.id) == [head])
        let proof = try PracticeSessionPricingChoiceSync.decode(try #require(pending.first))
        #expect(proof.heads == [removed, edited] && proof.selection == .init(field: firstField, source: selected))
        #expect(proof.settings == saved.settings)
        let local = try fixture.restoreLocal(from: chooser.store)
        #expect(try local.prepareBackupExport().summary.pending == 1)
        let remaining = try #require(try local.reviewSessionPricingConflict())
        #expect(Set(remaining.fields.map(\.field)) == remainingFields)
        #expect(try await fixture.upload(chooser) == pending)
        try await fixture.fetch([head, head], on: recipient)
        #expect(try recipient.store.reviewSessionPricingConflict() == remaining)
        try await fixture.checkCaughtUp()

        let recovered = try await fixture.restore(from: local)
        if !linked {
            let otherSource = keepFirst ? removed : edited
            let second = try recovered.second.store.resolveSessionPricingConflict(keeping: otherSource, expectedHeads: [head],
                for: recovered.binding, field: .duration(75))
            head = try #require(second.revisionID)
            let totals = settings(keepFirst ? [45, 60] : [60, 75], maximum: 2,
                rates: keepFirst ? [updatedShort, solo] : [solo, updatedLong], name: renamed)
            #expect(second.settings == totals)
            #expect(try await recovered.upload(recovered.second).map(\.operation.id) == [head])
            try await recovered.fetch([head], on: recovered.first)
        }
        let taxed = try recovered.first.store.resolveSessionPricingConflict(keeping: removed, expectedHeads: [head],
            for: recovered.binding, field: .taxBasisPoints)
        head = try #require(taxed.revisionID)
        #expect(taxed.settings.taxBasisPoints == 400)
        #expect(try await recovered.upload(recovered.first).map(\.operation.id) == [head])
        try await recovered.fetch([head], on: recovered.second)
        let planRates = try #require(taxed.settings.plans.first?.prices)
        let further = settings(taxed.settings.durations, maximum: taxed.settings.maximumPeople, rates: planRates,
                              name: renamed, tax: 400, taxIncluded: false)
        let edit = try recovered.second.store.saveSessionPricing(further, expectedRevisionID: head)
        let sent = try await recovered.upload(recovered.second)
        #expect(sent.map(\.operation.id) == [edit])
        let wire = try PracticeSessionPricingSync.decode(try #require(sent.first))
        #expect(wire.predecessors == [head] && PracticeSessionPricingSync.pricingRevision(wire.ledger.entry)?.settings == further)
        try await recovered.fetch([edit], on: recovered.first)
        #expect(try recovered.first.store.sessionPricing().settings == further)
        #expect(try recovered.first.store.reviewSessionPricingConflict() == nil)
        try await recovered.checkCaughtUp()
    }

    @Test(arguments: [false, true])
    func compatibleHeadcountAlternativesKeepTheSoloRateDisputeSeparate(chooseLargerLimit: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let plan = fixture.originalPlan
        let base = try #require(try fixture.first.store.sessionPricing().revisionID)
        let renamed = "Updated Example"
        func settings(capacity: Int, rate: Int, name: String, tax: Int = 0) -> SessionPricing {
            .init(durations: [60], maximumPeople: capacity, plans: [
                .init(id: plan.id, name: name, prices: [.init(duration: 60, people: 1, cents: rate)])
            ], defaultPlanID: plan.id, taxBasisPoints: tax)
        }
        let smaller = settings(capacity: 2, rate: 5_400, name: renamed)
        let larger = settings(capacity: 3, rate: 5_500, name: plan.name)
        let first = try fixture.first.store.saveSessionPricing(smaller, expectedRevisionID: base)
        let second = try fixture.second.store.saveSessionPricing(larger, expectedRevisionID: base)
        try await exchangePricingEdits(fixture, operations: [(first, smaller), (second, larger)], parent: base)
        let rate = SessionPricingField.price(plan.id, duration: 60, people: 1)
        for peer in [fixture.first, fixture.second] {
            let review = try #require(try peer.store.reviewSessionPricingConflict())
            #expect(Set(review.fields.map(\.field)) == [.maximumPeople, rate])
            #expect(review.fields.allSatisfy { Set($0.alternatives.map(\.id)) == [first, second] })
        }
        let chooser = chooseLargerLimit ? fixture.first : fixture.second
        let receiver = chooseLargerLimit ? fixture.second : fixture.first
        let selected = chooseLargerLimit ? second : first
        let chosenLimit = chooseLargerLimit ? 3 : 2
        let choice = try chooser.store.resolveSessionPricingConflict(keeping: selected, expectedHeads: [first, second],
            for: fixture.binding, field: .maximumPeople)
        let choiceID = try #require(choice.revisionID)
        #expect(choice.settings.maximumPeople == chosenLimit && choice.settings.plans.first?.name == renamed)
        let pending = try await fixture.pending(chooser)
        #expect(pending.map(\.operation.id) == [choiceID])
        let proof = try PracticeSessionPricingChoiceSync.decode(try #require(pending.first))
        #expect(proof.heads == [first, second] && proof.selection == .init(field: .maximumPeople, source: selected))
        #expect(proof.settings == choice.settings)
        let backup = try fixture.restoreLocal(from: chooser.store)
        #expect(try backup.prepareBackupExport().summary.pending == 1)
        let remaining = try #require(try backup.reviewSessionPricingConflict())
        #expect(remaining.fields.map(\.field) == [rate])
        #expect(try await fixture.upload(chooser) == pending)
        try await fixture.fetch([choiceID, choiceID], on: receiver)
        #expect(try receiver.store.reviewSessionPricingConflict() == remaining)
        try await fixture.checkCaughtUp()

        let recovered = try await fixture.restore(from: backup)
        let rateSource = chooseLargerLimit ? first : second
        let chosenRate = chooseLargerLimit ? 5_400 : 5_500
        let result = try recovered.second.store.resolveSessionPricingConflict(keeping: rateSource, expectedHeads: [choiceID],
            for: recovered.binding, field: rate)
        let resultID = try #require(result.revisionID)
        #expect(result.settings == settings(capacity: chosenLimit, rate: chosenRate, name: renamed))
        #expect(try await recovered.upload(recovered.second).map(\.operation.id) == [resultID])
        try await recovered.fetch([resultID], on: recovered.first)
        let further = settings(capacity: chosenLimit, rate: chosenRate, name: renamed, tax: 300)
        let next = try recovered.first.store.saveSessionPricing(further, expectedRevisionID: resultID)
        #expect(try await recovered.upload(recovered.first).map(\.operation.id) == [next])
        try await recovered.fetch([next], on: recovered.second)
        #expect(try recovered.second.store.sessionPricing().settings == further)
        #expect(try recovered.second.store.reviewSessionPricingConflict() == nil)
        try await recovered.checkCaughtUp()
    }

    @Test func keepingLinkedPriceDimensionsPreservesALaterUnobservedRateAddition() async throws {
        let fixture = try await DevelopmentProfileCloudFixture(maximumPeople: 2)
        let plan = fixture.originalPlan
        let originalSolo = SessionPricing.Price(duration: 60, people: 1, cents: 5_000)
        let changedSolo = SessionPricing.Price(duration: 60, people: 1, cents: 5_300)
        let originalShortPair = SessionPricing.Price(duration: 45, people: 2, cents: 6_500)
        let changedShortPair = SessionPricing.Price(duration: 45, people: 2, cents: 7_000)
        let newShortSolo = SessionPricing.Price(duration: 45, people: 1, cents: 4_000)
        func settings(_ prices: [SessionPricing.Price], tax: Int = 0) -> SessionPricing {
            .init(durations: [45, 60], maximumPeople: 2,
                  plans: [.init(id: plan.id, name: plan.name, prices: prices)], defaultPlanID: plan.id, taxBasisPoints: tax)
        }
        let base = try fixture.first.store.saveSessionPricing(settings([originalShortPair, originalSolo]),
            expectedRevisionID: fixture.first.store.sessionPricing().revisionID)
        #expect(try await fixture.upload(fixture.first).map(\.operation.id) == [base])
        try await fixture.fetch([base], on: fixture.second)
        let removed = SessionPricing(durations: [60], maximumPeople: 1,
            plans: [.init(id: plan.id, name: plan.name, prices: [changedSolo])], defaultPlanID: plan.id)
        let first = try fixture.first.store.saveSessionPricing(removed, expectedRevisionID: base)
        let second = try fixture.second.store.saveSessionPricing(settings([changedShortPair, originalSolo]), expectedRevisionID: base)
        #expect(try await fixture.upload(fixture.first).map(\.operation.id) == [first])
        #expect(try await fixture.upload(fixture.second).map(\.operation.id) == [second])
        try await fixture.fetch([second], on: fixture.first)

        let lateSettings = settings([newShortSolo, changedShortPair, originalSolo])
        let late = try fixture.second.store.saveSessionPricing(lateSettings, expectedRevisionID: second)
        let lateEntries = try await fixture.upload(fixture.second)
        #expect(lateEntries.map(\.operation.id) == [late])
        let wire = try PracticeSessionPricingSync.decode(try #require(lateEntries.first))
        #expect(wire.predecessors == [second])
        #expect(PracticeSessionPricingSync.pricingRevision(wire.ledger.entry)?.settings == lateSettings)
        let choice = try fixture.first.store.resolveSessionPricingConflict(keeping: second, expectedHeads: [first, second],
            for: fixture.binding, field: .rateDimensions)
        let choiceID = try #require(choice.revisionID)
        #expect(choice.settings == settings([changedShortPair, changedSolo]))
        let sent = try await fixture.upload(fixture.first)
        #expect(sent.map(\.operation.id) == [choiceID])
        let proof = try PracticeSessionPricingChoiceSync.decode(try #require(sent.first))
        #expect(proof.heads == [first, second] && proof.selection == .init(field: .rateDimensions, source: second))
        try await fixture.fetch([choiceID, first], on: fixture.second)
        try await fixture.fetch([late, late], on: fixture.first)
        let prices = [newShortSolo, changedShortPair, changedSolo]
        for peer in [fixture.first, fixture.second] {
            #expect(try peer.store.reviewSessionPricingConflict() == nil)
            #expect(try peer.store.sessionPricing().settings == settings(prices))
        }
        let recovered = try await fixture.restore(from: fixture.first.store)
        let further = settings(prices, tax: 550)
        let id = try recovered.second.store.saveSessionPricing(further, expectedRevisionID: recovered.second.store.sessionPricing().revisionID)
        let outbound = try await recovered.upload(recovered.second)
        #expect(outbound.map(\.operation.id) == [id])
        #expect(try PracticeSessionPricingSync.decode(try #require(outbound.first)).predecessors == [choiceID, late])
        try await recovered.fetch([id], on: recovered.first)
        #expect(try recovered.first.store.sessionPricing().settings == further)
        try await fixture.checkCaughtUp()
        try await recovered.checkCaughtUp()
    }

    private func pricing(_ id: UUID, price: Int, name: String, tax: Int,
                         discounts: [SessionPricing.DiscountBand] = [.init(maximumSessions: nil, basisPoints: 0)]) -> SessionPricing {
        let plan = SessionPricing.Plan(id: id, name: name, prices: [.init(duration: 60, people: 1, cents: price)])
        return SessionPricing(durations: [60], plans: [plan], defaultPlanID: id, discounts: discounts, taxBasisPoints: tax)
    }

    @Test(arguments: [false, true])
    func independentDiscountBandEditsMergeAndRecover(moveThresholds: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let plan = fixture.originalPlan
        let original = pricing(plan.id, price: 5_000, name: plan.name, tax: 0, discounts: discountBands(5, 100, 10, 700))
        let base = try fixture.first.store.saveSessionPricing(original, expectedRevisionID: fixture.first.store.sessionPricing().revisionID)
        #expect(try await fixture.upload(fixture.first).map(\.operation.id) == [base])
        try await fixture.fetch([base], on: fixture.second)
        let renamed = "Updated example pricing"
        let leftBands = moveThresholds ? discountBands(6, 100, 10, 700) : discountBands(5, 200, 10, 700)
        let rightBands = moveThresholds ? discountBands(5, 100, 12, 700) : discountBands(5, 100, 10, 900)
        let left = pricing(plan.id, price: 5_000, name: renamed, tax: 0, discounts: leftBands)
        let right = pricing(plan.id, price: 5_000, name: plan.name, tax: 500, discounts: rightBands)
        let first = try fixture.first.store.saveSessionPricing(left, expectedRevisionID: base)
        let second = try fixture.second.store.saveSessionPricing(right, expectedRevisionID: base)
        try await exchangePricingEdits(fixture, operations: [(first, left), (second, right)], parent: base)
        let combined = moveThresholds ? discountBands(6, 100, 12, 700) : discountBands(5, 200, 10, 900)
        let expected = pricing(plan.id, price: 5_000, name: renamed, tax: 500, discounts: combined)
        for peer in [fixture.first, fixture.second] {
            #expect(try peer.store.reviewSessionPricingConflict() == nil)
            #expect(try peer.store.sessionPricing().settings == expected)
        }
        let pendingSettings = pricing(plan.id, price: 5_100, name: renamed, tax: 500, discounts: combined)
        let observed = try fixture.first.store.sessionPricing().revisionID
        let pendingID = try fixture.first.store.saveSessionPricing(pendingSettings, expectedRevisionID: observed)
        let pending = try await fixture.pending(fixture.first)
        #expect(pending.map(\.operation.id) == [pendingID])
        let proof = try PracticeSessionPricingSync.decode(try #require(pending.first))
        #expect(proof.predecessors == [first, second])
        #expect(PracticeSessionPricingSync.pricingRevision(proof.ledger.entry)?.settings == pendingSettings)
        let saved = try fixture.restoreLocal(from: fixture.first.store)
        #expect(try saved.prepareBackupExport().summary.pending == 1)
        #expect(try saved.sessionPricing().settings == pendingSettings)
        let recovered = try await fixture.restore(from: saved)
        #expect(try await fixture.upload(fixture.first) == pending)
        try await fixture.fetch([pendingID, pendingID], on: fixture.second)
        try await checkFurtherDiscountEdit(on: recovered, before: pendingID, current: pendingSettings)
        try await fixture.checkCaughtUp()
    }

    @Test(arguments: [false, true])
    func choosingTheOtherDiscountThresholdOrRateKeepsIndependentTerms(keepRate: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let plan = fixture.originalPlan
        let original = pricing(plan.id, price: 5_000, name: plan.name, tax: 0, discounts: discountBands(5, 100, 10, 700))
        let base = try fixture.first.store.saveSessionPricing(original, expectedRevisionID: fixture.first.store.sessionPricing().revisionID)
        #expect(try await fixture.upload(fixture.first).map(\.operation.id) == [base])
        try await fixture.fetch([base], on: fixture.second)
        let renamed = "Updated example pricing"
        let moved = pricing(plan.id, price: 5_000, name: renamed, tax: 400, discounts: discountBands(6, 100, 10, 800))
        let edited = pricing(plan.id, price: 5_500, name: plan.name, tax: 700, discounts: discountBands(5, 300, 10, 700, final: 1_800))
        let first = try fixture.first.store.saveSessionPricing(moved, expectedRevisionID: base)
        let second = try fixture.second.store.saveSessionPricing(edited, expectedRevisionID: base)
        try await exchangePricingEdits(fixture, operations: [(first, moved), (second, edited)], parent: base)
        let band: SessionPricingField = .discount(5)
        for peer in [fixture.first, fixture.second] {
            let review = try #require(try peer.store.reviewSessionPricingConflict())
            #expect(Set(review.fields.map(\.field)) == [band, .taxBasisPoints])
            let field = try #require(review.fields.first { $0.field == band })
            #expect(field.replacementDiscountThreshold == 6 && Set(field.alternatives.map(\.id)) == [first, second])
        }
        let author = keepRate ? fixture.first : fixture.second
        let recipient = keepRate ? fixture.second : fixture.first
        let selected = keepRate ? second : first
        let choice = try author.store.resolveSessionPricingConflict(keeping: selected, expectedHeads: [first, second],
            for: fixture.binding, field: band)
        let choiceID = try #require(choice.revisionID)
        let expectedBands = discountBands(keepRate ? 5 : 6, keepRate ? 300 : 100, 10, 800, final: 1_800)
        let expected = pricing(plan.id, price: 5_500, name: renamed, tax: 0, discounts: expectedBands)
        #expect(choice.settings == expected)
        let pending = try await fixture.pending(author)
        #expect(pending.map(\.operation.id) == [choiceID])
        let proof = try PracticeSessionPricingChoiceSync.decode(try #require(pending.first))
        #expect(proof.heads == [first, second] && proof.selection == .init(field: band, source: selected))
        #expect(proof.settings == expected)
        let recoveredCopy = try fixture.restoreLocal(from: author.store)
        #expect(try recoveredCopy.prepareBackupExport().summary.pending == 1)
        let remaining = try #require(try recoveredCopy.reviewSessionPricingConflict())
        #expect(remaining.fields.map(\.field) == [.taxBasisPoints])
        #expect(try await fixture.upload(author) == pending)
        try await fixture.fetch([choiceID, choiceID], on: recipient)
        #expect(try recipient.store.reviewSessionPricingConflict() == remaining)
        try await fixture.checkCaughtUp()

        let recovered = try await fixture.restore(from: recoveredCopy)
        let tax = try recovered.second.store.resolveSessionPricingConflict(keeping: selected, expectedHeads: [choiceID],
            for: recovered.binding, field: .taxBasisPoints)
        let taxID = try #require(tax.revisionID)
        #expect(tax.settings == pricing(plan.id, price: 5_500, name: renamed, tax: keepRate ? 700 : 400, discounts: expectedBands))
        #expect(try await recovered.upload(recovered.second).map(\.operation.id) == [taxID])
        try await recovered.fetch([taxID], on: recovered.first)
        try await checkFurtherDiscountEdit(on: recovered, before: taxID, current: tax.settings)
    }

    @Test(arguments: [false, true])
    func crossingDiscountThresholdMovesKeepOneCoherentTable(sameDestination: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let plan = fixture.originalPlan
        let original = pricing(plan.id, price: 5_000, name: plan.name, tax: 0, discounts: discountBands(5, 100, 10, 700))
        let base = try fixture.first.store.saveSessionPricing(original, expectedRevisionID: fixture.first.store.sessionPricing().revisionID)
        #expect(try await fixture.upload(fixture.first).map(\.operation.id) == [base])
        try await fixture.fetch([base], on: fixture.second)
        let renamed = "Updated example pricing"
        let left = pricing(plan.id, price: 5_000, name: renamed, tax: 0,
                           discounts: discountBands(sameDestination ? 7 : 9, 100, 10, 700, final: sameDestination ? 1_800 : 1_500))
        let right = pricing(plan.id, price: 5_000, name: plan.name, tax: 400,
                            discounts: discountBands(5, 100, 7, 700, final: sameDestination ? 1_500 : 1_800))
        let first = try fixture.first.store.saveSessionPricing(left, expectedRevisionID: base)
        let second = try fixture.second.store.saveSessionPricing(right, expectedRevisionID: base)
        try await exchangePricingEdits(fixture, operations: [(first, left), (second, right)], parent: base)
        let author = sameDestination ? fixture.first : fixture.second
        let recipient = sameDestination ? fixture.second : fixture.first
        let kept = sameDestination ? second : first
        let selected = sameDestination ? right : left
        for peer in [fixture.first, fixture.second] {
            let review = try #require(try peer.store.reviewSessionPricingConflict())
            #expect(review.fields.map(\.field) == [.discountTerms])
            #expect(Set(review.fields.flatMap { $0.alternatives.map(\.id) }) == [first, second])
            #expect(review.fields.first?.affectedDiscountThresholds == (sameDestination ? [5, 7, 10] : [5, 7, 9, 10]))
        }
        let choice = try author.store.resolveSessionPricingConflict(keeping: kept, expectedHeads: [first, second],
            for: fixture.binding, field: .discountTerms)
        let id = try #require(choice.revisionID)
        let retainedBands = Array(selected.discounts.dropLast()) + [.init(maximumSessions: nil, basisPoints: 1_800)]
        let expected = pricing(plan.id, price: 5_000, name: renamed, tax: 400, discounts: retainedBands)
        #expect(choice.settings == expected)
        let pending = try await fixture.pending(author)
        #expect(pending.map(\.operation.id) == [id])
        let proof = try PracticeSessionPricingChoiceSync.decode(try #require(pending.first))
        #expect(proof.heads == [first, second] && proof.selection == .init(field: .discountTerms, source: kept))
        #expect(proof.settings == expected)
        let backup = try fixture.restoreLocal(from: author.store)
        #expect(try backup.prepareBackupExport().summary.pending == 1)
        let recovered = try await fixture.restore(from: backup)
        #expect(try await fixture.upload(author) == pending)
        try await fixture.fetch([id], on: recipient)
        #expect(try recipient.store.sessionPricing().settings == expected)
        try await checkFurtherDiscountEdit(on: recovered, before: id, current: expected)
        try await fixture.checkCaughtUp()
    }

    @Test(arguments: [false, true])
    func additionsToSeparateDiscountBandsMergeAfterRestore(reverseAuthors: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let plan = fixture.originalPlan
        let original = discountBands(5, 100, 10, 700)
        let baseline = pricing(plan.id, price: 5_000, name: plan.name, tax: 0, discounts: original)
        let base = try fixture.first.store.saveSessionPricing(baseline, expectedRevisionID: fixture.first.store.sessionPricing().revisionID)
        #expect(try await fixture.upload(fixture.first).map(\.operation.id) == [base])
        try await fixture.fetch([base], on: fixture.second)
        let earlyBand = SessionPricing.DiscountBand(maximumSessions: 3, basisPoints: 50)
        let laterBand = SessionPricing.DiscountBand(maximumSessions: 7, basisPoints: 400)
        let finalBand = SessionPricing.DiscountBand(maximumSessions: nil, basisPoints: 1_800)
        let renamed = "Updated Example"
        let early = pricing(plan.id, price: 5_000, name: renamed, tax: 0,
                            discounts: [earlyBand, original[0], original[1], finalBand])
        let later = pricing(plan.id, price: 5_200, name: plan.name, tax: 400,
                            discounts: [original[0], laterBand, original[1], original[2]])
        let author = reverseAuthors ? fixture.second : fixture.first
        let other = reverseAuthors ? fixture.first : fixture.second
        let addedEarly = try author.store.saveSessionPricing(early, expectedRevisionID: base)
        let addedLate = try other.store.saveSessionPricing(later, expectedRevisionID: base)
        let pending = try await fixture.pending(author)
        #expect(pending.map(\.operation.id) == [addedEarly])
        let pendingBackup = try fixture.restoreLocal(from: author.store)
        #expect(try pendingBackup.prepareBackupExport().summary.pending == 1)
        #expect(try pendingBackup.sessionPricing().settings == early)
        let authored = [(addedEarly, early), (addedLate, later)]
        try await exchangePricingEdits(fixture, operations: reverseAuthors ? Array(authored.reversed()) : authored, parent: base)
        let merged = pricing(plan.id, price: 5_200, name: renamed, tax: 400,
                             discounts: [earlyBand, original[0], laterBand, original[1], finalBand])
        for peer in [fixture.first, fixture.second] {
            let settings = try peer.store.sessionPricing().settings
            #expect(settings == merged)
            #expect((0...12).map { settings.discountBasisPoints(for: $0) } ==
                [50, 50, 50, 50, 100, 100, 400, 400, 700, 700, 700, 1_800, 1_800])
            #expect(try peer.store.reviewSessionPricingConflict() == nil)
        }
        try await fixture.checkCaughtUp()
        let recovered = try await fixture.restore(from: fixture.first.store)
        let next = pricing(plan.id, price: 5_400, name: renamed, tax: 400, discounts: merged.discounts)
        let observed = try recovered.second.store.sessionPricing().revisionID
        let saved = try recovered.second.store.saveSessionPricing(next, expectedRevisionID: observed)
        let sent = try await recovered.upload(recovered.second)
        #expect(sent.map(\.operation.id) == [saved])
        let wire = try PracticeSessionPricingSync.decode(try #require(sent.first))
        #expect(wire.predecessors == [addedEarly, addedLate] && PracticeSessionPricingSync.pricingRevision(wire.ledger.entry)?.settings == next)
        try await recovered.fetch([saved], on: recovered.first)
        #expect(try recovered.first.store.sessionPricing().settings == next)
        try await recovered.checkCaughtUp()
    }

    @Test(arguments: [false, true], [false, true])
    func additionsToTheSameDiscountBandKeepExactChoices(sameThreshold: Bool, keepOther: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let plan = fixture.originalPlan
        let original = discountBands(5, 100, 10, 700)
        let baseline = pricing(plan.id, price: 5_000, name: plan.name, tax: 0, discounts: original)
        let base = try fixture.first.store.saveSessionPricing(baseline, expectedRevisionID: fixture.first.store.sessionPricing().revisionID)
        #expect(try await fixture.upload(fixture.first).map(\.operation.id) == [base])
        try await fixture.fetch([base], on: fixture.second)
        let changedEarly = SessionPricing.DiscountBand(maximumSessions: 5, basisPoints: 150)
        let changedLater = SessionPricing.DiscountBand(maximumSessions: 10, basisPoints: 800)
        let leftAddition = SessionPricing.DiscountBand(maximumSessions: 12, basisPoints: 1_300)
        let rightAddition = SessionPricing.DiscountBand(maximumSessions: sameThreshold ? 12 : 14, basisPoints: 1_400)
        let leftFinal = SessionPricing.DiscountBand(maximumSessions: nil, basisPoints: 1_700)
        let rightFinal = SessionPricing.DiscountBand(maximumSessions: nil, basisPoints: sameThreshold ? 1_500 : 1_600)
        let renamed = "Updated Example"
        let left = pricing(plan.id, price: 5_000, name: renamed, tax: 400, discounts: [
            changedEarly, original[1], leftAddition, leftFinal
        ])
        let right = pricing(plan.id, price: 5_250, name: plan.name, tax: 700, discounts: [
            original[0], changedLater, rightAddition, rightFinal
        ])
        let first = try fixture.first.store.saveSessionPricing(left, expectedRevisionID: base)
        let second = try fixture.second.store.saveSessionPricing(right, expectedRevisionID: base)
        try await exchangePricingEdits(fixture, operations: [(first, left), (second, right)], parent: base)

        let band: SessionPricingField = sameThreshold ? .discount(12) : .discountTerms
        for peer in [fixture.first, fixture.second] {
            let review = try #require(try peer.store.reviewSessionPricingConflict())
            #expect(Set(review.fields.map(\.field)) == [band, .taxBasisPoints])
            let field = try #require(review.fields.first { $0.field == band })
            #expect(Set(field.alternatives.map(\.id)) == [first, second])
            #expect(field.affectedDiscountThresholds == (sameThreshold ? [] : [12, 14, nil]))
        }
        let chooser = keepOther ? fixture.first : fixture.second
        let recipient = keepOther ? fixture.second : fixture.first
        let chosen = keepOther ? second : first
        let saved = try chooser.store.resolveSessionPricingConflict(keeping: chosen, expectedHeads: [first, second],
            for: fixture.binding, field: band)
        let id = try #require(saved.revisionID)
        let bands = [changedEarly, changedLater, keepOther ? rightAddition : leftAddition, keepOther && !sameThreshold ? rightFinal : leftFinal]
        let expected = pricing(plan.id, price: 5_250, name: renamed, tax: 0, discounts: bands)
        #expect(saved.settings == expected)
        let pending = try await fixture.pending(chooser)
        #expect(pending.map(\.operation.id) == [id])
        let proof = try PracticeSessionPricingChoiceSync.decode(try #require(pending.first))
        #expect(proof.heads == [first, second] && proof.selection == .init(field: band, source: chosen))
        #expect(proof.settings == expected)
        let backup = try fixture.restoreLocal(from: chooser.store)
        #expect(try backup.prepareBackupExport().summary.pending == 1)
        let remaining = try #require(try backup.reviewSessionPricingConflict())
        #expect(remaining.fields.map(\.field) == [.taxBasisPoints])
        #expect(try await fixture.upload(chooser) == pending)
        try await fixture.fetch([id, id], on: recipient)
        #expect(try recipient.store.reviewSessionPricingConflict() == remaining)
        try await fixture.checkCaughtUp()

        let recovered = try await fixture.restore(from: backup)
        let tax = try recovered.second.store.resolveSessionPricingConflict(keeping: keepOther ? first : second,
            expectedHeads: [id], for: recovered.binding, field: .taxBasisPoints)
        let taxID = try #require(tax.revisionID)
        #expect(tax.settings == pricing(plan.id, price: 5_250, name: renamed, tax: keepOther ? 400 : 700, discounts: bands))
        #expect(try await recovered.upload(recovered.second).map(\.operation.id) == [taxID])
        try await recovered.fetch([taxID], on: recovered.first)
        try await checkFurtherDiscountEdit(on: recovered, before: taxID, current: tax.settings)
    }

    @Test(arguments: [false, true])
    func laterDiscountRateEditConflictsOnlyWithTheSplitItAffects(keepSplit: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let plan = fixture.originalPlan
        let original = discountBands(5, 100, 10, 700)
        func settings(_ bands: [SessionPricing.DiscountBand]) -> SessionPricing {
            pricing(plan.id, price: 5_000, name: plan.name, tax: 0, discounts: bands)
        }
        let base = try fixture.first.store.saveSessionPricing(settings(original),
            expectedRevisionID: fixture.first.store.sessionPricing().revisionID)
        #expect(try await fixture.upload(fixture.first).map(\.operation.id) == [base])
        try await fixture.fetch([base], on: fixture.second)
        let independent = SessionPricing.DiscountBand(maximumSessions: 3, basisPoints: 50)
        let split = SessionPricing.DiscountBand(maximumSessions: 7, basisPoints: 400)
        let changed = SessionPricing.DiscountBand(maximumSessions: 10, basisPoints: 900)
        let final = SessionPricing.DiscountBand(maximumSessions: nil, basisPoints: 1_800)
        let earlySettings = settings([independent] + original)
        let splitSettings = settings([original[0], split, original[1], original[2]])
        let editedSettings = settings([independent, original[0], changed, final])
        let early = try fixture.first.store.saveSessionPricing(earlySettings, expectedRevisionID: base)
        let laterEdit = try fixture.first.store.saveSessionPricing(editedSettings, expectedRevisionID: early)
        let laterSplit = try fixture.second.store.saveSessionPricing(splitSettings, expectedRevisionID: base)
        for (author, parent, authored, id) in [
            (fixture.first, base, earlySettings, early), (fixture.first, early, editedSettings, laterEdit),
            (fixture.second, base, splitSettings, laterSplit)
        ] {
            let sent = try await fixture.upload(author)
            #expect(sent.map(\.operation.id) == [id])
            let wire = try PracticeSessionPricingSync.decode(try #require(sent.first))
            #expect(wire.predecessors == [parent] && PracticeSessionPricingSync.pricingRevision(wire.ledger.entry)?.settings == authored)
        }
        try await fixture.fetch([laterEdit, early], on: fixture.second)
        try await fixture.fetch([laterSplit], on: fixture.first)
        for peer in [fixture.first, fixture.second] {
            let review = try #require(try peer.store.reviewSessionPricingConflict())
            #expect(review.fields.map(\.field) == [.discountTerms])
            let field = try #require(review.fields.first)
            #expect(Set(field.alternatives.map(\.id)) == [laterEdit, laterSplit])
            #expect(field.affectedDiscountThresholds == [7, 10])
        }
        let chooser = keepSplit ? fixture.first : fixture.second
        let recipient = keepSplit ? fixture.second : fixture.first
        let selected = keepSplit ? laterSplit : laterEdit
        let result = try chooser.store.resolveSessionPricingConflict(keeping: selected, expectedHeads: [laterEdit, laterSplit],
            for: fixture.binding, field: .discountTerms)
        let id = try #require(result.revisionID)
        let expected = keepSplit ? settings([independent, original[0], split, original[1], final]) : editedSettings
        #expect(result.settings == expected)
        let pending = try await fixture.pending(chooser)
        #expect(pending.map(\.operation.id) == [id])
        let proof = try PracticeSessionPricingChoiceSync.decode(try #require(pending.first))
        #expect(proof.heads == [laterEdit, laterSplit] && proof.selection == .init(field: .discountTerms, source: selected))
        #expect(proof.settings == expected)
        let backup = try fixture.restoreLocal(from: chooser.store)
        #expect(try backup.prepareBackupExport().summary.pending == 1)
        #expect(try backup.sessionPricing().settings == expected)
        #expect(try await fixture.upload(chooser) == pending)
        try await fixture.fetch([id, id], on: recipient)
        #expect(try recipient.store.sessionPricing().settings == expected)
        try await fixture.checkCaughtUp()
        let recovered = try await fixture.restore(from: backup)
        try await checkFurtherDiscountEdit(on: recovered, before: id, current: expected)
    }

    @Test(arguments: [false, true])
    func separateDiscountBandRemovalsCombineExactly(reverseAuthors: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let plan = fixture.originalPlan
        let early = SessionPricing.DiscountBand(maximumSessions: 5, basisPoints: 100)
        let afterEarly = SessionPricing.DiscountBand(maximumSessions: 10, basisPoints: 700)
        let late = SessionPricing.DiscountBand(maximumSessions: 15, basisPoints: 1_000)
        let afterLate = SessionPricing.DiscountBand(maximumSessions: 20, basisPoints: 1_300)
        let last = SessionPricing.DiscountBand(maximumSessions: nil, basisPoints: 1_500)
        let updatedLast = SessionPricing.DiscountBand(maximumSessions: nil, basisPoints: 1_800)
        let original = pricing(plan.id, price: 5_000, name: plan.name, tax: 0,
                               discounts: [early, afterEarly, late, afterLate, last])
        let base = try fixture.first.store.saveSessionPricing(original, expectedRevisionID: fixture.first.store.sessionPricing().revisionID)
        #expect(try await fixture.upload(fixture.first).map(\.operation.id) == [base])
        try await fixture.fetch([base], on: fixture.second)
        let renamed = "Updated Example"
        let left = pricing(plan.id, price: 5_000, name: renamed, tax: 0,
                           discounts: [afterEarly, late, afterLate, updatedLast])
        let right = pricing(plan.id, price: 5_250, name: plan.name, tax: 400, discounts: [early, afterEarly, afterLate, last])
        let author = reverseAuthors ? fixture.second : fixture.first
        let other = reverseAuthors ? fixture.first : fixture.second
        let removedEarly = try author.store.saveSessionPricing(left, expectedRevisionID: base)
        let removedLate = try other.store.saveSessionPricing(right, expectedRevisionID: base)
        let pending = try await fixture.pending(author)
        #expect(pending.map(\.operation.id) == [removedEarly])
        let local = try fixture.restoreLocal(from: author.store)
        #expect(try local.prepareBackupExport().summary.pending == 1)
        #expect(try local.sessionPricing().settings == left)
        let authored = [(removedEarly, left), (removedLate, right)]
        try await exchangePricingEdits(fixture, operations: reverseAuthors ? Array(authored.reversed()) : authored, parent: base)
        let merged = pricing(plan.id, price: 5_250, name: renamed, tax: 400, discounts: [afterEarly, afterLate, updatedLast])
        for peer in [fixture.first, fixture.second] {
            #expect(try peer.store.reviewSessionPricingConflict() == nil)
            let settings = try peer.store.sessionPricing().settings
            #expect(settings == merged)
            #expect([5, 6, 10, 11, 15, 16, 20, 21].map { settings.discountBasisPoints(for: $0) } ==
                [700, 700, 700, 1_300, 1_300, 1_300, 1_300, 1_800])
        }
        try await fixture.checkCaughtUp()
        let recovered = try await fixture.restore(from: fixture.first.store)
        let further = pricing(plan.id, price: 5_400, name: renamed, tax: 400, discounts: merged.discounts)
        let observed = try recovered.second.store.sessionPricing().revisionID
        let id = try recovered.second.store.saveSessionPricing(further, expectedRevisionID: observed)
        let sent = try await recovered.upload(recovered.second)
        #expect(sent.map(\.operation.id) == [id])
        let wire = try PracticeSessionPricingSync.decode(try #require(sent.first))
        #expect(wire.predecessors == [removedEarly, removedLate] && PracticeSessionPricingSync.pricingRevision(wire.ledger.entry)?.settings == further)
        try await recovered.fetch([id], on: recovered.first)
        #expect(try recovered.first.store.sessionPricing().settings == further)
        try await recovered.checkCaughtUp()
    }

    @Test(arguments: [false, true])
    func adjacentDiscountBandRemovalsStayOneRangeChoice(keepEarlyRemoval: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let plan = fixture.originalPlan
        let early = SessionPricing.DiscountBand(maximumSessions: 5, basisPoints: 100)
        let middle = SessionPricing.DiscountBand(maximumSessions: 10, basisPoints: 700)
        let later = SessionPricing.DiscountBand(maximumSessions: 15, basisPoints: 1_000)
        let last = SessionPricing.DiscountBand(maximumSessions: nil, basisPoints: 1_500)
        let final = SessionPricing.DiscountBand(maximumSessions: nil, basisPoints: 1_800)
        let original = pricing(plan.id, price: 5_000, name: plan.name, tax: 0, discounts: [early, middle, later, last])
        let base = try fixture.first.store.saveSessionPricing(original, expectedRevisionID: fixture.first.store.sessionPricing().revisionID)
        #expect(try await fixture.upload(fixture.first).map(\.operation.id) == [base])
        try await fixture.fetch([base], on: fixture.second)
        let left = pricing(plan.id, price: 5_000, name: plan.name, tax: 0, discounts: [middle, later, final])
        let right = pricing(plan.id, price: 5_250, name: plan.name, tax: 400, discounts: [early, later, last])
        let first = try fixture.first.store.saveSessionPricing(left, expectedRevisionID: base)
        let second = try fixture.second.store.saveSessionPricing(right, expectedRevisionID: base)
        try await exchangePricingEdits(fixture, operations: [(first, left), (second, right)], parent: base)
        for peer in [fixture.first, fixture.second] {
            let review = try #require(try peer.store.reviewSessionPricingConflict())
            #expect(review.fields.map(\.field) == [.discountTerms])
            let field = try #require(review.fields.first)
            #expect(field.affectedDiscountThresholds == [5, 10, 15])
            #expect(Set(field.alternatives.map(\.id)) == [first, second])
        }
        let chooser = keepEarlyRemoval ? fixture.second : fixture.first
        let recipient = keepEarlyRemoval ? fixture.first : fixture.second
        let chosen = keepEarlyRemoval ? first : second
        let result = try chooser.store.resolveSessionPricingConflict(keeping: chosen, expectedHeads: [first, second],
            for: fixture.binding, field: .discountTerms)
        let id = try #require(result.revisionID)
        let preserved = pricing(plan.id, price: 5_250, name: plan.name, tax: 400,
                               discounts: [keepEarlyRemoval ? middle : early, later, final])
        #expect(result.settings == preserved)
        let pending = try await fixture.pending(chooser)
        #expect(pending.map(\.operation.id) == [id])
        let proof = try PracticeSessionPricingChoiceSync.decode(try #require(pending.first))
        #expect(proof.heads == [first, second] && proof.selection == .init(field: .discountTerms, source: chosen))
        #expect(proof.settings == preserved)
        let local = try fixture.restoreLocal(from: chooser.store)
        #expect(try local.prepareBackupExport().summary.pending == 1)
        #expect(try local.sessionPricing().settings == preserved)
        #expect(try await fixture.upload(chooser) == pending)
        try await fixture.fetch([id], on: recipient)
        #expect(try recipient.store.sessionPricing().settings == preserved)
        try await fixture.checkCaughtUp()
        let recovered = try await fixture.restore(from: local)
        try await checkFurtherDiscountEdit(on: recovered, before: id, current: preserved)
    }

    enum RemovalRateConflict: CaseIterable, Sendable { case deletedBand, extendedBand, finalBand }

    @Test(arguments: RemovalRateConflict.allCases, [false, true])
    func removingADiscountRangeKeepsBothAuthoredRateEffects(conflict: RemovalRateConflict, keepRemoval: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let plan = fixture.originalPlan
        let original = [
            SessionPricing.DiscountBand(maximumSessions: 5, basisPoints: 100),
            .init(maximumSessions: 10, basisPoints: 700),
            .init(maximumSessions: 15, basisPoints: 1_000),
            .init(maximumSessions: 20, basisPoints: 1_300),
            .init(maximumSessions: nil, basisPoints: 1_500)
        ]
        let baseline = pricing(plan.id, price: 5_000, name: plan.name, tax: 0, discounts: original)
        let base = try fixture.first.store.saveSessionPricing(baseline, expectedRevisionID: fixture.first.store.sessionPricing().revisionID)
        #expect(try await fixture.upload(fixture.first).map(\.operation.id) == [base])
        try await fixture.fetch([base], on: fixture.second)

        let affected: Set<Int?> = conflict == .finalBand ? [20, nil] : [5, 10]
        let firstIndependent = SessionPricing.DiscountBand(maximumSessions: 15, basisPoints: 1_050)
        let otherIndependent = SessionPricing.DiscountBand(maximumSessions: conflict == .finalBand ? 5 : 20, basisPoints: 1_360)
        let changedBound: Int? = switch conflict {
        case .deletedBand: 5
        case .extendedBand: 10
        case .finalBand: nil
        }
        let editedRate = SessionPricing.DiscountBand(maximumSessions: changedBound, basisPoints: 1_700)
        let removed = conflict == .finalBand
            ? [original[0], original[1], firstIndependent, .init(maximumSessions: nil, basisPoints: 1_300)]
            : [original[1], firstIndependent, original[3], original[4]]
        let kept = original.map { band in
            if band.maximumSessions == changedBound { return editedRate }
            if band.maximumSessions == otherIndependent.maximumSessions { return otherIndependent }
            return band
        }
        let renamed = "Updated Example"
        let left = pricing(plan.id, price: 5_000, name: renamed, tax: 400, discounts: removed)
        let right = pricing(plan.id, price: 5_250, name: plan.name, tax: 700, discounts: kept)
        let first = try fixture.first.store.saveSessionPricing(left, expectedRevisionID: base)
        let second = try fixture.second.store.saveSessionPricing(right, expectedRevisionID: base)
        try await exchangePricingEdits(fixture, operations: [(first, left), (second, right)], parent: base)
        for peer in [fixture.first, fixture.second] {
            let review = try #require(try peer.store.reviewSessionPricingConflict())
            #expect(Set(review.fields.map(\.field)) == [.discountTerms, .taxBasisPoints])
            let field = try #require(review.fields.first { $0.field == .discountTerms })
            #expect(field.affectedDiscountThresholds == affected)
            #expect(Set(field.alternatives.map(\.id)) == [first, second])
        }
        let chooser = keepRemoval ? fixture.second : fixture.first
        let recipient = keepRemoval ? fixture.first : fixture.second
        let selected = keepRemoval ? first : second
        let result = try chooser.store.resolveSessionPricingConflict(keeping: selected, expectedHeads: [first, second],
            for: fixture.binding, field: .discountTerms)
        let id = try #require(result.revisionID)
        let expectedBands = (keepRemoval ? removed : kept).map { band in
            if band.maximumSessions == firstIndependent.maximumSessions { return firstIndependent }
            if band.maximumSessions == otherIndependent.maximumSessions { return otherIndependent }
            return band
        }
        let expected = pricing(plan.id, price: 5_250, name: renamed, tax: 0, discounts: expectedBands)
        #expect(result.settings == expected)
        let pending = try await fixture.pending(chooser)
        #expect(pending.map(\.operation.id) == [id])
        let proof = try PracticeSessionPricingChoiceSync.decode(try #require(pending.first))
        #expect(proof.heads == [first, second] && proof.selection == .init(field: .discountTerms, source: selected))
        #expect(proof.settings == expected)
        let local = try fixture.restoreLocal(from: chooser.store)
        #expect(try local.prepareBackupExport().summary.pending == 1)
        let remaining = try #require(try local.reviewSessionPricingConflict())
        #expect(remaining.fields.map(\.field) == [.taxBasisPoints])
        #expect(try await fixture.upload(chooser) == pending)
        try await fixture.fetch([id, id], on: recipient)
        #expect(try recipient.store.reviewSessionPricingConflict() == remaining)
        try await fixture.checkCaughtUp()

        let recovered = try await fixture.restore(from: local)
        let tax = try recovered.second.store.resolveSessionPricingConflict(keeping: keepRemoval ? second : first,
            expectedHeads: [id], for: recovered.binding, field: .taxBasisPoints)
        let taxID = try #require(tax.revisionID)
        #expect(tax.settings == pricing(plan.id, price: 5_250, name: renamed, tax: keepRemoval ? 700 : 400, discounts: expectedBands))
        #expect(try await recovered.upload(recovered.second).map(\.operation.id) == [taxID])
        try await recovered.fetch([taxID], on: recovered.first)
        try await checkFurtherDiscountEdit(on: recovered, before: taxID, current: tax.settings)
    }

    enum DiscountMixedSave: CaseIterable, Sendable { case oneEach, severalSeparate, matchingSplit }

    @Test(arguments: DiscountMixedSave.allCases, [false, true])
    func mixedDiscountSplitsAndRemovalsMergeInSeparateRanges(change: DiscountMixedSave, reverseAuthors: Bool) async throws {
        let severalChanges = change != .oneEach
        let fixture = try await DevelopmentProfileCloudFixture()
        let plan = fixture.originalPlan
        let original = [
            SessionPricing.DiscountBand(maximumSessions: 5, basisPoints: 100),
            .init(maximumSessions: 10, basisPoints: 400), .init(maximumSessions: 15, basisPoints: 700),
            .init(maximumSessions: 20, basisPoints: 1_000), .init(maximumSessions: 25, basisPoints: 1_300),
            .init(maximumSessions: 30, basisPoints: 1_600), .init(maximumSessions: nil, basisPoints: 1_800)
        ]
        let baseline = pricing(plan.id, price: 5_000, name: plan.name, tax: 0, discounts: original)
        let base = try fixture.first.store.saveSessionPricing(baseline, expectedRevisionID: fixture.first.store.sessionPricing().revisionID)
        #expect(try await fixture.upload(fixture.first).map(\.operation.id) == [base])
        try await fixture.fetch([base], on: fixture.second)
        let earlySplit = SessionPricing.DiscountBand(maximumSessions: 3, basisPoints: 50)
        let laterSplit = SessionPricing.DiscountBand(maximumSessions: 23, basisPoints: 1_100)
        let updatedRate = SessionPricing.DiscountBand(maximumSessions: 10, basisPoints: 450)
        let splitBands = [earlySplit, original[0], updatedRate, original[2], original[3]]
            + (severalChanges ? [laterSplit] : []) + Array(original.suffix(3))
        let removedBounds: Set<Int?> = severalChanges ? [15, 30] : [15]
        let renamed = "Updated Example"
        let left = pricing(plan.id, price: 5_000, name: renamed, tax: 0, discounts: splitBands)
        let matching = change == .matchingSplit ? [earlySplit] : []
        let right = pricing(plan.id, price: 5_250, name: plan.name, tax: 400,
                            discounts: matching + original.filter { !removedBounds.contains($0.maximumSessions) })
        let author = reverseAuthors ? fixture.second : fixture.first
        let other = reverseAuthors ? fixture.first : fixture.second
        let split = try author.store.saveSessionPricing(left, expectedRevisionID: base)
        let removed = try other.store.saveSessionPricing(right, expectedRevisionID: base)
        for (peer, settings) in [(author, left), (other, right)] {
            let restored = try fixture.restoreLocal(from: peer.store)
            #expect(try restored.prepareBackupExport().summary.pending == 1)
            #expect(try restored.sessionPricing().settings == settings)
        }
        let authored = [(split, left), (removed, right)]
        try await exchangePricingEdits(fixture, operations: reverseAuthors ? Array(authored.reversed()) : authored, parent: base)
        let bands = splitBands.filter { !removedBounds.contains($0.maximumSessions) }
        let expected = pricing(plan.id, price: 5_250, name: renamed, tax: 400, discounts: bands)
        for peer in [fixture.first, fixture.second] {
            #expect(try peer.store.reviewSessionPricingConflict() == nil)
            #expect(try peer.store.sessionPricing().settings == expected)
        }
        try await fixture.checkCaughtUp()
        let recovered = try await fixture.restore(from: fixture.first.store)
        let next = pricing(plan.id, price: 5_400, name: renamed, tax: 400, discounts: bands)
        let observed = try recovered.second.store.sessionPricing().revisionID
        let id = try recovered.second.store.saveSessionPricing(next, expectedRevisionID: observed)
        let sent = try await recovered.upload(recovered.second)
        #expect(sent.map(\.operation.id) == [id])
        let wire = try PracticeSessionPricingSync.decode(try #require(sent.first))
        #expect(wire.predecessors == [split, removed] && PracticeSessionPricingSync.pricingRevision(wire.ledger.entry)?.settings == next)
        try await recovered.fetch([id], on: recovered.first)
        #expect(try recovered.first.store.sessionPricing().settings == next)
        try await recovered.checkCaughtUp()
    }

    @Test(arguments: [false, true])
    func multiThresholdDiscountSavesReviewOnlyTheirOverlappingRange(keepSplit: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let plan = fixture.originalPlan
        let original = [
            SessionPricing.DiscountBand(maximumSessions: 5, basisPoints: 100),
            .init(maximumSessions: 10, basisPoints: 400), .init(maximumSessions: 15, basisPoints: 700),
            .init(maximumSessions: 20, basisPoints: 1_000), .init(maximumSessions: 30, basisPoints: 1_500),
            .init(maximumSessions: nil, basisPoints: 1_800)
        ]
        let baseline = pricing(plan.id, price: 5_000, name: plan.name, tax: 0, discounts: original)
        let base = try fixture.first.store.saveSessionPricing(baseline, expectedRevisionID: fixture.first.store.sessionPricing().revisionID)
        #expect(try await fixture.upload(fixture.first).map(\.operation.id) == [base])
        try await fixture.fetch([base], on: fixture.second)
        let earlySplit = SessionPricing.DiscountBand(maximumSessions: 3, basisPoints: 50)
        let middleSplit = SessionPricing.DiscountBand(maximumSessions: 18, basisPoints: 900)
        let lateSplit = SessionPricing.DiscountBand(maximumSessions: 25, basisPoints: 1_200)
        let final = SessionPricing.DiscountBand(maximumSessions: nil, basisPoints: 1_900)
        let renamed = "Updated Example"
        let left = pricing(plan.id, price: 5_000, name: renamed, tax: 400, discounts: [
            earlySplit, original[0], original[1], original[3], original[4], final
        ])
        let right = pricing(plan.id, price: 5_250, name: plan.name, tax: 700, discounts: [
            original[0], original[1], original[2], middleSplit, original[3], lateSplit, original[4], original[5]
        ])
        let first = try fixture.first.store.saveSessionPricing(left, expectedRevisionID: base)
        let second = try fixture.second.store.saveSessionPricing(right, expectedRevisionID: base)
        try await exchangePricingEdits(fixture, operations: [(first, left), (second, right)], parent: base)
        for peer in [fixture.first, fixture.second] {
            let review = try #require(try peer.store.reviewSessionPricingConflict())
            #expect(Set(review.fields.map(\.field)) == [.discountTerms, .taxBasisPoints])
            let field = try #require(review.fields.first { $0.field == .discountTerms })
            #expect(field.affectedDiscountThresholds == [15, 18, 20])
            #expect(Set(field.alternatives.map(\.id)) == [first, second])
        }
        let chooser = keepSplit ? fixture.first : fixture.second
        let recipient = keepSplit ? fixture.second : fixture.first
        let selected = keepSplit ? second : first
        let result = try chooser.store.resolveSessionPricingConflict(keeping: selected, expectedHeads: [first, second],
            for: fixture.binding, field: .discountTerms)
        let id = try #require(result.revisionID)
        let bands = [earlySplit, original[0], original[1]] + (keepSplit ? [original[2], middleSplit] : [])
            + [original[3], lateSplit, original[4], final]
        let expected = pricing(plan.id, price: 5_250, name: renamed, tax: 0, discounts: bands)
        #expect(result.settings == expected)
        let pending = try await fixture.pending(chooser)
        #expect(pending.map(\.operation.id) == [id])
        let proof = try PracticeSessionPricingChoiceSync.decode(try #require(pending.first))
        #expect(proof.heads == [first, second] && proof.selection == .init(field: .discountTerms, source: selected))
        #expect(proof.settings == expected)
        let backup = try fixture.restoreLocal(from: chooser.store)
        #expect(try backup.prepareBackupExport().summary.pending == 1)
        let remaining = try #require(try backup.reviewSessionPricingConflict())
        #expect(remaining.fields.map(\.field) == [.taxBasisPoints])
        #expect(try await fixture.upload(chooser) == pending)
        try await fixture.fetch([id], on: recipient)
        #expect(try recipient.store.reviewSessionPricingConflict() == remaining)
        try await fixture.checkCaughtUp()
        let recovered = try await fixture.restore(from: backup)
        let tax = try recovered.second.store.resolveSessionPricingConflict(keeping: keepSplit ? first : second,
            expectedHeads: [id], for: recovered.binding, field: .taxBasisPoints)
        let taxID = try #require(tax.revisionID)
        #expect(tax.settings == pricing(plan.id, price: 5_250, name: renamed, tax: keepSplit ? 400 : 700, discounts: bands))
        #expect(try await recovered.upload(recovered.second).map(\.operation.id) == [taxID])
        try await recovered.fetch([taxID], on: recovered.first)
        try await checkFurtherDiscountEdit(on: recovered, before: taxID, current: tax.settings)
    }

    @Test(arguments: [false, true], [false, true])
    func separateContestedDiscountRangesKeepSeparateChoices(keepEarlierSplit: Bool, simultaneous: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let plan = fixture.originalPlan
        let original = [
            SessionPricing.DiscountBand(maximumSessions: 5, basisPoints: 100),
            .init(maximumSessions: 10, basisPoints: 400), .init(maximumSessions: 15, basisPoints: 700),
            .init(maximumSessions: 20, basisPoints: 1_000), .init(maximumSessions: nil, basisPoints: 1_800)
        ]
        let baseline = pricing(plan.id, price: 5_000, name: plan.name, tax: 0, discounts: original)
        let base = try fixture.first.store.saveSessionPricing(baseline, expectedRevisionID: fixture.first.store.sessionPricing().revisionID)
        #expect(try await fixture.upload(fixture.first).map(\.operation.id) == [base])
        try await fixture.fetch([base], on: fixture.second)
        let splitEarly = SessionPricing.DiscountBand(maximumSessions: 3, basisPoints: 50)
        let splitOther = SessionPricing.DiscountBand(maximumSessions: 4, basisPoints: 75)
        let splitLater = SessionPricing.DiscountBand(maximumSessions: 18, basisPoints: 900)
        let final = SessionPricing.DiscountBand(maximumSessions: nil, basisPoints: 1_900)
        let renamed = "Updated Example"
        let left = pricing(plan.id, price: 5_000, name: renamed, tax: 0,
                           discounts: [splitEarly, original[0], original[1], original[3], final])
        let right = pricing(plan.id, price: 5_250, name: plan.name, tax: 400,
                            discounts: [splitOther, original[0], original[1], original[2], splitLater, original[3], original[4]])
        let first = try fixture.first.store.saveSessionPricing(left, expectedRevisionID: base)
        let second = try fixture.second.store.saveSessionPricing(right, expectedRevisionID: base)
        try await exchangePricingEdits(fixture, operations: [(first, left), (second, right)], parent: base)
        let early = SessionPricingField.discount(5)
        let later = SessionPricingField.discount(15)
        for peer in [fixture.first, fixture.second] {
            let review = try #require(try peer.store.reviewSessionPricingConflict())
            #expect(Set(review.fields.map(\.field)) == [early, later])
            let firstRange = try #require(review.fields.first { $0.field == early })
            let secondRange = try #require(review.fields.first { $0.field == later })
            #expect(firstRange.affectedDiscountThresholds == [3, 4, 5])
            #expect(secondRange.affectedDiscountThresholds == [15, 18, 20])
            #expect(review.fields.allSatisfy { Set($0.alternatives.map(\.id)) == [first, second] })
        }
        let chooser = keepEarlierSplit ? fixture.second : fixture.first
        let recipient = keepEarlierSplit ? fixture.first : fixture.second
        let source = keepEarlierSplit ? first : second
        let firstChoice = try chooser.store.resolveSessionPricingConflict(keeping: source, expectedHeads: [first, second],
            for: fixture.binding, field: early)
        let id = try #require(firstChoice.revisionID)
        let firstBand = keepEarlierSplit ? splitEarly : splitOther
        let laterSource = keepEarlierSplit ? second : first
        let bands = [firstBand, original[0], original[1]] + (keepEarlierSplit ? [original[2], splitLater] : [])
            + [original[3], final]
        let expected = pricing(plan.id, price: 5_250, name: renamed, tax: 400, discounts: bands)
        #expect(firstChoice.settings.discounts.first == firstBand)
        let pending = try await fixture.pending(chooser)
        #expect(pending.map(\.operation.id) == [id])
        let proof = try PracticeSessionPricingChoiceSync.decode(try #require(pending.first))
        #expect(proof.heads == [first, second] && proof.selection == .init(field: early, source: source))
        #expect(proof.settings == firstChoice.settings)
        let backup = try fixture.restoreLocal(from: chooser.store)
        #expect(try backup.prepareBackupExport().summary.pending == 1)
        let remaining = try #require(try backup.reviewSessionPricingConflict())
        #expect(remaining.fields.map(\.field) == [later])
        #expect(Set(remaining.fields.flatMap(\.alternatives).map(\.id)) == [first, second])
        if simultaneous {
            let parallel = try recipient.store.resolveSessionPricingConflict(keeping: laterSource, expectedHeads: [first, second],
                for: fixture.binding, field: later)
            let parallelID = try #require(parallel.revisionID)
            let laterPending = try await fixture.pending(recipient)
            #expect(laterPending.map(\.operation.id) == [parallelID])
            let parallelProof = try PracticeSessionPricingChoiceSync.decode(try #require(laterPending.first))
            #expect(parallelProof.heads == [first, second] && parallelProof.selection == .init(field: later, source: laterSource))
            #expect(parallelProof.settings == parallel.settings)
            #expect(try await fixture.upload(chooser) == pending)
            #expect(try await fixture.upload(recipient) == laterPending)
            try await fixture.fetch([parallelID], on: chooser)
            try await fixture.fetch([id], on: recipient)
            for peer in [chooser, recipient] {
                #expect(try peer.store.sessionPricing().settings == expected)
                #expect(try peer.store.reviewSessionPricingConflict() == nil)
            }
            try await fixture.checkCaughtUp()
            let recovered = try await fixture.restore(from: recipient.store)
            let current = try recovered.first.store.sessionPricing()
            let further = pricing(plan.id, price: 5_400, name: renamed, tax: 400, discounts: bands)
            let edit = try recovered.first.store.saveSessionPricing(further, expectedRevisionID: current.revisionID)
            let sent = try await recovered.upload(recovered.first)
            #expect(sent.map(\.operation.id) == [edit])
            let wire = try PracticeSessionPricingSync.decode(try #require(sent.first))
            #expect(wire.predecessors == [id, parallelID] && PracticeSessionPricingSync.pricingRevision(wire.ledger.entry)?.settings == further)
            try await recovered.fetch([edit], on: recovered.second)
            #expect(try recovered.second.store.sessionPricing().settings == further)
            try await recovered.checkCaughtUp()
            return
        }
        #expect(try await fixture.upload(chooser) == pending)
        try await fixture.fetch([id, id], on: recipient)
        #expect(try recipient.store.reviewSessionPricingConflict() == remaining)
        try await fixture.checkCaughtUp()
        let recovered = try await fixture.restore(from: backup)
        let lastChoice = try recovered.second.store.resolveSessionPricingConflict(keeping: laterSource, expectedHeads: [id],
            for: recovered.binding, field: later)
        let lastID = try #require(lastChoice.revisionID)
        #expect(lastChoice.settings == expected)
        #expect(try await recovered.upload(recovered.second).map(\.operation.id) == [lastID])
        try await recovered.fetch([lastID], on: recovered.first)
        try await checkFurtherDiscountEdit(on: recovered, before: lastID, current: expected)
    }

    private func discountBands(_ first: Int, _ firstRate: Int, _ second: Int, _ secondRate: Int, final: Int = 1_500)
        -> [SessionPricing.DiscountBand] {
        [.init(maximumSessions: first, basisPoints: firstRate), .init(maximumSessions: second, basisPoints: secondRate),
         .init(maximumSessions: nil, basisPoints: final)]
    }

    private func exchangePricingEdits(_ fixture: DevelopmentProfileCloudFixture,
                                      operations: [(UUID, SessionPricing)], parent: UUID) async throws {
        for (peer, operation) in zip([fixture.first, fixture.second], operations) {
            let sent = try await fixture.upload(peer)
            #expect(sent.map(\.operation.id) == [operation.0])
            let wire = try PracticeSessionPricingSync.decode(try #require(sent.first))
            #expect(wire.predecessors == [parent] && PracticeSessionPricingSync.pricingRevision(wire.ledger.entry)?.settings == operation.1)
        }
        try await fixture.fetch([operations[1].0], on: fixture.first)
        try await fixture.fetch([operations[0].0], on: fixture.second)
    }

    private func checkFurtherDiscountEdit(on fixture: DevelopmentProfileCloudFixture, before parent: UUID,
                                          current: SessionPricing) async throws {
        for peer in [fixture.first, fixture.second] {
            #expect(try peer.store.sessionPricing().settings == current)
            #expect(try peer.store.reviewSessionPricingConflict() == nil)
        }
        let plan = try #require(current.plans.first)
        let discounts = Array(current.discounts.dropLast()) + [.init(maximumSessions: nil, basisPoints: 2_000)]
        let next = pricing(plan.id, price: try #require(plan.prices.first).cents, name: plan.name, tax: current.taxBasisPoints,
                           discounts: discounts)
        let id = try fixture.first.store.saveSessionPricing(next, expectedRevisionID: parent)
        let sent = try await fixture.upload(fixture.first)
        #expect(sent.map(\.operation.id) == [id])
        let wire = try PracticeSessionPricingSync.decode(try #require(sent.first))
        #expect(wire.predecessors == [parent] && PracticeSessionPricingSync.pricingRevision(wire.ledger.entry)?.settings == next)
        try await fixture.fetch([id, id], on: fixture.second)
        #expect(try fixture.second.store.sessionPricing().settings == next)
        try await fixture.checkCaughtUp()
    }

    @Test(arguments: [false, true], [false, true])
    func ordinaryPricingUndoAndRedoPreserveIndependentPeerPlanEdits(authorOnSecond: Bool, receiveBeforeReversing: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let author = authorOnSecond ? fixture.second : fixture.first
        let peer = authorOnSecond ? fixture.first : fixture.second
        let plan = fixture.originalPlan
        let alternate = SessionPricing.Plan(name: "Independent Example", prices: [.init(duration: 60, people: 1, cents: 6_700)])
        func settings(rate: Int, tax: Int, includeAlternate: Bool) -> SessionPricing {
            let priced = SessionPricing.Plan(id: plan.id, name: plan.name, prices: [.init(duration: 60, people: 1, cents: rate)])
            return .init(durations: [60], plans: includeAlternate ? [priced, alternate] : [priced],
                         defaultPlanID: plan.id, taxBasisPoints: tax)
        }
        let current = try author.store.sessionPricing()
        let edit = try author.store.editSessionPricing(settings(rate: 5_000, tax: 725, includeAlternate: false),
                                                        expectedRevisionID: current.revisionID)
        let editID = try #require(edit.after.revisionID)
        #expect(try await fixture.upload(author).map(\.operation.id) == [editID])
        try await fixture.fetch([editID], on: peer)

        let addedPlan = settings(rate: 5_100, tax: 725, includeAlternate: true)
        let peerSave = try peer.store.saveSessionPricing(addedPlan, expectedRevisionID: editID)
        let peerReceipt = try await fixture.upload(peer)
        #expect(peerReceipt.map(\.operation.id) == [peerSave])
        let planWire = try PracticeSessionPricingSync.decode(try #require(peerReceipt.first))
        #expect(planWire.predecessors == [editID] && PracticeSessionPricingSync.pricingRevision(planWire.ledger.entry)?.settings == addedPlan)
        if receiveBeforeReversing { try await fixture.fetch([peerSave], on: author) }

        let undo = try author.store.restoreSessionPricing(edit.before, ifCurrent: edit.after, originalEdit: edit)
        let undoID = try #require(undo.revisionID)
        let undoParents: Set<UUID> = receiveBeforeReversing ? [peerSave] : [editID]
        let rawUndo = receiveBeforeReversing ? settings(rate: 5_100, tax: 0, includeAlternate: true) : edit.before.settings
        #expect(undo.settings == rawUndo)
        let undoBackup = try fixture.restoreLocal(from: author.store)
        #expect(try undoBackup.prepareBackupExport().summary.pending == 1)
        #expect(try undoBackup.sessionPricing().settings == rawUndo)
        let undoSent = try await fixture.upload(author)
        #expect(undoSent.map(\.operation.id) == [undoID])
        let undoWire = try PracticeSessionPricingSync.decode(try #require(undoSent.first))
        #expect(undoWire.predecessors == undoParents && PracticeSessionPricingSync.pricingRevision(undoWire.ledger.entry)?.settings == rawUndo)
        try await fixture.fetch([undoID, undoID], on: peer)
        if !receiveBeforeReversing { try await fixture.fetch([peerSave], on: author) }
        for device in [author, peer] {
            #expect(try device.store.sessionPricing().settings == settings(rate: 5_100, tax: 0, includeAlternate: true))
            #expect(try device.store.reviewSessionPricingConflict() == nil)
        }
        try await fixture.checkCaughtUp()
        let afterUndo: Set<UUID> = receiveBeforeReversing ? [undoID] : [undoID, peerSave]
        let peerCurrent = try peer.store.sessionPricing()
        let changedRate = settings(rate: 5_200, tax: 0, includeAlternate: true)
        let peerRate = try peer.store.saveSessionPricing(changedRate, expectedRevisionID: peerCurrent.revisionID)
        let rateSent = try await fixture.upload(peer)
        #expect(rateSent.map(\.operation.id) == [peerRate])
        let rateWire = try PracticeSessionPricingSync.decode(try #require(rateSent.first))
        #expect(rateWire.predecessors == afterUndo && PracticeSessionPricingSync.pricingRevision(rateWire.ledger.entry)?.settings == changedRate)
        if receiveBeforeReversing { try await fixture.fetch([peerRate], on: author) }

        let redo = try author.store.restoreSessionPricing(edit.after, ifCurrent: undo, originalEdit: edit)
        let redoID = try #require(redo.revisionID)
        let redoParents = receiveBeforeReversing ? Set([peerRate]) : afterUndo
        let rawRedo = settings(rate: receiveBeforeReversing ? 5_200 : 5_100, tax: 725, includeAlternate: true)
        #expect(redo.settings == rawRedo)
        let redoBackup = try fixture.restoreLocal(from: author.store)
        #expect(try redoBackup.prepareBackupExport().summary.pending == 1)
        #expect(try redoBackup.sessionPricing().settings == rawRedo)
        let redoSent = try await fixture.upload(author)
        #expect(redoSent.map(\.operation.id) == [redoID])
        let redoWire = try PracticeSessionPricingSync.decode(try #require(redoSent.first))
        #expect(redoWire.predecessors == redoParents && PracticeSessionPricingSync.pricingRevision(redoWire.ledger.entry)?.settings == rawRedo)
        try await fixture.fetch([redoID, redoID], on: peer)
        if !receiveBeforeReversing { try await fixture.fetch([peerRate], on: author) }
        for device in [author, peer] {
            #expect(try device.store.sessionPricing().settings == settings(rate: 5_200, tax: 725, includeAlternate: true))
            #expect(try device.store.reviewSessionPricingConflict() == nil)
        }
        try await fixture.checkCaughtUp()
        let recovered = try await fixture.restore(from: author.store)
        let recoveredCurrent = try recovered.first.store.sessionPricing()
        let further = settings(rate: 5_400, tax: 725, includeAlternate: true)
        let id = try recovered.first.store.saveSessionPricing(further, expectedRevisionID: recoveredCurrent.revisionID)
        let sent = try await recovered.upload(recovered.first)
        #expect(sent.map(\.operation.id) == [id])
        let wire = try PracticeSessionPricingSync.decode(try #require(sent.first))
        #expect(wire.predecessors == (receiveBeforeReversing ? [redoID] : [redoID, peerRate]))
        #expect(PracticeSessionPricingSync.pricingRevision(wire.ledger.entry)?.settings == further)
        try await recovered.fetch([id], on: recovered.second)
        #expect(try recovered.second.store.sessionPricing().settings == further)
        try await recovered.checkCaughtUp()
    }

    @Test func pricingUndoRejectsUnknownHistoryAndAnOverlappingOlderClockEdit() async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let author = fixture.first
        let current = try author.store.sessionPricing()
        let plan = fixture.originalPlan
        func settings(tax: Int) -> SessionPricing {
            .init(durations: [60], plans: [plan], defaultPlanID: plan.id, taxBasisPoints: tax)
        }
        let edit = try author.store.editSessionPricing(settings(tax: 725), expectedRevisionID: current.revisionID)
        let saved = try #require(edit.after.revisionID)
        let original = try await fixture.upload(author)
        #expect(original.map(\.operation.id) == [saved])
        let originalWire = try PracticeSessionPricingSync.decode(try #require(original.first))
        let unknown = SessionPricingSnapshot(settings: edit.after.settings, revisionID: UUID())
        #expect(throws: SessionPricingError.settingsChanged) {
            _ = try author.store.restoreSessionPricing(edit.before, ifCurrent: unknown, originalEdit: edit)
        }
        let unrecorded = SessionPricingSnapshot(settings: settings(tax: 125), revisionID: current.revisionID)
        #expect(throws: SessionPricingError.settingsChanged) {
            _ = try author.store.restoreSessionPricing(unrecorded, ifCurrent: edit.after, originalEdit: (unrecorded, edit.after))
        }
        let earlierClock = try await fixture.anotherPeer(now: Date(timeIntervalSince1970: 1))
        let edited = try earlierClock.store.saveSessionPricing(settings(tax: 925), expectedRevisionID: saved)
        let sent = try await fixture.upload(earlierClock)
        #expect(sent.map(\.operation.id) == [edited])
        let wire = try PracticeSessionPricingSync.decode(try #require(sent.first))
        #expect(wire.predecessors == [saved])
        #expect(wire.ledger.entry.recordedAt < originalWire.ledger.entry.recordedAt)
        try await fixture.fetch([edited], on: author)
        #expect(try author.store.sessionPricing().settings == settings(tax: 925))
        #expect(throws: SessionPricingError.settingsChanged) {
            _ = try author.store.restoreSessionPricing(edit.before, ifCurrent: edit.after, originalEdit: edit)
        }
        #expect(try await fixture.pending(author).isEmpty)
        #expect(try author.store.sessionPricing().settings == settings(tax: 925))
    }

    @Test func offlinePricingUndoKeepsAnIndependentRateDisputeOpen() async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let author = fixture.first
        let peer = fixture.second
        let plan = fixture.originalPlan
        let current = try author.store.sessionPricing()
        let original = try #require(plan.prices.first).cents
        let applied = pricing(plan.id, price: original, name: plan.name, tax: 725, discounts: current.settings.discounts)
        let edit = try author.store.editSessionPricing(applied, expectedRevisionID: current.revisionID)
        let parent = try #require(edit.after.revisionID)
        #expect(try await fixture.upload(author).map(\.operation.id) == [parent])
        try await fixture.fetch([parent], on: peer)
        let another = try await fixture.anotherPeer()
        let left = pricing(plan.id, price: 5_100, name: plan.name, tax: 725, discounts: applied.discounts)
        let right = pricing(plan.id, price: 5_200, name: plan.name, tax: 725, discounts: applied.discounts)
        let first = try peer.store.saveSessionPricing(left, expectedRevisionID: parent)
        let second = try another.store.saveSessionPricing(right, expectedRevisionID: parent)
        #expect(try await fixture.upload(peer).map(\.operation.id) == [first])
        #expect(try await fixture.upload(another).map(\.operation.id) == [second])
        try await fixture.fetch([second], on: peer)
        let field = SessionPricingField.price(plan.id, duration: 60, people: 1)
        let existing = try #require(try peer.store.reviewSessionPricingConflict())
        #expect(existing.fields.map(\.field) == [field])
        #expect(Set(existing.fields.flatMap(\.alternatives).map(\.id)) == [first, second])

        let undone = try author.store.restoreSessionPricing(edit.before, ifCurrent: edit.after, originalEdit: edit)
        let undoID = try #require(undone.revisionID)
        let sent = try await fixture.upload(author)
        #expect(sent.map(\.operation.id) == [undoID])
        let wire = try PracticeSessionPricingSync.decode(try #require(sent.first))
        #expect(wire.predecessors == [parent] && PracticeSessionPricingSync.pricingRevision(wire.ledger.entry)?.settings == edit.before.settings)
        try await fixture.fetch([undoID], on: peer)
        try await fixture.fetch([first, second], on: author)
        try await fixture.fetch([first, undoID], on: another)
        for device in [author, peer, another] {
            let review = try #require(try device.store.reviewSessionPricingConflict())
            #expect(review.fields == existing.fields)
            #expect(review.observedHeads == [first, second, undoID])
        }
        try await fixture.checkCaughtUp()
        let local = try fixture.restoreLocal(from: peer.store)
        #expect(try local.reviewSessionPricingConflict() == peer.store.reviewSessionPricingConflict())
        let recovered = try await fixture.restore(from: local)
        let chosen = try recovered.second.store.resolveSessionPricingConflict(keeping: second,
            expectedHeads: [first, second, undoID], for: recovered.binding, field: field)
        let chosenID = try #require(chosen.revisionID)
        #expect(chosen.settings == pricing(plan.id, price: 5_200, name: plan.name, tax: 0, discounts: applied.discounts))
        #expect(try await recovered.upload(recovered.second).map(\.operation.id) == [chosenID])
        try await recovered.fetch([chosenID], on: recovered.first)
        try await checkFurtherDiscountEdit(on: recovered, before: chosenID, current: chosen.settings)
    }

    @Test func pricingSavedBeforeConnectionArrivesInTheInitialPractice() async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let initial = try fixture.first.store.sessionPricing()
        let revisionID = try #require(initial.revisionID)
        #expect(initial.settings.plans == [fixture.originalPlan])
        let joined = try fixture.second.store.sessionPricing()
        #expect(joined.revisionID == revisionID)
        #expect(joined.settings == initial.settings)
        try await fixture.checkCaughtUp()
    }

    @Test(arguments: [false, true])
    func ordinaryPricingSaveUndoAndRedoDeliverAfterPendingRecovery(authorOnSecondPeer: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let author = authorOnSecondPeer ? fixture.second : fixture.first
        let receiver = authorOnSecondPeer ? fixture.first : fixture.second
        let current = try author.store.sessionPricing()
        let settings = SessionPricing(durations: current.settings.durations, plans: current.settings.plans,
                                      defaultPlanID: current.settings.defaultPlanID, taxBasisPoints: 725)
        let edit = try author.store.editSessionPricing(settings, expectedRevisionID: current.revisionID)
        let undone = try author.store.restoreSessionPricing(edit.before, ifCurrent: edit.after)
        let redone = try author.store.restoreSessionPricing(edit.after, ifCurrent: undone)
        let snapshots = [edit.after, undone, redone]
        let ids = try snapshots.map { try #require($0.revisionID) }
        let recoveredLocal = try fixture.restoreLocal(from: author.store)
        #expect(try recoveredLocal.prepareBackupExport().summary.pending == 3)
        #expect(try recoveredLocal.sessionPricing().revisionID == ids.last)
        #expect(try recoveredLocal.sessionPricing().settings == settings)
        let recovered = try await fixture.restore(from: author.store)

        var predecessor = current.revisionID
        for (id, snapshot) in zip(ids, snapshots) {
            let submitted = try await fixture.upload(author)
            #expect(submitted.map(\.operation.id) == [id])
            let receipt = try #require(submitted.first)
            let revision = try PracticeSessionPricingSync.decode(receipt)
            #expect(revision.predecessors == Set(predecessor.map { [$0] } ?? []))
            guard case .billing(let billing) = revision.ledger.entry.fact,
                  case .sessionPricing(let settings) = billing.change else {
                Issue.record("Expected a session pricing revision")
                return
            }
            #expect(settings == snapshot.settings)
            predecessor = id
        }
        try await fixture.fetch(Array(ids.reversed()) + ids, on: receiver)
        for peer in [fixture.first, fixture.second, recovered.first, recovered.second] {
            #expect(try peer.store.sessionPricing().revisionID == redone.revisionID)
            #expect(try peer.store.sessionPricing().settings == settings)
            #expect(try peer.store.prepareBackupExport().summary.pending == 0)
        }
        let later = SessionPricing(durations: current.settings.durations, plans: current.settings.plans,
                                   defaultPlanID: current.settings.defaultPlanID, taxBasisPoints: 800)
        let next = try recovered.second.store.saveSessionPricing(later, expectedRevisionID: redone.revisionID)
        #expect(try await recovered.upload(recovered.second).map(\.operation.id) == [next])
        try await recovered.fetch([next], on: recovered.first)
        #expect(try recovered.first.store.sessionPricing().settings == later)
        try await fixture.checkCaughtUp()
        try await recovered.checkCaughtUp()
    }
}
