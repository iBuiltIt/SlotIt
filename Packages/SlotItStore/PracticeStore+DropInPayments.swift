import Foundation
import GRDB
import SlotItDomain

public enum VisitDropInPaymentError: Error, Equatable {
    case reviewChanged
}

public struct VisitDropInPayment: Equatable, Sendable {
    public enum Choice: Sendable {
        case upgrade
        case purchase(GroupPackagePurchase)
        case noCharge(clients: Set<UUID>, guests: Int)
    }

    public let account: PackagePurchaseAccount
    public let required: GroupPackage
    public let used: GroupPackage?
    public let base: GroupPackage?
    public let upgrade: VisitSessionUpgrade?
    public let dropIns: [Client]
    public let billableGuests: Int
    public let offer: GroupPurchaseOffer
    public let pricingPlanID: UUID?
    fileprivate let session: GroupAttendanceSession
    fileprivate let basePurchaseID: UUID?

    public var complimentaryPlaces: Int { base.map { required.people - $0.people } ?? 0 }
}

extension PracticeStore {
    func dropInPayment(for session: GroupAttendanceSession, decision: GroupAttendanceDecision, group: ClientGroup,
                       snapshot: LedgerSnapshot, in db: Database) throws -> VisitDropInPayment? {
        let dropInIDs = decision.groupBilledDropIns(in: session.roster)
        let guests = (decision.guestCount ?? 0) - decision.noChargeGuestCount
        guard decision.hasOpenGroupPayment, !dropInIDs.isEmpty || guests > 0 else { return nil }

        let required = GroupPackage(duration: session.appointment.time.duration, people: decision.billedHeadcount)
        let used = decision.purchaseID.flatMap { snapshot.credits.records[$0] }
        let payer = try decision.payerID ?? decision.purchaseID.flatMap { snapshot.byID[$0]?.clientID } ??
            (decision.needsPayment ? defaultGroupPayer(group, on: session.appointment.time.civilDate, in: db)?.id : nil)
        guard payer != nil || used != nil else { return nil }
        let account = payer.map(PackagePurchaseAccount.personal) ?? .group(group.id)
        let client: Client?
        let purchases: [GroupPurchaseRecord]
        switch account {
        case .personal(let id):
            client = try Self.client(withID: id, in: db)
            purchases = snapshot.soloPurchases[id, default: []]
        case .group(let id):
            client = nil
            purchases = snapshot.groupPurchases.filter { $0.purchase.groupID == id }
        case .groupBuyer:
            return nil
        }
        let smaller = used ?? GroupPurchaseRecord.smallerPurchase(in: purchases, ownerID: account.id,
            duration: required.duration, headcount: required.people) { record in
                snapshot.remainingCredit(in: record, excluding: session.id) -
                    decision.attendeePayments.values.count { $0.purchaseID == record.id }
            }
        let base = smaller.flatMap { record in
            let shortfall = required.people - record.purchase.package.people
            return shortfall > 0 && shortfall <= dropInIDs.count + guests ? record : nil
        }
        let pricing: SessionPricing
        do {
            pricing = try sessionPricing(from: snapshot).settings
        } catch AttendanceError.billingTermsNeedReview {
            pricing = SessionPricing()
        }
        let planID = try groupPricingPlanID(for: group, pricing: pricing, in: db)
        let offer = client.map { GroupPurchaseOffer(soloClient: $0, pricing: pricing, soloPricingPlanID: planID) }
            ?? GroupPurchaseOffer(group: group, pricing: pricing, pricingPlanID: planID)
        let today = AppointmentTime.dayKey(now(), in: StandingSlot.weekCalendar(in: timeZone))
        let upgrade = base.flatMap {
            VisitSessionUpgrade(base: $0.purchase.package, required: required, offer: offer, planID: planID, date: today)
        }
        let dropIns = try dropInIDs.map { try Self.client(withID: $0, in: db) }
            .sorted { ($0.name, $0.id.uuidString) < ($1.name, $1.id.uuidString) }
        return .init(account: account, required: required, used: used?.purchase.package, base: base?.purchase.package,
                     upgrade: upgrade, dropIns: dropIns, billableGuests: guests, offer: offer,
                     pricingPlanID: planID, session: session, basePurchaseID: base?.id)
    }

