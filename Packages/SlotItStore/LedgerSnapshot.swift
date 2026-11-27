import Foundation
import SlotItDomain

struct LedgerSnapshot {
    let entries: [LedgerEntry]
    let byID: [UUID: LedgerEntry]
    let outcomes: [UUID: OutcomeState]
    let purchases: [(entry: LedgerEntry, purchase: SessionPurchase)]
    let soloPurchases: [UUID: [GroupPurchaseRecord]]
    let soloPackageClaims: [UUID: Int]
    let soloPackageConflicts: Set<UUID>
    let noChargeClientIDs: Set<UUID>
    let groupPurchases: [GroupPurchaseRecord]
    let groupAttendance: GroupAttendanceProjection
    let outcomeClients: [UUID: UUID]
    private let billingRevisions: [BillingScope: [LedgerEntry]]
    private let refundEntries: [UUID: [LedgerEntry]]
    private let outcomesWaitingForDependency: Set<UUID>

    init(_ entries: [LedgerEntry], bookingClients: [UUID: UUID], groupBookingRevisions: [UUID: BookingOperation],
         noChargeClientIDs: Set<UUID> = []) {
        self.entries = entries
        self.noChargeClientIDs = noChargeClientIDs
        byID = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0) })
        let entryIDs = Set(entries.map(\.id))
        var waitingForDependency: Set<UUID> = []
        let knownOutcomes = entries.filter { entry in
            guard case .outcome(let operation) = entry.fact, entry.clientID != nil,
                  entry.clientID == bookingClients[operation.appointmentID] else { return false }
            if let decision = operation.decision {
                if let purchaseID = decision.packagePayment?.purchaseID, !entryIDs.contains(purchaseID) {
                    waitingForDependency.insert(operation.appointmentID)
                    return false
                }
                if decision.chargedMissedVisit, decision.policyRevision.map(entryIDs.contains) != true {
                    waitingForDependency.insert(operation.appointmentID)
                    return false
                }
            }
            return true
        }
        outcomesWaitingForDependency = waitingForDependency
        let outcomes = LedgerProjection.outcomes(knownOutcomes)
        self.outcomes = outcomes
        purchases = entries.compactMap { entry in
            guard case .purchase(let purchase) = entry.fact else { return nil }
            return (entry, purchase)
        }
        var soloPurchases: [UUID: [GroupPurchaseRecord]] = [:]
        var groupPurchases: [GroupPurchaseRecord] = []
        var soloPurchaseSizes: [UUID: Int] = [:]
        for entry in entries {
            guard case .groupPurchase(let purchase) = entry.fact else { continue }
            let record = GroupPurchaseRecord(id: entry.id, purchase: purchase, recordedAt: entry.recordedAt)
            if let clientID = entry.clientID {
                soloPurchases[clientID, default: []].append(record)
                soloPurchaseSizes[record.id] = purchase.sessions
            } else {
                groupPurchases.append(record)
            }
        }
        self.soloPurchases = soloPurchases
        self.groupPurchases = groupPurchases
        var groupAttendance = GroupAttendanceProjection(entries: entries, purchases: groupPurchases,
                                                        bookingRevisions: groupBookingRevisions, personalPurchases: soloPurchases,
                                                        existingSoloOutcomes: Set(outcomes.filter { $0.value.decision != nil }.keys))
        let individualGroupClaims = groupAttendance.reviews.values.flatMap {
            let personal = $0.decision?.attendeePayments.values.compactMap(\.purchaseID) ?? []
            if $0.settled?.soloHostID != nil, let hostPurchase = $0.decision?.purchaseID { return personal + [hostPurchase] }
            return personal
        }
        let individualSoloClaims = outcomes.values.compactMap { $0.decision?.packagePayment?.purchaseID }
        let claims = (individualSoloClaims + individualGroupClaims).reduce(into: [UUID: Int]()) {
            $0[$1, default: 0] += 1
        }
        let overclaimed = Set(claims.filter { $0.value > soloPurchaseSizes[$0.key, default: 0] }.keys)
        groupAttendance.markPersonalPackageConflicts(overclaimed)
        self.groupAttendance = groupAttendance
        soloPackageClaims = claims
        soloPackageConflicts = Set(outcomes.compactMap { id, outcome in
            guard let purchaseID = outcome.decision?.packagePayment?.purchaseID,
                  overclaimed.contains(purchaseID) else { return nil }
            return id
        })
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
        outcomesWaitingForDependency.contains(appointmentID) || outcomes[appointmentID]?.hasPendingOperations == true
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
            total + (outcomeClients[pair.key] == clientID ? pair.value.decision?.legacyQuarterUnits ?? 0 : 0)
        }
        return SessionBalance(purchased: purchased, refunded: refunded, usedQuarterUnits: used)
    }

    func remainingSoloSessions(in record: GroupPurchaseRecord, excluding appointmentID: UUID? = nil) -> Int {
        let previous = appointmentID.flatMap {
            let review = groupAttendance.reviews[$0]
            if review?.settled?.soloHostID == record.purchase.groupID { return review?.decision?.purchaseID }
            return outcomes[$0]?.decision?.packagePayment?.purchaseID ??
                review?.decision?.attendeePayments[record.purchase.groupID]?.purchaseID
        }
        let claims = soloPackageClaims[record.id, default: 0] - (previous == record.id ? 1 : 0)
        return max(0, record.purchase.sessions - claims)
    }

    func eligiblePersonalPurchase(clientID: UUID, duration: Int, excluding appointmentID: UUID? = nil) -> GroupPurchaseRecord? {
        GroupPurchaseRecord.eligiblePurchase(in: soloPurchases[clientID, default: []], ownerID: clientID,
                                            duration: duration, headcount: 1) {
            remainingSoloSessions(in: $0, excluding: appointmentID)
        }
    }

    func payments(on date: String) -> [BillingCurrency: Int] {
        var amounts: [BillingCurrency: Int] = [:]
        for record in groupPurchases + soloPurchases.values.flatMap({ $0 }) where record.purchase.date == date {
            amounts[record.purchase.currency, default: 0] += record.purchase.charge
        }
        amounts[.canadianDollar, default: 0] += purchases.reduce(0) { total, item in
            let paid = item.purchase.date == date ? item.purchase.amount : 0
            let refunded = refundState(purchaseID: item.entry.id, purchase: item.purchase).applied.values
                .filter { $0.date == date }.reduce(0) { $0 + $1.amount }
            return total + paid - refunded
        }
        return amounts.filter { $0.value != 0 }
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
