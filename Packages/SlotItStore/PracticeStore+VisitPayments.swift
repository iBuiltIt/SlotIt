import Foundation
import GRDB
import SlotItDomain

public struct VisitPaymentLine: Identifiable, Sendable {
    public struct ID: Hashable, Sendable {
        let account: PackagePurchaseAccount
        let isHost: Bool
    }

    public enum Status: Equatable, Sendable {
        case needsPayment, overage, covered, waived, noCharge
    }

    public enum Settlement: Sendable {
        case solo(AttendanceCorrectionPreview)
        case shared(GroupAttendanceSession, GroupAttendancePreview)
        case overage(GroupOveragePreview)
    }

    public let account: PackagePurchaseAccount
    public let name: String
    public let isHost: Bool
    public let required: GroupPackage
    public let status: Status
    public let used: GroupPackage?
    public let available: GroupPackage?
    public let availableOwnerName: String?
    public let settlement: Settlement?
    public let waiver: GroupOveragePreview?
    public var alternatePayers: [Client] = []
    public var payerChangeSession: GroupAttendanceSession? = nil
    public var requiresPayer: Bool = false
    public var pricingPlanID: UUID? = nil
    public var dropInPayment: VisitDropInPayment? = nil
    public var upgrade: VisitSessionUpgrade? = nil
    public var noChargeGuests = 0
    public var id: ID { ID(account: account, isHost: isHost) }
    public internal(set) var paymentOnHold = false
    public var canRecordPurchase: Bool {
        (status == .needsPayment || status == .overage) && !paymentOnHold && !requiresPayer &&
            settlement == nil && dropInPayment == nil
    }

    struct Revision: Equatable, Sendable {
        let appointment: Appointment
        let bookingHeads: Set<UUID>
        let attendanceHeads: Set<UUID>
    }
    var revision: Revision?

    public func matchesReview(_ other: VisitPaymentLine) -> Bool {
        id == other.id && status == other.status && required == other.required && revision == other.revision
    }
}

extension PracticeStore {
    public func reviewVisitPayment(for appointment: Appointment) throws -> [VisitPaymentLine] {
        try db.read { try reviewVisitPayment(for: appointment, snapshot: ledgerSnapshot($0), in: $0) }
    }

    func reviewVisitPayment(for appointment: Appointment, snapshot: LedgerSnapshot, in db: Database) throws -> [VisitPaymentLine] {
        let bookings = try bookingStates(in: db)
        guard let booking = bookings.first(where: { $0.id == appointment.id }),
              booking.canEdit, booking.overlappingBookingIDs.isEmpty
        else { throw AttendanceError.appointmentNotEligible }
        guard booking.time == appointment.time, booking.clientID == appointment.client.id,
              booking.group == appointment.group else { throw AttendanceError.outcomeChanged }
        var lines: [VisitPaymentLine]
        let heads: Set<UUID>
        if let review = snapshot.groupAttendance.reviews[appointment.id], review.blocksBookingEdit {
            guard !review.needsReview, let decision = review.decision else { throw AttendanceError.outcomeNeedsReview }
            let session = try groupAttendanceSession(for: appointment, snapshot: snapshot, bookings: bookings, in: db)
            lines = try sharedPaymentLines(decision, in: session, snapshot: snapshot, bookings: bookings, db: db)
            heads = review.headIDs
        } else {
            lines = try soloPaymentLines(for: appointment, booking: booking, snapshot: snapshot, in: db)
            heads = snapshot.outcomes[appointment.id]?.headIDs ?? []
        }
        for index in lines.indices {
            lines[index].revision = .init(appointment: appointment, bookingHeads: booking.headIDs, attendanceHeads: heads)
        }
        return lines
    }

