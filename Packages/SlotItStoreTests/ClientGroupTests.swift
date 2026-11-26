import Foundation
import GRDB
import SlotItDomain
import SlotItStore
import Testing

@Test func groupSharesDefaultsAndBooksOnlyTheSelectedStandingVisit() throws {
    let practice = GroupPractice()
    let store = try practice.open()
    let alternatePlan = SessionPricing.Plan(name: "Old Example")
    try practice.setPricing(in: store, plans: [practice.plan, alternatePlan])
    let jack = try store.addClient(name: "Jack Example")
    let karen = try store.addClient(name: "Karen Example")
    let existing = try store.book(clientID: karen.id, at: practice.time("2026-11-30", minute: 600))
    let group = try store.createClientGroup(memberIDs: [jack.id, karen.id], defaults: practice.defaults)
    let first = try practice.time("2026-11-30", duration: 90)
    let next = try practice.time("2026-12-07", duration: 90)

    let slot = try store.addGroupStandingSlot(groupID: group.id, expectedRevisionID: group.revisionID, startingAt: first)
    #expect(try store.addGroupStandingSlot(groupID: group.id, expectedRevisionID: group.revisionID, startingAt: first) == slot)
    #expect(try store.standingSlots(for: jack.id) == [slot])
    #expect(try store.standingSlots(for: karen.id) == [slot])
    let proposals = try store.projectedStandingVisits(on: [first.start, next.start])
    let visit = try #require(proposals.first?.first)
    let nextVisit = try #require(proposals.last?.first)
    #expect(visit.slot.group?.id == group.id)
    #expect(try store.appointments() == [existing])

    let booked = try #require(try store.bookStandingVisits([visit]).first)
    #expect(booked.id == visit.id)
    #expect(booked.group == group.roster)
    #expect(booked.displayName == "Jack Example & Karen Example")
    #expect(try store.bookStandingVisits([visit]) == [booked])
    try store.setBookingConfirmation(true, for: booked)
    #expect(try store.bookingHistory(appointmentID: booked.id).map(\.group) == [group.roster, group.roster])
    let defaults = GroupDefaults(planID: alternatePlan.id, duration: 60)
    let saved = try store.updateGroupDefaults(groupID: group.id, expectedRevisionID: group.revisionID, defaults: defaults)

    let reopened = try practice.open(asOf: "2026-12-01")
    #expect(try reopened.clientGroups() == [saved])
    #expect(try reopened.standingSlots(for: jack.id).first?.group?.defaults == defaults)
    #expect(try reopened.standingSlots(for: karen.id).first?.group?.defaults == defaults)
    #expect(try reopened.appointments(for: karen.id) == [existing, booked])
    #expect(try reopened.appointments(for: jack.id) == [booked])
    #expect(try reopened.bookingStates().first { $0.id == booked.id }?.phase == .confirmed)
    #expect(try reopened.projectedStandingVisits(on: first.start).isEmpty)
    let followingVisit = try #require(try reopened.projectedStandingVisits(on: next.start).first)
    #expect(followingVisit.id == nextVisit.id)
    #expect(followingVisit.time == next)
    #expect(try reopened.eligibleForReconciliation(on: first.civilDate) == [existing.id])
    #expect(throws: AttendanceError.appointmentNotEligible) {
        try reopened.recordAttendance(AttendanceInput(.attended), appointmentID: booked.id)
    }
    #expect(try reopened.sessionBalance(for: jack.id).usedQuarterUnits == 0)
    #expect(try reopened.sessionBalance(for: karen.id).usedQuarterUnits == 0)
    #expect(try practice.groupOutboxCount() == 3)
}

@Test func groupCreationRechecksMembershipCapacityAndTheOutboxOnSave() throws {
    let practice = GroupPractice()
    let store = try practice.open()
    let peer = try practice.open()
    try practice.setPricing(in: store, capacity: 2)
    let first = try store.addClient(name: "Jamie Example")
    let second = try store.addClient(name: "Robin Example")
    let third = try store.addClient(name: "Sam Example")
    let other = try store.addClient(name: "Pat Example")
    let time = try practice.time("2026-11-30")
    #expect(throws: ClientGroupError.capacityExceeded) {
        try store.createClientGroup(memberIDs: [first.id, second.id, third.id], defaults: practice.defaults)
    }
    try peer.addStandingSlot(clientID: third.id, startingAt: time)
    #expect(throws: ClientGroupError.memberHasStandingAppointments) {
        try store.createClientGroup(memberIDs: [first.id, third.id], defaults: practice.defaults)
    }
    let db = try DatabaseQueue(path: practice.database.path)
    try db.write { try $0.execute(sql: """
        CREATE TRIGGER fail_group_outbox BEFORE INSERT ON client_group_outbox
        BEGIN SELECT RAISE(ABORT, 'test interruption'); END
        """) }
    #expect(throws: DatabaseError.self) {
        try store.createClientGroup(memberIDs: [first.id, second.id], defaults: practice.defaults)
    }
    #expect(try peer.clientGroups().isEmpty)
    try db.write { try $0.execute(sql: "DROP TRIGGER fail_group_outbox") }

    let group = try store.createClientGroup(memberIDs: [first.id, second.id], defaults: practice.defaults)
    #expect(throws: ClientGroupError.memberAlreadyGrouped) {
        try peer.createClientGroup(memberIDs: [other.id, second.id], defaults: practice.defaults)
    }
    #expect(throws: ClientGroupError.memberAlreadyGrouped) {
        try peer.addStandingSlot(clientID: second.id, startingAt: time)
    }
    let revised = GroupDefaults(planID: practice.plan.id, duration: 60)
    let newer = try peer.updateGroupDefaults(groupID: group.id, expectedRevisionID: group.revisionID, defaults: revised)
    #expect(throws: ClientGroupError.groupChanged) {
        try store.updateGroupDefaults(groupID: group.id, expectedRevisionID: group.revisionID, defaults: practice.defaults)
    }
    #expect(throws: ClientGroupError.groupChanged) {
        try store.addGroupStandingSlot(groupID: group.id, expectedRevisionID: group.revisionID, startingAt: time)
    }
    try db.write { try $0.execute(sql: """
        CREATE TRIGGER fail_group_slot_outbox BEFORE INSERT ON client_group_outbox WHEN NEW.standing_id IS NOT NULL
        BEGIN SELECT RAISE(ABORT, 'test interruption'); END
        """) }
    #expect(throws: DatabaseError.self) {
        try store.addGroupStandingSlot(groupID: group.id, expectedRevisionID: newer.revisionID, startingAt: time)
    }
    #expect(try peer.standingSlots(for: second.id).isEmpty)
    #expect(try practice.groupOutboxCount() == 2)
    try db.write { try $0.execute(sql: "DROP TRIGGER fail_group_slot_outbox") }
    let saved = try store.addGroupStandingSlot(groupID: group.id, expectedRevisionID: newer.revisionID, startingAt: time)
    #expect(try peer.standingSlots(for: second.id) == [saved])
}

