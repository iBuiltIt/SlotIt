import Foundation
import GRDB
import SlotItDomain

public struct GroupAttendanceSession: Equatable, Identifiable, Sendable {
    public let appointment: Appointment
    public let bookingHeads: Set<UUID>
    public let review: GroupAttendanceReview?
    public let scheduledDropIns: [PlannedDropIn]
    public let plannedAway: Set<PlannedAttendeeID>
    public fileprivate(set) var standingVisit: StandingVisit?

    public var id: UUID { appointment.id }
    public var roster: GroupRoster { review?.settled?.roster ?? appointment.group ?? .solo(appointment.client) }
}

public struct GroupAttendancePreview: Equatable, Sendable {
    public let operation: GroupAttendanceOperation
    public let previousPackage: GroupPackage?
    public let previousOwnerName: String?
    public let selectedPackage: GroupPackage?
    public let smallerPackage: GroupPackage?
    public let selectedOwnerName: String?
    fileprivate let appliesPrepaidSession: Bool
    fileprivate let appliesPersonalSessionFor: UUID?
    fileprivate let useSmallerPackage: Bool?
    fileprivate let additionalOwnSessions: Set<UUID>

    public var appliesAvailablePersonalSession: Bool {
        guard let clientID = appliesPersonalSessionFor else { return false }
        return operation.decision?.attendeePayments[clientID]?.purchaseID != nil
    }
}

public enum GroupAttendanceSaveResult: Equatable, Sendable {
    case recorded(GroupAttendanceReview)
    case review(GroupAttendancePreview)
}

extension PracticeStore {
    public func groupAttendanceReviews() throws -> [UUID: GroupAttendanceReview] {
        try db.read { try ledgerSnapshot($0).groupAttendance.reviews }
    }

    public func groupAttendanceSession(for appointment: Appointment) throws -> GroupAttendanceSession {
        try db.read { db in
            let snapshot = try ledgerSnapshot(db)
            let session = try groupAttendanceSession(for: appointment, snapshot: snapshot, in: db)
            guard session.review?.hasPendingOperations != true else { throw AttendanceError.outcomeNeedsReview }
            return session
        }
    }

    public func groupAttendanceSession(for visit: StandingVisit) throws -> GroupAttendanceSession {
        try db.read { try standingGroupAttendanceSession(for: visit, in: $0) }
    }

    public func previewGroupAttendance(_ attendeeIDs: Set<UUID>?, guestCount: Int = 0, useSmallerPackage: Bool? = nil,
                                       additionalOwnSessions: Set<UUID> = [], in session: GroupAttendanceSession) throws
        -> GroupAttendancePreview {
        try previewGroupAttendance(in: session, attendeeIDs: attendeeIDs, guestCount: guestCount,
                                   useSmallerPackage: useSmallerPackage, appliesPrepaidSession: false, additionalOwnSessions: additionalOwnSessions)
    }

    public func previewGroupPrepaidSession(in session: GroupAttendanceSession) throws -> GroupAttendancePreview {
        try previewGroupAttendance(in: session, attendeeIDs: session.review?.decision?.attendeeIDs,
                                   guestCount: session.review?.decision?.guestCount ?? 0, useSmallerPackage: nil,
                                   appliesPrepaidSession: true)
    }

    public func previewGroupPersonalSession(for clientID: UUID, in session: GroupAttendanceSession) throws -> GroupAttendancePreview {
        try previewGroupAttendance(in: session, attendeeIDs: session.review?.decision?.attendeeIDs,
                                   guestCount: session.review?.decision?.guestCount ?? 0, useSmallerPackage: nil,
                                   appliesPrepaidSession: false, appliesPersonalSessionFor: clientID)
    }

    private func previewGroupAttendance(in session: GroupAttendanceSession, attendeeIDs: Set<UUID>?,
                                        guestCount: Int, useSmallerPackage: Bool?,
                                        appliesPrepaidSession: Bool, appliesPersonalSessionFor: UUID? = nil,
                                        additionalOwnSessions: Set<UUID> = []) throws -> GroupAttendancePreview {
        try db.read { db in
            let snapshot = try ledgerSnapshot(db)
            let live = try liveGroupAttendanceSession(session, snapshot: snapshot, in: db)
            guard live == session else { throw AttendanceError.outcomeChanged }
            return try groupAttendancePreview(attendeeIDs, guestCount: guestCount, useSmallerPackage: useSmallerPackage,
                                              in: live, snapshot: snapshot, appliesPrepaidSession: appliesPrepaidSession,
                                              appliesPersonalSessionFor: appliesPersonalSessionFor,
                                              additionalOwnSessions: additionalOwnSessions, db: db)
        }
    }