    private func soloPaymentLines(for appointment: Appointment, booking: BookingState,
                                  snapshot: LedgerSnapshot, in db: Database) throws -> [VisitPaymentLine] {
        guard let review = snapshot.outcomes[booking.id], let decision = review.decision,
              let payment = decision.packagePayment else { return [] }
        guard !review.needsResolution, !snapshot.hasPendingOutcome(booking.id), decision.kind == .attended,
              !snapshot.soloPackageConflicts.contains(booking.id), let headcount = snapshot.requiredSoloPeople(for: review)
        else { throw AttendanceError.outcomeNeedsReview }
        let required = GroupPackage(duration: decision.scheduled.duration, people: headcount)
        let settlement: VisitPaymentLine.Settlement?
        let available: GroupPackage?
        let held = try payment == .needsPayment && PracticeSoloAttendanceConflictSync.holdsOrdinaryCorrection(
            for: booking.id, heads: review.headIDs, in: db)
        if payment == .needsPayment && !held {
            try requireReviewedAttendanceMove(for: booking, snapshot: snapshot, in: db)
            let input = AttendanceInput(decision.kind, actual: decision.actual,
                                        reportedCancellation: decision.reportedCancellation,
                                        chargeMissedVisit: decision.chargedMissedVisit)
            let impact = try correctionImpact(booking: booking, expectedHeads: review.headIDs, replacement: input,
                                              snapshot: snapshot)
            available = paymentPackage(impact.proposed?.packagePayment?.purchaseID, snapshot: snapshot)
            settlement = available.map { _ in
                .solo(.init(appointmentID: appointment.id, bookingHeads: booking.headIDs,
                            outcomeHeads: review.headIDs, replacement: input, impact: impact))
            }
        } else {
            available = nil
            settlement = nil
        }
        return [.init(account: .personal(booking.clientID), name: appointment.client.name, isHost: true,
                      required: required, status: payment == .needsPayment ? .needsPayment : .covered,
                      used: paymentPackage(payment.purchaseID, snapshot: snapshot), available: available,
                      availableOwnerName: nil, settlement: settlement, waiver: nil, paymentOnHold: held)]
    }