@Test func groupVisitRechecksTheOtherMembersAbsenceAndBookingConflicts() throws {
    let practice = GroupPractice()
    let store = try practice.open()
    let peer = try practice.open()
    try practice.setPricing(in: store, capacity: 2)
    let first = try store.addClient(name: "Jamie Example")
    let second = try store.addClient(name: "Robin Example")
    let other = try store.addClient(name: "Pat Example")
    let time = try practice.time("2026-11-30")
    let existing = try store.book(clientID: other.id, at: time)
    let group = try store.createClientGroup(memberIDs: [first.id, second.id], defaults: practice.defaults)
    let slot = try store.addGroupStandingSlot(groupID: group.id, expectedRevisionID: group.revisionID, startingAt: time)
    let visit = try #require(slot.visit(on: time.start))
    #expect(throws: ScheduleError.overlap(client: other.name)) {
        try store.bookStandingVisits([visit])
    }
    try peer.cancel(appointmentID: existing.id, reason: "Cancelled")
    let absence = try peer.saveClientAbsence(clientID: second.id, firstDate: time.civilDate, lastDate: time.civilDate)
    #expect(try store.projectedStandingVisits(on: time.start).isEmpty)
    #expect(throws: ScheduleError.standingVisitUnavailable) {
        try store.bookStandingVisits([visit])
    }
    #expect(try store.bookingHistory(appointmentID: visit.id).isEmpty)
    try peer.withdrawClientAbsence(id: absence.id)
    let db = try DatabaseQueue(path: practice.database.path)
    try db.write { try $0.execute(sql: """
        CREATE TRIGGER fail_group_booking_outbox BEFORE INSERT ON appointment_outbox
        BEGIN SELECT RAISE(ABORT, 'test interruption'); END
        """) }
    #expect(throws: DatabaseError.self) {
        try store.bookStandingVisits([visit])
    }
    #expect(try peer.bookingHistory(appointmentID: visit.id).isEmpty)
    try db.write { try $0.execute(sql: "DROP TRIGGER fail_group_booking_outbox") }
    let booked = try #require(try store.bookStandingVisits([visit]).first)
    #expect(throws: ScheduleError.overlap(client: group.roster.name)) {
        try peer.book(clientID: other.id, at: time)
    }
    try peer.setBookingConfirmation(true, for: booked)
    let reopened = try practice.open()
    #expect(try reopened.appointments() == [booked])
}

@Test func groupPackagesUseSharedOwnershipAndKeepTheirTaxInclusiveTerms() throws {
    let practice = GroupPractice()
    let store = try practice.open()
    let pricedPlan = SessionPricing.Plan(id: practice.plan.id, name: practice.plan.name, prices: [
        .init(duration: 90, people: 2, cents: 9_500),
        .init(duration: 60, people: 1, cents: 6_000),
        .init(duration: 60, people: 2, cents: 0),
    ])
    let discounts: [SessionPricing.DiscountBand] = [
        .init(maximumSessions: 9, basisPoints: 0),
        .init(maximumSessions: 19, basisPoints: 1_000),
        .init(maximumSessions: 29, basisPoints: 1_200),
        .init(maximumSessions: nil, basisPoints: 1_500),
    ]
    let initialPricing = SessionPricing(durations: [60, 90], maximumPeople: 4, plans: [pricedPlan],
                                        discounts: discounts, taxBasisPoints: 1_200)
    let pricingID = try store.saveSessionPricing(initialPricing, expectedRevisionID: nil)
    let jack = try store.addClient(name: "Jack Example")
    let karen = try store.addClient(name: "Karen Example")
    let group = try store.createClientGroup(memberIDs: [jack.id, karen.id], defaults: practice.defaults)
    let offer = try store.groupPurchaseOffer(for: jack.id)
    #expect(try store.groupPurchaseOffer(for: karen.id) == offer)
    let date = "2026-11-26"
    let doubles = GroupPackage(duration: 90, people: 2)
    let singles = GroupPackage(duration: 60, people: 1)
    let doublesQuote = try #require(offer.quote(doubles, sessions: 30, date: date))
    let singlesQuote = try #require(offer.quote(singles, sessions: 10, date: date))
    #expect(offer.quote(doubles, sessions: 29, date: date)?.discountBasisPoints == 1_200)
    #expect(doublesQuote.discountBasisPoints == 1_500)
    #expect(doublesQuote.subtotal == 285_000)
    #expect(doublesQuote.discount == 42_750)
    #expect(doublesQuote.charge == 242_250)
    #expect(doublesQuote.includedTax == 25_955)
    #expect(doublesQuote.beforeTax == 216_295)
    #expect(singlesQuote.charge == 54_000)
    #expect(offer.quote(.init(duration: 90, people: 1), sessions: 1, date: date) == nil)
    #expect(offer.quote(.init(duration: 60, people: 2), sessions: 1, date: date)?.charge == 0)
    #expect(try store.groupPurchaseHistory(groupID: group.id).isEmpty)

    let doublesID = UUID()
    let singlesID = UUID()
    #expect(try store.recordGroupPurchase(doublesQuote, for: jack.id, id: doublesID) == .recorded)
    #expect(try store.recordGroupPurchase(singlesQuote, for: karen.id, id: singlesID) == .recorded)
    let changedPlan = SessionPricing.Plan(id: pricedPlan.id, name: "Renamed Example")
    try store.saveSessionPricing(SessionPricing(durations: [60, 90], maximumPeople: 4, plans: [changedPlan]),
                                 expectedRevisionID: pricingID)

    let reopened = try practice.open()
    #expect(try reopened.recordGroupPurchase(doublesQuote, for: jack.id, id: doublesID) == .recorded)
    let history = try reopened.groupPurchaseHistory(groupID: group.id)
    #expect(Set(history.map(\.id)) == [doublesID, singlesID])
    #expect(history.first { $0.id == doublesID }?.purchase == doublesQuote)
    #expect(history.first { $0.id == singlesID }?.purchase == singlesQuote)
    #expect(try reopened.dailyValue(on: date).paymentsCollected == 296_250)
    #expect(try reopened.sessionBalance(for: jack.id).purchased == 0)
    #expect(try reopened.sessionBalance(for: karen.id).purchased == 0)
}

@Test func soloPackagesPreserveEarlierPurchasesAndUseTheSameTaxAndQuoteRules() throws {
    let practice = GroupPractice()
    let store = try practice.open()
    let solo = try store.addClient(name: "Jamie Example")
    let other = try store.addClient(name: "Robin Example")
    let first = try store.book(clientID: solo.id, at: practice.time("2026-11-24"))
    let second = try store.book(clientID: solo.id, at: practice.time("2026-11-25"))
    let oldPurchase = SessionPurchase(date: "2026-11-24", sessions: 4, amount: 25_000)
    let oldID = try store.recordPurchase(oldPurchase, clientID: solo.id)
    try store.recordAttendance(AttendanceInput(.attended), appointmentID: first.id)
    _ = try store.refundPurchase(oldID, on: "2026-11-25", sessions: 1, amount: 6_000)
    let originalLog = try store.sessionLog(for: solo.id)
    let originalBalance = try store.sessionBalance(for: solo.id)
    #expect(originalBalance.remainingQuarterUnits == 8)

    let duration = 60
    let package = GroupPackage(duration: duration, people: 1)
    let plan = SessionPricing.Plan(name: "Solo Example", prices: [.init(duration: duration, people: 1, cents: 12_500)])
    let alternate = SessionPricing.Plan(name: "Alternative Example", prices: [.init(duration: duration, people: 1, cents: 20_000)])
    let discounts = [SessionPricing.DiscountBand(maximumSessions: nil, basisPoints: 2_000)]
    let included = SessionPricing(durations: [duration], maximumPeople: 2, plans: [plan, alternate],
                                  discounts: discounts, taxBasisPoints: 1_200)
    let excluded = SessionPricing(durations: [duration], maximumPeople: 2, plans: [plan, alternate],
                                  discounts: discounts, taxBasisPoints: 1_200, taxIncludedInPrice: false)
    let pricingID = try store.saveSessionPricing(included, expectedRevisionID: nil)
    let date = "2026-11-26"
    let offer = try store.groupPurchaseOffer(for: solo.id)
    #expect(offer.defaultPeople == 1)
    #expect(offer.defaultDuration == duration)
    #expect(offer.quote(package, sessions: 1, date: date, planID: alternate.id)?.charge == 16_000)
    let inclusive = try #require(offer.quote(package, sessions: 1, date: date))
    #expect(inclusive.beforeTax == 8_929)
    #expect(inclusive.includedTax == 1_071)
    #expect(inclusive.charge == 10_000)
    let inclusiveID = UUID()
    try store.recordGroupPurchase(inclusive, for: solo.id, id: inclusiveID)
    let peer = try practice.open()
    try peer.saveSessionPricing(excluded, expectedRevisionID: pricingID)

    let exclusiveID = UUID()
    guard case .review(let updated) = try store.recordGroupPurchase(inclusive, for: solo.id, id: exclusiveID) else {
        Issue.record("Changing the tax mode did not require review.")
        return
    }
    #expect(try store.soloPackages(clientID: solo.id).history.map(\.id) == [inclusiveID])
    let exclusive = try #require(updated.quote(package, sessions: 1, date: date))
    #expect(exclusive.beforeTax == 10_000)
    #expect(exclusive.includedTax == 1_200)
    #expect(exclusive.charge == 11_200)
    let db = try DatabaseQueue(path: practice.database.path)
    try db.write { try $0.execute(sql: """
        CREATE TRIGGER fail_solo_purchase_outbox BEFORE INSERT ON ledger_outbox
        BEGIN SELECT RAISE(ABORT, 'test interruption'); END
        """) }
    #expect(throws: DatabaseError.self) {
        try store.recordGroupPurchase(exclusive, for: solo.id, id: exclusiveID)
    }
    #expect(try peer.soloPackages(clientID: solo.id).history.map(\.id) == [inclusiveID])
    try db.write { try $0.execute(sql: "DROP TRIGGER fail_solo_purchase_outbox") }
    #expect(try store.recordGroupPurchase(exclusive, for: solo.id, id: exclusiveID) == .recorded)

    let reopened = try practice.open()
    #expect(try reopened.sessionPricing().settings == excluded)
    #expect(try reopened.recordGroupPurchase(exclusive, for: solo.id, id: exclusiveID) == .recorded)
    #expect(try reopened.soloPackages(clientID: other.id).history.isEmpty)
    #expect(try reopened.groupPackages(groupID: solo.id).history.isEmpty)
    #expect(try reopened.soloPackages(clientID: solo.id).balances == [package: 2])
    #expect(try reopened.dailyValue(on: date).paymentsCollected == 21_200)

    try reopened.recordAttendance(AttendanceInput(.attended), appointmentID: second.id)
    let review = try reopened.attendanceReview(appointmentID: second.id)
    #expect(review.decision?.packagePayment?.purchaseID != nil)
    #expect(try reopened.soloPackages(clientID: solo.id).balances == [package: 1])
    #expect(try reopened.sessionBalance(for: solo.id) == originalBalance)
    let log = try reopened.sessionLog(for: solo.id)
    #expect(originalLog.allSatisfy(log.contains))
    #expect(log.contains { $0.id == .transaction(inclusiveID) && $0.activity == .packagePurchase(inclusive) })
    #expect(log.contains { $0.id == .transaction(exclusiveID) && $0.activity == .packagePurchase(exclusive) })
    try reopened.correctAttendance(appointmentID: second.id, expectedHeads: review.headIDs,
                                   replacement: nil, note: "Cleared attendance")
    #expect(try practice.open().soloPackages(clientID: solo.id).balances == [package: 2])
    #expect(try reopened.sessionBalance(for: solo.id) == originalBalance)
}