    public func saveGroupAttendance(_ preview: GroupAttendancePreview, in session: GroupAttendanceSession,
                                    id: UUID = UUID()) throws -> GroupAttendanceSaveResult {
        try db.write { db in
            let snapshot = try ledgerSnapshot(db)
            let operation = preview.operation
            guard operation.appointmentID == session.id else { throw AttendanceError.invalidEntry }
            if let prior = snapshot.byID[id] {
                guard prior.clientID == nil, case .groupAttendance(let saved) = prior.fact,
                      saved == storedGroupOperation(operation, for: session, bookingHeads: saved.bookingHeads),
                      let review = snapshot.groupAttendance.reviews[session.id] else { throw AttendanceError.invalidEntry }
                return .recorded(review)
            }
            let live = try liveGroupAttendanceSession(session, snapshot: snapshot, in: db)
            guard live == session else { throw AttendanceError.outcomeChanged }
            let current = try groupAttendancePreview(operation.decision?.attendeeIDs,
                                                     guestCount: operation.decision?.guestCount ?? 0,
                                                     useSmallerPackage: preview.useSmallerPackage, in: live,
                                                     snapshot: snapshot, appliesPrepaidSession: preview.appliesPrepaidSession,
                                                     appliesPersonalSessionFor: preview.appliesPersonalSessionFor,
                                                     additionalOwnSessions: preview.additionalOwnSessions, db: db)
            guard current == preview, !preview.appliesPrepaidSession || current.selectedPackage != nil,
                  preview.appliesPersonalSessionFor == nil || current.appliesAvailablePersonalSession
            else { return .review(current) }
            if let review = live.review, !review.needsReview, review.decision == operation.decision {
                return .recorded(review)
            }

            var heads = live.bookingHeads
            if let visit = live.standingVisit {
                _ = try commit(visit, requireSelectedTime: true, in: db)
                guard let booking = try bookingStates(in: db).first(where: { $0.id == visit.id }) else {
                    throw AttendanceError.appointmentNotEligible
                }
                heads = booking.headIDs
            }
            let recorded = storedGroupOperation(operation, for: session, bookingHeads: heads)
            let entry = LedgerEntry(id: id, clientID: nil, recordedAt: now(), fact: .groupAttendance(recorded))
            try validateLedgerEntry(entry, in: db)
            try validateDependencies(entry, with: snapshot.byID)
            try LedgerRecords.append(entry, in: db)
            guard let saved = try ledgerSnapshot(db).groupAttendance.reviews[session.id]
            else { throw AttendanceError.invalidEntry }
            return .recorded(saved)
        }
    }

    private func storedGroupOperation(_ operation: GroupAttendanceOperation, for session: GroupAttendanceSession,
                                      bookingHeads: Set<UUID>) -> GroupAttendanceOperation {
        guard session.standingVisit != nil else { return operation }
        return GroupAttendanceOperation(appointmentID: operation.appointmentID, roster: operation.roster,
                                        scheduled: operation.scheduled, bookingHeads: bookingHeads,
                                        predecessors: operation.predecessors, decision: operation.decision,
                                        overageResolution: operation.overageResolution, soloHostID: operation.soloHostID)
    }

    private func liveGroupAttendanceSession(_ session: GroupAttendanceSession, snapshot: LedgerSnapshot, in db: Database)
        throws -> GroupAttendanceSession {
        if let visit = session.standingVisit { return try standingGroupAttendanceSession(for: visit, snapshot: snapshot, in: db) }
        return try groupAttendanceSession(for: session.appointment, snapshot: snapshot, in: db)
    }

    private func standingGroupAttendanceSession(for selected: StandingVisit, snapshot: LedgerSnapshot? = nil,
                                                in db: Database) throws -> GroupAttendanceSession {
        guard let time = selected.time, time.end <= now() else {
            throw AttendanceError.appointmentNotEligible
        }
        let plan = try plannedAttendeesReview(for: .proposal(selected), ledger: snapshot, in: db)
        let appointment = Appointment(id: selected.id, client: selected.slot.client, time: time, group: selected.slot.group?.roster)
        return GroupAttendanceSession(appointment: appointment, bookingHeads: [], review: nil,
                                      scheduledDropIns: plan.dropIns, plannedAway: plan.away, standingVisit: selected)
    }

