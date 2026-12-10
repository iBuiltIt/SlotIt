import Foundation
import GRDB
import SlotItDomain

public struct AttendanceReview: Equatable, Sendable {
    public let decision: AttendanceDecision?
    public let headIDs: Set<UUID>
    public let hasLedgerConflict: Bool
    public let hasPendingOutcome: Bool
    public let hasActiveCancellation: Bool
}

public struct AttendanceCorrectionPreview: Sendable {
    public let appointmentID: UUID
    public let bookingHeads: Set<UUID>
    public let outcomeHeads: Set<UUID>
    public let replacement: AttendanceInput?
    public let impact: AttendanceImpact
}

public struct SessionLogEntry: Identifiable, Equatable, Sendable {
    public enum ID: Hashable, Sendable {
        case transaction(UUID)
        case visit(UUID)
        case payment(UUID, isGroupPayer: Bool)
        case releasedAssignmentCharge(UUID, fundingID: UUID, isGroupPayer: Bool)
    }

    public enum Activity: Equatable, Sendable {
        case purchase(SessionPurchase)
        case packagePurchase(GroupPackagePurchase)
        case packagePurchaseNeedsReview(GroupPackagePurchase)
        case packageCreditMove(PackageCreditMove, applied: Bool)
        case refund(SessionRefund)
        case visit(AttendanceDecision)
        case groupVisit(GroupAttendanceOperation)
        case groupOverageAdjustment(GroupOverageAdjustment)
        case sessionUpgrade(VisitSessionUpgrade)
        case sessionCharge(String, GroupPackage, GroupAttendeePayment, needsReview: Bool)
        case releasedAssignmentCharge(String, GroupPackage, fundingID: UUID)
    }

    public let id: ID
    public let date: String
    public let activity: Activity
    public let transferWasReleased: Bool
    public let retainedTransferSessions: Int?

    init(id: ID, date: String, activity: Activity, transferWasReleased: Bool = false, retainedTransferSessions: Int? = nil) {
        self.id = id
        self.date = date
        self.activity = activity
        self.transferWasReleased = transferWasReleased
        self.retainedTransferSessions = retainedTransferSessions
    }
}

public struct SessionPricingSnapshot: Equatable, Sendable {
    public let settings: SessionPricing
    public let revisionID: UUID?
}

extension PracticeStore {
    public func ledgerHistory(for clientID: UUID? = nil) throws -> [LedgerEntry] {
        try db.read { try LedgerRecords.entries(in: $0).filter { clientID == nil || $0.clientID == clientID } }
    }

    public func sessionBalance(for clientID: UUID) throws -> SessionBalance {
        try db.read { db in
            _ = try Self.client(withID: clientID, in: db)
            return try ledgerSnapshot(db).balance(for: clientID)
        }
    }

    public func sessionBalances() throws -> [UUID: SessionBalance] {
        try db.read { db in
            let snapshot = try ledgerSnapshot(db)
            let clients = try UUID.fetchAll(db, sql: "SELECT client_id FROM current_client")
            return Dictionary(uniqueKeysWithValues: clients.map { ($0, snapshot.balance(for: $0)) })
        }
    }

    /// Available credit for recording or correcting this solo visit, in quarter-session units.
    public func matchingDaySoloCredit(clientID: UUID, time: AppointmentTime, visitID: UUID) throws -> DayAttendanceCredit? {
        try db.read { db in
            let snapshot = try ledgerSnapshot(db)
            let outcome = snapshot.outcomes[visitID]
            let decision = outcome?.decision
            let noCharge = decision?.noCharge ?? snapshot.noChargeClientIDs.contains(clientID)
            guard snapshot.tracksPayments, !noCharge, !snapshot.conflictedProfileIDs.contains(clientID) else { return nil }
            let guest = try snapshot.visitGuest(visitID)
            let people = outcome.flatMap { snapshot.requiredSoloPeople(for: $0) } ?? (guest.attending ? 2 : 1)
            let packaged = snapshot.matchingPersonalSessions(for: clientID, duration: time.duration,
                                                              headcount: people, excluding: visitID)
            let legacy = snapshot.balance(for: clientID).remainingQuarterUnits + (decision?.legacyQuarterUnits ?? 0)
            return DayAttendanceCredit(quarterUnits: 4 * packaged + max(0, legacy), headcount: people)
        }
    }

    public func hasBillingHistory(for clientID: UUID) throws -> Bool {
        try sessionLog(for: clientID, includingCharges: true).contains { entry in
            switch entry.activity {
            case .visit(let decision): decision.quarterUnits > 0
            case .groupVisit: false
            default: true
            }
        }
    }

    public func sessionLog(for clientID: UUID, includingCharges: Bool = false) throws -> [SessionLogEntry] {
        try db.read { db in
            _ = try Self.client(withID: clientID, in: db)
            let snapshot = try ledgerSnapshot(db)
            var log: [(entry: SessionLogEntry, time: Date, tieBreak: String)] = []

            for (entry, purchase) in snapshot.purchases where entry.clientID == clientID {
                log.append((SessionLogEntry(id: .transaction(entry.id), date: purchase.date, activity: .purchase(purchase)),
                            entry.recordedAt, entry.id.uuidString))
                for (id, refund) in snapshot.refundState(purchaseID: entry.id).applied {
                    log.append((SessionLogEntry(id: .transaction(id), date: refund.date, activity: .refund(refund)),
                                snapshot.byID[id]?.recordedAt ?? entry.recordedAt, id.uuidString))
                }
            }
            for record in snapshot.soloPurchases[clientID, default: []] where !record.isMovedCredit {
                let activity: SessionLogEntry.Activity = record.needsReview
                    ? .packagePurchaseNeedsReview(record.purchase) : .packagePurchase(record.purchase)
                log.append((SessionLogEntry(id: .transaction(record.id), date: record.purchase.date,
                                            activity: activity),
                            record.recordedAt, record.id.uuidString))
            }
            for (entry, upgrade) in snapshot.visitUpgrades where upgrade.quote.groupID == clientID {
                log.append((SessionLogEntry(id: .transaction(entry.id), date: upgrade.quote.date, activity: .sessionUpgrade(upgrade)),
                            entry.recordedAt, entry.id.uuidString))
            }
            for entry in snapshot.entries {
                guard case .packageCreditMove(let move) = entry.fact,
                      move.recipientID == clientID || (move.sourceGroupID == nil && move.sourceID == clientID) else { continue }
                let retained = snapshot.credits.records[entry.id]?.purchase.sessions
                log.append((SessionLogEntry(id: .transaction(entry.id), date: move.date,
                                            activity: .packageCreditMove(move, applied: snapshot.credits.applied.contains(entry.id)),
                                            transferWasReleased: snapshot.releasedPersonalTransfers.contains(entry.id) ||
                                                snapshot.releasedGroupCreditAssignments.contains(entry.id),
                                            retainedTransferSessions: retained == move.sessions ? nil : retained),
                            entry.recordedAt, entry.id.uuidString))
            }
            for (id, outcome) in snapshot.outcomes where snapshot.outcomeClients[id] == clientID {
                guard let decision = outcome.decision else { continue }
                log.append((SessionLogEntry(id: .visit(id), date: decision.visitDate, activity: .visit(decision)),
                            (decision.actual ?? decision.scheduled).start, id.uuidString))
                if includingCharges, let payment = decision.packagePayment {
                    let required = GroupPackage(duration: decision.scheduled.duration,
                                                people: snapshot.requiredSoloPeople(for: outcome) ?? 2)
                    let entry = chargeEntry(for: id, groupPayer: false, name: "Solo", time: decision.scheduled,
                                            required: required, payment: payment.purchaseID.map(GroupAttendeePayment.prepaid) ?? .needsPayment,
                                            needsReview: outcome.needsResolution || snapshot.soloPackageConflicts.contains(id), snapshot: snapshot)
                    log.append((entry, decision.scheduled.start, id.uuidString))
                }
            }

            for (id, review) in snapshot.groupAttendance.reviews {
                guard let operation = review.settled, let decision = operation.decision else { continue }
                if decision.attendeeIDs.contains(clientID) {
                    log.append((SessionLogEntry(id: .visit(id), date: operation.scheduled.civilDate, activity: .groupVisit(operation)),
                                operation.scheduled.start, id.uuidString))
                }
                guard includingCharges else { continue }
                let time = operation.scheduled
                let label = operation.soloHostID == nil ? operation.roster.name : "Solo"
                let groupPayer = decision.payerID ?? operation.soloHostID ?? decision.purchaseID.flatMap { snapshot.byID[$0]?.clientID }
                if groupPayer == clientID, decision.billedHeadcount > 0 {
                    let required = GroupPackage(duration: time.duration, people: decision.billedHeadcount)
                    let payment = decision.purchaseID.map(GroupAttendeePayment.prepaid) ?? .needsPayment
                    log.append((chargeEntry(for: id, groupPayer: true, name: label, time: time, required: required,
                                            payment: payment, needsReview: review.needsReview, snapshot: snapshot),
                                time.start, id.uuidString + "-group"))
                }
                if let payment = decision.attendeePayments[clientID], payment != .noCharge {
                    let required = GroupPackage(duration: time.duration, people: 1)
                    log.append((chargeEntry(for: id, groupPayer: false, name: label, time: time, required: required,
                                            payment: payment, needsReview: review.needsReview, snapshot: snapshot),
                                time.start, id.uuidString))
                }
            }
            if includingCharges {
                for (id, fundingIDs) in snapshot.releasedGroupAssignmentPayments {
                    guard let original = snapshot.byID[id] else { continue }
                    func appendRelease(_ fundingID: UUID?, name: String, time: AppointmentTime, groupPayer: Bool) {
                        guard let fundingID, fundingIDs.contains(fundingID),
                              let package = snapshot.byID[fundingID]?.packageRecord?.purchase.package else { return }
                        let row = SessionLogEntry(id: .releasedAssignmentCharge(id, fundingID: fundingID, isGroupPayer: groupPayer),
                            date: time.civilDate, activity: .releasedAssignmentCharge(name, package, fundingID: fundingID))
                        log.append((row, original.recordedAt, id.uuidString + fundingID.uuidString + (groupPayer ? "-group" : "")))
                    }
                    switch original.fact {
                    case .outcome(let outcome) where original.clientID == clientID:
                        guard let decision = outcome.decision else { continue }
                        appendRelease(decision.packagePayment?.purchaseID, name: "Solo",
                                      time: decision.actual ?? decision.scheduled, groupPayer: false)
                    case .groupAttendance(let operation):
                        guard let decision = operation.decision else { continue }
                        let name = operation.soloHostID == nil ? operation.roster.name : "Solo"
                        let payer = decision.payerID ?? operation.soloHostID ?? decision.purchaseID.flatMap { snapshot.byID[$0]?.clientID }
                        if payer == clientID {
                            appendRelease(decision.purchaseID, name: name, time: operation.scheduled, groupPayer: true)
                        }
                        appendRelease(decision.attendeePayments[clientID]?.purchaseID, name: name,
                                      time: operation.scheduled, groupPayer: false)
                    default:
                        continue
                    }
                }
            }
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = timeZone
            for id in snapshot.groupAttendance.settledOverageResolutions.values.joined() {
                guard case .groupAttendance(let visit) = snapshot.byID[id]?.fact,
                      visit.decision?.attendeeIDs.contains(clientID) == true,
                      let adjustment = snapshot.overageAdjustment(id) else { continue }
                let date = AppointmentTime.dayKey(adjustment.recordedAt, in: calendar)
                log.append((SessionLogEntry(id: .transaction(id), date: date, activity: .groupOverageAdjustment(adjustment)),
                            adjustment.recordedAt, id.uuidString))
            }

            return log.sorted { ($0.entry.date, $0.time, $0.tieBreak) > ($1.entry.date, $1.time, $1.tieBreak) }.map(\.entry)
        }
    }

