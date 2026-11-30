import Foundation
import GRDB
import SlotItDomain
import SlotItStore
import Testing

@Test func clientPlansStayAssignedWhenThePracticeDefaultChangesAndQuotesUseCurrentRates() throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: directory) }
    let database = directory.appending(path: "Practice.sqlite")
    let store = try PracticeStore(url: database, initialTimeZone: .gmt)
    let package = GroupPackage(duration: 60, people: 1)
    let date = "2026-11-30"
    let regular = SessionPricing.Plan(name: "Regular", prices: [.init(duration: 60, people: 1, cents: 10_000)])
    let special = SessionPricing.Plan(name: "Special", prices: [.init(duration: 60, people: 1, cents: 8_000)])
    let newDefault = SessionPricing.Plan(name: "New rate", prices: [.init(duration: 60, people: 1, cents: 13_000)])

    var revision = try store.saveSessionPricing(SessionPricing(durations: [60], plans: [regular]),
                                                expectedRevisionID: nil)
    let first = try store.addClientProfile(name: "Avery Example")
    let second = try store.addClientProfile(name: "Casey Example")
    #expect(first.details.soloPricingPlanID == regular.id)
    #expect(second.details.soloPricingPlanID == regular.id)
    let firstAccount = PackagePurchaseAccount.personal(first.client.id)
    let originalOffer = try store.packagePurchaseOffer(for: firstAccount)
    let receipt = try #require(originalOffer.quote(package, sessions: 1, date: date))
    #expect(receipt.sessionPrice == 10_000)
    #expect(try store.recordPackagePurchase(receipt, for: firstAccount, id: UUID()) == .recorded)

    revision = try store.saveSessionPricing(SessionPricing(durations: [60], plans: [regular, special]),
                                            expectedRevisionID: revision)
    var details = second.details
    details.soloPricingPlanID = special.id
    let reassigned = try store.updateClientProfile(clientID: second.client.id, expectedRevisionID: second.revisionID,
                                                   name: second.client.name, details: details)
    revision = try store.saveSessionPricing(SessionPricing(durations: [60], plans: [regular, special, newDefault],
                                                           defaultPlanID: newDefault.id), expectedRevisionID: revision)
    let reopened = try PracticeStore(url: database)
    #expect(try reopened.sessionPricing().settings.defaultPlanID == newDefault.id)
    #expect(try reopened.clientProfile(id: first.client.id) == first)
    #expect(try reopened.clientProfile(id: second.client.id) == reassigned)
    let third = try reopened.addClientProfile(name: "Finley Example")
    #expect(third.details.soloPricingPlanID == newDefault.id)
    let fourth = try reopened.addClientProfile(name: "Gale Example", details: ClientDetails(soloPricingPlanID: regular.id))
    #expect(fourth.details.soloPricingPlanID == regular.id)

    let raised = SessionPricing.Plan(id: regular.id, name: regular.name,
                                    prices: [.init(duration: 60, people: 1, cents: 12_000)])
    try reopened.saveSessionPricing(SessionPricing(durations: [60], plans: [raised, special, newDefault],
                                                  defaultPlanID: newDefault.id), expectedRevisionID: revision)
    for (client, plan, rate) in [(first.client, regular, 12_000), (second.client, special, 8_000),
                                 (third.client, newDefault, 13_000), (fourth.client, regular, 12_000)] {
        let offer = try store.packagePurchaseOffer(for: .personal(client.id))
        #expect(offer.plan?.id == plan.id)
        #expect(offer.quote(package, sessions: 1, date: date)?.sessionPrice == rate)
    }
    #expect(try reopened.soloPackages(clientID: first.client.id).history.map(\.purchase) == [receipt])
}

@Test func existingFallbackAssignmentsAreSavedAtomicallyAndOnlyOnce() throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: directory) }
    let database = directory.appending(path: "Practice.sqlite")
    let store = try PracticeStore(url: database, initialTimeZone: .gmt)
    let regular = SessionPricing.Plan(name: "Regular")
    let special = SessionPricing.Plan(name: "Special")
    let fallback = try store.addClientProfile(name: "Avery Example", details: ClientDetails(notes: "Keep this note"))
    let explicit = try store.addClientProfile(name: "Casey Example", details: ClientDetails(soloPricingPlanID: special.id))
    let oldPricing = SessionPricing(plans: [regular, special])
    let oldRevision = LedgerEntry(clientID: nil, recordedAt: .now, fact: .billing(.init(change: .sessionPricing(oldPricing))))
    try store.replayLedgerEntries([oldRevision])
    #expect(try store.clientProfile(id: fallback.client.id).details.soloPricingPlanID == nil)

    let db = try DatabaseQueue(path: database.path)
    try db.write { try $0.execute(sql: """
        CREATE TRIGGER fail_plan_assignment BEFORE INSERT ON practice_data_outbox
        BEGIN SELECT RAISE(ABORT, 'test interruption'); END
        """) }
    let switchedDefault = SessionPricing(plans: [regular, special], defaultPlanID: special.id)
    #expect(throws: DatabaseError.self) { try store.saveSessionPricing(switchedDefault, expectedRevisionID: oldRevision.id) }
    #expect(throws: DatabaseError.self) { try PracticeStore(url: database) }
    #expect(try store.sessionPricing().revisionID == oldRevision.id)
    #expect(try store.clientProfile(id: fallback.client.id) == fallback)
    try db.write { try $0.execute(sql: "DROP TRIGGER fail_plan_assignment") }

    let reopened = try PracticeStore(url: database)
    let assigned = try reopened.clientProfile(id: fallback.client.id)
    #expect(assigned.details.soloPricingPlanID == regular.id)
    #expect(assigned.details.notes == fallback.details.notes)
    #expect(assigned.revisionID != fallback.revisionID)
    #expect(try reopened.clientProfile(id: explicit.client.id) == explicit)
    try reopened.saveSessionPricing(switchedDefault, expectedRevisionID: oldRevision.id)
    #expect(try PracticeStore(url: database).clientProfile(id: fallback.client.id) == assigned)
    #expect(try db.read {
        try UUID.fetchAll($0, sql: "SELECT client_op_id FROM practice_data_outbox ORDER BY rowid")
    } == [fallback.revisionID, explicit.revisionID, assigned.revisionID])
}

