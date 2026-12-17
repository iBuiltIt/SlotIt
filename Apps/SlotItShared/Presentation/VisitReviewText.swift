import Foundation
import SlotItDomain
import SlotItStore

extension SessionAttention.Kind {
    var historyTitle: String {
        switch self {
        case .bookingConflict: "Booking conflict"
        case .needsNewTime: "Needs a new time"
        case .blackout: "Paused by blackout"
        case .attendanceReview: "Attendance needs review"
        case .needsPayment: "Needs Payment"
        case .overage: "Overage"
        case .needsAttendance: "Needs Attendance"
        }
    }
}

extension GroupPackage {
    var label: String { people == 1 ? "\(duration) min · 1 person" : "\(duration) min · \(people) people" }
}

func currencyAmount(_ minorUnits: Int, in currency: BillingCurrency, locale: Locale) -> String {
    currency.amount(minorUnits)
        .formatted(.currency(code: currency.code).precision(.fractionLength(currency.fractionDigits)).locale(locale))
}

extension VisitPaymentLine {
    func accountDescription(for appointment: Appointment) -> String {
        let title: String
        switch account {
        case .group, .groupBuyer: title = "Group visit"
        case .personal: title = isHost && appointment.group != nil ? "Group visit" : "Personal balance"
        }
        guard status != .noCharge else { return title }
        let count = required.people
        let summary = "\(title) · \(count) \(count == 1 ? "person" : "people") billed"
        // A moved group visit can keep a session charged at its original length.
        let duration = used?.duration ?? required.duration
        guard duration != appointment.time.duration else { return summary }
        if status == .needsPayment { return "\(summary) for \(duration) min" }
        return "\(summary) · \(duration) min charged"
    }

    enum CreditContext { case review, confirmation }

    func creditDescription(locale: Locale, context: CreditContext = .review) -> String {
        let credit = available.map { package in
            availableOwnerName.map { "\($0)’s \(package.label) package" } ?? package.label
        }
        switch status {
        case .noCharge:
            return "No charge."
        case .waived:
            return used.map { "Overage waived. Used 1 session from \($0.label)." } ?? "Overage waived."
        case .covered:
            if let upgrade {
                let total = currencyAmount(upgrade.quote.charge, in: upgrade.quote.currency, locale: locale)
                return "Used one \(upgrade.base.people)-person session and recorded a \(total) upgrade."
            }
            return used.map { "Used 1 session from \($0.label)." } ?? "Payment applied."
        case .needsPayment:
            if paymentOnHold {
                return "This visit still needs payment. SlotIt can’t apply a session to this attendance record. Check Purchase History before recording another purchase."
            }
            if requiresPayer { return "Choose who pays for this visit." }
            if let credit {
                return context == .confirmation ? "Use 1 session from \(credit)." : "Available to apply · 1 session from \(credit)."
            }
            if let base = dropInPayment?.base {
                return "No prepaid session covers the full visit. A \(base.people)-person session is available."
            }
            return "No eligible prepaid sessions."
        case .overage:
            guard let used else { return "Overage needs review." }
            guard let credit else { return "Used 1 session from \(used.label). No prepaid session covers the full visit." }
            if context == .confirmation {
                return "Return 1 session to \(used.label) and use 1 from \(credit)."
            }
            return "Applying 1 session from \(credit) returns 1 to \(used.label)."
        }
    }

    var waiverDescription: String {
        used.map { "Keep the session already used from \($0.label)." } ?? "Close the overage for this visit."
    }

    var noChargeGuestDescription: String? {
        guard noChargeGuests > 0 else { return nil }
        return noChargeGuests == 1 ? "1 guest attended at no charge." : "\(noChargeGuests) guests attended at no charge."
    }
}

/// The receipt has committed before this step. Only the session application can fail here.
enum VisitPurchaseApplication: Equatable {
    case complete, applied, notCovered, notApplied, reviewChanged

    static func finish(_ original: VisitPaymentLine, read: () throws -> [VisitPaymentLine],
                       apply: (VisitPaymentLine.Settlement) throws -> Void) -> Self {
        guard let current = try? read().first(where: { $0.matchesReview(original) }),
              !current.paymentOnHold, !current.requiresPayer else { return .reviewChanged }
        guard let settlement = current.settlement else { return .notCovered }
        do {
            try apply(settlement)
        } catch {
            return .notApplied
        }
        guard let after = try? read(), !after.isEmpty,
              after.allSatisfy({ $0.status != .needsPayment && $0.status != .overage }) else { return .applied }
        return .complete
    }

    var message: String {
        switch self {
        case .complete, .applied: "Purchase recorded and 1 session applied to this visit."
        case .notCovered: "Purchase recorded. This visit still needs a session that covers it."
        case .notApplied: "Purchase recorded. SlotIt couldn’t apply the session. Check the available credit before recording another purchase."
        case .reviewChanged: "Purchase recorded. Check this visit’s payment before recording another purchase."
        }
    }
}