@Test func changingCurrencyReviewsTheQuoteAndPreservesPurchaseCurrencies() throws {
    let practice = GroupPractice()
    let store = try practice.open()
    let solo = try store.addClient(name: "Jamie Example")
    let yen = try #require(BillingCurrency(code: "JPY"))
    let dinar = try #require(BillingCurrency(code: "BHD"))
    #expect(yen.fractionDigits == 0)
    #expect(dinar.fractionDigits == 3)
    let package = GroupPackage(duration: 60, people: 1)
    let id = UUID()
    let date = "2026-11-26"
    func pricing(in currency: BillingCurrency) -> SessionPricing {
        let plan = SessionPricing.Plan(id: id, name: "Example", prices: [
            .init(duration: package.duration, people: package.people, cents: 80 * currency.unitsPerWhole)
        ])
        return SessionPricing(durations: [package.duration], plans: [plan], taxBasisPoints: 1_200, currency: currency)
    }
    let revision = try store.saveSessionPricing(pricing(in: .canadianDollar), expectedRevisionID: nil)
    let cadOffer = try store.groupPurchaseOffer(for: solo.id)
    let cadQuote = try #require(cadOffer.quote(package, sessions: 1, date: date))
    let paid = UUID()
    try store.recordGroupPurchase(cadQuote, for: solo.id, id: paid)

    let peer = try practice.open()
    try peer.saveSessionPricing(pricing(in: yen), expectedRevisionID: revision)
    #expect(try store.recordGroupPurchase(cadQuote, for: solo.id, id: paid) == .recorded)
    let pending = UUID()
    guard case .review(let yenOffer) = try store.recordGroupPurchase(cadQuote, for: solo.id, id: pending) else {
        Issue.record("A currency change must require review.")
        return
    }
    let yenQuote = try #require(yenOffer.quote(package, sessions: 1, date: date))
    #expect(yenQuote.charge == 80)
    #expect(yenQuote.includedTax == 9)
    #expect(try store.recordGroupPurchase(yenQuote, for: solo.id, id: pending) == .recorded)
    let reopened = try practice.open()
    #expect(try reopened.sessionPricing().settings.currency == yen)
    let purchases = try reopened.soloPackages(clientID: solo.id).history
    #expect(purchases.first { $0.id == paid }?.purchase == cadQuote)
    #expect(purchases.first { $0.id == pending }?.purchase == yenQuote)
    #expect(try reopened.dailyValue(on: date).paymentsByCurrency == [.canadianDollar: 8_000, yen: 80])
}

@Test func weeklyDurationPrefersTheNearestPrepaidLengthThatCoversTheRoster() {
    let short = GroupPackage(duration: 45, people: 2)
    let long = GroupPackage(duration: 75, people: 3)
    let tooFewPeople = GroupPackage(duration: 60, people: 1)
    let preferred = GroupPackage(duration: 60, people: 2)
    var balances = [short: 1, long: 1, tooFewPeople: 5, preferred: 0]
    #expect(GroupPackage.preferredWeeklyDuration(defaultMinutes: 60, headcount: 2, balances: balances) == 45)
    #expect(GroupPackage.preferredWeeklyDuration(defaultMinutes: 60, headcount: 3, balances: balances) == 75)
    #expect(GroupPackage.preferredWeeklyDuration(defaultMinutes: 60, headcount: 4, balances: balances) == 60)
    balances[preferred] = 1
    #expect(GroupPackage.preferredWeeklyDuration(defaultMinutes: 60, headcount: 2, balances: balances) == 60)
}

@Test func soloAttendanceUsesEarlierCreditAndCanApplyALaterPurchase() throws {
    let practice = GroupPractice()
    let store = try practice.open()
    let solo = try store.addClient(name: "Jamie Example")
    let first = try store.book(clientID: solo.id, at: practice.time("2026-11-24"))
    let second = try store.book(clientID: solo.id, at: practice.time("2026-11-25"))
    try store.recordPurchase(SessionPurchase(date: "2026-11-24", sessions: 1, amount: 7_500), clientID: solo.id)
    let plan = SessionPricing.Plan(name: "Example", prices: [.init(duration: 60, people: 1, cents: 7_500)])
    try practice.setPricing(in: store, plans: [plan])
    try store.recordAttendance(AttendanceInput(.attended), appointmentID: first.id)
    #expect(try store.sessionBalance(for: solo.id).remainingQuarterUnits == 0)
    try store.recordAttendance(AttendanceInput(.attended), appointmentID: second.id)
    let unpaid = try store.attendanceReview(appointmentID: second.id)
    #expect(unpaid.decision?.packagePayment == .needsPayment)

    let package = GroupPackage(duration: 60, people: 1)
    let quote = try #require(try store.groupPurchaseOffer(for: solo.id).quote(package, sessions: 1, date: "2026-11-26"))
    let purchaseID = UUID()
    try store.recordGroupPurchase(quote, for: solo.id, id: purchaseID)
    let replacement = AttendanceInput(.attended)
    let impact = try store.previewAttendanceCorrection(appointmentID: second.id, expectedHeads: unpaid.headIDs,
                                                        replacement: replacement)
    let requestID = UUID()
    for connection in [store, try practice.open()] {
        try connection.correctAttendance(appointmentID: second.id, expectedHeads: unpaid.headIDs,
                                         replacement: replacement, note: "Applied prepaid session",
                                         expectedImpact: impact, id: requestID)
    }
    #expect(try store.soloPackages(clientID: solo.id).balances == [package: 0])
    #expect(try store.sessionBalance(for: solo.id).remainingQuarterUnits == 0)
    #expect(try store.attendanceReview(appointmentID: second.id).decision?.packagePayment == .prepaid(purchaseID))
    #expect(try store.sessionLog(for: solo.id).filter { $0.id == .visit(second.id) }.count == 1)
}

