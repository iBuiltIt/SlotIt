import Foundation
import GRDB
import SlotItDomain
import SlotItStore
import Testing

@Test func overviewReportsAttendanceAndCurrentScheduleAcrossFourPeriodsWithoutWriting() throws {
    let fixture = OverviewPractice()
    let store = try fixture.open("2026-12-01", minute: 750)
    let plan = SessionPricing.Plan(name: "Regular Example", prices: [
        .init(duration: 60, people: 1, cents: 8_800),
        .init(duration: 60, people: 2, cents: 11_000),
    ])
    try store.saveSessionPricing(SessionPricing(durations: [45, 60], maximumPeople: 2, plans: [plan],
        discounts: [.init(maximumSessions: nil, basisPoints: 1_000)], taxBasisPoints: 1_000), expectedRevisionID: nil)
    let avery = try store.addClient(name: "Avery Example")
    let robin = try store.addClient(name: "Robin Example")
    let group = try store.createClientGroup(memberIDs: [avery.id, robin.id],
                                            defaults: .init(duration: 60, name: "Morning Partners"))

    let account = PackagePurchaseAccount.personal(avery.id)
    let offer = try store.packagePurchaseOffer(for: account)
    let receipt = try #require(offer.quote(GroupPackage(duration: 60, people: 2), sessions: 2, date: "2026-11-30"))
    #expect(receipt.beforeTax == 18_000)
    try store.recordPackagePurchase(receipt, for: account)
    let visited = try store.book(groupID: group.id, expectedRevisionID: group.revisionID,
                                 at: fixture.time("2026-12-01", minute: 540))
    let session = try store.groupAttendanceSession(for: visited)
    let preview = try store.previewGroupAttendance([avery.id, robin.id], in: session)
    _ = try store.saveGroupAttendance(preview, in: session)

    let unrecorded = try store.book(clientID: robin.id, at: fixture.time("2026-12-01", minute: 630))
    let running = try store.book(clientID: avery.id, at: fixture.time("2026-12-01", minute: 720))
    let unpriced = try store.book(clientID: robin.id, at: fixture.time("2026-12-01", minute: 840, duration: 45))
    let first = try fixture.time("2026-12-01", minute: 900)
    let standing = try store.addStandingSlot(clientID: avery.id, startingAt: first)
    let skipped = try fixture.time("2026-12-08", minute: 900)
    let booked = try fixture.time("2026-12-22", minute: 900)
    try store.cancelStandingVisit(slotID: standing.id, on: skipped.start, reason: "Out of town")
    _ = try store.saveTrainerBlock(civilDate: "2026-12-15", localMinutes: 900..<960)
    _ = try store.bookStandingVisit(slotID: standing.id, on: booked.start)

    let counts = try fixture.counts()
    let balances = try store.soloPackageBalances()
    let keyDate = "2026-12-01"
    let day = try store.practiceOverview(in: fixture.period(.day, keyDate))
    let week = try store.practiceOverview(in: fixture.period(.weekOfYear, keyDate))
    let month = try store.practiceOverview(in: fixture.period(.month, keyDate))
    let year = try store.practiceOverview(in: fixture.period(.year, keyDate))
    let nextYear = try store.practiceOverview(in: fixture.period(.year, "2027-01-01"))
    let cad = BillingCurrency.canadianDollar
    #expect(day.visits.count == 5)
    #expect(day.visits.first { $0.id == visited.id }?.totals.earned[cad] == 9_000)
    #expect(day.visits.first { $0.id == unrecorded.id }?.status == .awaitingAttendance)
    #expect(day.visits.first { $0.id == running.id }?.totals.expected[cad] == 8_000)
    #expect(day.visits.first { $0.id == unpriced.id }?.issues == [.price])
    #expect(day.totals.worked == 60)
    #expect(day.totals.remaining == 135)
    #expect(day.totals.elapsedInProgress == 30)
    #expect(day.totals.hoursTotal == 195)
    #expect(day.totals.earned[cad] == 9_000)
    #expect(day.totals.expected[cad] == 25_000)
    #expect(day.issueCounts == [.attendance: 1, .price: 1])
    #expect(day.refreshAt == fixture.cutoff.addingTimeInterval(60))
    #expect(week.totals == day.totals)
    #expect(month.totals.worked == 60)
    #expect(month.totals.remaining == 255)
    #expect(month.totals.expected[cad] == 41_000)
    #expect(month.breakdown.first { $0.id == .group(group.id) }?.totals.earned[cad] == 9_000)
    #expect(month.breakdown.first { $0.id == .client(avery.id) }?.totals.expected[cad] == 32_000)
    #expect(year.totals == month.totals)
    #expect(nextYear.visits.count == 52)
    #expect(nextYear.totals.expected[cad] == 416_000)
    for report in [week, month, year, nextYear] {
        #expect(Set(report.breakdown.flatMap(\.visits).map(\.id)) == Set(report.visits.map(\.id)))
        for subject in report.breakdown {
            #expect(subject.visits.allSatisfy { $0.subject == subject.id })
            #expect(subject.visits.map(\.id) == report.visits.filter { $0.subject == subject.id }.map(\.id))
            #expect(subject.totals.earned[cad, default: 0] ==
                    subject.visits.reduce(0) { $0 + $1.totals.earned[cad, default: 0] })
            #expect(subject.totals.expected[cad, default: 0] ==
                    subject.visits.reduce(0) { $0 + $1.totals.expected[cad, default: 0] })
        }
    }
    #expect(try fixture.counts() == counts)
    #expect(try store.soloPackageBalances() == balances)

    _ = try fixture.open("2026-12-01", minute: 780)
    let elapsed = try store.practiceOverview(in: fixture.period(.day, keyDate))
    #expect(elapsed.visits.first { $0.id == running.id }?.status == .awaitingAttendance)
    #expect(elapsed.totals.remaining == 105)
    #expect(elapsed.totals.earned[cad] == 9_000)
    #expect(elapsed.totals.expected[cad] == 17_000)
    #expect(try fixture.counts() == counts)
}

