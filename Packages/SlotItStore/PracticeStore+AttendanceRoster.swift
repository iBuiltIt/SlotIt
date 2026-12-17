import Foundation
import GRDB
import SlotItDomain

public enum AttendanceRosterDraft: Equatable, Sendable {
    case clear
    case record(Set<UUID>, guests: Int, separate: Set<UUID>? = nil, useSmallerPackage: Bool? = nil)
}

public enum SavedAttendanceRoster {
    case solo(Appointment, AttendanceDecision?)
    case group(GroupAttendanceSession, GroupAttendanceReview)
}

public enum AttendanceRosterOutcome: Equatable, Sendable {
    case unrecorded
    case solo(AttendanceDecision)
    case shared(GroupAttendanceDecision)

    fileprivate var purchaseIDs: Set<UUID> {
        switch self {
        case .unrecorded: return []
        case .solo(let decision): return Set([decision.packagePayment?.purchaseID].compactMap { $0 })
        case .shared(let decision):
            var ids = Set(decision.attendeePayments.values.compactMap(\.purchaseID))
            if let id = decision.purchaseID { ids.insert(id) }
            return ids
        }
    }
}

/// Only the store can issue a session. A cleared outcome still has revisions.
public struct AttendanceRosterSession: Sendable {
    public let appointment: Appointment
    public let profiles: [ClientProfile]
    public var clients: [Client] { profiles.map(\.client) }
    public var tracksPayments: Bool { version.tracksPayments }
    public var ownerID: UUID? { version.defaultPayer }
    public let matchingCredit: [UUID: DayAttendanceCredit]
    public let smallerPackage: GroupPackage?
    public var saved: AttendanceRosterOutcome { version.saved }
    public var dropIns: [PlannedDropIn] { version.dropIns }
    public var away: Set<PlannedAttendeeID> { version.away }
    public let proposed: AttendanceRosterOutcome?
    public let packages: [UUID: GroupPackage]
    public let purchaseOwners: [UUID: UUID]
    fileprivate let version: RosterVersion
    fileprivate let reviewedDraft: AttendanceRosterDraft?
    fileprivate let noCharge: Set<UUID>
}

private struct RosterVersion: Equatable, Sendable {
    let booking: Set<UUID>
    let confirmations: Set<UUID>
    let solo: AttendanceReview
    let group: GroupAttendanceReview?
    let plan: Set<UUID>
    let dropIns: [PlannedDropIn]
    let away: Set<PlannedAttendeeID>
    let tracksPayments: Bool
    let defaultPayer: UUID?

    var saved: AttendanceRosterOutcome {
        if let decision = group?.decision { return .shared(decision) }
        if let decision = solo.decision { return .solo(decision) }
        return .unrecorded
    }
}

private enum RosterChange {
    case unchanged(AttendanceRosterOutcome)
    case firstSolo(AttendanceInput, AttendanceDecision)
    case solo(AttendanceInput?, AttendanceImpact)
    case shared(GroupAttendanceSession, GroupAttendancePreview)

    var outcome: AttendanceRosterOutcome {
        switch self {
        case .unchanged(let saved): saved
        case .firstSolo(_, let decision): .solo(decision)
        case .solo(_, let impact): impact.proposed.map(AttendanceRosterOutcome.solo) ?? .unrecorded
        case .shared(_, let preview): preview.operation.decision.map(AttendanceRosterOutcome.shared) ?? .unrecorded
        }
    }
}

extension PracticeStore {
    public func timeUntilNoShow(for time: AppointmentTime) -> TimeInterval {
        max(0, time.start.timeIntervalSince(now()))
    }