@Test func competingSoloVisitsCannotSilentlySpendTheSamePackageSession() throws {
    let practice = GroupPractice()
    let store = try practice.open()
    let solo = try store.addClient(name: "Jamie Example")
    let first = try store.book(clientID: solo.id, at: practice.time("2026-11-23"))
    let second = try store.book(clientID: solo.id, at: practice.time("2026-11-24"))
    let third = try store.book(clientID: solo.id, at: practice.time("2026-11-25"))
    let plan = SessionPricing.Plan(name: "Example", prices: [.init(duration: 60, people: 1, cents: 7_500)])
    try practice.setPricing(in: store, plans: [plan])
    let package = GroupPackage(duration: 60, people: 1)
    let quote = try #require(try store.groupPurchaseOffer(for: solo.id).quote(package, sessions: 1, date: "2026-11-26"))
    let purchaseID = UUID()
    try store.recordGroupPurchase(quote, for: solo.id, id: purchaseID)

    let attended = AttendanceInput(.attended)
    try store.reconcileAttendance([first.id: attended, second.id: attended])
    let firstTwo = [first.id, second.id]
    let reviews = try store.attendanceReviews()
    let coveredID = try #require(firstTwo.first { reviews[$0]?.decision?.packagePayment == .prepaid(purchaseID) })
    let unpaidID = try #require(firstTwo.first { $0 != coveredID })
    #expect(reviews[unpaidID]?.decision?.packagePayment == .needsPayment)
    #expect(try store.soloPackages(clientID: solo.id).balances == [package: 0])

    let competing = AttendanceDecision(input: attended, scheduled: third.time, regularValue: 0, guestValue: 0,
                                       guestUsage: .none, policyRevision: nil, packagePayment: .prepaid(purchaseID))
    let operation = OutcomeOperation(appointmentID: third.id, decision: competing)
    let entry = LedgerEntry(clientID: solo.id, recordedAt: try practice.time("2026-11-26").start, fact: .outcome(operation))
    try store.replayLedgerEntries([entry, entry])
    let reopened = try practice.open()
    #expect(try reopened.attendanceReview(appointmentID: coveredID).hasLedgerConflict)
    #expect(try reopened.attendanceReview(appointmentID: third.id).hasLedgerConflict)
    #expect(try reopened.soloPackages(clientID: solo.id).balances == [package: 0])
    try reopened.correctAttendance(appointmentID: third.id, expectedHeads: [entry.id], replacement: nil,
                                   note: "Cleared attendance")
    #expect(try !reopened.attendanceReview(appointmentID: coveredID).hasLedgerConflict)
    #expect(try reopened.attendanceReview(appointmentID: third.id).decision == nil)
    #expect(try reopened.soloPackages(clientID: solo.id).balances == [package: 0])
}

@Test func groupPurchaseRequotesStalePricingAndRollsBackAnInterruptedOutboxWrite() throws {
    let practice = GroupPractice()
    let store = try practice.open()
    let peer = try practice.open()
    let oldPlan = SessionPricing.Plan(id: practice.plan.id, name: practice.plan.name, prices: [
        .init(duration: 90, people: 2, cents: 10_000),
    ])
    let dated = "2026-11-26"
    let oldPricing = SessionPricing(durations: [90], maximumPeople: 2, plans: [oldPlan])
    let pricingID = try store.saveSessionPricing(oldPricing, expectedRevisionID: nil)
    let first = try store.addClient(name: "Jamie Example")
    let second = try store.addClient(name: "Robin Example")
    let group = try store.createClientGroup(memberIDs: [first.id, second.id], defaults: practice.defaults)
    let package = GroupPackage(duration: 90, people: 2)
    let original = try #require(try store.groupPurchaseOffer(for: first.id).quote(package, sessions: 1, date: dated))
    let newerPlan = SessionPricing.Plan(id: oldPlan.id, name: oldPlan.name, prices: [
        .init(duration: 90, people: 2, cents: 8_100),
    ])
    try peer.saveSessionPricing(SessionPricing(durations: [90], maximumPeople: 2, plans: [newerPlan], taxBasisPoints: 1_200),
                                expectedRevisionID: pricingID)
    let id = UUID()
    let result = try store.recordGroupPurchase(original, for: first.id, id: id)
    guard case .review(let updated) = result else {
        Issue.record("The stale quote was recorded.")
        return
    }
    #expect(try peer.groupPurchaseHistory(groupID: group.id).isEmpty)
    let confirmed = try #require(updated.quote(package, sessions: 10, date: dated))
    #expect(confirmed.charge == 81_000)
    #expect(confirmed.includedTax == 8_679)
    #expect(confirmed.beforeTax == 72_321)
    let db = try DatabaseQueue(path: practice.database.path)
    try db.write { try $0.execute(sql: """
        CREATE TRIGGER fail_group_purchase_outbox BEFORE INSERT ON ledger_outbox
        BEGIN SELECT RAISE(ABORT, 'test interruption'); END
        """) }
    #expect(throws: DatabaseError.self) {
        try store.recordGroupPurchase(confirmed, for: first.id, id: id)
    }
    #expect(try peer.groupPurchaseHistory(groupID: group.id).isEmpty)
    try db.write { try $0.execute(sql: "DROP TRIGGER fail_group_purchase_outbox") }
    #expect(try store.recordGroupPurchase(confirmed, for: first.id, id: id) == .recorded)
    #expect(try peer.recordGroupPurchase(confirmed, for: second.id, id: id) == .recorded)
    let history = try peer.groupPurchaseHistory(groupID: group.id)
    #expect(history.map(\.id) == [id])
    #expect(history.map(\.purchase) == [confirmed])
    #expect(try db.read {
        try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM ledger_outbox WHERE op_id = ?", arguments: [id])
    } == 1)
}