    func groupAttendanceSession(for appointment: Appointment, snapshot: LedgerSnapshot,
                                bookings: [BookingState]? = nil, in db: Database) throws
        -> GroupAttendanceSession {
        let bookings = try bookings ?? bookingStates(in: db)
        guard let booking = bookings.first(where: { $0.id == appointment.id }),
              booking.canEdit, booking.overlappingBookingIDs.isEmpty,
              let time = booking.time, time.end <= now() else { throw AttendanceError.appointmentNotEligible }
        guard time == appointment.time, booking.group == appointment.group, booking.clientID == appointment.client.id else {
            throw AttendanceError.outcomeChanged
        }
        if booking.group == nil, snapshot.outcomes[booking.id]?.decision != nil || snapshot.hasPendingOutcome(booking.id) {
            throw AttendanceError.outcomeChanged
        }
        let roster = appointment.group ?? .solo(appointment.client)
        let review = snapshot.groupAttendance.reviews[booking.id]
        if let settled = review?.settled, settled.decision != nil,
           settled.scheduled != time || (booking.group != nil && settled.roster != roster) { throw AttendanceError.outcomeNeedsReview }
        let planned = try plannedAttendance(for: booking, roster: roster, bookings: bookings, in: db)
        return GroupAttendanceSession(appointment: appointment, bookingHeads: booking.headIDs, review: review,
                                      scheduledDropIns: planned.dropIns, plannedAway: planned.away)
    }

    func plannedAttendance(for booking: BookingState, roster: GroupRoster, bookings: [BookingState]? = nil, in db: Database)
        throws -> (dropIns: [PlannedDropIn], away: Set<PlannedAttendeeID>) {
        let recurring = try standingSeriesID(for: booking, in: db).map {
            try recurringDropIns(in: db, bookingStates: bookings, seriesID: $0)[booking.id, default: []]
        } ?? []
        let saved = try PlannedAttendeeRecords.current(for: booking.id, in: db)
        let dropIns = PlannedDropIn.attendees(oneTime: saved.dropIns,
                                             recurring: recurring.filter { !saved.removedRecurring.contains($0.id) }, roster: roster)
        let attendees = Set(roster.members.map { PlannedAttendeeID.client($0.id) } + dropIns.map(\.attendeeID))
        return (dropIns, saved.away.intersection(attendees))
    }

    func groupAttendancePreview(_ attendees: Set<UUID>?, guestCount: Int, useSmallerPackage: Bool?,
                                in session: GroupAttendanceSession, snapshot: LedgerSnapshot,
                                appliesPrepaidSession: Bool, appliesPersonalSessionFor: UUID? = nil,
                                additionalOwnSessions: Set<UUID>, db: Database) throws
        -> GroupAttendancePreview {
        let roster = session.roster
        let soloHost = session.appointment.group == nil ? session.appointment.client.id : nil
        guard session.review?.hasPendingOperations != true else { throw AttendanceError.outcomeNeedsReview }
        let previous = session.review?.decision
        if let clientID = appliesPersonalSessionFor {
            guard let previous, previous.attendeePayments[clientID] == .needsPayment,
                  previous.attendeeIDs == attendees, previous.guestCount ?? 0 == guestCount,
                  session.review?.needsReview == false else { throw AttendanceError.outcomeChanged }
        }
        if appliesPrepaidSession {
            guard let previous, previous.needsPayment || (soloHost != nil && previous.overage != nil), previous.attendeeIDs == attendees,
                  previous.guestCount ?? 0 == guestCount,
                  session.review?.needsReview == false else { throw AttendanceError.outcomeChanged }
        }
        guard (0...1_000_000).contains(guestCount) else { throw AttendanceError.invalidEntry }
        if let attendees {
            for id in attendees.subtracting(roster.members.map(\.id)) {
                _ = try Self.client(withID: id, in: db)
            }
        } else {
            guard previous != nil || session.review?.hasAttendanceConflict == true else { throw AttendanceError.invalidEntry }
        }
        guard additionalOwnSessions.isSubset(of: (attendees ?? []).subtracting(roster.members.map(\.id))) else {
            throw AttendanceError.invalidEntry
        }
        let duration = session.appointment.time.duration
        let payments = groupAttendeePayments(attendees ?? [], in: session, snapshot: snapshot,
                                             applyingPersonalSessionFor: appliesPersonalSessionFor, additionalOwnSessions: additionalOwnSessions)
        let headcount = attendees.map { $0.count + guestCount - payments.count } ?? 0
        let purchases = try soloHost.map { snapshot.soloPurchases[$0, default: []] }
            ?? snapshot.groupCredit(for: roster, currentMembers: currentGroupMembers(roster.id, in: db))
        let remaining: (GroupPurchaseRecord) -> Int = { record in
            snapshot.remainingCredit(in: record, excluding: session.id)
        }
        let record = GroupPurchaseRecord.eligiblePurchase(in: purchases, ownerID: nil, duration: duration,
                                                         headcount: headcount, remaining: remaining)
        let smaller = record == nil && !appliesPrepaidSession
            ? GroupPurchaseRecord.smallerPurchase(in: purchases, ownerID: nil, duration: duration,
                                                 headcount: headcount, remaining: remaining)
            : nil
        let proposed = attendees.map { attendees in
            if appliesPersonalSessionFor != nil, let previous {
                return GroupAttendanceDecision(attendeeIDs: attendees, purchaseID: previous.purchaseID, guestCount: guestCount,
                                               overage: previous.overage, attendeePayments: payments)
            }
            if !appliesPrepaidSession, useSmallerPackage == nil, let previous,
               previous.billedHeadcount == headcount, session.review?.needsReview != true {
                return GroupAttendanceDecision(attendeeIDs: attendees, purchaseID: previous.purchaseID, guestCount: guestCount,
                                               overage: previous.overage, attendeePayments: payments)
            }
            if useSmallerPackage == true, let smaller {
                return GroupAttendanceDecision(attendeeIDs: attendees, purchaseID: smaller.id, guestCount: guestCount,
                                               overage: .open(coveredPeople: smaller.purchase.package.people), attendeePayments: payments)
            }
            return GroupAttendanceDecision(attendeeIDs: attendees, purchaseID: record?.id, guestCount: guestCount,
                                           attendeePayments: payments)
        }
        let operation = GroupAttendanceOperation(appointmentID: session.id, roster: roster, scheduled: session.appointment.time,
                                                bookingHeads: session.bookingHeads, predecessors: session.review?.headIDs ?? [],
                                                decision: proposed, soloHostID: soloHost)
        return try GroupAttendancePreview(operation: operation,
                                      previousPackage: package(for: previous, snapshot: snapshot),
                                      previousOwnerName: packageOwnerName(previous?.purchaseID, snapshot: snapshot, in: db),
                                      selectedPackage: package(for: proposed, snapshot: snapshot),
                                      smallerPackage: smaller?.purchase.package,
                                      selectedOwnerName: packageOwnerName(proposed?.purchaseID, snapshot: snapshot, in: db),
                                      appliesPrepaidSession: appliesPrepaidSession,
                                      appliesPersonalSessionFor: appliesPersonalSessionFor, useSmallerPackage: useSmallerPackage,
                                      additionalOwnSessions: additionalOwnSessions)
    }