    private func chargeEntry(for appointmentID: UUID, groupPayer: Bool, name: String, time: AppointmentTime,
                             required: GroupPackage, payment: GroupAttendeePayment, needsReview: Bool,
                             snapshot: LedgerSnapshot) -> SessionLogEntry {
        let used = payment.purchaseID.flatMap { snapshot.credits.records[$0]?.purchase.package }
        return SessionLogEntry(id: .payment(appointmentID, isGroupPayer: groupPayer), date: time.civilDate,
                               activity: .sessionCharge(name, used ?? required, payment, needsReview: needsReview))
    }

    public func restoreCancelledOneOff(_ appointment: Appointment, expectedHeads: Set<UUID>,
                                       recording: ((BookingEditReceipt) -> Void)? = nil) throws -> Appointment {
        try writeBookingEdit([appointment.id], recording: recording) { db in
            guard let booking = try bookingStates(in: db).first(where: { $0.id == appointment.id }),
                  booking.phase == .cancelled, booking.headIDs == expectedHeads, let parent = booking.heads.first,
                  booking.clientID == appointment.client.id,
                  booking.heads.allSatisfy({ $0.standingSlotID == nil && $0.time == appointment.time && $0.group == appointment.group })
            else { throw BookingError.appointmentChanged }
            guard booking.heads.allSatisfy({ $0.reason != GroupRecords.disbandReason }) else {
                throw BookingError.appointmentChanged
            }
            try requireUnrecordedOutcome(booking.id, ledger: ledgerSnapshot(db))
            try validateDestination(appointment, in: db)
            try appendBooking(appointment, kind: .reinstate, after: expectedHeads, inheriting: parent, in: db)
            return appointment
        }
    }

    public func attendanceHistory(for clientID: UUID, from firstDate: String,
                                  through lastDate: String) throws -> [AttendanceDecision] {
        try validateLedgerDate(firstDate)
        try validateLedgerDate(lastDate)
        guard firstDate <= lastDate else { throw AttendanceError.invalidEntry }
        return try db.read { db in
            let snapshot = try ledgerSnapshot(db)
            let matched: [(id: UUID, decision: AttendanceDecision)] = snapshot.outcomes.compactMap { id, outcome in
                guard snapshot.outcomeClients[id] == clientID, let decision = outcome.decision,
                      (firstDate...lastDate).contains(decision.visitDate) else { return nil }
                return (id, decision)
            }
            return matched.sorted {
                let left = ($0.decision.actual ?? $0.decision.scheduled).start
                let right = ($1.decision.actual ?? $1.decision.scheduled).start
                return (left, $0.id.uuidString) < (right, $1.id.uuidString)
            }.map(\.decision)
        }
    }

    public func attendanceReview(appointmentID: UUID) throws -> AttendanceReview {
        try db.read { db in
            let booking = try ledgerBooking(appointmentID, in: db)
            return attendanceReview(for: booking, snapshot: try ledgerSnapshot(db))
        }
    }

    public func attendanceReviews() throws -> [UUID: AttendanceReview] {
        try db.read { db in
            try attendanceReviews(for: bookingStates(in: db), snapshot: ledgerSnapshot(db))
        }
    }

    func attendanceReviews(for bookings: [BookingState], snapshot: LedgerSnapshot) -> [UUID: AttendanceReview] {
        var reviews: [UUID: AttendanceReview] = [:]
        for booking in bookings where booking.canEdit {
            let review = attendanceReview(for: booking, snapshot: snapshot)
            if review.decision != nil || review.hasLedgerConflict || review.hasPendingOutcome {
                reviews[booking.id] = review
            }
        }
        return reviews
    }

    func attendanceReview(for booking: BookingState, snapshot: LedgerSnapshot) -> AttendanceReview {
        let outcome = snapshot.outcomes[booking.id]
        return AttendanceReview(decision: outcome?.decision, headIDs: outcome?.headIDs ?? [],
                                hasLedgerConflict: outcome?.needsResolution == true || snapshot.soloPackageConflicts.contains(booking.id),
                                hasPendingOutcome: snapshot.hasPendingOutcome(booking.id),
                                hasActiveCancellation: activeCancellation(booking, outcome: outcome))
    }

    public func eligibleForReconciliation(on date: String) throws -> [UUID] {
        try validateLedgerDate(date)
        let cutoff = now()
        return try db.read { db in
            let snapshot = try ledgerSnapshot(db)
            return try bookingStates(in: db).filter { booking in
                guard booking.group == nil, let time = booking.time, time.civilDate == date, time.end <= cutoff,
                      booking.overlappingBookingIDs.isEmpty else { return false }
                let outcome = snapshot.outcomes[booking.id]
                if try PracticeSoloAttendanceClearDelivery.blocksUnsupportedSuccessor(outcome?.headIDs ?? [], in: db) { return false }
                return outcome?.decision == nil && outcome?.needsResolution != true && !snapshot.hasPendingOutcome(booking.id) &&
                    snapshot.groupAttendance.reviews[booking.id]?.blocksBookingEdit != true
            }.map(\.id)
        }
    }

    public func dailyValue(on date: String) throws -> DailyPracticeValue {
        try validateLedgerDate(date)
        return try db.read { db in
            let snapshot = try ledgerSnapshot(db)
            let tracksPayments = snapshot.tracksPayments
            let recorded = snapshot.outcomes.values.compactMap(\.decision)
                .filter { $0.visitDate == date }.reduce(0) { $0 + $1.value }
            let projected = try bookingStates(in: db).reduce(into: 0) { total, booking in
                let outcome = snapshot.outcomes[booking.id]
                guard tracksPayments, booking.group == nil, booking.time?.civilDate == date, booking.overlappingBookingIDs.isEmpty,
                      !snapshot.noChargeClientIDs.contains(booking.clientID), !snapshot.conflictedProfileIDs.contains(booking.clientID),
                      snapshot.groupAttendance.reviews[booking.id]?.blocksBookingEdit != true,
                      outcome?.decision == nil, outcome?.needsResolution != true, !snapshot.hasPendingOutcome(booking.id)
                else { return }
                let terms = try snapshot.terms(for: booking)
                total += terms.rate + (terms.guest.price ?? 0)
            }
            return DailyPracticeValue(projected: projected, recorded: recorded, paymentsByCurrency: snapshot.payments(on: date))
        }
    }

    public func sessionPricing() throws -> (settings: SessionPricing, revisionID: UUID?) {
        try db.read { try sessionPricing(in: $0) }
    }

    func sessionPricing(in db: Database) throws -> (settings: SessionPricing, revisionID: UUID?) {
        try sessionPricing(from: ledgerSnapshot(db))
    }

    func sessionPricing(from snapshot: LedgerSnapshot) throws -> (settings: SessionPricing, revisionID: UUID?) {
        let projected = try PracticeSessionPricingSync.projectedSettings(from: snapshot)
        return (projected.settings, projected.revisionID)
    }