@Test func addingMembersKeepsBookedRostersAndSharesTheScheduleAndPackages() throws {
    let practice = GroupPractice()
    let store = try practice.open()
    let plan = SessionPricing.Plan(id: practice.plan.id, name: practice.plan.name, prices: [
        .init(duration: 90, people: 2, cents: 9_500), .init(duration: 90, people: 3, cents: 12_000),
    ])
    try practice.setPricing(in: store, capacity: 3, plans: [plan])
    let first = try store.addClient(name: "Jamie Example")
    let second = try store.addClient(name: "Robin Example")
    let third = try store.addClient(name: "Sam Example")
    let fourth = try store.addClient(name: "Pat Example")
    let group = try store.createClientGroup(memberIDs: [first.id, second.id], defaults: practice.defaults)
    let bookedTime = try practice.time("2026-11-30", duration: 60)
    let nextTime = try practice.time("2026-12-07", duration: 60)
    let slot = try store.addGroupStandingSlot(groupID: group.id, expectedRevisionID: group.revisionID, startingAt: bookedTime)
    let booked = try store.bookStandingVisit(slotID: slot.id, on: bookedTime.start)
    let stale = try #require(slot.visit(on: nextTime.start))
    let offer = try store.groupPurchaseOffer(for: first.id)
    let purchase = try #require(offer.quote(.init(duration: 90, people: 2), sessions: 10, date: "2026-11-26"))
    try store.recordGroupPurchase(purchase, for: first.id)

    let peer = try practice.open()
    let db = try DatabaseQueue(path: practice.database.path)
    try db.write { try $0.execute(sql: """
        CREATE TRIGGER fail_roster_outbox BEFORE INSERT ON client_group_outbox
        BEGIN SELECT RAISE(ABORT, 'test interruption'); END
        """) }
    #expect(throws: DatabaseError.self) {
        try store.updateGroupDefaults(groupID: group.id, expectedRevisionID: group.revisionID,
                                      defaults: group.defaults, adding: [third.id])
    }
    #expect(try peer.clientGroups() == [group])
    try db.write { try $0.execute(sql: "DROP TRIGGER fail_roster_outbox") }
    let updated = try store.updateGroupDefaults(groupID: group.id, expectedRevisionID: group.revisionID,
                                                defaults: group.defaults, adding: [third.id])
    #expect(try store.updateGroupDefaults(groupID: group.id, expectedRevisionID: group.revisionID,
                                          defaults: group.defaults, adding: [third.id]) == updated)
    #expect(try practice.groupOutboxCount() == 3)
    #expect(throws: ClientGroupError.groupChanged) {
        try peer.updateGroupDefaults(groupID: group.id, expectedRevisionID: group.revisionID,
                                     defaults: group.defaults, adding: [fourth.id])
    }
    #expect(throws: ClientGroupError.capacityExceeded) {
        try peer.updateGroupDefaults(groupID: group.id, expectedRevisionID: updated.revisionID,
                                     defaults: group.defaults, adding: [fourth.id])
    }

    let reopened = try practice.open()
    #expect(try reopened.appointments(for: third.id).isEmpty)
    #expect(try reopened.appointments(for: first.id) == [booked])
    #expect(try reopened.standingSlots(for: third.id).first?.group?.members == [first, second, third])
    #expect(throws: BookingError.appointmentChanged) { try reopened.bookStandingVisits([stale]) }
    let current = try #require(try reopened.projectedStandingVisits(on: nextTime.start).first)
    #expect(current.id == stale.id)
    #expect(current.time == stale.time)
    #expect(try reopened.bookStandingVisits([current]).first?.group == updated.roster)
    let updatedOffer = try reopened.groupPurchaseOffer(for: third.id)
    #expect(updatedOffer.group?.members.count == 3)
    #expect(updatedOffer.group?.defaults.duration == 90)
    #expect(try reopened.groupPurchaseHistory(groupID: updated.id).map(\.purchase) == [purchase])

    let root = try #require(try reopened.bookingHistory(appointmentID: booked.id).first)
    let historicalConfirmation = BookingOperation(appointmentID: booked.id, clientID: first.id, kind: .confirm,
                                                  time: booked.time, predecessors: [root.id], standingSlotID: slot.id,
                                                  occurrenceDate: bookedTime.civilDate, recordedAt: bookedTime.start,
                                                  group: booked.group)
    try reopened.replayBookingOperations([historicalConfirmation])
    #expect(try reopened.bookingStates().first { $0.id == booked.id }?.phase == .confirmed)
    #expect(try reopened.appointments(for: first.id).first?.group == group.roster)
}

@Test func removingFirstGroupMemberKeepsBookedRostersTheSeriesAndThePackages() throws {
    let practice = GroupPractice()
    let original = try practice.open(asOf: "2026-12-15")
    let doubles = GroupPackage(duration: 90, people: 2)
    let plan = SessionPricing.Plan(id: practice.plan.id, name: practice.plan.name, prices: [
        .init(duration: 90, people: 2, cents: 9_500),
    ])
    try practice.setPricing(in: original, plans: [plan])
    let departing = try original.addClient(name: "Jamie Example")
    let remaining = try original.addClient(name: "Robin Example")
    let group = try original.createClientGroup(memberIDs: [departing.id, remaining.id], defaults: practice.defaults)
    let time = try practice.time("2026-11-30", duration: 90)
    let next = try practice.time("2026-12-07", duration: 90)
    let slot = try original.addGroupStandingSlot(groupID: group.id, expectedRevisionID: group.revisionID, startingAt: time)
    let booked = try original.bookStandingVisit(slotID: slot.id, on: time.start)
    try original.setBookingConfirmation(true, for: booked)
    let oldProposal = try #require(original.projectedStandingVisits(on: next.start).first)
    let offer = try original.groupPurchaseOffer(for: departing.id)
    let purchase = try #require(offer.quote(doubles, sessions: 3, date: "2026-11-26"))
    try original.recordGroupPurchase(purchase, for: departing.id)

    let db = try DatabaseQueue(path: practice.database.path)
    // Reopen these records with the migration that first supports removal.
    try db.write { try $0.execute(sql: """
        DROP TABLE client_group_revision_member;
        DELETE FROM grdb_migrations WHERE identifier = 'client-group-revision-rosters';
        """) }
    let store = try practice.open(asOf: "2026-12-15")
    let peer = try practice.open(asOf: "2026-12-15")
    try db.write { try $0.execute(sql: """
        CREATE TRIGGER fail_group_removal_outbox BEFORE INSERT ON client_group_outbox
        BEGIN SELECT RAISE(ABORT, 'test interruption'); END
        """) }
    func remove() throws -> ClientGroup {
        try store.updateGroupDefaults(groupID: group.id, expectedRevisionID: group.revisionID,
                                      defaults: group.defaults, removing: departing.id)
    }
    #expect(throws: DatabaseError.self) { try remove() }
    #expect(try peer.clientGroups() == [group])
    try db.write { try $0.execute(sql: "DROP TRIGGER fail_group_removal_outbox") }
    let saved = try remove()
    #expect(try remove() == saved)
    #expect(try practice.groupOutboxCount() == 3)
    #expect(throws: ClientGroupError.groupChanged) {
        try peer.updateGroupDefaults(groupID: group.id, expectedRevisionID: group.revisionID,
                                     defaults: group.defaults, removing: remaining.id)
    }
    #expect(throws: ClientGroupError.keepGroupMember) {
        try store.updateGroupDefaults(groupID: group.id, expectedRevisionID: saved.revisionID,
                                      defaults: group.defaults, removing: remaining.id)
    }

    let reopened = try practice.open(asOf: "2026-12-15")
    #expect(try reopened.clientGroups() == [saved])
    #expect(saved.members == [remaining])
    #expect(try reopened.appointments(for: departing.id) == [booked])
    #expect(try reopened.appointments(for: remaining.id) == [booked])
    #expect(try reopened.bookingStates().first { $0.id == booked.id }?.phase == .confirmed)
    #expect(try reopened.standingSlots(for: departing.id).isEmpty)
    #expect(try reopened.standingSlots(for: remaining.id).map(\.id) == [slot.id])
    #expect(try reopened.groupPurchaseOffer(for: remaining.id).group?.id == group.id)
    #expect(try reopened.groupPackages(groupID: group.id).balances == [doubles: 3])
    #expect(try reopened.groupPurchaseHistory(groupID: group.id).map(\.purchase) == [purchase])
    #expect(throws: BookingError.appointmentChanged) { try reopened.bookStandingVisits([oldProposal]) }
    let proposal = try #require(reopened.projectedStandingVisits(on: next.start).first)
    #expect(proposal.id == oldProposal.id)
    #expect(proposal.time == next)
    let single = try #require(reopened.bookStandingVisits([proposal]).first)
    #expect(single.group == saved.roster)

    let historical = try reopened.groupAttendanceSession(for: booked)
    let both = try reopened.previewGroupAttendance([departing.id, remaining.id], in: historical)
    try reopened.saveGroupAttendance(both, in: historical)
    #expect(try reopened.sessionLog(for: departing.id).map(\.activity) == [.groupVisit(both.operation)])
    let solo = try reopened.groupAttendanceSession(for: single)
    let one = try reopened.previewGroupAttendance([remaining.id], in: solo)
    #expect(one.selectedPackage == doubles)
    try reopened.saveGroupAttendance(one, in: solo)
    #expect(try reopened.groupPackages(groupID: group.id).balances == [doubles: 1])
    #expect(try reopened.sessionLog(for: remaining.id).map(\.activity) == [.groupVisit(one.operation), .groupVisit(both.operation)])
}