    public func saveDropInPayment(_ choice: VisitDropInPayment.Choice, from review: VisitDropInPayment, id: UUID) throws {
        let purchaseID = ScheduleIdentity.version5(namespace: id, name: "visit-payment-purchase")
        let (operation, purchase) = try dropInPaymentOperation(choice, from: review, purchaseID: purchaseID)
        try db.write { db in
            let snapshot = try ledgerSnapshot(db)
            let clientID = operation.decision?.payerID
            if let prior = snapshot.byID[id] {
                guard prior.fact == .groupAttendance(operation),
                      purchase.map({ snapshot.byID[purchaseID]?.fact == .groupPurchase($0) &&
                          snapshot.byID[purchaseID]?.clientID == clientID }) != false else { throw AttendanceError.invalidEntry }
                return
            }
            let live = try groupAttendanceSession(for: review.session.appointment, snapshot: snapshot, in: db)
            guard live == review.session, let decision = live.review?.decision,
                  live.review?.needsReview == false, let group = try groupForBilling(live.roster.id, in: db),
                  let current = try dropInPayment(for: live, decision: decision, group: group, snapshot: snapshot, in: db),
                  current == review else { throw VisitDropInPaymentError.reviewChanged }
            let date = now()
            var dependencies = snapshot.byID
            if let purchase {
                guard purchase.package == current.required,
                      purchase == current.offer.quote(current.required, sessions: purchase.sessions, date: purchase.date,
                                                      planID: current.pricingPlanID, overrides: purchase.overrides),
                      dependencies[purchaseID] == nil else { throw VisitDropInPaymentError.reviewChanged }
                let entry = LedgerEntry(id: purchaseID, clientID: clientID, recordedAt: date, fact: .groupPurchase(purchase),
                                        paymentApplicationID: id)
                try validateLedgerEntry(entry, in: db)
                try LedgerRecords.append(entry, in: db)
                dependencies[purchaseID] = entry
            }
            let entry = LedgerEntry(id: id, clientID: nil, recordedAt: date, fact: .groupAttendance(operation))
            try validateLedgerEntry(entry, in: db)
            try validateDependencies(entry, with: dependencies)
            try LedgerRecords.append(entry, in: db)
            guard let saved = try ledgerSnapshot(db).groupAttendance.reviews[live.id],
                  !saved.needsReview, saved.decision == operation.decision else { throw AttendanceError.outcomeChanged }
        }
    }

    private func dropInPaymentOperation(_ choice: VisitDropInPayment.Choice, from review: VisitDropInPayment,
                                        purchaseID: UUID) throws -> (GroupAttendanceOperation, GroupPackagePurchase?) {
        let session = review.session
        guard let previous = session.review?.decision, previous.hasOpenGroupPayment else { throw AttendanceError.outcomeChanged }
        var payments = previous.attendeePayments
        var freeGuests = previous.noChargeGuestCount
        let credit: UUID
        let resolution: DropInPaymentResolution
        var upgrade: VisitSessionUpgrade?
        var purchase: GroupPackagePurchase?
        switch choice {
        case .upgrade:
            guard let base = review.basePurchaseID, let quote = review.upgrade else { throw AttendanceError.outcomeChanged }
            credit = base
            resolution = .upgrade
            upgrade = quote
        case .purchase(let quote):
            credit = purchaseID
            resolution = .purchase
            purchase = quote
        case .noCharge(let ids, let guests):
            guard let base = review.basePurchaseID, (0...review.billableGuests).contains(guests),
                  ids.isSubset(of: Set(review.dropIns.map(\.id))),
                  ids.count + guests == review.complimentaryPlaces else { throw AttendanceError.invalidEntry }
            for id in ids { payments[id] = .noCharge }
            freeGuests += guests
            credit = base
            resolution = .noCharge
        }
        let payerID: UUID?
        if case .personal(let id) = review.account { payerID = id } else { payerID = nil }
        let decision = GroupAttendanceDecision(attendeeIDs: previous.attendeeIDs, purchaseID: credit,
            guestCount: previous.guestCount ?? 0, attendeePayments: payments, payerID: payerID,
            noChargeGuestCount: freeGuests, upgrade: upgrade)
        let operation = GroupAttendanceOperation(appointmentID: session.id, roster: session.roster,
            scheduled: session.appointment.time, bookingHeads: session.bookingHeads,
            predecessors: session.review?.headIDs ?? [], decision: decision, dropInPaymentResolution: resolution)
        return (operation, purchase)
    }
}