    @discardableResult
    public func saveSessionPricing(_ pricing: SessionPricing, expectedRevisionID: UUID?) throws -> UUID {
        let (_, after) = try editSessionPricing(pricing, expectedRevisionID: expectedRevisionID)
        guard let id = after.revisionID else { throw SessionPricingError.settingsChanged }
        return id
    }

    public func editSessionPricing(_ pricing: SessionPricing, expectedRevisionID: UUID?) throws
        -> (before: SessionPricingSnapshot, after: SessionPricingSnapshot) {
        try db.write { db in
            let binding = try PracticeSessionPricingSync.editingBinding(in: db)
            let snapshot = try ledgerSnapshot(db)
            let current = try sessionPricing(from: snapshot)
            let before = SessionPricingSnapshot(settings: current.settings, revisionID: current.revisionID)
            if before.revisionID != nil, before.settings == pricing { return (before, before) }
            guard before.revisionID == expectedRevisionID else { throw SessionPricingError.settingsChanged }
            return (before, try appendSessionPricing(pricing, replacing: before.settings, using: snapshot,
                                                     syncBinding: binding, in: db))
        }
    }

    public func restoreSessionPricing(_ desired: SessionPricingSnapshot, ifCurrent expected: SessionPricingSnapshot,
                                      originalEdit: (before: SessionPricingSnapshot, after: SessionPricingSnapshot)? = nil)
        throws -> SessionPricingSnapshot {
        try db.write { db in
            let binding = try PracticeSessionPricingSync.editingBinding(in: db)
            let snapshot = try ledgerSnapshot(db)
            let current = try sessionPricing(from: snapshot)
            let settings: SessionPricing
            if let originalEdit {
                let heads = Set(snapshot.billingHeads(for: .sessionPricing).map(\.id))
                guard let expectedID = expected.revisionID, let originalID = originalEdit.after.revisionID,
                      let projection = try PracticeSessionPricingSync.projection(for: heads, in: snapshot.byID),
                      projection.containsRevision(expectedID), projection.containsRevision(originalID),
                      snapshot.byID[expectedID].flatMap(PracticeSessionPricingSync.pricingRevision)?.settings == expected.settings,
                      let original = snapshot.byID[originalID].flatMap(PracticeSessionPricingSync.pricingRevision),
                      original.settings == originalEdit.after.settings, original.selection == nil,
                      let baseline = projection.settings(for: original.parents),
                      let restored = SessionPricingRevisionProjection.restoring(desired.settings, expected: expected.settings,
                          current: current.settings, originalBefore: originalEdit.before.settings, originalAfter: originalEdit.after.settings,
                          authoredBaseline: baseline)
                else { throw SessionPricingError.settingsChanged }
                settings = restored
            } else {
                guard current.revisionID == expected.revisionID, current.settings == expected.settings
                else { throw SessionPricingError.settingsChanged }
                settings = desired.settings
            }
            return try appendSessionPricing(settings, replacing: current.settings, using: snapshot,
                                            syncBinding: binding, in: db)
        }
    }

    private func appendSessionPricing(_ pricing: SessionPricing, replacing previous: SessionPricing,
                                      using snapshot: LedgerSnapshot, syncBinding: PracticeSyncBinding?, in db: Database) throws
        -> SessionPricingSnapshot {
        let predecessors = Set(snapshot.billingHeads(for: .sessionPricing).map(\.id))
        let entry = try appendBilling(.sessionPricing(pricing), clientID: nil, predecessors: predecessors, in: db)
        if let syncBinding { try PracticeSessionPricingSync.enrollNewRevision(entry.id, for: syncBinding, in: db) }
        if let planID = previous.defaultPlanID ?? pricing.defaultPlanID {
            try PracticeDataRecords.assignUnassignedPricePlans(to: planID, in: db)
        }
        return SessionPricingSnapshot(settings: pricing, revisionID: entry.id)
    }

    public func practiceBilling() throws -> PracticeBilling {
        try db.read { try ledgerSnapshot($0).practiceBilling().settings }
    }

    public func tracksPayments() throws -> Bool {
        try db.read { try ledgerSnapshot($0).tracksPayments }
    }

    public func setTracksPayments(_ enabled: Bool) throws {
        try db.write { db in
            let settings = try ledgerSnapshot(db).practiceBilling().settings
            let updated = PracticeBilling(visitRate: settings.visitRate, guest: settings.guest,
                allowsLateCancellationCharge: settings.allowsLateCancellationCharge,
                allowsNoShowCharge: settings.allowsNoShowCharge, tracksPayments: enabled)
            try writeBilling(.practice(updated), clientID: nil, in: db)
        }
    }

    public func clientBilling(clientID: UUID) throws -> ClientBilling {
        try db.read { try ledgerSnapshot($0).clientBilling(clientID) }
    }

    public func visitGuest(appointmentID: UUID) throws -> VisitGuest {
        try db.read { try ledgerSnapshot($0).visitGuest(appointmentID) }
    }

    public func setPracticeBilling(_ settings: PracticeBilling) throws {
        try db.write { try writeBilling(.practice(settings), clientID: nil, in: $0) }
    }

    public func setClientBilling(_ settings: ClientBilling, clientID: UUID) throws {
        try db.write { try writeBilling(.client(settings), clientID: clientID, in: $0) }
    }

    public func billingPolicyFieldReviews(clientID: UUID? = nil) throws -> [BillingPolicyFieldReview] {
        let scope = clientID.map(BillingScope.client) ?? .practice
        return try db.read { try ledgerSnapshot($0).billingPolicy(scope).reviews }
    }

    public func billingPolicyFieldReviews(appointmentID: UUID) throws -> [BillingPolicyFieldReview] {
        try db.read { try ledgerSnapshot($0).billingPolicy(.visit(appointmentID)).reviews }
    }

    public func billingPolicyReviewSubjects() throws -> (practice: Bool, clients: [Client], visits: [Appointment]) {
        try db.read { db in
            let snapshot = try ledgerSnapshot(db)
            let practice = !snapshot.billingPolicy(.practice).reviews.isEmpty
            let clients = try clientProfiles(in: db).map(\.client).filter {
                !snapshot.billingPolicy(.client($0.id)).reviews.isEmpty
            }
            let held = snapshot.visitsWithBillingPolicyReviews
            let visits = held.isEmpty ? [] : try Self.currentBookings(db, for: nil, states: bookingStates(in: db)).filter { held.contains($0.id) }
            return (practice, clients, visits)
        }
    }

    @discardableResult
    public func resolveBillingPolicyField(_ review: BillingPolicyFieldReview, keeping revisionID: UUID,
                                          clientID: UUID? = nil) throws -> UUID {
        let scope = clientID.map(BillingScope.client) ?? .practice
        return try db.write { try resolveBillingPolicyField(review, keeping: revisionID, scope: scope, clientID: clientID, in: $0) }
    }

    @discardableResult
    public func resolveBillingPolicyField(_ review: BillingPolicyFieldReview, keeping revisionID: UUID,
                                          appointmentID: UUID) throws -> UUID {
        try db.write { db in
            let booking = try ledgerBooking(appointmentID, in: db)
            guard booking.canEdit else { throw AttendanceError.appointmentNotEligible }
            return try resolveBillingPolicyField(review, keeping: revisionID, scope: .visit(appointmentID), clientID: booking.clientID, in: db)
        }
    }

    private func resolveBillingPolicyField(_ review: BillingPolicyFieldReview, keeping revisionID: UUID,
                                           scope: BillingScope, clientID: UUID?, in db: Database) throws -> UUID {
        let policy = try ledgerSnapshot(db).billingPolicy(scope)
        guard policy.reviews.contains(review) else { throw AttendanceError.outcomeChanged }
        let selection = BillingPolicySelection(field: review.field, selectedRevisionID: revisionID,
            comparedRevisionIDs: Set(review.alternatives.flatMap(\.revisionIDs)))
        guard let change = policy.change(selecting: selection, at: review.headIDs) else { throw AttendanceError.invalidEntry }
        return try appendBilling(change, clientID: clientID, predecessors: review.headIDs, policySelection: selection, in: db).id
    }

    public func setVisitGuest(_ guest: VisitGuest, appointmentID: UUID) throws {
        try db.write { db in
            let booking = try ledgerBooking(appointmentID, in: db)
            guard booking.canEdit else { throw AttendanceError.appointmentNotEligible }
            try writeBilling(.visit(appointmentID: appointmentID, guest), clientID: booking.clientID, in: db)
        }
    }

    @discardableResult
    public func recordPurchase(_ purchase: SessionPurchase, clientID: UUID, id: UUID = UUID()) throws -> UUID {
        try db.write { db in
            let snapshot = try ledgerSnapshot(db)
            let fact = LedgerEntry.Fact.purchase(purchase)
            if try previouslySaved(id, clientID: clientID, fact: fact, snapshot: snapshot) { return id }
            let entry = LedgerEntry(id: id, clientID: clientID, recordedAt: now(), fact: fact)
            try validateLedgerEntry(entry, in: db)
            try LedgerRecords.append(entry, in: db)
            return id
        }
    }

    public func refundState(purchaseID: UUID) throws -> LedgerProjection.RefundState {
        try db.read { db in
            let snapshot = try ledgerSnapshot(db)
            _ = try purchaseEntry(purchaseID, snapshot: snapshot)
            return snapshot.refundState(purchaseID: purchaseID)
        }
    }