@Test func soloScheduleHandoverKeepsBookedMovedAndSkippedOccurrences() throws {
    let practice = GroupPractice()
    let store = try practice.open()
    let peer = try practice.open()
    try practice.setPricing(in: store)
    let solo = try store.addClient(name: "Jamie Example")
    let partner = try store.addClient(name: "Robin Example")
    let members = [solo.id, partner.id]
    let today = try practice.time("2026-11-26")
    let confirmedDay = try practice.time("2026-12-03")
    let movedDay = try practice.time("2026-12-10")
    let movedTime = try practice.time("2026-12-10", minute: 1_020)
    let skippedDay = try practice.time("2026-12-17")
    let later = try practice.time("2026-12-24")
    let slot = try store.addStandingSlot(clientID: solo.id, startingAt: today)
    let confirmed = try store.bookStandingVisit(slotID: slot.id, on: confirmedDay.start)
    try store.setBookingConfirmation(true, for: confirmed)
    let moved = try store.moveStandingVisit(slotID: slot.id, on: movedDay.start, to: movedTime)
    let skipped = try #require(slot.visit(on: skippedDay.start))
    try store.cancelStandingVisit(slotID: slot.id, on: skippedDay.start, reason: "Skipped for testing")
    let previousProposal = try #require(slot.visit(on: later.start))

    #expect(throws: ClientGroupError.memberHasStandingAppointments) {
        try store.createClientGroup(memberIDs: members, defaults: practice.defaults)
    }
    let stale = try #require(try store.groupScheduleHandover(for: solo.id))
    let nextDay = try practice.time("2026-11-27", minute: 600)
    let secondSlot = try peer.addStandingSlot(clientID: solo.id, startingAt: nextDay)
    #expect(throws: ClientGroupError.scheduleHandoverChanged) {
        try store.createClientGroup(memberIDs: members, defaults: practice.defaults, handingOver: stale)
    }
    let handover = try #require(try store.groupScheduleHandover(for: solo.id))
    #expect(handover.effectiveDate == nextDay.civilDate)
    #expect(handover.slots == [slot, secondSlot])
    let db = try DatabaseQueue(path: practice.database.path)
    try db.write { try $0.execute(sql: """
        CREATE TRIGGER fail_schedule_handover BEFORE INSERT ON client_group_schedule_handover
        BEGIN SELECT RAISE(ABORT, 'test interruption'); END
        """) }
    func createGroup() throws -> ClientGroup {
        try store.createClientGroup(memberIDs: members, defaults: practice.defaults, handingOver: handover)
    }
    #expect(throws: DatabaseError.self) { try createGroup() }
    #expect(try peer.clientGroups().isEmpty)
    #expect(try peer.standingSlots(for: solo.id) == [slot, secondSlot])
    #expect(try practice.groupOutboxCount() == 0)
    try db.write { try $0.execute(sql: "DROP TRIGGER fail_schedule_handover") }
    let group = try createGroup()
    #expect(throws: ClientGroupError.scheduleHandoverChanged) { try createGroup() }
    #expect(try practice.groupOutboxCount() == 1)
    #expect(try db.read {
        try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM client_group_schedule_handover WHERE revision_id = ?",
                         arguments: [group.revisionID])
    } == 2)

    let reopened = try practice.open()
    #expect(try reopened.standingSlots(for: partner.id).map(\.id) == [slot.id, secondSlot.id])
    #expect(try reopened.standingSlots(for: solo.id).map(\.groupStartsOn) == [handover.effectiveDate, handover.effectiveDate])
    let todayProposal = try #require(slot.visit(on: today.start))
    #expect(try reopened.projectedStandingVisits(on: today.start) == [todayProposal])
    #expect(try reopened.projectedStandingVisits(on: nextDay.start).map { $0.slot.group?.id } == [group.id])
    #expect(try reopened.appointments(for: solo.id) == [confirmed, moved])
    #expect(try reopened.appointments(for: partner.id).isEmpty)
    #expect(try reopened.bookingStates().first { $0.id == confirmed.id }?.phase == .confirmed)
    #expect(try reopened.bookingStates().first { $0.id == skipped.id }?.phase == .cancelled)
    for day in [confirmedDay, movedDay, skippedDay] {
        #expect(try reopened.projectedStandingVisits(on: day.start).isEmpty)
    }
    #expect(throws: BookingError.appointmentChanged) { try reopened.bookStandingVisits([previousProposal]) }
    let proposals = try reopened.projectedStandingVisits(on: later.start)
    #expect(proposals.map(\.id) == [previousProposal.id])
    let next = try #require(proposals.first)
    #expect(next.time == later)
    #expect(next.slot.group?.roster == group.roster)
    let newBooking = try #require(reopened.bookStandingVisits([next]).first)
    #expect(newBooking.group == group.roster)

    let historical = BookingOperation(appointmentID: newBooking.id, clientID: solo.id, kind: .create, time: later,
                                      standingSlotID: slot.id, occurrenceDate: later.civilDate, recordedAt: today.start)
    try reopened.replayBookingOperations([historical])
    let conflict = try #require(reopened.bookingStates().first { $0.id == next.id })
    #expect(conflict.phase == .conflict)
    #expect(conflict.heldTimes == [later])
    try reopened.resolveBookingConflict(appointmentID: conflict.id, expectedHeads: conflict.headIDs,
                                        choosing: historical.id)
    #expect(try reopened.appointments().last?.id == historical.appointmentID)
    #expect(try reopened.appointments().last?.group == nil)
}

@Test func weekBookingRechecksHandedOverAndAlreadyBookedRostersAtomically() throws {
    let practice = GroupPractice()
    let store = try practice.open()
    let peer = try practice.open()
    try practice.setPricing(in: store)
    let solo = try store.addClient(name: "Jamie Example")
    let partner = try store.addClient(name: "Robin Example")
    let first = try practice.time("2026-11-26")
    let next = try practice.time("2026-11-27")
    let last = try practice.time("2026-12-02")
    let firstSlot = try store.addStandingSlot(clientID: solo.id, startingAt: first)
    let nextSlot = try store.addStandingSlot(clientID: solo.id, startingAt: next)
    let original = try store.previewStandingBookings(firstDate: first.start, lastDate: last.start)
    #expect(original.map(\.visit.slot.id) == [firstSlot.id, nextSlot.id])
    #expect(original.allSatisfy { $0.issue == nil && $0.visit.slot.group == nil })

    let handover = try #require(try peer.groupScheduleHandover(for: solo.id))
    let group = try peer.createClientGroup(memberIDs: [solo.id, partner.id], defaults: practice.defaults,
                                          handingOver: handover)
    #expect(throws: BookingError.appointmentChanged) { try store.bookStandingVisits(original.map(\.visit)) }
    #expect(try store.bookingStates().isEmpty)

    let reviewed = try store.previewStandingBookings(firstDate: first.start, lastDate: last.start)
    #expect(reviewed.map(\.visit.id) == original.map(\.visit.id))
    #expect(reviewed.map { $0.visit.slot.group?.roster } == [nil, group.roster])
    let sharedVisit = try #require(reviewed.last?.visit)
    // A peer saved the original solo visit before learning about the handover.
    let historical = BookingOperation(appointmentID: sharedVisit.id, clientID: solo.id, kind: .create,
                                      time: next, standingSlotID: nextSlot.id, occurrenceDate: next.civilDate,
                                      recordedAt: first.start)
    try peer.replayBookingOperations([historical])
    #expect(throws: BookingError.appointmentChanged) { try store.bookStandingVisits(reviewed.map(\.visit)) }
    #expect(try store.bookingStates().map(\.id) == [historical.appointmentID])
    let refreshed = try store.previewStandingBookings(firstDate: first.start, lastDate: last.start)
    #expect(refreshed.map(\.visit.id) == [reviewed[0].visit.id])
    let booked = try store.bookStandingVisits(refreshed.map(\.visit))
    #expect(booked.count == 1)
    #expect(try store.bookStandingVisits(refreshed.map(\.visit)) == booked)
    #expect(try practice.open().appointments().map(\.group) == [nil, nil])
}

