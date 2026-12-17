/// The review a booked visit can offer in addition to any scheduling review.
/// A payment dispute must be settled before applying a new payment.
public enum DayAttendanceReview: Equatable, Sendable {
    case overlappingAttendance
    case competingAttendance
    case competingPayment
    case paymentDue

    public enum Outcome: Sendable {
        case recorded(shared: Bool, paymentDue: Bool)
        case competingAttendance
        case competingPayment
    }

    public static func available(for outcome: Outcome, overlaps: Bool, moved: Bool,
                                 prepaidDispute: Bool, tracksPayments: Bool) -> Self? {
        guard !moved, !prepaidDispute else { return nil }
        if overlaps {
            guard case .recorded(shared: true, paymentDue: _) = outcome else { return nil }
            return .overlappingAttendance
        }
        switch outcome {
        case .competingPayment: return .competingPayment
        case .competingAttendance: return .competingAttendance
        case .recorded(_, let due): return tracksPayments && due ? .paymentDue : nil
        }
    }
}