    public func previewRefund(purchaseID: UUID, on date: String, sessions: Int, amount: Int) throws -> RefundImpact {
        try db.read { db in
            let snapshot = try ledgerSnapshot(db)
            let (clientID, purchase) = try purchaseEntry(purchaseID, snapshot: snapshot)
            let refund = try approvedRefund(purchaseID: purchaseID, purchase: purchase, clientID: clientID, date: date,
                                            sessions: sessions, amount: amount, note: nil, snapshot: snapshot, in: db)
            return RefundImpact(remainingQuarterUnits: snapshot.balance(for: clientID).remainingQuarterUnits - 4 * refund.sessions,
                                returnedAmount: refund.amount)
        }
    }

    @discardableResult
    public func refundPurchase(_ purchaseID: UUID, on date: String, sessions: Int, amount: Int,
                               note: String? = nil, id: UUID = UUID()) throws -> UUID {
        try db.write { db in
            let snapshot = try ledgerSnapshot(db)
            let (clientID, purchase) = try purchaseEntry(purchaseID, snapshot: snapshot)
            if let saved = snapshot.byID[id] {
                guard saved.clientID == clientID, case .refund(let refund) = saved.fact,
                      refund.purchaseID == purchaseID, refund.date == date, refund.sessions == sessions,
                      refund.amount == amount, refund.note == note else { throw AttendanceError.invalidEntry }
                return id
            }
            let refund = try approvedRefund(purchaseID: purchaseID, purchase: purchase, clientID: clientID, date: date,
                                            sessions: sessions, amount: amount, note: note, snapshot: snapshot, in: db)
            let entry = LedgerEntry(id: id, clientID: clientID, recordedAt: now(), fact: .refund(refund))
            try LedgerRecords.append(entry, in: db)
            return id
        }
    }

    public func resolveRefunds(purchaseID: UUID, expectedHeads: Set<UUID>, keeping refundIDs: Set<UUID>) throws {
        try saveRefundResolution(purchaseID: purchaseID, expectedHeads: expectedHeads, keeping: refundIDs, reviewed: nil)
    }

    func saveRefundResolution(purchaseID: UUID, expectedHeads: Set<UUID>, keeping refundIDs: Set<UUID>,
                              reviewed: RefundConflictReviewState?) throws {
        try db.write { db in
            let snapshot = try ledgerSnapshot(db)
            let (clientID, purchase) = try purchaseEntry(purchaseID, snapshot: snapshot)
            let refunds = snapshot.refunds(for: clientID)
            if refunds.headIDs.count == 1, let id = refunds.headIDs.first,
               case .resolveRefunds(let saved) = snapshot.byID[id]?.fact,
               saved.purchaseID == purchaseID, saved.predecessors == expectedHeads, saved.keeping == refundIDs { return }
            guard expectedHeads == refunds.headIDs else { throw AttendanceError.outcomeChanged }
            guard !refunds.hasPendingOperations else { throw AttendanceError.outcomeNeedsReview }
            if let reviewed {
                let current = try refundConflictReview(purchaseID: purchaseID, purchase: purchase, clientID: clientID,
                                                       snapshot: snapshot, in: db)
                guard current == reviewed else { throw AttendanceError.outcomeChanged }
                guard refundIDs.isSubset(of: Set(current.choices.map(\.id))) else { throw AttendanceError.invalidEntry }
            }
            guard refunds.needsResolution, Set(refunds.applied.keys).isSubset(of: refundIDs)
            else { throw AttendanceError.invalidEntry }
            let resolution = RefundResolution(purchaseID: purchaseID, predecessors: expectedHeads, keeping: refundIDs,
                                              funding: snapshot.resolutionFunding(for: clientID))
            let entry = LedgerEntry(clientID: clientID, recordedAt: now(), fact: .resolveRefunds(resolution))
            try validateDependencies(entry, with: snapshot.byID)
            try LedgerRecords.append(entry, in: db)
            let updated = try ledgerSnapshot(db)
            let settled = updated.refunds(for: clientID)
            let extra = settled.sessions - refunds.sessions
            guard !settled.needsResolution,
                  extra == 0 || extra * 4 <= snapshot.balance(for: clientID).remainingQuarterUnits
            else { throw AttendanceError.refundExceedsAvailable }
            if reviewed != nil, Set(settled.applied.keys) != refundIDs { throw AttendanceError.outcomeChanged }
        }
    }

    public func previewAttendance(_ input: AttendanceInput, appointmentID: UUID,
                                  cancellingBooking: Bool = false,
                                  soloAttendanceTrialBinding: PracticeSyncBinding? = nil,
                                  includesFirstSoloPrepaidAttendance: Bool = false,
                                  allowsOrdinaryNoShow: Bool = false) throws -> AttendanceImpact {
        try db.read { db in
            let booking = try ledgerBooking(appointmentID, in: db)
            let snapshot = try ledgerSnapshot(db)
            let ordinaryNoShow = allowsOrdinaryNoShow && input.kind == .noShow
            guard try !PracticeSoloAttendanceClearDelivery.blocksUnsupportedSuccessor(snapshot.outcomes[booking.id]?.headIDs ?? [],
                                                                                       in: db)
            else { throw AttendanceError.outcomeNeedsReview }
            if let binding = soloAttendanceTrialBinding {
                try requireSoloAttendanceTrialBinding(binding, in: db)
                guard !cancellingBooking, isSoloAttendanceTrialInput(input) || ordinaryNoShow else {
                    throw AttendanceError.invalidEntry
                }
                try requireTrialFirstAttendance(input, booking: booking, snapshot: snapshot, binding: binding,
                    includesFirstSoloPrepaidAttendance: includesFirstSoloPrepaidAttendance, in: db)
            }
            if !input.kind.isCancellation {
                try requireReviewedAttendanceMove(for: booking, snapshot: snapshot, in: db)
            } else if try terminalAttendanceClearReview(for: booking, snapshot: snapshot, in: db) != nil {
                throw AttendanceError.outcomeNeedsReview
            }
            let proposed = try newDecision(
                input, booking: booking, cancellingBooking: cancellingBooking, snapshot: snapshot
            )
            if let binding = soloAttendanceTrialBinding, !ordinaryNoShow, !PracticeSoloAttendanceSyncWire.isZeroEffect(proposed) {
                guard includesFirstSoloPrepaidAttendance, proposed.kind == .attended,
                      case .prepaid(let purchaseID) = proposed.packagePayment,
                      let purchase = try PracticeLedgerSyncWire.stored(purchaseID, in: db)
                else { throw AttendanceError.outcomeChanged }
                if case .packageCreditMove = purchase.entry.fact {
                    guard try PracticeLedgerSyncWire.hasAcknowledgedTransfer(purchase, for: binding, in: db)
                    else { throw AttendanceError.outcomeChanged }
                } else {
                    guard try PracticeSoloPrepaidAttendanceSyncWire.hasFundingEvidence(purchase, for: binding, in: db),
                          try PracticeSoloPrepaidAttendanceSyncInbox.permitsAdditionalClaim(purchase, on: booking.id,
                                                                                           for: binding, in: self, db: db)
                    else { throw AttendanceError.outcomeChanged }
                }
            }
            if booking.group == nil, !input.kind.isCancellation {
                try requireCertainRecurringAttendees(for: booking, in: db)
            }
            return AttendanceImpact(previous: nil, proposed: proposed)
        }
    }

    public func previewAttendanceCorrection(appointmentID: UUID, expectedHeads: Set<UUID>,
                                            replacement: AttendanceInput?) throws -> AttendanceImpact {
        try db.read { db in
            let booking = try ledgerBooking(appointmentID, in: db)
            let snapshot = try ledgerSnapshot(db)
            try requireReviewedAttendanceMove(for: booking, snapshot: snapshot, in: db)
            if try PracticeSoloAttendanceConflictSync.holdsOrdinaryCorrection(for: appointmentID,
                heads: snapshot.outcomes[appointmentID]?.headIDs ?? [], in: db) {
                throw AttendanceError.outcomeNeedsReview
            }
            return try correctionImpact(booking: booking, expectedHeads: expectedHeads,
                                        replacement: replacement, snapshot: snapshot)
        }
    }

    public func previewAttendanceCorrections(for appointment: Appointment,
                                             replacements: [AttendanceInput?]) throws -> [AttendanceCorrectionPreview] {
        try db.read { db in
            let booking = try ledgerBooking(appointment.id, in: db)
            guard booking.time == appointment.time, booking.clientID == appointment.client.id
            else { throw BookingError.appointmentChanged }
            let snapshot = try ledgerSnapshot(db)
            return try correctionPreviews(for: booking, replacements: replacements, snapshot: snapshot, in: db)
        }
    }

    /// Available menu actions for the visible bookings, using one booking and ledger snapshot.
    public func attendanceCorrectionMenus(for ids: Set<UUID>) throws -> [UUID: [AttendanceCorrectionPreview]] {
        guard !ids.isEmpty else { return [:] }
        return try db.read { db in
            let snapshot = try ledgerSnapshot(db)
            var result: [UUID: [AttendanceCorrectionPreview]] = [:]
            for booking in try bookingStates(in: db) where ids.contains(booking.id) && booking.group == nil && booking.canEdit {
                let outcome = snapshot.outcomes[booking.id]
                let replacements: [AttendanceInput?]
                switch outcome?.decision?.kind {
                case .attended: replacements = [nil]
                case .noShow: replacements = [AttendanceInput(.attended), nil]
                case .some(let kind) where kind.isCancellation && activeCancellation(booking, outcome: outcome): replacements = [nil]
                default: continue
                }
                result[booking.id] = try? correctionPreviews(for: booking, replacements: replacements, snapshot: snapshot, in: db)
            }
            return result
        }
    }