    private func groupAttendeePayments(_ attendees: Set<UUID>, in session: GroupAttendanceSession,
                                       snapshot: LedgerSnapshot, applyingPersonalSessionFor applying: UUID?,
                                       additionalOwnSessions: Set<UUID>)
        -> [UUID: GroupAttendeePayment] {
        let previous = session.review?.decision
        let ownSessions = Set(session.scheduledDropIns.compactMap { dropIn -> UUID? in
            guard dropIn.usesOwnSessions, case .client(let id) = dropIn.person else { return nil }
            return id
        }).union(additionalOwnSessions)
        return attendees.reduce(into: [:]) { payments, clientID in
            let recorded = previous?.attendeePayments[clientID]
            if let applying, applying != clientID {
                payments[clientID] = recorded
            } else if previous?.attendeeIDs.contains(clientID) == true {
                switch recorded {
                case .needsPayment where applying == clientID:
                    payments[clientID] = personalSession(for: clientID, in: session, snapshot: snapshot)
                case .prepaid where session.review?.hasPackageConflict == true:
                    payments[clientID] = personalSession(for: clientID, in: session, snapshot: snapshot)
                default:
                    payments[clientID] = recorded
                }
            } else if snapshot.noChargeClientIDs.contains(clientID) {
                payments[clientID] = .noCharge
            } else if ownSessions.contains(clientID) {
                payments[clientID] = personalSession(for: clientID, in: session, snapshot: snapshot)
            }
        }
    }

    private func personalSession(for clientID: UUID, in session: GroupAttendanceSession,
                                 snapshot: LedgerSnapshot) -> GroupAttendeePayment {
        let purchase = snapshot.eligiblePersonalPurchase(clientID: clientID, duration: session.appointment.time.duration,
                                                         excluding: session.id)
        return purchase.map { .prepaid($0.id) } ?? .needsPayment
    }

    func packageOwnerName(_ purchaseID: UUID?, snapshot: LedgerSnapshot, in db: Database) throws -> String? {
        guard let id = purchaseID, let owner = snapshot.byID[id]?.clientID else { return nil }
        return try Self.client(withID: owner, in: db).name
    }

    private func package(for decision: GroupAttendanceDecision?, snapshot: LedgerSnapshot) -> GroupPackage? {
        decision?.purchaseID.flatMap { snapshot.credits.records[$0]?.purchase.package }
    }
}