@Test func bookedGroupForecastUsesCurrentOwnersRateAndBookedRoster() throws {
    let fixture = OverviewPractice()
    let store = try fixture.open("2026-12-01", minute: 720)
    let standard = SessionPricing.Plan(name: "Standard", prices: [.init(duration: 60, people: 2, cents: 12_000)])
    let alternate = SessionPricing.Plan(name: "Alternate", prices: [.init(duration: 60, people: 2, cents: 15_000)])
    try store.saveSessionPricing(SessionPricing(durations: [60], maximumPeople: 3, plans: [standard, alternate]),
                                expectedRevisionID: nil)
    let owner = try store.addClientProfile(name: "Avery Example", details: .init(soloPricingPlanID: standard.id))
    let partner = try store.addClient(name: "Blair Example")
    let third = try store.addClientProfile(name: "Casey Example", details: .init(soloPricingPlanID: alternate.id))
    let group = try store.createClientGroup(memberIDs: [owner.client.id, partner.id],
                                            defaults: .init(duration: 60, name: "Morning Partners"))
    let time = try fixture.time("2027-02-01", minute: 600)
    let booked = try store.book(groupID: group.id, expectedRevisionID: group.revisionID, at: time)

    func checkForecast(cents: Int) throws {
        let counts = try fixture.counts()
        let expected = [BillingCurrency.canadianDollar: cents]
        for unit in [Calendar.Component.day, .weekOfYear] {
            let report = try store.practiceOverview(in: fixture.period(unit, time.civilDate))
            #expect(report.visits.map(\.id) == [booked.id])
            #expect(report.totals.remaining == 60)
            #expect(report.totals.expected == expected)
            #expect(report.breakdown.map(\.id) == [.group(group.id)])
            let subtotal = try #require(report.breakdown.first)
            #expect(subtotal.totals == report.totals)
            #expect(subtotal.visits.map(\.id) == [booked.id])
            #expect(subtotal.visits.first?.totals.expected == expected)
        }
        let current = try #require(try store.appointments().first { $0.id == booked.id })
        #expect(current.group?.members.map(\.id) == [owner.client.id, partner.id])
        #expect(try fixture.counts() == counts)
    }

    try checkForecast(cents: 12_000)
    let expanded = try store.updateGroupDefaults(groupID: group.id, expectedRevisionID: group.revisionID,
                                                  defaults: group.defaults, adding: [third.client.id])
    try checkForecast(cents: 12_000)
    _ = try store.transferGroupOwnership(groupID: group.id, expectedRevisionID: expanded.revisionID, to: third.client.id)
    try checkForecast(cents: 15_000)
}