    /// Review uses the same read transaction for both sides of the comparison.
    public func attendanceRosterSession(for appointment: Appointment, reviewing draft: AttendanceRosterDraft? = nil,
                                        ifCurrent original: AttendanceRosterSession? = nil) throws
        -> AttendanceRosterSession {
        try db.read { db in
            let snapshot = try ledgerSnapshot(db)
            let (booking, version) = try rosterVersion(for: appointment, snapshot: snapshot, in: db)
            if let original {
                guard original.appointment.id == appointment.id else { throw AttendanceError.outcomeChanged }
                try validateRoster(original, version: version, draft: draft, snapshot: snapshot)
            }
            let change = try draft.map {
                try rosterChange($0, for: appointment, booking: booking, version: version, snapshot: snapshot, in: db)
            }
            var matching: [UUID: DayAttendanceCredit] = [:]
            var smaller: GroupPackage?
            if case .shared(let group, let preview) = change {
                matching = matchingCredit(for: preview, in: group, snapshot: snapshot)
                smaller = preview.smallerPackage
            } else if case .solo(let decision) = change?.outcome, decision.kind == .attended {
                matching[booking.clientID] = try matchingDaySoloCredit(clientID: booking.clientID, time: appointment.time,
                                                                      visitID: booking.id, snapshot: snapshot)
            }
            let proposed = change?.outcome
            let purchases = version.saved.purchaseIDs.union(proposed?.purchaseIDs ?? [])
            let owners = purchases.reduce(into: [UUID: UUID]()) { $0[$1] = snapshot.byID[$1]?.clientID }
            let packages = purchases.reduce(into: [UUID: GroupPackage]()) { $0[$1] = snapshot.credits.records[$1]?.purchase.package }
            return try AttendanceRosterSession(appointment: appointment, profiles: original?.profiles ?? clientProfiles(in: db),
                matchingCredit: matching, smallerPackage: smaller,
                proposed: proposed, packages: packages, purchaseOwners: owners, version: version,
                reviewedDraft: draft, noCharge: original?.noCharge ?? snapshot.noChargeClientIDs)
        }
    }

    private func validateRoster(_ session: AttendanceRosterSession, version: RosterVersion,
                                draft: AttendanceRosterDraft?, snapshot: LedgerSnapshot) throws {
        guard version == session.version else { throw AttendanceError.outcomeChanged }
        if case .record(let people, _, _, _) = draft,
           !people.isDisjoint(with: session.noCharge.symmetricDifference(snapshot.noChargeClientIDs)) {
            throw AttendanceError.outcomeChanged
        }
    }

    @discardableResult
    public func saveAttendanceRoster(_ draft: AttendanceRosterDraft, in session: AttendanceRosterSession) throws
        -> SavedAttendanceRoster {
        try db.write { db in
            let snapshot = try ledgerSnapshot(db)
            let (booking, version) = try rosterVersion(for: session.appointment, snapshot: snapshot, in: db)
            try validateRoster(session, version: version, draft: draft, snapshot: snapshot)
            let change = try rosterChange(draft, for: session.appointment, booking: booking,
                                          version: version, snapshot: snapshot, in: db)
            if session.reviewedDraft == draft {
                guard session.proposed == change.outcome, session.packages.allSatisfy({ id, package in
                    snapshot.credits.records[id]?.purchase.package == package
                }) else { throw AttendanceError.outcomeChanged }
            }
            switch change {
            case .unchanged: return .solo(session.appointment, version.solo.decision)
            case .firstSolo(let input, let decision):
                try requireAvailableForAttendance(session.appointment.time, in: db)
                let saved = try record(input, booking: booking, id: UUID(), expectedDecision: decision, snapshot: snapshot, in: db)
                return .solo(session.appointment, saved)
            case .solo(let replacement, let impact):
                try applyAttendanceCorrection(appointmentID: booking.id, expectedHeads: version.solo.headIDs,
                    replacement: replacement, note: replacement == nil ? "Cleared attendance" : "Corrected attendance",
                    expectedBookingHeads: version.booking, expectedImpact: impact, in: db)
                return .solo(session.appointment, impact.proposed)
            case .shared(let group, let preview):
                if version.solo.decision != nil {
                    try applyAttendanceCorrection(appointmentID: booking.id, expectedHeads: version.solo.headIDs,
                        replacement: nil, note: "Corrected attendance", expectedBookingHeads: version.booking, in: db)
                }
                // Recompute after returning any solo credit. Roll back both steps if the charge changed.
                guard case .recorded(let review) = try applyGroupAttendance(preview, in: group, id: UUID(), in: db)
                else { throw AttendanceError.outcomeChanged }
                return .group(group, review)
            }
        }
    }