    private func correctionPreviews(for booking: BookingState, replacements: [AttendanceInput?],
                                    snapshot: LedgerSnapshot, in db: Database) throws -> [AttendanceCorrectionPreview] {
        try requireReviewedAttendanceMove(for: booking, snapshot: snapshot, in: db)
        guard let current = snapshot.outcomes[booking.id] else { throw AttendanceError.outcomeChanged }
        guard try !PracticeSoloAttendanceConflictSync.holdsOrdinaryCorrection(for: booking.id, heads: current.headIDs, in: db)
        else { return [] }
        return try replacements.compactMap { replacement in
            do {
                let impact = try correctionImpact(booking: booking, expectedHeads: current.headIDs,
                                                  replacement: replacement, snapshot: snapshot)
                return AttendanceCorrectionPreview(appointmentID: booking.id, bookingHeads: booking.headIDs,
                                                  outcomeHeads: current.headIDs, replacement: replacement, impact: impact)
            } catch AttendanceError.billingTermsNeedReview {
                return nil
            }
        }
    }

    public func recordAttendance(_ input: AttendanceInput, appointmentID: UUID,
                                 expectedBookingHeads: Set<UUID>? = nil, expectedDecision: AttendanceDecision? = nil,
                                 soloAttendanceTrialBinding: PracticeSyncBinding? = nil,
                                 includesFirstSoloPrepaidAttendance: Bool = false,
                                 allowsOrdinaryNoShow: Bool = false,
                                 id: UUID = UUID()) throws {
        if includesFirstSoloPrepaidAttendance, let binding = soloAttendanceTrialBinding,
           let decision = expectedDecision, case .prepaid(let purchaseID) = decision.packagePayment {
            guard input.kind == .attended, isSoloAttendanceTrialInput(input),
                  let heads = expectedBookingHeads, heads.count == 1, let create = heads.first
            else { throw AttendanceError.outcomeChanged }
            let usesTransfer = try db.read { db in
                if case .packageCreditMove? = try PracticeLedgerSyncWire.stored(purchaseID, in: db)?.entry.fact { return true }
                return false
            }
            if usesTransfer {
                _ = try saveAttendance(input, appointmentID: appointmentID, selected: nil, expectedBookingHeads: heads,
                                       expectedDecision: decision, trialBinding: binding, transferredCreditID: purchaseID, id: id)
                return
            }
            _ = try recordFirstSoloPrepaidAttendance(appointmentID: appointmentID, expectedBookingCreateID: create,
                                                   expectedDecision: decision, binding: binding, id: id)
            return
        }
        _ = try saveAttendance(input, appointmentID: appointmentID, selected: nil, expectedBookingHeads: expectedBookingHeads,
                               expectedDecision: expectedDecision, trialBinding: soloAttendanceTrialBinding,
                               allowsOrdinaryNoShow: allowsOrdinaryNoShow, id: id)
    }

    /// Validate the card the user acted on and record its charge in the same transaction.
    public func recordAttendance(_ input: AttendanceInput, for selected: Appointment,
                                 soloAttendanceTrialBinding: PracticeSyncBinding? = nil, id: UUID = UUID()) throws -> AttendanceDecision {
        try saveAttendance(input, appointmentID: selected.id, selected: selected, expectedBookingHeads: nil,
                           expectedDecision: nil, trialBinding: soloAttendanceTrialBinding, id: id)
    }

    /// Commit the reviewed first paid decision and its exact delivery intent together.
    func recordFirstSoloPrepaidAttendance(appointmentID: UUID, expectedBookingCreateID: UUID,
                                          expectedDecision: AttendanceDecision, binding: PracticeSyncBinding,
                                          id: UUID) throws -> AttendanceDecision {
        try db.write { db in
            try requireSoloAttendanceTrialBinding(binding, in: db)
            let input = AttendanceInput(.attended)
            let snapshot = try ledgerSnapshot(db)
            if let saved = try savedOutcome(id, appointmentID: appointmentID, input: input, snapshot: snapshot) {
                guard saved == expectedDecision,
                      let receipt = try PracticeSoloPrepaidAttendanceSyncOutbox.exactInstalled(id, for: binding, in: db),
                      try PracticeSoloPrepaidAttendanceSyncWire.decode(receipt).proof.bookingCreateID == expectedBookingCreateID
                else { throw AttendanceError.outcomeChanged }
                return saved
            }
            let booking = try ledgerBooking(appointmentID, expectedHeads: [expectedBookingCreateID], in: db)
            guard snapshot.outcomes[appointmentID] == nil,
                  try isEligibleSoloAttendanceTrialBooking(booking, binding: binding, in: db),
                  let time = booking.time
            else { throw AttendanceError.outcomeChanged }
            try requireAvailableForAttendance(time, in: db)
            let saved = try record(input, booking: booking, id: id, expectedDecision: expectedDecision,
                                   snapshot: snapshot, pendingUpload: false, in: db)
            try PracticeSoloPrepaidAttendanceSyncOutbox.enroll(id, booking: booking, for: binding, in: self, db: db)
            return saved
        }
    }

    private func saveAttendance(_ input: AttendanceInput, appointmentID: UUID, selected: Appointment?,
                                expectedBookingHeads: Set<UUID>?, expectedDecision: AttendanceDecision?,
                                trialBinding: PracticeSyncBinding?, transferredCreditID: UUID? = nil,
                                allowsOrdinaryNoShow: Bool = false,
                                id: UUID) throws -> AttendanceDecision {
        try db.write { db in
            let ordinaryNoShow = allowsOrdinaryNoShow && input.kind == .noShow
            if let trialBinding {
                try requireSoloAttendanceTrialBinding(trialBinding, in: db)
                guard isSoloAttendanceTrialInput(input) || ordinaryNoShow else { throw AttendanceError.invalidEntry }
                if let transferredCreditID {
                    guard let funding = try PracticeLedgerSyncWire.stored(transferredCreditID, in: db),
                          try PracticeLedgerSyncWire.hasAcknowledgedTransfer(funding, for: trialBinding, in: db)
                    else { throw AttendanceError.outcomeChanged }
                }
            }
            let snapshot = try ledgerSnapshot(db)
            if let saved = try savedOutcome(id, appointmentID: appointmentID, input: input, snapshot: snapshot) {
                let usesOrdinaryReceipt = transferredCreditID != nil ||
                    (ordinaryNoShow && !PracticeSoloAttendanceSyncWire.isZeroEffect(saved))
                if let trialBinding {
                    guard expectedDecision == nil || expectedDecision == saved,
                          selected == nil || selected?.time == saved.scheduled,
                          try hasConnectedAttendanceReceipt(id, bookingHeads: expectedBookingHeads, clientID: selected?.client.id,
                              ordinaryDecision: usesOrdinaryReceipt ? saved : nil, for: trialBinding, in: db)
                    else { throw AttendanceError.outcomeChanged }
                }
                return saved
            }
            let booking = try ledgerBooking(appointmentID, expectedHeads: expectedBookingHeads, in: db)
            if let selected, booking.time != selected.time || booking.clientID != selected.client.id { throw BookingError.appointmentChanged }
            if let trialBinding {
                try requireTrialFirstAttendance(input, booking: booking, snapshot: snapshot, binding: trialBinding,
                    includesFirstSoloPrepaidAttendance: transferredCreditID != nil, in: db)
            }
            if !input.kind.isCancellation, let time = booking.time,
               hasUnrecordedOutcome(booking.id, ledger: snapshot) {
                try requireAvailableForAttendance(time, in: db)
            }
            let saved = try record(input, booking: booking, id: id, expectedDecision: expectedDecision, snapshot: snapshot,
                                   standaloneFirstAttendance: trialBinding != nil, in: db)
            let usesOrdinaryReceipt = transferredCreditID != nil ||
                (ordinaryNoShow && !PracticeSoloAttendanceSyncWire.isZeroEffect(saved))
            if let trialBinding, try !hasConnectedAttendanceReceipt(id, bookingHeads: expectedBookingHeads,
                clientID: booking.clientID, ordinaryDecision: usesOrdinaryReceipt ? saved : nil, for: trialBinding, in: db) {
                throw AttendanceError.outcomeChanged
            }
            return saved
        }
    }

    private func hasConnectedAttendanceReceipt(_ id: UUID, bookingHeads: Set<UUID>?, clientID: UUID?,
                                               ordinaryDecision: AttendanceDecision?, for binding: PracticeSyncBinding,
                                               in db: Database) throws -> Bool {
        if let ordinaryDecision {
            guard let record = try PracticeLedgerSyncWire.stored(id, in: db), case .outcome(let outcome) = record.entry.fact,
                  outcome.decision == ordinaryDecision, outcome.predecessors.isEmpty,
                  let observed = outcome.observedBookingHeads, !observed.isEmpty,
                  bookingHeads == nil || observed == bookingHeads,
                  clientID == nil || clientID == record.entry.clientID
            else { return false }
            return try PracticeLedgerSyncWire.hasOrdinaryReceipt(id, for: binding, in: db)
        }
        return try PracticeSoloAttendanceConflictSync.hasExactFirstReceipt(id: id, expectedBookingHeads: bookingHeads,
            expectedClientID: clientID, binding: binding, in: db)
    }

