import SlotItDomain
import Testing

struct DayAttendanceReviewTests {
    typealias Review = DayAttendanceReview

    @Test func onlySettledSharedAttendanceCanBeClearedDuringAnOverlap() {
        for due in [false, true] {
            #expect(review(.recorded(shared: true, paymentDue: due), overlaps: true) == .overlappingAttendance)
            #expect(review(.recorded(shared: false, paymentDue: due), overlaps: true) == nil)
        }
        #expect(review(.competingAttendance, overlaps: true) == nil)
        #expect(review(.competingPayment, overlaps: true) == nil)
    }

    @Test func disputesAndOrdinaryPaymentUseDifferentReviews() {
        for tracking in [true, false] {
            #expect(review(.competingAttendance, tracking: tracking) == .competingAttendance)
            #expect(review(.competingPayment, tracking: tracking) == .competingPayment)
            for shared in [false, true] {
                #expect(review(.recorded(shared: shared, paymentDue: false), tracking: tracking) == nil)
                #expect(review(.recorded(shared: shared, paymentDue: true), tracking: tracking) == (tracking ? .paymentDue : nil))
            }
        }
    }

    @Test func movedVisitsAndPrepaidDisputesRequireTheirOwnReviewsFirst() {
        for outcome: Review.Outcome in [.competingAttendance, .competingPayment, .recorded(shared: true, paymentDue: true)] {
            for overlaps in [true, false] {
                #expect(review(outcome, overlaps: overlaps, moved: true) == nil)
                #expect(review(outcome, overlaps: overlaps, prepaid: true) == nil)
            }
        }
    }

    private func review(_ outcome: Review.Outcome, overlaps: Bool = false, moved: Bool = false,
                        prepaid: Bool = false, tracking: Bool = true) -> Review? {
        Review.available(for: outcome, overlaps: overlaps, moved: moved, prepaidDispute: prepaid, tracksPayments: tracking)
    }
}
