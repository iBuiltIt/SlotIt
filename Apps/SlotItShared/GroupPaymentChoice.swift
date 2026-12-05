import Foundation
import SlotItDomain

func groupPaymentChoiceTitle(_ choice: GroupAttendanceReview.RecordedChoice,
                             among choices: [GroupAttendanceReview.RecordedChoice],
                             clientName: (UUID) -> String) -> String? {
    if choice.isPayerChoice, let payer = choice.decision?.payerID { return "Keep \(clientName(payer)) as Payer" }
    if let resolution = choice.overageResolution {
        switch resolution {
        case .applyPrepaidSession: return "Keep Applied Prepaid Session"
        case .waive: return "Keep Waived Overage"
        }
    }
    switch choice.dropInPaymentResolution {
    case .purchase:
        guard let quote = choice.purchase else { return nil }
        let amount = quote.currency.amount(quote.charge).formatted(.currency(code: quote.currency.code))
        let quantity = quote.sessions == 1 ? "1 session" : "\(quote.sessions) sessions"
        let matchingLabel = choices.contains { other in
            guard other.id != choice.id, let purchase = other.purchase else { return false }
            return purchase.date == quote.date && purchase.sessions == quote.sessions &&
                purchase.charge == quote.charge && purchase.currency == quote.currency
        }
        let receipt = matchingLabel ? " · Receipt \((choice.decision?.purchaseID ?? choice.id).uuidString.prefix(8))" : ""
        return "Keep Buy & Apply (\(quantity) · \(amount) · \(quote.date)\(receipt))"
    case .noCharge:
        guard let decision = choice.decision, choices.contains(where: { $0.id != choice.id && $0.dropInPaymentResolution == .noCharge })
        else { return "Keep No Charge" }
        var names = decision.attendeePayments.compactMap { id, payment in payment == .noCharge ? clientName(id) : nil }.sorted()
        let guests = decision.noChargeGuestCount
        if guests > 0 { names.append(guests == 1 ? "1 guest" : "\(guests) guests") }
        return "Keep No Charge for \(names.formatted(.list(type: .and)))"
    case .upgrade:
        guard let quote = choice.decision?.upgrade?.quote else { return nil }
        let amount = quote.currency.amount(quote.charge).formatted(.currency(code: quote.currency.code))
        return "Keep Upgrade (\(amount))"
    case nil:
        return nil
    }
}

func groupPaymentChoiceNote(_ choices: [GroupAttendanceReview.RecordedChoice]) -> String? {
    let purchases = choices.filter { $0.dropInPaymentResolution == .purchase }.count
    if purchases > 1 { return "The payments stay recorded. Keeping a purchase applies one session from its receipt." }
    if purchases == 1 { return "Choosing another payment releases the session held from this purchase." }
    if choices.contains(where: { $0.overageResolution == .applyPrepaidSession }) {
        return "Keeping another payment releases the held prepaid session."
    }
    return nil
}
