import Foundation
import SlotItDomain
@testable import SlotItPresentation
@testable import SlotItStore
import Testing

struct VisitReviewTextTests {
    private let locale = Locale(identifier: "en_CA")
    private let client = Client(id: UUID(), name: "Avery Example")
    private let solo = GroupPackage(duration: 60, people: 1)
    private let pair = GroupPackage(duration: 60, people: 2)
    private let trio = GroupPackage(duration: 60, people: 3)

    private func visit(minutes: Int, group: Bool = false) throws -> Appointment {
        let time = try AppointmentTime(civilDate: "2026-12-10", minuteOfDay: 540, zone: .gmt, duration: minutes)
        let roster = GroupRoster(id: UUID(), members: [.init(id: client.id, name: client.name),
                                                       .init(id: UUID(), name: "Robin Example")])
        return Appointment(id: UUID(), client: client, time: time, group: group ? roster : nil)
    }

    private func line(_ status: VisitPaymentLine.Status, required: GroupPackage, used: GroupPackage? = nil,
                      available: GroupPackage? = nil, owner: String? = nil, host: Bool = true) -> VisitPaymentLine {
        VisitPaymentLine(account: .personal(client.id), name: client.name, isHost: host, required: required,
                         status: status, used: used, available: available, availableOwnerName: owner,
                         settlement: nil, waiver: nil)
    }