    private func rosterVersion(for appointment: Appointment, snapshot: LedgerSnapshot, in db: Database) throws
        -> (BookingState, RosterVersion) {
        let bookings = try bookingStates(in: db)
        guard let booking = bookings.first(where: { $0.id == appointment.id }), booking.canEdit,
              booking.time == appointment.time, booking.clientID == appointment.client.id, booking.group == appointment.group
        else { throw AttendanceError.outcomeChanged }
        let solo = attendanceReview(for: booking, snapshot: snapshot)
        let group = snapshot.groupAttendance.reviews[booking.id]
        guard !solo.hasLedgerConflict, !solo.hasPendingOutcome, !solo.hasActiveCancellation,
              group?.needsReview != true, solo.decision == nil || group?.decision == nil,
              booking.overlappingBookingIDs.isEmpty else { throw AttendanceError.outcomeNeedsReview }
        let roster = appointment.group ?? .solo(appointment.client)
        let plan = try plannedAttendance(for: booking, roster: roster, bookings: bookings, in: db)
        let heads = try UUID.fetchAll(db, sql: "SELECT id FROM planned_attendees_head WHERE visit_id = ?", arguments: [booking.id])
        let payer = try booking.group.flatMap { try groupForBilling($0.id, in: db) }.flatMap {
            try defaultGroupPayer($0, on: appointment.time.civilDate, in: db)?.id
        }
        return (booking, RosterVersion(booking: booking.headIDs, confirmations: booking.confirmationIDs,
            solo: solo, group: group, plan: Set(heads), dropIns: plan.dropIns, away: plan.away,
            tracksPayments: snapshot.tracksPayments, defaultPayer: payer))
    }

    private func rosterChange(_ draft: AttendanceRosterDraft, for appointment: Appointment, booking: BookingState,
                              version: RosterVersion, snapshot: LedgerSnapshot, in db: Database) throws -> RosterChange {
        let people: Set<UUID>?
        let guests: Int
        var separate: Set<UUID>?
        var smaller: Bool?
        switch draft {
        case .clear:
            if version.saved == .unrecorded { return .unchanged(.unrecorded) }
            people = nil
            guests = 0
        case .record(let present, let count, let payers, let useSmaller):
            guard count >= 0, payers?.isSubset(of: present) != false else { throw AttendanceError.invalidEntry }
            if present.isEmpty, count == 0, !AttendanceKind.noShow.canRecord(for: appointment.time, at: now()) {
                throw AttendanceError.noShowBeforeStart
            }
            separate = payers
            smaller = useSmaller
            people = present
            guests = count
        }
        if booking.group == nil, guests == 0, people == nil || people == [booking.clientID] || people?.isEmpty == true,
           version.group?.decision == nil, version.solo.decision != nil || (version.dropIns.isEmpty && version.away.isEmpty) {
            let input = people.map { AttendanceInput($0.isEmpty ? .noShow : .attended) }
            if let input, version.solo.decision == nil {
                try requireReviewedAttendanceMove(for: booking, snapshot: snapshot, in: db)
                try requireCertainRecurringAttendees(for: booking, in: db)
                return try .firstSolo(input, newDecision(input, booking: booking, snapshot: snapshot))
            }
            if version.solo.decision?.kind == input?.kind { return .unchanged(version.saved) }
            return try .solo(input, correctionImpact(booking: booking, expectedHeads: version.solo.headIDs,
                                                     replacement: input, snapshot: snapshot))
        }
        // The preview already excludes this visit's claims when counting available credit.
        let group = try groupAttendanceSession(for: appointment, snapshot: snapshot,
                                               previewingSoloReplacement: version.solo.decision != nil, in: db)
        if version.saved == .unrecorded { try requireCertainRecurringAttendees(for: group, in: db) }
        let members = Set(appointment.participantIDs)
        let preview = try groupAttendancePreview(people, guestCount: guests, useSmallerPackage: smaller, in: group,
            snapshot: snapshot, appliesPrepaidSession: false, additionalOwnSessions: [],
            selfChargingMembers: booking.group == nil ? nil : separate?.intersection(members),
            selfChargingDropIns: separate?.subtracting(members), db: db)
        return .shared(group, preview)
    }
}