@Test(arguments: [false, true])
func overviewCountsOnlyPlacedRepeats(monthlyIsBooked: Bool) throws {
    let fixture = OverviewPractice()
    let store = try fixture.open("2026-12-01", minute: 720)
    let plan = SessionPricing.Plan(name: "Standard", prices: [.init(duration: 60, people: 1, cents: 8_000)])
    try store.saveSessionPricing(SessionPricing(durations: [60], plans: [plan]), expectedRevisionID: nil)
    let monthlyClient = try store.addClient(name: "Monthly Example")
    let weeklyClient = try store.addClient(name: "Weekly Example")
    let monthly = try store.bookRepeatingAppointment(clientID: monthlyClient.id,
        startingAt: fixture.time("2027-01-01", minute: 600), recurrence: .monthlyDate)
    let collision = try fixture.time("2027-02-01", minute: 600)
    if monthlyIsBooked {
        _ = try store.bookStandingVisit(slotID: monthly.slot.id, on: collision.start)
    }
    let weekly = try store.bookRepeatingAppointment(clientID: weeklyClient.id,
        startingAt: fixture.time("2027-01-04", minute: 600), recurrence: .weekly)
    let counts = try fixture.counts()

    let previews = try store.previewStandingBookings(firstDate: collision.start, lastDate: collision.start)
    #expect(previews.count == (monthlyIsBooked ? 1 : 2))
    for preview in previews {
        let blocker = preview.visit.slot.id == weekly.slot.id ? monthlyClient : weeklyClient
        let issue = monthlyIsBooked ? ScheduleError.overlap(client: blocker.name) : .standingOverlap(client: blocker.name)
        #expect(preview.issue == issue)
        #expect(throws: issue) { try store.bookStandingVisit(slotID: preview.visit.slot.id, on: collision.start) }
        let log = try store.sessionVisits(for: preview.visit.slot.client.id, projecting: [collision.start])
        let row = try #require(log.first { $0.id == preview.visit.id })
        #expect(row.issues == [.needsNewTime])
        #expect(row.expectedCharges.isEmpty)
    }
    let day = try store.practiceOverview(in: fixture.period(.day, collision.civilDate))
    #expect(day.totals.remaining == (monthlyIsBooked ? 60 : 0))
    let rate = [BillingCurrency.canadianDollar: 8_000]
    #expect(day.totals.expected == (monthlyIsBooked ? rate : [:]))
    if monthlyIsBooked {
        let occurrence = try #require(monthly.slot.visit(on: collision.start))
        #expect(day.visits.map(\.id) == [occurrence.id])
        #expect(day.visits.first?.status == .scheduled)
        let log = try store.sessionVisits(for: monthlyClient.id, projecting: [collision.start])
        #expect(log.first { $0.id == occurrence.id }?.issues == [])
    }

    let control = try fixture.time("2027-02-08", minute: 600)
    let next = try store.previewStandingBookings(firstDate: control.start, lastDate: control.start)
    #expect(next.count == 1 && next.first?.issue == nil)
    let following = try store.practiceOverview(in: fixture.period(.day, control.civilDate))
    #expect(following.visits.map(\.id) == next.map { $0.visit.id })
    #expect(following.totals.remaining == 60)
    #expect(following.totals.expected == rate)
    let log = try store.sessionVisits(for: weeklyClient.id, projecting: [control.start])
    let row = try #require(log.first { $0.id == next.first?.visit.id })
    #expect(row.issues.isEmpty && row.expectedCharges.count == 1)
    #expect(try fixture.counts() == counts)
}