    private func isSoloAttendanceTrialInput(_ input: AttendanceInput) -> Bool {
        (input.kind == .attended || input.kind == .noShow) &&
            input.actual == nil && input.reportedCancellation == nil && !input.chargeMissedVisit
    }

    private func requireTrialFirstAttendance(_ input: AttendanceInput, booking: BookingState, snapshot: LedgerSnapshot,
                                             binding: PracticeSyncBinding, includesFirstSoloPrepaidAttendance: Bool = false,
                                             in db: Database) throws {
        guard snapshot.outcomes[booking.id] == nil,
              input.kind != .attended || !snapshot.tracksPayments ||
                snapshot.noChargeClientIDs.contains(booking.clientID) || includesFirstSoloPrepaidAttendance,
              try isEligibleSoloAttendanceTrialBooking(booking, binding: binding, in: db),
              try PracticeSoloAttendanceConflictSync.canReview(booking, for: binding, in: self, db: db)
        else { throw AttendanceError.outcomeChanged }
    }

    public func reconcileAttendance(_ selection: [UUID: AttendanceInput]) throws {
        try db.write { db in
            let bookings = Dictionary(uniqueKeysWithValues: try bookingStates(in: db).map { ($0.id, $0) })
            for id in selection.keys.sorted(by: { $0.uuidString < $1.uuidString }) {
                guard let input = selection[id], let booking = bookings[id], let time = booking.time, !input.kind.isCancellation,
                      booking.group == nil, booking.canEdit, booking.overlappingBookingIDs.isEmpty
                else { throw AttendanceError.appointmentNotEligible }
                let snapshot = try ledgerSnapshot(db)
                if hasUnrecordedOutcome(booking.id, ledger: snapshot) {
                    guard time.end <= now() else { throw AttendanceError.appointmentNotEligible }
                    try requireAvailableForAttendance(time, in: db)
                }
                try record(input, booking: booking, id: UUID(), snapshot: snapshot, in: db)
            }
        }
    }

    public func recordStandingAttendance(_ input: AttendanceInput, slotID: UUID, on day: Date) throws {
        try db.write { db in
            let visit = try standingVisit(slotID: slotID, on: day, in: db)
            _ = try commit(visit, requireSelectedTime: true, in: db)
            try record(input, booking: ledgerBooking(visit.id, in: db), id: UUID(), snapshot: ledgerSnapshot(db), in: db)
        }
    }

    public func recordStandingAttendance(_ input: AttendanceInput, for selected: StandingVisit, id: UUID = UUID()) throws
        -> Appointment {
        try saveStandingAttendance(input, for: selected, id: id).appointment
    }

    public func saveStandingAttendance(_ input: AttendanceInput, for selected: StandingVisit, id: UUID = UUID()) throws
        -> (appointment: Appointment, decision: AttendanceDecision) {
        try db.write { db in
            let snapshot = try ledgerSnapshot(db)
            if let saved = try savedOutcome(id, appointmentID: selected.id, input: input, snapshot: snapshot) {
                let booking = try ledgerBooking(selected.id, in: db)
                guard let time = booking.time else { throw AttendanceError.appointmentNotEligible }
                return (Appointment(id: booking.id, client: try Self.client(withID: booking.clientID, in: db), time: time), saved)
            }
            let visit = try matchingStandingVisit(selected, in: db)
            guard visit.slot.group == nil, try !bookingStates(in: db).contains(where: { $0.id == visit.id }) else {
                throw AttendanceError.outcomeChanged
            }
            let appointment = try commit(visit, requireSelectedTime: true, in: db)
            let decision = try record(input, booking: ledgerBooking(visit.id, in: db), id: id, snapshot: snapshot, in: db)
            return (appointment, decision)
        }
    }

    public func cancelBookingRecordingOutcome(appointmentID: UUID, reason: String, outcome input: AttendanceInput,
                                              expectedBookingHeads: Set<UUID>? = nil,
                                              expectedDecision: AttendanceDecision? = nil, id: UUID = UUID()) throws {
        guard input.kind.isCancellation else { throw AttendanceError.invalidEntry }
        let reason = try cancellationReason(reason)
        try db.write { db in
            let snapshot = try ledgerSnapshot(db)
            if try savedOutcome(id, appointmentID: appointmentID, input: input, snapshot: snapshot) != nil { return }
            let before = try ledgerBooking(appointmentID, expectedHeads: expectedBookingHeads, in: db)
            guard try terminalAttendanceClearReview(for: before, snapshot: snapshot, in: db) == nil
            else { throw AttendanceError.outcomeNeedsReview }
            try cancel(before, reason: reason, in: db)
            let after = try ledgerBooking(appointmentID, in: db)
            try record(input, booking: after, id: id, expectedDecision: expectedDecision, snapshot: snapshot, in: db)
        }
    }

    public func correctAttendance(appointmentID: UUID, expectedHeads: Set<UUID>,
                                  replacement: AttendanceInput?, note: String,
                                  expectedBookingHeads: Set<UUID>? = nil, expectedImpact: AttendanceImpact? = nil,
                                  id: UUID = UUID()) throws {
        let note = note.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !note.isEmpty else { throw AttendanceError.invalidEntry }
        try db.write { db in
            try applyAttendanceCorrection(appointmentID: appointmentID, expectedHeads: expectedHeads, replacement: replacement,
                                          note: note, expectedBookingHeads: expectedBookingHeads, expectedImpact: expectedImpact,
                                          id: id, in: db)
        }
    }

    func applyAttendanceCorrection(appointmentID: UUID, expectedHeads: Set<UUID>, replacement: AttendanceInput?, note: String,
                                   expectedBookingHeads: Set<UUID>? = nil, expectedImpact: AttendanceImpact? = nil,
                                   id: UUID = UUID(), in db: Database) throws {
        let snapshot = try ledgerSnapshot(db)
        if let saved = snapshot.byID[id] {
            guard case .outcome(let outcome) = saved.fact, outcome.appointmentID == appointmentID,
                  outcome.reviewedMoveClear == nil, outcome.reviewedPaidMove == nil,
                  outcome.predecessors == expectedHeads, outcome.note == note,
                  outcome.decision.map({ decision in replacement.map { matches(decision, input: $0) } ?? false })
                      ?? (replacement == nil)
            else { throw AttendanceError.invalidEntry }
            return
        }
        let booking = try ledgerBooking(appointmentID, expectedHeads: expectedBookingHeads, in: db)
        try requireReviewedAttendanceMove(for: booking, snapshot: snapshot, in: db)
        if try PracticeSoloAttendanceConflictSync.holdsOrdinaryCorrection(for: appointmentID,
            heads: snapshot.outcomes[appointmentID]?.headIDs ?? [], in: db) {
            throw AttendanceError.outcomeNeedsReview
        }
        let impact = try correctionImpact(booking: booking, expectedHeads: expectedHeads,
                                          replacement: replacement, snapshot: snapshot)
        if let expectedImpact, impact != expectedImpact { throw AttendanceError.outcomeChanged }
        let reuse = try snapshot.groupAssignmentReuse(for: impact.proposed, appointmentID: appointmentID, id: id, clientID: booking.clientID)
        let op = OutcomeOperation(appointmentID: appointmentID, decision: impact.proposed,
                                  predecessors: expectedHeads, note: note,
                                  refundContext: snapshot.debitContext(for: impact.proposed, clientID: booking.clientID),
                                  observedBookingHeads: observedBookingHeads(for: impact.proposed, booking: booking),
                                  reviewedMoveClear: nil, groupAssignmentReuse: reuse)
        try LedgerRecords.append(LedgerEntry(id: id, clientID: booking.clientID, recordedAt: now(), fact: .outcome(op)), in: db)
    }