@Test func groupAttendanceChoosesExactLengthAndHeadcountAndCorrectsBothLogsAndLedger() throws {
    let practice = GroupPractice()
    let store = try practice.open(asOf: "2026-12-15")
    let singles = GroupPackage(duration: 90, people: 1)
    let doubles = GroupPackage(duration: 90, people: 2)
    let plan = SessionPricing.Plan(id: practice.plan.id, name: practice.plan.name, prices: [
        .init(duration: 90, people: 1, cents: 7_500), .init(duration: 90, people: 2, cents: 10_000),
    ])
    try practice.setPricing(in: store, plans: [plan])
    let jack = try store.addClient(name: "Jack Example")
    let karen = try store.addClient(name: "Karen Example")
    let group = try store.createClientGroup(memberIDs: [jack.id, karen.id], defaults: practice.defaults)
    let offer = try store.groupPurchaseOffer(for: jack.id)
    let newer = try #require(offer.quote(singles, sessions: 1, date: "2026-11-20"))
    let older = try #require(offer.quote(singles, sessions: 1, date: "2026-11-10"))
    let shared = try #require(offer.quote(doubles, sessions: 2, date: "2026-11-20"))
    let earlyID = UUID()
    let doubleID = UUID()
    try store.recordGroupPurchase(newer, for: jack.id)
    try store.recordGroupPurchase(older, for: jack.id, id: earlyID)
    try store.recordGroupPurchase(shared, for: karen.id, id: doubleID)

    let time = try practice.time("2026-11-30", duration: 90)
    let slot = try store.addGroupStandingSlot(groupID: group.id, expectedRevisionID: group.revisionID, startingAt: time)
    let booked = try store.bookStandingVisit(slotID: slot.id, on: time.start)
    let session = try store.groupAttendanceSession(for: booked)
    let preview = try store.previewGroupAttendance([jack.id], in: session)
    #expect(try store.groupPackages(groupID: group.id).balances == [singles: 2, doubles: 2])
    #expect(preview.operation.decision?.purchaseID == earlyID)
    #expect(preview.selectedPackage == singles)
    #expect(try store.sessionLog(for: jack.id).isEmpty)
    try store.saveGroupAttendance(preview, in: session)
    #expect(try store.groupPackages(groupID: group.id).balances == [singles: 1, doubles: 2])
    #expect(try store.sessionLog(for: jack.id).map(\.activity) == [.groupVisit(preview.operation)])
    #expect(try store.sessionLog(for: karen.id).isEmpty)
    #expect(throws: BookingError.visitHasRecordedOutcome) {
        try store.cancel(appointmentID: booked.id, reason: "Checked attended lock")
    }

    let edit = try store.groupAttendanceSession(for: booked)
    let both = try store.previewGroupAttendance([jack.id, karen.id], in: edit)
    #expect(both.previousPackage == singles)
    #expect(both.operation.decision?.purchaseID == doubleID)
    try store.saveGroupAttendance(both, in: edit)
    let reopened = try practice.open(asOf: "2026-12-15")
    #expect(try reopened.groupPackages(groupID: group.id).balances == [singles: 2, doubles: 1])
    #expect(try reopened.sessionLog(for: jack.id).map(\.activity) == [.groupVisit(both.operation)])
    #expect(try reopened.sessionLog(for: karen.id).map(\.activity) == [.groupVisit(both.operation)])
    #expect(try reopened.sessionBalance(for: jack.id).usedQuarterUnits == 0)

    let unmatchedTime = try practice.time("2026-12-02", duration: 60)
    let unmatchedSlot = try store.addGroupStandingSlot(groupID: group.id, expectedRevisionID: group.revisionID,
                                                       startingAt: unmatchedTime)
    let unmatched = try store.bookStandingVisit(slotID: unmatchedSlot.id, on: unmatchedTime.start)
    let uncovered = try reopened.groupAttendanceSession(for: unmatched)
    let uncoveredPreview = try reopened.previewGroupAttendance([karen.id], in: uncovered)
    #expect(uncoveredPreview.operation.decision?.needsPayment == true)
    try reopened.saveGroupAttendance(uncoveredPreview, in: uncovered)
    #expect(try reopened.groupPackages(groupID: group.id).balances == [singles: 2, doubles: 1])
    #expect(try reopened.sessionLog(for: karen.id).first?.activity == .groupVisit(uncoveredPreview.operation))
    #expect(try reopened.sessionLog(for: jack.id).count == 1)

    let clearSession = try reopened.groupAttendanceSession(for: booked)
    let clear = try reopened.previewGroupAttendance(nil, in: clearSession)
    try reopened.saveGroupAttendance(clear, in: clearSession)
    #expect(try reopened.groupPackages(groupID: group.id).balances == [singles: 2, doubles: 2])
    #expect(try reopened.sessionLog(for: jack.id).isEmpty)
    #expect(try reopened.sessionLog(for: karen.id).count == 1)
}

@Test func applyingPrepaidSessionKeepsTheAttendanceAndDebitsOnce() throws {
    let practice = GroupPractice()
    let store = try practice.open(asOf: "2026-12-15")
    let peer = try practice.open(asOf: "2026-12-15")
    let doubles = GroupPackage(duration: 90, people: 2)
    let plan = SessionPricing.Plan(id: practice.plan.id, name: practice.plan.name, prices: [
        .init(duration: 90, people: 2, cents: 10_000),
    ])
    try practice.setPricing(in: store, plans: [plan])
    let first = try store.addClient(name: "Jamie Example")
    let second = try store.addClient(name: "Robin Example")
    let absent = try store.addClient(name: "Casey Example")
    let attendees: Set<UUID> = [first.id, second.id]
    let group = try store.createClientGroup(memberIDs: [first.id, second.id, absent.id], defaults: practice.defaults)
    let time = try practice.time("2026-11-30", duration: 90)
    let slot = try store.addGroupStandingSlot(groupID: group.id, expectedRevisionID: group.revisionID, startingAt: time)
    let booking = try store.bookStandingVisit(slotID: slot.id, on: time.start)
    let initial = try store.groupAttendanceSession(for: booking)
    let unpaid = try store.previewGroupAttendance(attendees, in: initial)
    try store.saveGroupAttendance(unpaid, in: initial)
    let session = try store.groupAttendanceSession(for: booking)
    let originalLog = try #require(store.sessionLog(for: first.id).first)
    let withoutCredit = try store.previewGroupPrepaidSession(in: session)
    #expect(withoutCredit.selectedPackage == nil)
    #expect(try store.saveGroupAttendance(withoutCredit, in: session) == .review(withoutCredit))
    #expect(try store.groupAttendanceSession(for: booking) == session)

    let offer = try store.groupPurchaseOffer(for: first.id)
    let laterPurchase = try #require(offer.quote(doubles, sessions: 1, date: "2026-12-08"))
    try store.recordGroupPurchase(laterPurchase, for: first.id)
    let preview = try store.previewGroupPrepaidSession(in: session)
    #expect(preview.selectedPackage == doubles)
    #expect(preview.operation.decision?.attendeeIDs == attendees)
    #expect(try store.previewGroupAttendance(attendees, in: session).selectedPackage == nil)

    let olderPurchase = try #require(offer.quote(doubles, sessions: 1, date: "2026-12-01"))
    let purchaseID = UUID()
    try peer.recordGroupPurchase(olderPurchase, for: second.id, id: purchaseID)
    let requestID = UUID()
    guard case .review(let updated) = try store.saveGroupAttendance(preview, in: session, id: requestID) else {
        Issue.record("The changed purchase was applied without review.")
        return
    }
    #expect(updated.operation.decision?.purchaseID == purchaseID)
    #expect(try store.groupPackages(groupID: group.id).balances[doubles] == 2)
    #expect(try store.groupAttendanceReviews()[booking.id]?.decision?.needsPayment == true)

    let saved = try store.saveGroupAttendance(updated, in: session, id: requestID)
    let reopened = try practice.open(asOf: "2026-12-15")
    #expect(try reopened.saveGroupAttendance(updated, in: session, id: requestID) == saved)
    #expect(throws: AttendanceError.outcomeChanged) {
        try peer.saveGroupAttendance(updated, in: session)
    }
    #expect(try reopened.groupAttendanceReviews()[booking.id]?.decision?.needsPayment == false)
    #expect(try reopened.groupPackages(groupID: group.id).balances[doubles] == 1)
    for attendee in attendees {
        let log = try reopened.sessionLog(for: attendee)
        #expect(log.map(\.id) == [originalLog.id])
        #expect(log.map(\.date) == [originalLog.date])
        #expect(log.map(\.activity) == [.groupVisit(updated.operation)])
    }
    #expect(try reopened.sessionLog(for: absent.id).isEmpty)
    #expect(try DatabaseQueue(path: practice.database.path).read {
        try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM ledger_outbox WHERE op_id = ?", arguments: [requestID])
    } == 1)
}

