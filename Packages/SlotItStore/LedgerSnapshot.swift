import Foundation
import SlotItDomain

struct LedgerSnapshot {
    let entries: [LedgerEntry]
    let byID: [UUID: LedgerEntry]
    let outcomes: [UUID: OutcomeState]
    let purchases: [(entry: LedgerEntry, purchase: SessionPurchase)]
    let groupPurchases: [GroupPurchaseRecord]
    let groupAttendance: GroupAttendanceProjection
    let outcomeClients: [UUID: UUID]
    private let billingRevisions: [BillingScope: [LedgerEntry]]
    private let refundEntries: [UUID: [LedgerEntry]]
    private let outcomesWaitingForPolicy: Set<UUID>

    init(_ entries: [LedgerEntry], bookingClients: [UUID: UUID], groupBookingRevisions: [UUID: BookingOperation]) {
        self.entries = entries
        byID = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0) })
        let entryIDs = Set(entries.map(\.id))
        var waitingForPolicy: Set<UUID> = []
        let knownOutcomes = entries.filter { entry in
            guard case .outcome(let operation) = entry.fact, entry.clientID != nil,
                  entry.clientID == bookingClients[operation.appointmentID] else { return false }
            guard let decision = operation.decision, decision.chargedMissedVisit else { return true }
            guard decision.policyRevision.map(entryIDs.contains) == true else {
                waitingForPolicy.insert(operation.appointmentID)
                return false
            }
            return true
        }
        outcomesWaitingForPolicy = waitingForPolicy
        outcomes = LedgerProjection.outcomes(knownOutcomes)
        purchases = entries.compactMap { entry in
            guard case .purchase(let purchase) = entry.fact else { return nil }
            return (entry, purchase)
        }
        let groupPurchases = entries.compactMap { entry -> GroupPurchaseRecord? in
            guard case .groupPurchase(let purchase) = entry.fact else { return nil }
            return GroupPurchaseRecord(id: entry.id, purchase: purchase, recordedAt: entry.recordedAt)
        }
        self.groupPurchases = groupPurchases
        groupAttendance = GroupAttendanceProjection(entries: entries, purchases: groupPurchases,
                                                    bookingRevisions: groupBookingRevisions)
        var clients: [UUID: UUID] = [:]
        for entry in knownOutcomes {
            if case .outcome(let operation) = entry.fact { clients[operation.appointmentID] = entry.clientID }
        }
        outcomeClients = clients
        var billing: [BillingScope: [LedgerEntry]] = [:]
        var refunds: [UUID: [LedgerEntry]] = [:]
        for entry in entries {
            switch entry.fact {
            case .billing(let revision):
                if let scope = BillingScope(revision.change, clientID: entry.clientID) {
                    billing[scope, default: []].append(entry)
                }
            case .refund(let refund): refunds[refund.purchaseID, default: []].append(entry)
            case .resolveRefunds(let resolution): refunds[resolution.purchaseID, default: []].append(entry)
            default: break
            }
        }
        billingRevisions = billing
        refundEntries = refunds
    }

    func hasPendingOutcome(_ appointmentID: UUID) -> Bool {
        outcomesWaitingForPolicy.contains(appointmentID) || outcomes[appointmentID]?.hasPendingOperations == true
    }

    func refundState(purchaseID: UUID, purchase: SessionPurchase) -> LedgerProjection.RefundState {
        LedgerProjection.refunds(for: purchaseID, purchase: purchase, entries: refundEntries[purchaseID, default: []])
    }

    func balance(for clientID: UUID) -> SessionBalance {
        let purchases = purchases.filter { $0.entry.clientID == clientID }
        let purchased = purchases.reduce(0) { $0 + $1.purchase.sessions }
        let refunded = purchases.reduce(0) {
            $0 + refundState(purchaseID: $1.entry.id, purchase: $1.purchase).sessions
        }
        let used = outcomes.reduce(0) { total, pair in
            total + (outcomeClients[pair.key] == clientID ? pair.value.decision?.quarterUnits ?? 0 : 0)
        }
        return SessionBalance(purchased: purchased, refunded: refunded, usedQuarterUnits: used)
    }

    func payments(on date: String) -> Int {
        let groupPayments = groupPurchases.reduce(0) { total, record in
            total + (record.purchase.date == date ? record.purchase.charge : 0)
        }
        return purchases.reduce(groupPayments) { total, item in
            let paid = item.purchase.date == date ? item.purchase.amount : 0
            let refunded = refundState(purchaseID: item.entry.id, purchase: item.purchase).applied.values
                .filter { $0.date == date }.reduce(0) { $0 + $1.amount }
            return total + paid - refunded
        }
    }

    func billingHeads(for scope: BillingScope) -> [LedgerEntry] {
        LedgerProjection.billingHeads(billingRevisions[scope, default: []])
    }

    func practiceBilling() throws -> (settings: PracticeBilling, revision: UUID?) {
        let entry = try settledBilling(for: .practice)
        if case .billing(let revision) = entry?.fact, case .practice(let settings) = revision.change {
            return (settings, entry?.id)
        }
        return (PracticeBilling(), nil)
    }

    func clientBilling(_ id: UUID) throws -> ClientBilling {
        if case .billing(let revision) = try settledBilling(for: .client(id))?.fact,
           case .client(let settings) = revision.change { return settings }
        return ClientBilling()
    }

    func visitGuest(_ id: UUID) throws -> VisitGuest {
        if case .billing(let revision) = try settledBilling(for: .visit(id))?.fact,
           case .visit(_, let visit) = revision.change { return visit }
        return VisitGuest(attending: false)
    }

    func terms(for booking: BookingState) throws -> (practice: PracticeBilling, revision: UUID?, rate: Int, guest: GuestTerms) {
        let (practice, revision) = try practiceBilling()
        let client = try clientBilling(booking.clientID)
        let visit = try visitGuest(booking.id)
        let guest = visit.attending ? visit.terms.over(client.guest.over(practice.guest)) : GuestTerms()
        return (practice, revision, client.visitRate ?? practice.visitRate, guest)
    }

    func settledBilling(for scope: BillingScope) throws -> LedgerEntry? {
        let heads = billingHeads(for: scope)
        guard let first = heads.first, case .billing(let revision) = first.fact else { return nil }
        guard heads.allSatisfy({
            if case .billing(let other) = $0.fact { return other.change == revision.change }
            return false
        }) else { throw AttendanceError.billingTermsNeedReview }
        return first
    }
}

enum BillingScope: Hashable {
    case practice, sessionPricing, client(UUID), visit(UUID)

    init?(_ change: BillingChange, clientID: UUID?) {
        switch change {
        case .practice where clientID == nil: self = .practice
        case .sessionPricing where clientID == nil: self = .sessionPricing
        case .client:
            guard let clientID else { return nil }
            self = .client(clientID)
        case .visit(let id, _) where clientID != nil: self = .visit(id)
        default: return nil
        }
    }
}