@Test func overviewUsesDiscountedTransferredValueAndKeepsCurrenciesSeparateAfterAPlanChange() throws {
    let fixture = OverviewPractice()
    let store = try fixture.open("2026-12-01", minute: 720)
    let cad = BillingCurrency.canadianDollar
    let usd = try #require(BillingCurrency(code: "USD"))
    let originalPlan = SessionPricing.Plan(name: "Example", prices: [.init(duration: 60, people: 1, cents: 10_000)])
    let revision = try store.saveSessionPricing(SessionPricing(durations: [60], plans: [originalPlan],
        taxBasisPoints: 1_000, taxIncludedInPrice: false), expectedRevisionID: nil)
    let avery = try store.addClient(name: "Avery Example")
    let robin = try store.addClient(name: "Robin Example")
    let package = GroupPackage(duration: 60, people: 1)
    let account = PackagePurchaseAccount.personal(avery.id)
    let offer = try store.packagePurchaseOffer(for: account)
    let receipt = try #require(offer.quote(package, sessions: 2, date: "2026-11-30",
        overrides: .init(discount: .amount(minorUnits: 2_000))))
    try store.recordPackagePurchase(receipt, for: account)
    try store.movePackageCredit(from: account, to: robin.id, package: package, sessions: 1, expectedBalance: 2)

    let visited = try store.book(clientID: robin.id, at: fixture.time("2026-11-30", minute: 540))
    let actual = try fixture.time("2026-12-01", minute: 540, duration: 50)
    try store.recordAttendance(AttendanceInput(.attended, actual: actual), appointmentID: visited.id)
    let unpaid = try store.book(clientID: robin.id, at: fixture.time("2026-12-01", minute: 615))
    try store.recordAttendance(AttendanceInput(.attended), appointmentID: unpaid.id)
    let changedPlan = SessionPricing.Plan(id: originalPlan.id, name: originalPlan.name,
                                          prices: [.init(duration: 60, people: 1, cents: 13_000)])
    try store.saveSessionPricing(SessionPricing(durations: [60], plans: [changedPlan], currency: usd),
                                 expectedRevisionID: revision)
    _ = try store.book(clientID: robin.id, at: fixture.time("2026-12-01", minute: 780))

    let report = try store.practiceOverview(in: fixture.period(.day, "2026-12-01"))
    let reportedVisit = try #require(report.visits.first { $0.id == visited.id })
    #expect(reportedVisit.time.start == actual.start)
    #expect(reportedVisit.calendarDate == visited.time.start)
    #expect(report.totals.worked == 110)
    #expect(report.totals.remaining == 60)
    #expect(report.totals.earned == [cad: 9_000])
    #expect(report.totals.expected == [cad: 9_000, usd: 13_000])
    #expect(report.issueCounts == [.payment: 1])
}

@Test func overviewRoundsTransferredHalfCentOncePerUseAcrossSuccessiveTransfers() throws {
    let fixture = OverviewPractice()
    let store = try fixture.open("2026-12-01", minute: 720)
    let plan = SessionPricing.Plan(name: "Example", prices: [.init(duration: 60, people: 1, cents: 1_002)])
    try store.saveSessionPricing(SessionPricing(durations: [60], plans: [plan]), expectedRevisionID: nil)
    let avery = try store.addClient(name: "Avery Example")
    let robin = try store.addClient(name: "Robin Example")
    let drew = try store.addClient(name: "Drew Example")
    let account = PackagePurchaseAccount.personal(avery.id)
    let package = GroupPackage(duration: 60, people: 1)
    let offer = try store.packagePurchaseOffer(for: account)
    let discounted = try #require(offer.quote(package, sessions: 2, date: "2026-11-29",
        overrides: .init(discount: .amount(minorUnits: 3))))
    let regular = try #require(offer.quote(package, sessions: 2, date: "2026-11-30"))
    #expect(discounted.beforeTax == 2_001 && regular.beforeTax == 2_004)
    try store.recordPackagePurchase(discounted, for: account)
    try store.recordPackagePurchase(regular, for: account)
    let initialUse = try store.book(clientID: avery.id, at: fixture.time("2026-12-01", minute: 480))
    try store.recordAttendance(AttendanceInput(.attended), appointmentID: initialUse.id)

    // One remaining credit at 1,000.5 cents and two at 1,002 average exactly 1,001.5.
    try store.movePackageCredit(from: account, to: robin.id, package: package, sessions: 3, expectedBalance: 3)
    let firstUse = try store.book(clientID: robin.id, at: fixture.time("2026-12-01", minute: 540))
    try store.recordAttendance(AttendanceInput(.attended), appointmentID: firstUse.id)
    try store.movePackageCredit(from: .personal(robin.id), to: drew.id, package: package,
                                sessions: 2, expectedBalance: 2)
    let nextUse = try store.book(clientID: drew.id, at: fixture.time("2026-12-01", minute: 600))
    try store.recordAttendance(AttendanceInput(.attended), appointmentID: nextUse.id)

    let report = try store.practiceOverview(in: fixture.period(.day, "2026-12-01"))
    let cad = BillingCurrency.canadianDollar
    #expect(report.visits.first { $0.id == initialUse.id }?.totals.earned[cad] == 1_001)
    #expect(report.visits.first { $0.id == firstUse.id }?.totals.earned[cad] == 1_002)
    #expect(report.visits.first { $0.id == nextUse.id }?.totals.earned[cad] == 1_002)
}