@Test func buyingATwoPersonPackageUsesTheBuyersPlanAndKeepsAOneOffOverride() throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: directory) }
    let database = directory.appending(path: "Practice.sqlite")
    let store = try PracticeStore(url: database, initialTimeZone: .gmt)
    let peer = try PracticeStore(url: database)
    let date = "2026-11-29"
    let package = GroupPackage(duration: 60, people: 2)
    let standard = SessionPricing.Plan(name: "Standard", prices: [.init(duration: 60, people: 2, cents: 12_000)])
    let special = SessionPricing.Plan(name: "Special", prices: [.init(duration: 60, people: 2, cents: 8_000)])
    let solo = SessionPricing.Plan(name: "Solo", prices: [.init(duration: 60, people: 1, cents: 5_000)])
    let originalPricing = SessionPricing(durations: [60], maximumPeople: 2, plans: [special, standard, solo])
    let revision = try store.saveSessionPricing(originalPricing, expectedRevisionID: nil)
    let owner = try store.addClient(name: "Jamie Example")
    let buyer = try store.addClientProfile(name: "Robin Example", details: ClientDetails(soloPricingPlanID: standard.id)).client
    let group = try store.createClientGroup(memberIDs: [owner.id, buyer.id],
                                            defaults: GroupDefaults(duration: 60))
    let account = PackagePurchaseAccount.personal(buyer.id)
    let offer = try store.packagePurchaseOffer(for: account)
    #expect(offer.plan?.id == standard.id)
    #expect(offer.suggestedSessionPrice(for: package) == 12_000)
    #expect(offer.quote(package, sessions: 1, date: date, planID: solo.id) == nil)
    let original = try #require(offer.quote(package, sessions: 1, date: date, planID: special.id))
    #expect(original.charge == 8_000)

    let repriced = SessionPricing.Plan(id: special.id, name: special.name,
                                      prices: [.init(duration: 60, people: 2, cents: 9_000)])
    try peer.saveSessionPricing(SessionPricing(durations: [60], maximumPeople: 2, plans: [repriced, standard, solo]),
                                expectedRevisionID: revision)
    let requestID = UUID()
    guard case .review(let updated) = try store.recordPackagePurchase(original, for: account, id: requestID) else {
        Issue.record("The stale group quote was recorded.")
        return
    }
    #expect(try store.soloPackages(clientID: buyer.id).history.isEmpty)
    let confirmed = try #require(updated.quote(package, sessions: 1, date: date, planID: special.id))
    #expect(confirmed.charge == 9_000)
    #expect(try store.recordPackagePurchase(confirmed, for: account, id: requestID) == .recorded)
    #expect(try peer.recordPackagePurchase(confirmed, for: account, id: requestID) == .recorded)

    let history = try peer.soloPackages(clientID: buyer.id).history
    #expect(history.map(\.id) == [requestID])
    #expect(history.first?.purchase.planID == special.id)
    #expect(history.first?.purchase.planName == special.name)
    #expect(history.first?.purchase.charge == 9_000)
    #expect(history.first?.purchase.sharedGroupID == nil)
    #expect(try peer.soloPackages(clientID: owner.id).history.isEmpty)
    #expect(try peer.packagePurchaseOffer(for: account).plan?.id == standard.id)
    #expect(try peer.packagePurchaseOffer(for: .group(group.id)).plan?.id == special.id)
}