    @Test func historyIssueLabels() {
        let issues: [SessionAttention.Kind] = [.bookingConflict, .needsNewTime, .blackout, .attendanceReview,
                                               .needsPayment, .overage, .needsAttendance]
        #expect(issues.map(\.historyTitle) == ["Booking conflict", "Needs a new time", "Paused by blackout",
                                              "Attendance needs review", "Needs Payment", "Overage", "Needs Attendance"])
    }

    @Test func originalChargeAppearsOnlyWhenTheLengthDiffers() throws {
        let paid = line(.covered, required: solo, used: solo)
        #expect(try paid.accountDescription(for: visit(minutes: 60)) == "Personal balance · 1 person billed")
        #expect(try paid.accountDescription(for: visit(minutes: 90)) == "Personal balance · 1 person billed · 60 min charged")
        #expect(paid.creditDescription(locale: locale) == "Used 1 session from 60 min · 1 person.")
        let moved = line(.covered, required: .init(duration: 90, people: 2), used: pair)
        #expect(try moved.accountDescription(for: visit(minutes: 90, group: true)) == "Group visit · 2 people billed · 60 min charged")
        let unpaid = line(.needsPayment, required: solo)
        #expect(try unpaid.accountDescription(for: visit(minutes: 90)) == "Personal balance · 1 person billed for 60 min")
    }

    @Test func upgradeShowsTheRecordedDifferenceIncludingTax() {
        let plan = SessionPricing.Plan(name: "Example", prices: [
            .init(duration: 60, people: 2, cents: 10_000), .init(duration: 60, people: 3, cents: 12_000)
        ])
        let pricing = SessionPricing(durations: [60], maximumPeople: 3, plans: [plan],
                                     taxBasisPoints: 500, taxIncludedInPrice: false)
        let offer = GroupPurchaseOffer(soloClient: client, pricing: pricing, soloPricingPlanID: plan.id)
        var paid = line(.covered, required: trio, used: pair)
        paid.upgrade = VisitSessionUpgrade(base: pair, required: trio, offer: offer, planID: plan.id, date: "2026-12-10")
        #expect(paid.creditDescription(locale: locale) == "Used one 2-person session and recorded a $21.00 upgrade.")
    }

    @Test func overageExplainsWhetherTheSmallerSessionComesBack() {
        let open = line(.overage, required: trio, used: pair)
        #expect(open.creditDescription(locale: locale) ==
                "Used 1 session from 60 min · 2 people. No prepaid session covers the full visit.")
        #expect(open.waiverDescription == "Keep the session already used from 60 min · 2 people.")
        let covered = line(.overage, required: trio, used: pair, available: trio, owner: "Robin Example")
        #expect(covered.creditDescription(locale: locale) ==
                "Applying 1 session from Robin Example’s 60 min · 3 people package returns 1 to 60 min · 2 people.")
        #expect(covered.creditDescription(locale: locale, context: .confirmation) ==
                "Return 1 session to 60 min · 2 people and use 1 from Robin Example’s 60 min · 3 people package.")
        let waived = line(.waived, required: trio, used: pair)
        #expect(waived.creditDescription(locale: locale) == "Overage waived. Used 1 session from 60 min · 2 people.")
    }

    @Test func paymentReviewAndConfirmationDistinguishAvailableCreditFromApplyingIt() {
        let due = line(.needsPayment, required: solo, available: solo)
        #expect(due.creditDescription(locale: locale) == "Available to apply · 1 session from 60 min · 1 person.")
        #expect(due.creditDescription(locale: locale, context: .confirmation) == "Use 1 session from 60 min · 1 person.")
        var missing = line(.needsPayment, required: pair)
        #expect(missing.creditDescription(locale: locale) == "No eligible prepaid sessions.")
        missing.requiresPayer = true
        #expect(missing.creditDescription(locale: locale) == "Choose who pays for this visit.")
    }

    @Test func complimentaryAttendeesShowNoBilledTimeOrHeadcount() throws {
        var free = line(.noCharge, required: solo, host: false)
        #expect(try free.accountDescription(for: visit(minutes: 90, group: true)) == "Personal balance")
        #expect(free.creditDescription(locale: locale) == "No charge.")
        #expect(free.noChargeGuestDescription == nil)
        free.noChargeGuests = 1
        #expect(free.noChargeGuestDescription == "1 guest attended at no charge.")
        free.noChargeGuests = 2
        #expect(free.noChargeGuestDescription == "2 guests attended at no charge.")
    }

    @Test func protectedVisitExplainsTheHoldWithoutOfferingCredit() {
        var held = line(.needsPayment, required: solo)
        held.paymentOnHold = true
        #expect(!held.canRecordPurchase)
        #expect(held.creditDescription(locale: locale).contains("can’t apply a session"))
        #expect(held.creditDescription(locale: locale).contains("Purchase History"))
    }

    @Test func recordedPurchaseSurvivesReadAndApplicationErrors() throws {
        let time = try visit(minutes: 60).time
        let store = try PracticeStore(inMemoryWith: .gmt, now: { time.end })
        let plan = SessionPricing.Plan(name: "Example", prices: [.init(duration: 60, people: 1, cents: 8_000)])
        try store.saveSessionPricing(.init(durations: [60], plans: [plan]), expectedRevisionID: nil)
        let payer = try store.addClient(name: client.name)
        let booked = try store.book(clientID: payer.id, at: time)
        try store.recordAttendance(.init(.attended), appointmentID: booked.id)
        func read() throws -> [VisitPaymentLine] { try store.reviewVisitPayment(for: booked) }
        let due = try #require(try read().first)
        let offer = try store.packagePurchaseOffer(for: due.account)
        let receipt = try #require(offer.quote(solo, sessions: 1, date: booked.time.civilDate))
        try store.recordPackagePurchase(receipt, for: due.account, forVisit: due)
        let changed = VisitPurchaseApplication.finish(due, read: { throw AttendanceError.outcomeChanged },
                                                       apply: { _ in Issue.record("Cannot apply an unreadable review") })
        #expect(changed == .reviewChanged && changed.message.hasPrefix("Purchase recorded."))
        let failed = VisitPurchaseApplication.finish(due, read: read, apply: { _ in throw AttendanceError.outcomeChanged })
        #expect(failed == .notApplied && failed.message.hasPrefix("Purchase recorded."))
        #expect(failed.message.contains("couldn’t apply"))
        #expect(try read().first?.available == solo)
        let success = VisitPurchaseApplication.finish(due, read: read) { settlement in
            guard case .solo(let preview) = settlement else { throw AttendanceError.invalidEntry }
            try store.correctAttendance(appointmentID: booked.id, expectedHeads: preview.outcomeHeads,
                replacement: preview.replacement, note: "Applied prepaid session", expectedBookingHeads: preview.bookingHeads,
                expectedImpact: preview.impact)
        }
        #expect(success == .complete)
        let stale = VisitPurchaseApplication.finish(due, read: read, apply: { _ in Issue.record("Already paid") })
        #expect(stale == .reviewChanged)
    }
}