    public func resolveAttendance(appointmentID: UUID, expectedHeads: Set<UUID>, choosing selectedID: UUID,
                                  soloAttendanceTrialBinding: PracticeSyncBinding? = nil) throws {
        try db.write { db in
            let trialBooking: BookingState?
            if let binding = soloAttendanceTrialBinding {
                try requireSoloAttendanceTrialBinding(binding, in: db)
                let booking = try ledgerBooking(appointmentID, in: db)
                guard try isEligibleSoloAttendanceTrialBooking(booking, binding: binding, in: db)
                else { throw AttendanceError.outcomeChanged }
                trialBooking = booking
            } else { trialBooking = nil }
            let snapshot = try ledgerSnapshot(db)
            guard snapshot.heldAttendanceReviewPurchasesByVisit[appointmentID] == nil
            else { throw AttendanceError.outcomeNeedsReview }
            let current = snapshot.outcomes[appointmentID]
            if let current, current.headIDs.count == 1, let id = current.headIDs.first,
               case .outcome(let resolution) = snapshot.byID[id]?.fact,
               resolution.predecessors == expectedHeads, resolution.chosenOperationID == selectedID {
                if let binding = soloAttendanceTrialBinding, let booking = trialBooking {
                    guard try PracticeSoloAttendanceConflictSync.hasExactCurrentChoice(current, booking: booking,
                        binding: binding, snapshot: snapshot, in: db)
                    else { throw AttendanceError.outcomeChanged }
                }
                return
            }
            guard let current, current.headIDs == expectedHeads else { throw AttendanceError.outcomeChanged }
            if let binding = soloAttendanceTrialBinding, let booking = trialBooking {
                guard try PracticeSoloAttendanceConflictSync.canReview(booking, for: binding, in: self, db: db)
                else { throw AttendanceError.outcomeChanged }
            }
            guard !snapshot.hasPendingOutcome(appointmentID),
                  try !PracticeSoloAttendanceConflictSync.hasUnreviewedEvidence(for: appointmentID, heads: expectedHeads, in: db),
                  current.needsResolution, expectedHeads.contains(selectedID),
                  let selected = snapshot.byID[selectedID], case .outcome(let operation) = selected.fact
            else { throw AttendanceError.invalidEntry }
            let resolution = OutcomeOperation(appointmentID: appointmentID, decision: operation.decision,
                                              predecessors: expectedHeads, chosenOperationID: selectedID,
                                              refundContext: snapshot.debitContext(for: operation.decision, clientID: selected.clientID),
                                              observedBookingHeads: operation.observedBookingHeads)
            try LedgerRecords.append(LedgerEntry(clientID: selected.clientID, recordedAt: now(), fact: .outcome(resolution)), in: db)
            if snapshot.mixedPrepaidHolds.fundingByVisit[appointmentID] != nil {
                let settled = try ledgerSnapshot(db)
                guard settled.outcomes[appointmentID]?.decision == operation.decision,
                      !settled.soloPackageConflicts.contains(appointmentID),
                      snapshot.credits.applied.isSubset(of: settled.credits.applied),
                      settled.outcomes.filter({ $0.key != appointmentID }) == snapshot.outcomes.filter({ $0.key != appointmentID }),
                      settled.groupAttendance.reviews == snapshot.groupAttendance.reviews
                else { throw AttendanceError.outcomeNeedsReview }
            }
            if resolution.decision == nil, let booking = try bookingStates(in: db).first(where: { $0.id == appointmentID }),
               try terminalAttendanceClearReview(for: booking, snapshot: ledgerSnapshot(db), in: db) != nil {
                throw AttendanceError.outcomeNeedsReview
            }
        }
    }

    private func savedOutcome(_ id: UUID, appointmentID: UUID, input: AttendanceInput,
                              snapshot: LedgerSnapshot) throws -> AttendanceDecision? {
        guard let saved = snapshot.byID[id] else { return nil }
        guard case .outcome(let op) = saved.fact, op.appointmentID == appointmentID,
              op.reviewedPaidMove == nil, let decision = op.decision, matches(decision, input: input)
        else { throw AttendanceError.invalidEntry }
        return decision
    }

    @discardableResult
    private func record(_ input: AttendanceInput, booking: BookingState, id: UUID,
                        expectedDecision: AttendanceDecision? = nil, snapshot: LedgerSnapshot,
                        standaloneFirstAttendance: Bool = false, pendingUpload: Bool = true,
                        in db: Database) throws -> AttendanceDecision {
        if !input.kind.isCancellation { try requireReviewedAttendanceMove(for: booking, snapshot: snapshot, in: db) }
        let current = snapshot.outcomes[booking.id]
        guard try !PracticeSoloAttendanceClearDelivery.blocksUnsupportedSuccessor(current?.headIDs ?? [], in: db)
        else { throw AttendanceError.outcomeNeedsReview }
        if current?.needsResolution != true, !activeCancellation(booking, outcome: current),
           let decision = current?.decision, matches(decision, input: input) { return decision }
        let decision = try newDecision(input, booking: booking, snapshot: snapshot)
        if booking.group == nil, !input.kind.isCancellation {
            let client = try Self.client(withID: booking.clientID, in: db)
            let planned = try plannedAttendance(for: booking, roster: .solo(client), in: db)
            guard planned.dropIns.isEmpty, planned.away.isEmpty else { throw AttendanceError.attendeesNeedReview }
            try requireCertainRecurringAttendees(for: booking, roster: .solo(client), in: db)
        }
        if let expectedDecision, expectedDecision != decision { throw AttendanceError.outcomeChanged }
        let reuse = try snapshot.groupAssignmentReuse(for: decision, appointmentID: booking.id, id: id, clientID: booking.clientID)
        let operation = OutcomeOperation(appointmentID: booking.id, decision: decision, predecessors: current?.headIDs ?? [],
                                         note: nil,
                                         refundContext: snapshot.debitContext(for: decision, clientID: booking.clientID),
                                         observedBookingHeads: observedBookingHeads(for: decision, booking: booking),
                                         reviewedMoveClear: nil, groupAssignmentReuse: reuse)
        let enrollTyped = standaloneFirstAttendance && booking.phase == .scheduled && booking.overlappingBookingIDs.isEmpty
            && snapshot.groupAttendance.reviews[booking.id] == nil && current == nil
        try LedgerRecords.append(LedgerEntry(id: id, clientID: booking.clientID, recordedAt: now(), fact: .outcome(operation)),
                                 pendingUpload: pendingUpload, standaloneFirstAttendance: enrollTyped, in: db)
        return decision
    }

    private func newDecision(_ input: AttendanceInput, booking: BookingState, cancellingBooking: Bool = false,
                             snapshot: LedgerSnapshot) throws -> AttendanceDecision {
        let current = snapshot.outcomes[booking.id]
        guard snapshot.groupAttendance.reviews[booking.id]?.blocksBookingEdit != true,
              current?.needsResolution != true, !snapshot.hasPendingOutcome(booking.id),
              !activeCancellation(booking, outcome: current)
        else { throw AttendanceError.outcomeNeedsReview }
        guard current?.decision == nil else { throw AttendanceError.outcomeChanged }
        return try makeDecision(input, booking: booking, cancellingBooking: cancellingBooking, snapshot: snapshot)
    }

    func correctionImpact(booking: BookingState, expectedHeads: Set<UUID>, replacement: AttendanceInput?,
                          snapshot: LedgerSnapshot) throws -> AttendanceImpact {
        guard let current = snapshot.outcomes[booking.id], current.headIDs == expectedHeads
        else { throw AttendanceError.outcomeChanged }
        guard snapshot.directPrepaidChoices.heldVisitPurchases[booking.id] == nil,
              !current.needsResolution, !snapshot.hasPendingOutcome(booking.id), let previous = current.decision
        else { throw AttendanceError.outcomeNeedsReview }
        if replacement != nil, activeCancellation(booking, outcome: current) { throw AttendanceError.outcomeNeedsReview }
        let decision = try replacement.map { try makeDecision($0, booking: booking, historical: previous, snapshot: snapshot) }
        return AttendanceImpact(previous: previous, proposed: decision)
    }

    private func makeDecision(_ input: AttendanceInput, booking: BookingState, historical: AttendanceDecision? = nil,
                              cancellingBooking: Bool = false, snapshot: LedgerSnapshot) throws -> AttendanceDecision {
        let cutoff = now()
        guard input.actual == nil || (input.kind == .attended && input.actual?.zone == timeZone &&
                                     input.actual.map { $0.end <= cutoff } == true),
              input.reportedCancellation == nil || (input.kind.isCancellation &&
                                                   input.reportedCancellation.map { $0 <= cutoff } == true)
        else { throw AttendanceError.invalidEntry }
        let observed: AppointmentTime
        if cancellingBooking && !input.kind.isCancellation { throw AttendanceError.invalidEntry }
        if input.kind.isCancellation {
            guard booking.phase == .cancelled || (cancellingBooking && booking.canEdit),
                  let time = booking.heads.first?.time else { throw AttendanceError.appointmentNotEligible }
            observed = time
        } else if let historical, !historical.kind.isCancellation,
                  input.kind.canRecord(for: historical.scheduled, at: cutoff) {
            observed = historical.scheduled
        } else {
            guard let time = booking.time, input.kind.canRecord(for: time, at: cutoff), booking.overlappingBookingIDs.isEmpty
            else { throw AttendanceError.appointmentNotEligible }
            observed = time
        }
        let tracksPayments = snapshot.tracksPayments
        if historical == nil, tracksPayments, snapshot.conflictedProfileIDs.contains(booking.clientID) {
            throw PracticeRevisionConflict.client(booking.clientID)
        }
        let addsAttendanceWithoutBilling = !tracksPayments && (historical?.quarterUnits ?? 0) == 0 &&
            historical?.packagePayment == nil
        if addsAttendanceWithoutBilling ||
            (historical?.noCharge == true && !input.chargeMissedVisit) {
            guard !input.chargeMissedVisit else { throw AttendanceError.invalidEntry }
            return AttendanceDecision(input: input, scheduled: observed, regularValue: 0, guestValue: 0,
                                      guestUsage: .none, policyRevision: nil, noCharge: true)
        }
        let noCharge = historical.map { $0.noCharge == true } ?? snapshot.noChargeClientIDs.contains(booking.clientID)
        if noCharge {
            let (policy, revision) = try snapshot.practiceBilling(charging: input.chargeMissedVisit ? input.kind : nil)
            guard !input.chargeMissedVisit || policy.permitsCharge(for: input.kind) else { throw AttendanceError.invalidEntry }
            return AttendanceDecision(input: input, scheduled: observed, regularValue: 0, guestValue: 0,
                                      guestUsage: .none, policyRevision: input.chargeMissedVisit ? revision : nil,
                                      noCharge: true)
        }
        if let historical {
            let (policy, revision) = try snapshot.practiceBilling(charging: input.chargeMissedVisit ? input.kind : nil)
            guard !input.chargeMissedVisit || policy.permitsCharge(for: input.kind) else { throw AttendanceError.invalidEntry }
            let coverage = try soloPackagePayment(input, booking: booking, time: observed,
                                                  guestUsage: historical.guestUsage, historical: historical, snapshot: snapshot)
            return AttendanceDecision(input: input, scheduled: observed, regularValue: historical.regularValue,
                                      guestValue: historical.guestValue, guestUsage: historical.guestUsage,
                                      policyRevision: input.chargeMissedVisit ? revision : historical.policyRevision,
                                      packagePayment: coverage.payment, requiredPeople: coverage.people)
        }
        let terms = try snapshot.terms(for: booking, charging: input.chargeMissedVisit ? input.kind : nil)
        guard !input.chargeMissedVisit || terms.practice.permitsCharge(for: input.kind)
        else { throw AttendanceError.invalidEntry }
        let coverage = try soloPackagePayment(input, booking: booking, time: observed,
                                              guestUsage: terms.guest.usage ?? .none, snapshot: snapshot)
        return AttendanceDecision(input: input, scheduled: observed, regularValue: terms.rate,
                                  guestValue: terms.guest.price ?? 0, guestUsage: terms.guest.usage ?? .none,
                                  policyRevision: terms.revision, packagePayment: coverage.payment,
                                  requiredPeople: coverage.people)
    }