@Test func purchaseOverridesKeepExactAmountAndRecheckTaxBeforeRecording() throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: directory) }
    let database = directory.appending(path: "Practice.sqlite")
    let store = try PracticeStore(url: database, initialTimeZone: .gmt)
    let peer = try PracticeStore(url: database)
    let date = "2026-11-27"
    let package = GroupPackage(duration: 60, people: 1)
    let plan = SessionPricing.Plan(name: "Example", prices: [.init(duration: 60, people: 1, cents: 10_000)])
    let discounts: [SessionPricing.DiscountBand] = [.init(maximumSessions: nil, basisPoints: 1_500)]
    let originalPricing = SessionPricing(durations: [60], plans: [plan], discounts: discounts)
    let revision = try store.saveSessionPricing(originalPricing, expectedRevisionID: nil)
    let client = try store.addClient(name: "Jamie Example")
    let account = PackagePurchaseAccount.personal(client.id)
    let offer = try store.packagePurchaseOffer(for: account)
    let override = PackagePurchaseOverrides(sessionPrice: 9_000, discount: .amount(minorUnits: 1_600))
    let original = try #require(offer.quote(package, sessions: 10, date: date, overrides: override))
    #expect(original.sessionPrice == 9_000)
    #expect(original.subtotal == 90_000)
    #expect(original.discountBasisPoints == 178)
    #expect(original.discount == 1_600)
    #expect(original.charge == 88_400)
    #expect(original.hasValidTerms)
    #expect(offer.suggestedSessionPrice(for: package) == 10_000)
    #expect(offer.quote(package, sessions: 10, date: date)?.discountBasisPoints == 1_500)
    #expect(offer.quote(package, sessions: 0, date: date, overrides: override) == nil)

    let taxablePricing = SessionPricing(durations: [60], plans: [plan], discounts: discounts, taxBasisPoints: 1_200,
                                         taxIncludedInPrice: false)
    try peer.saveSessionPricing(taxablePricing, expectedRevisionID: revision)
    let requestID = UUID()
    guard case .review(let updated) = try store.recordPackagePurchase(original, for: account, id: requestID) else {
        Issue.record("The edited purchase used a stale tax rate.")
        return
    }
    #expect(try peer.soloPackages(clientID: client.id).history.isEmpty)
    let confirmed = try #require(updated.quote(package, sessions: 10, date: date, overrides: override))
    #expect(confirmed.beforeTax == 88_400)
    #expect(confirmed.includedTax == 10_608)
    #expect(confirmed.charge == 99_008)

    let db = try DatabaseQueue(path: database.path)
    try db.write { try $0.execute(sql: """
        CREATE TRIGGER interrupt_manual_purchase BEFORE INSERT ON ledger_outbox
        BEGIN SELECT RAISE(ABORT, 'test interruption'); END
        """) }
    #expect(throws: DatabaseError.self) {
        try store.recordPackagePurchase(confirmed, for: account, id: requestID)
    }
    #expect(try peer.soloPackages(clientID: client.id).history.isEmpty)
    try db.write { try $0.execute(sql: "DROP TRIGGER interrupt_manual_purchase") }
    #expect(try store.recordPackagePurchase(confirmed, for: account, id: requestID) == .recorded)
    let reopened = try PracticeStore(url: database)
    #expect(try reopened.recordPackagePurchase(confirmed, for: account, id: requestID) == .recorded)
    let history = try reopened.soloPackages(clientID: client.id)
    #expect(history.history.map(\.id) == [requestID])
    #expect(history.history.map(\.purchase) == [confirmed])
    #expect(history.balances == [package: 10])
    #expect(try reopened.sessionPricing().settings == taxablePricing)
    #expect(try db.read {
        try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM ledger_outbox WHERE op_id = ?", arguments: [requestID])
    } == 1)
}

@Test func purchaseOverridesReplaceDiscountsAndRespectCurrencyPrecisionAndLimits() throws {
    let currency = try #require(BillingCurrency(code: "BHD"))
    let plan = SessionPricing.Plan(name: "Example", prices: [.init(duration: 60, people: 1, cents: 90_000)])
    let pricing = SessionPricing(durations: [60], plans: [plan],
                                 discounts: [.init(maximumSessions: nil, basisPoints: 800)], currency: currency)
    let offer = GroupPurchaseOffer(soloClient: Client(id: UUID(), name: "Jamie Example"), pricing: pricing,
                                   soloPricingPlanID: plan.id)
    let package = GroupPackage(duration: 60, people: 1)
    let date = "2026-11-27"
    let rate = try #require(offer.quote(package, sessions: 2, date: date,
                                       overrides: .init(sessionPrice: 80_001, discount: .percentage(basisPoints: 1_500))))
    #expect(rate.discount == 24_000)
    #expect(rate.charge == 136_002)
    #expect(rate.currency == currency)
    #expect(rate.hasValidTerms)
    #expect(offer.quote(package, sessions: 1, date: date, overrides: .init(sessionPrice: -1)) == nil)
    #expect(offer.quote(package, sessions: 1, date: date, overrides: .init(discount: .amount(minorUnits: 90_001))) == nil)
    #expect(offer.quote(package, sessions: 1, date: date, overrides: .init(discount: .percentage(basisPoints: 10_001))) == nil)
    let free = try #require(offer.quote(package, sessions: 1, date: date, overrides: .init(sessionPrice: 0,
                                                                                         discount: .amount(minorUnits: 0))))
    #expect(free.charge == 0)
    #expect(free.discountBasisPoints == 0)
    #expect(free.hasValidTerms)
}