@Test func groupAttendanceRechecksCreditsAndSavesOnceAfterOutboxFailure() throws {
    let practice = GroupPractice()
    let store = try practice.open(asOf: "2026-12-15")
    let peer = try practice.open(asOf: "2026-12-15")
    let double = GroupPackage(duration: 90, people: 2)
    let triple = GroupPackage(duration: 90, people: 3)
    let plan = SessionPricing.Plan(id: practice.plan.id, name: practice.plan.name, prices: [
        .init(duration: 90, people: 2, cents: 10_000), .init(duration: 90, people: 3, cents: 13_000),
    ])
    try practice.setPricing(in: store, plans: [plan])
    let first = try store.addClient(name: "Jamie Example")
    let second = try store.addClient(name: "Robin Example")
    let group = try store.createClientGroup(memberIDs: [first.id, second.id], defaults: practice.defaults)
    let offer = try store.groupPurchaseOffer(for: first.id)
    for package in [triple, double] {
        try store.recordGroupPurchase(#require(offer.quote(package, sessions: 1, date: "2026-11-20")), for: first.id)
    }

    let monday = try practice.time("2026-11-30", duration: 90)
    let slot = try store.addGroupStandingSlot(groupID: group.id, expectedRevisionID: group.revisionID, startingAt: monday)
    let a = try store.bookStandingVisit(slotID: slot.id, on: monday.start)
    let b = try store.bookStandingVisit(slotID: slot.id, on: practice.time("2026-12-07").start)
    let sessionA = try store.groupAttendanceSession(for: a)
    let sessionB = try peer.groupAttendanceSession(for: b)
    let previewA = try store.previewGroupAttendance([first.id], in: sessionA)
    let previewB = try peer.previewGroupAttendance([first.id], in: sessionB)
    #expect(previewA.selectedPackage == double)
    #expect(previewB.selectedPackage == double)
    try store.saveGroupAttendance(previewA, in: sessionA)
    let requestID = UUID()
    guard case .review(let updated) = try peer.saveGroupAttendance(previewB, in: sessionB, id: requestID) else {
        Issue.record("A stale package was recorded.")
        return
    }
    #expect(updated.selectedPackage == triple)
    #expect(try peer.groupAttendanceReviews()[b.id] == nil)

    let db = try DatabaseQueue(path: practice.database.path)
    try db.write { try $0.execute(sql: """
        CREATE TRIGGER fail_group_attendance_outbox BEFORE INSERT ON ledger_outbox
        BEGIN SELECT RAISE(ABORT, 'test interruption'); END
        """) }
    #expect(throws: DatabaseError.self) { try peer.saveGroupAttendance(updated, in: sessionB, id: requestID) }
    #expect(try store.groupPackages(groupID: group.id).balances == [double: 0, triple: 1])
    #expect(try store.sessionLog(for: first.id).count == 1)
    try db.write { try $0.execute(sql: "DROP TRIGGER fail_group_attendance_outbox") }
    let saved = try peer.saveGroupAttendance(updated, in: sessionB, id: requestID)
    #expect(try peer.saveGroupAttendance(updated, in: sessionB, id: requestID) == saved)
    #expect(try store.groupPackages(groupID: group.id).balances == [double: 0, triple: 0])
    #expect(try store.sessionLog(for: first.id).count == 2)
    #expect(try db.read {
        try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM ledger_outbox WHERE op_id = ?", arguments: [requestID])
    } == 1)
}

@Test func replayedGroupAttendanceKeepsCompetingLastCreditClaimsForReview() throws {
    let practice = GroupPractice()
    let store = try practice.open(asOf: "2026-12-15")
    let package = GroupPackage(duration: 90, people: 2)
    let plan = SessionPricing.Plan(id: practice.plan.id, name: practice.plan.name, prices: [
        .init(duration: 90, people: 2, cents: 10_000),
    ])
    try practice.setPricing(in: store, plans: [plan])
    let first = try store.addClient(name: "Jamie Example")
    let second = try store.addClient(name: "Robin Example")
    let group = try store.createClientGroup(memberIDs: [first.id, second.id], defaults: practice.defaults)
    let offer = try store.groupPurchaseOffer(for: first.id)
    try store.recordGroupPurchase(#require(offer.quote(package, sessions: 1, date: "2026-11-20")), for: first.id)
    let monday = try practice.time("2026-11-30", duration: 90)
    let slot = try store.addGroupStandingSlot(groupID: group.id, expectedRevisionID: group.revisionID, startingAt: monday)
    let a = try store.bookStandingVisit(slotID: slot.id, on: monday.start)
    let b = try store.bookStandingVisit(slotID: slot.id, on: practice.time("2026-12-07").start)
    let aSession = try store.groupAttendanceSession(for: a)
    let bSession = try store.groupAttendanceSession(for: b)
    let aPreview = try store.previewGroupAttendance([first.id], in: aSession)
    let bPreview = try store.previewGroupAttendance([second.id], in: bSession)
    let time = try practice.time("2026-12-15").start
    let aEntry = LedgerEntry(clientID: nil, recordedAt: time, fact: .groupAttendance(aPreview.operation))
    let bEntry = LedgerEntry(clientID: nil, recordedAt: time, fact: .groupAttendance(bPreview.operation))
    try store.replayLedgerEntries([bEntry, aEntry])
    #expect(try store.groupAttendanceReviews()[a.id]?.hasPackageConflict == true)
    #expect(try store.groupAttendanceReviews()[b.id]?.hasPackageConflict == true)
    #expect(try store.groupPackages(groupID: group.id).balances[package] == 0)
    #expect(try store.sessionLog(for: first.id).first?.activity == .groupVisit(aPreview.operation))
    #expect(try store.sessionLog(for: second.id).first?.activity == .groupVisit(bPreview.operation))

    let review = try store.groupAttendanceSession(for: b)
    let resolve = try store.previewGroupAttendance([second.id], in: review)
    #expect(resolve.operation.decision?.needsPayment == true)
    try store.saveGroupAttendance(resolve, in: review)
    #expect(try store.groupAttendanceReviews()[a.id]?.needsReview == false)
    #expect(try store.groupAttendanceReviews()[b.id]?.decision?.needsPayment == true)
    #expect(try store.groupPackages(groupID: group.id).balances[package] == 0)
}

private final class GroupPractice {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let plan = SessionPricing.Plan(name: "Regular Example")
    var database: URL { directory.appending(path: "Practice.sqlite") }
    var defaults: GroupDefaults { GroupDefaults(planID: plan.id, duration: 90) }

    deinit { try? FileManager.default.removeItem(at: directory) }

    func open(asOf date: String = "2026-11-26") throws -> PracticeStore {
        let now = try time(date).start
        return try PracticeStore(url: database, initialTimeZone: .gmt, now: { now })
    }

    func time(_ date: String, minute: Int = 900, duration: Int = 60) throws -> AppointmentTime {
        try AppointmentTime(civilDate: date, minuteOfDay: minute, zone: .gmt, duration: duration)
    }

    func setPricing(in store: PracticeStore, capacity: Int = 4, plans: [SessionPricing.Plan]? = nil) throws {
        let pricing = SessionPricing(durations: [60, 90], maximumPeople: capacity, plans: plans ?? [plan])
        try store.saveSessionPricing(pricing, expectedRevisionID: nil)
    }

    func groupOutboxCount() throws -> Int {
        try DatabaseQueue(path: database.path).read {
            try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM client_group_outbox") ?? 0
        }
    }
}