    private func sharedPaymentLines(_ decision: GroupAttendanceDecision, in session: GroupAttendanceSession,
                                    snapshot: LedgerSnapshot, bookings: [BookingState], db: Database)
        throws -> [VisitPaymentLine] {
        var lines: [VisitPaymentLine] = []
        let length = session.appointment.time.duration
        if decision.billedHeadcount > 0 {
            let groupAccount = session.appointment.group.map { PackagePurchaseAccount.group($0.id) }
                ?? .personal(session.appointment.client.id)
            let group = try session.appointment.group.flatMap { try groupForBilling($0.id, in: db) }
            let defaultOwner = try decision.needsPayment && decision.payerID == nil
                ? group.flatMap { try defaultGroupPayer($0, on: session.appointment.time.civilDate, in: db) } : nil
            let recordedPayer = decision.payerID ?? decision.purchaseID.flatMap { snapshot.byID[$0]?.clientID }
            let account = (recordedPayer ?? defaultOwner?.id).map(PackagePurchaseAccount.personal) ?? groupAccount
            let requiresPayer = session.appointment.group != nil && decision.needsPayment && decision.payerID == nil && defaultOwner == nil
            let required = GroupPackage(duration: length, people: decision.billedHeadcount)
            let used = paymentPackage(decision.purchaseID, snapshot: snapshot)
            let status: VisitPaymentLine.Status
            let available: GroupPackage?
            let settlement: VisitPaymentLine.Settlement?
            var waiver: GroupOveragePreview?
            var availableOwnerName: String?
            switch decision.overage {
            case .open:
                status = .overage
                let apply = try groupOveragePreview(account: groupAccount, resolution: .applyPrepaidSession,
                                                    selecting: [session.id], snapshot: snapshot, bookings: bookings, in: db)
                let replacement = apply.visits.first { $0.id == session.id }
                available = replacement?.replacement
                availableOwnerName = replacement?.replacementOwnerName
                settlement = apply.resolvedIDs.contains(session.id) ? .overage(apply) : nil
                let waive = try groupOveragePreview(account: groupAccount, resolution: .waive, selecting: [session.id],
                                                    snapshot: snapshot, bookings: bookings, in: db)
                waiver = waive.resolvedIDs.contains(session.id) ? waive : nil
            case .waived:
                status = .waived
                available = nil
                settlement = nil
            case nil:
                status = decision.needsPayment ? .needsPayment : .covered
                if decision.needsPayment && !requiresPayer {
                    let apply = try groupAttendancePreview(decision.attendeeIDs, guestCount: decision.guestCount ?? 0,
                        useSmallerPackage: nil, in: session, snapshot: snapshot, appliesPrepaidSession: true,
                        additionalOwnSessions: [], db: db)
                    available = apply.selectedPackage
                    availableOwnerName = apply.selectedOwnerName
                    settlement = available.map { _ in .shared(session, apply) }
                } else {
                    available = nil
                    settlement = nil
                }
            }
            let chargedOwner = try decision.payerID.map { try Self.client(withID: $0, in: db).name }
                ?? packageOwnerName(decision.purchaseID, snapshot: snapshot, in: db)
            let alternatePayers = try alternateGroupPayers(in: session, db: db)
            let dropInPayment = requiresPayer ? nil : try group.flatMap {
                try self.dropInPayment(for: session, decision: decision, group: $0, snapshot: snapshot, in: db)
            }
            let pricingPlanID = try group.flatMap {
                try groupPricingPlanID(for: $0, pricing: (try? sessionPricing(from: snapshot).settings) ?? SessionPricing(), in: db)
            }
            lines.append(.init(account: account, name: chargedOwner ?? defaultOwner?.name ?? session.appointment.displayName, isHost: true,
                               required: required, status: status, used: used, available: available,
                               availableOwnerName: availableOwnerName, settlement: settlement, waiver: waiver,
                               alternatePayers: alternatePayers,
                               payerChangeSession: alternatePayers.isEmpty ? nil : session, requiresPayer: requiresPayer,
                               pricingPlanID: pricingPlanID, dropInPayment: dropInPayment,
                               upgrade: decision.upgrade, noChargeGuests: decision.noChargeGuestCount))
        }
        let personalLines = try decision.attendeePayments.map { id, payment -> VisitPaymentLine in
            let client = try Self.client(withID: id, in: db)
            let required = GroupPackage(duration: length, people: 1)
            let status: VisitPaymentLine.Status
            var available: GroupPackage?
            var settlement: VisitPaymentLine.Settlement?
            switch payment {
            case .needsPayment:
                status = .needsPayment
                let apply = try groupAttendancePreview(decision.attendeeIDs, guestCount: decision.guestCount ?? 0,
                    useSmallerPackage: nil, in: session, snapshot: snapshot, appliesPrepaidSession: false,
                    appliesPersonalSessionFor: id, additionalOwnSessions: [], db: db)
                available = paymentPackage(apply.operation.decision?.attendeePayments[id]?.purchaseID, snapshot: snapshot)
                settlement = available.map { _ in .shared(session, apply) }
            case .prepaid: status = .covered
            case .noCharge: status = .noCharge
            }
            return .init(account: .personal(id), name: client.name, isHost: false, required: required, status: status,
                         used: paymentPackage(payment.purchaseID, snapshot: snapshot), available: available,
                         availableOwnerName: nil, settlement: settlement, waiver: nil)
        }
        lines.append(contentsOf: personalLines.sorted {
            ($0.name, $0.account.id.uuidString) < ($1.name, $1.account.id.uuidString)
        })
        return lines
    }

    private func paymentPackage(_ id: UUID?, snapshot: LedgerSnapshot) -> GroupPackage? {
        id.flatMap { snapshot.credits.records[$0]?.purchase.package }
    }
}