    private func soloPackagePayment(_ input: AttendanceInput, booking: BookingState, time: AppointmentTime,
                                    guestUsage: GuestUsage, historical: AttendanceDecision? = nil,
                                    snapshot: LedgerSnapshot) throws -> (payment: SoloPackagePayment?, people: Int?) {
        guard input.kind == .attended, booking.group == nil else { return (nil, nil) }
        let headcount: Int
        if let historical, historical.kind == .attended {
            guard let payment = historical.packagePayment else { return (nil, nil) }
            guard let outcome = snapshot.outcomes[booking.id], let people = snapshot.requiredSoloPeople(for: outcome)
            else { throw AttendanceError.outcomeNeedsReview }
            if payment != .needsPayment { return (payment, people) }
            headcount = people
        } else {
            headcount = try snapshot.visitGuest(booking.id).attending ? 2 : 1
        }
        let purchases = snapshot.soloPurchases[booking.clientID, default: []]
        if let record = GroupPurchaseRecord.eligiblePurchase(
            in: purchases, ownerID: booking.clientID, duration: time.duration, headcount: headcount,
            remaining: { snapshot.remainingSoloSessions(in: $0, excluding: booking.id) }
        ) {
            return (.prepaid(record.id), headcount)
        }
        if historical?.packagePayment == .needsPayment { return (.needsPayment, headcount) }
        let pricing = try? sessionPricing(from: snapshot).settings
        let usesPackages = !purchases.isEmpty || pricing?.plans.contains { plan in
            plan.prices.contains { $0.people == 1 }
        } == true
        guard usesPackages, snapshot.balance(for: booking.clientID).remainingQuarterUnits < 4 + guestUsage.rawValue
        else { return (nil, nil) }
        return (.needsPayment, headcount)
    }

    private func matches(_ decision: AttendanceDecision, input: AttendanceInput) -> Bool {
        decision.kind == input.kind && decision.actual == input.actual &&
            decision.reportedCancellation == input.reportedCancellation &&
            decision.chargedMissedVisit == input.chargeMissedVisit
    }

    private func activeCancellation(_ booking: BookingState, outcome: OutcomeState?) -> Bool {
        booking.canEdit && outcome?.decision?.kind.isCancellation == true
    }

    func ledgerBooking(_ id: UUID, expectedHeads: Set<UUID>? = nil, in db: Database) throws -> BookingState {
        guard let booking = try bookingStates(in: db).first(where: { $0.id == id })
        else { throw ScheduleError.appointmentUnavailable }
        guard booking.group == nil else { throw AttendanceError.appointmentNotEligible }
        if let expectedHeads, booking.headIDs != expectedHeads { throw BookingError.appointmentChanged }
        return booking
    }

    func ledgerSnapshot(_ db: Database) throws -> LedgerSnapshot {
        try projectionCache?.refresh(in: db)
        if let cached = projectionCache?.ledger { return cached }
        var snapshot = try ledgerSnapshot(db, entries: LedgerRecords.entries(in: db))
        snapshot.heldSoloPrepaidVisits = try PracticeSoloPrepaidAttendanceSyncInbox.heldVisits(in: db)
        let otherHolds = try PracticeSoloMixedAttendanceConflictSync.heldPurchasesByVisit(snapshot: snapshot, in: db)
        snapshot.heldAttendanceReviewPurchasesByVisit.merge(otherHolds) { direct, _ in direct }
        projectionCache?.ledger = snapshot
        return snapshot
    }

    func ledgerSnapshot(_ db: Database, entries: [LedgerEntry]) throws -> LedgerSnapshot {
        let rows = try Row.fetchAll(db, sql: "SELECT DISTINCT appointment_id, client_id FROM appointment_op WHERE group_roster IS NULL")
        var clients: [UUID: UUID] = [:]
        for row in rows { clients[row["appointment_id"]] = row["client_id"] }
        let hasGroupAttendance = entries.contains { if case .groupAttendance = $0.fact { true } else { false } }
        let includesSolo = entries.contains { entry in
            if case .groupAttendance(let operation) = entry.fact { return operation.soloHostID != nil }
            return false
        }
        let groupRevisions = hasGroupAttendance ? try BookingRecords.operations(in: db, groupOnly: !includesSolo) : []
        let noCharge = try UUID.fetchAll(db, sql: """
            SELECT client_id FROM current_client WHERE json_extract(CAST(details AS TEXT), '$.noCharge') = 1
            """)
        return LedgerSnapshot(entries, bookingClients: clients,
                              groupBookingRevisions: Dictionary(uniqueKeysWithValues: groupRevisions.map { ($0.id, $0) }),
                              noChargeClientIDs: Set(noCharge),
                              conflictedProfileIDs: try Set(UUID.fetchAll(db, sql: "SELECT client_id FROM client_profile_dispute")))
    }

    private func writeBilling(_ change: BillingChange, clientID: UUID?, in db: Database) throws {
        guard let scope = BillingScope(change, clientID: clientID) else { throw AttendanceError.invalidEntry }
        let snapshot = try ledgerSnapshot(db)
        switch scope {
        case .practice, .client, .visit:
            guard snapshot.billingPolicy(scope).reviews.isEmpty else { throw AttendanceError.billingTermsNeedReview }
        case .sessionPricing:
            break
        }
        let heads = snapshot.billingHeads(for: scope)
        if heads.count == 1, case .billing(let current) = heads[0].fact, current.change == change { return }
        try appendBilling(change, clientID: clientID, predecessors: Set(heads.map(\.id)), in: db)
    }

    @discardableResult
    private func appendBilling(_ change: BillingChange, clientID: UUID?, predecessors: Set<UUID>,
                               policySelection: BillingPolicySelection? = nil, in db: Database) throws -> LedgerEntry {
        let revision = BillingRevision(change: change, predecessors: predecessors, policySelection: policySelection)
        let entry = LedgerEntry(clientID: clientID, recordedAt: now(), fact: .billing(revision))
        try validateLedgerEntry(entry, in: db)
        try LedgerRecords.append(entry, in: db)
        return entry
    }

    private func previouslySaved(_ id: UUID, clientID: UUID, fact: LedgerEntry.Fact,
                                 snapshot: LedgerSnapshot) throws -> Bool {
        guard let saved = snapshot.byID[id] else { return false }
        guard saved.clientID == clientID, saved.fact == fact else { throw AttendanceError.invalidEntry }
        return true
    }

    private func approvedRefund(purchaseID: UUID, purchase: SessionPurchase, clientID: UUID, date: String,
                                sessions: Int, amount: Int, note: String?, snapshot: LedgerSnapshot,
                                in db: Database) throws -> SessionRefund {
        let refunds = snapshot.refundState(purchaseID: purchaseID)
        guard !refunds.needsResolution, !refunds.hasPendingOperations else { throw AttendanceError.outcomeNeedsReview }
        let refund = SessionRefund(purchaseID: purchaseID, date: date, sessions: sessions, amount: amount,
                                   predecessors: refunds.headIDs, note: note,
                                   funding: sessions > 0 ? snapshot.refundFunding(for: clientID) : nil,
                                   creditReleases: sessions > 0 ? snapshot.refundCreditReleases(for: clientID) : nil)
        let entry = LedgerEntry(clientID: clientID, recordedAt: now(), fact: .refund(refund))
        try validateLedgerEntry(entry, in: db)
        guard date >= purchase.date, sessions <= purchase.sessions - refunds.sessions,
              amount <= purchase.amount - refunds.amount,
              sessions == 0 || 4 * sessions <= snapshot.balance(for: clientID).remainingQuarterUnits
        else { throw AttendanceError.refundExceedsAvailable }
        return refund
    }

    private func purchaseEntry(_ id: UUID, snapshot: LedgerSnapshot) throws -> (UUID, SessionPurchase) {
        guard let entry = snapshot.byID[id], let clientID = entry.clientID, case .purchase(let purchase) = entry.fact
        else { throw AttendanceError.invalidEntry }
        return (clientID, purchase)
    }

    func validateLedgerDate(_ date: String) throws {
        _ = try AppointmentTime(civilDate: date, minuteOfDay: 720, zone: timeZone, duration: 1)
    }
}