@Test func transferredThirdsAndLongTransferChainsKeepTheirExactValue() {
    // Two different receipts each contribute one of three credits to a new two-credit lot.
    var combined = PackageCreditValue(minorUnits: 3_004).share(1, of: 3)
    combined += PackageCreditValue(minorUnits: 3_005).share(1, of: 3)
    let halfCent = combined.share(1, of: 2)
    #expect(halfCent.roundedMinorUnits == 1_002)

    // Successive transfers bring the values arbitrarily close to the half-cent on either side.
    var below = PackageCreditValue(minorUnits: 1_001)
    var above = PackageCreditValue(minorUnits: 1_002)
    for _ in 0..<100 {
        below += combined
        below = below.share(1, of: 3)
        above += combined
        above = above.share(1, of: 3)
    }
    #expect(below.roundedMinorUnits == 1_001)
    #expect(above.roundedMinorUnits == 1_002)
    below += above
    #expect(below.share(1, of: 2).roundedMinorUnits == 1_002)
}

@Test func overviewSplitsOvernightHoursAcrossPeriodsAndAttributesValueOnce() throws {
    let fixture = OverviewPractice()
    let store = try fixture.open("2026-12-01", minute: 15)
    let client = try store.addClient(name: "Evening Example")
    try store.setPracticeBilling(PracticeBilling(visitRate: 10_000, allowsNoShowCharge: true))
    try store.setPracticeHours(weekday: 2, windows: [0..<1440])
    try store.setPracticeHours(weekday: 3, windows: [0..<1440])
    let time = try fixture.time("2026-11-30", minute: 23 * 60 + 45)
    let appointment = try store.book(clientID: client.id, at: time)
    let november = try fixture.period(.month, "2026-11-30")
    let december = try fixture.period(.month, "2026-12-01")
    let cad = BillingCurrency.canadianDollar

    let current = try store.practiceOverview(in: november)
    #expect(current.totals.elapsedInProgress == 15)
    #expect(current.totals.remaining == 0)
    #expect(current.totals.expected[cad] == 10_000)
    let following = try store.practiceOverview(in: december)
    #expect(following.totals.elapsedInProgress == 15)
    #expect(following.totals.remaining == 30)
    #expect(following.totals.expected.isEmpty)

    _ = try fixture.open("2026-12-01", minute: 60)
    try store.recordAttendance(AttendanceInput(.noShow, chargeMissedVisit: true), appointmentID: appointment.id)
    let missed = try store.practiceOverview(in: november)
    #expect(missed.totals.hoursTotal == 0)
    #expect(missed.totals.earned[cad] == 10_000)
    #expect(try store.practiceOverview(in: december).totals.earned.isEmpty)

    let startsMonday = try fixture.time("2026-12-07", minute: 23 * 60 + 45)
    _ = try store.addStandingSlot(clientID: client.id, startingAt: startsMonday)
    _ = try fixture.open("2026-12-08", minute: 15)
    let monday = try store.practiceOverview(in: fixture.period(.day, "2026-12-07"))
    #expect(monday.totals.elapsedInProgress == 15)
    #expect(monday.totals.expected[cad] == 10_000)
}

private final class OverviewPractice {
    private let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    private var database: URL { directory.appending(path: "Practice.sqlite") }
    private let zone = TimeZone(identifier: "America/Vancouver") ?? .gmt
    private(set) var cutoff = Date.distantPast

    deinit { try? FileManager.default.removeItem(at: directory) }

    func open(_ date: String, minute: Int) throws -> PracticeStore {
        cutoff = try time(date, minute: minute).start
        return try PracticeStore(url: database, initialTimeZone: zone, now: { self.cutoff })
    }

    func time(_ date: String, minute: Int, duration: Int = 60) throws -> AppointmentTime {
        try AppointmentTime(civilDate: date, minuteOfDay: minute, zone: zone, duration: duration)
    }

    func period(_ unit: Calendar.Component, _ date: String) throws -> DateInterval {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        calendar.firstWeekday = 1
        return try #require(calendar.dateInterval(of: unit, for: time(date, minute: 720).start))
    }

    func counts() throws -> [Int] {
        try DatabaseQueue(path: database.path).read { db in
            try ["appointment_op", "appointment_outbox", "ledger_op", "ledger_outbox", "practice_data_outbox"].map {
                try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM \($0)") ?? 0
            }
        }
    }
}
