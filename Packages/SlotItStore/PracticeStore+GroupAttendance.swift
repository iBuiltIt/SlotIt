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
    public fileprivate(set) var requiresClearingOverlappingBooking = false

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
    fileprivate let selfChargingMembers: Set<UUID>?
    fileprivate var selfChargingDropIns: Set<UUID>? = nil
    fileprivate let reassignPayerTo: UUID?
    fileprivate let recordedChoiceID: UUID?

    public var appliesAvailablePersonalSession: Bool {
        guard let clientID = appliesPersonalSessionFor else { return false }
        return operation.decision?.attendeePayments[clientID]?.purchaseID != nil
    }
}

public struct DayAttendanceCredit: Equatable, Sendable {
    public let quarterUnits: Int
    public let headcount: Int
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
            let session = try groupAttendanceSession(for: appointment, snapshot: snapshot, allowsClearingOverlap: true, in: db)
            guard session.review?.hasPendingOperations != true else { throw AttendanceError.outcomeNeedsReview }
            return session
        }
    }

    public func groupAttendanceSession(for visit: StandingVisit) throws -> GroupAttendanceSession {
        try db.read { try standingGroupAttendanceSession(for: visit, in: $0) }
    }

    /// An explicit drop-in payer set applies to this outcome and leaves the attendee plan intact.
    public func previewGroupAttendance(_ attendeeIDs: Set<UUID>?, guestCount: Int = 0, useSmallerPackage: Bool? = nil,
                                       additionalOwnSessions: Set<UUID> = [], selfChargingMembers: Set<UUID>? = nil,
                                       selfChargingDropIns: Set<UUID>? = nil,
                                       in session: GroupAttendanceSession) throws
        -> GroupAttendancePreview {
        try previewGroupAttendance(in: session, attendeeIDs: attendeeIDs, guestCount: guestCount,
                                   useSmallerPackage: useSmallerPackage, appliesPrepaidSession: false,
                                   additionalOwnSessions: additionalOwnSessions, selfChargingMembers: selfChargingMembers,
                                   selfChargingDropIns: selfChargingDropIns).preview
    }

    /// Counts credit usable for the draft before saving, including credit already held by this visit.
    public func previewDayGroupAttendance(_ attendeeIDs: Set<UUID>?, guestCount: Int, useSmallerPackage: Bool?,
                                          selfChargingMembers: Set<UUID>?, selfChargingDropIns: Set<UUID>?,
                                          in session: GroupAttendanceSession) throws
        -> (preview: GroupAttendancePreview, matchingCredit: [UUID: DayAttendanceCredit]) {
        try previewGroupAttendance(in: session, attendeeIDs: attendeeIDs, guestCount: guestCount,
                                   useSmallerPackage: useSmallerPackage, appliesPrepaidSession: false,
                                   selfChargingMembers: selfChargingMembers, selfChargingDropIns: selfChargingDropIns,
                                   includesMatchingSessions: true)
    }

    public func previewGroupAttendanceChoice(_ choiceID: UUID, in session: GroupAttendanceSession) throws -> GroupAttendancePreview {
        guard let choice = session.review?.recordedChoices.first(where: { $0.id == choiceID }) else {
            throw AttendanceError.outcomeChanged
        }
        return try previewGroupAttendance(in: session, attendeeIDs: choice.decision?.attendeeIDs,
                                          guestCount: choice.decision?.guestCount ?? 0, useSmallerPackage: nil,
                                          appliesPrepaidSession: false, recordedChoiceID: choiceID).preview
    }

    public func previewGroupPayerChange(to clientID: UUID, in session: GroupAttendanceSession) throws -> GroupAttendancePreview {
        try previewGroupAttendance(in: session, attendeeIDs: session.review?.decision?.attendeeIDs,
                                   guestCount: session.review?.decision?.guestCount ?? 0, useSmallerPackage: nil,
                                   appliesPrepaidSession: false, reassignPayerTo: clientID).preview
    }

    public func previewGroupPrepaidSession(in session: GroupAttendanceSession) throws -> GroupAttendancePreview {
        try previewGroupAttendance(in: session, attendeeIDs: session.review?.decision?.attendeeIDs,
                                   guestCount: session.review?.decision?.guestCount ?? 0, useSmallerPackage: nil,
                                   appliesPrepaidSession: true).preview
    }

    public func previewGroupPersonalSession(for clientID: UUID, in session: GroupAttendanceSession) throws -> GroupAttendancePreview {
        try previewGroupAttendance(in: session, attendeeIDs: session.review?.decision?.attendeeIDs,
                                   guestCount: session.review?.decision?.guestCount ?? 0, useSmallerPackage: nil,
                                   appliesPrepaidSession: false, appliesPersonalSessionFor: clientID).preview
    }

    private func previewGroupAttendance(in session: GroupAttendanceSession, attendeeIDs: Set<UUID>?,
                                        guestCount: Int, useSmallerPackage: Bool?,
                                        appliesPrepaidSession: Bool, appliesPersonalSessionFor: UUID? = nil,
                                        additionalOwnSessions: Set<UUID> = [], selfChargingMembers: Set<UUID>? = nil,
                                        selfChargingDropIns: Set<UUID>? = nil,
                                        reassignPayerTo: UUID? = nil, recordedChoiceID: UUID? = nil,
                                        includesMatchingSessions: Bool = false) throws
        -> (preview: GroupAttendancePreview, matchingCredit: [UUID: DayAttendanceCredit]) {
        try db.read { db in
            let snapshot = try ledgerSnapshot(db)
            let live = try liveGroupAttendanceSession(session, snapshot: snapshot, in: db)
            guard live == session else { throw AttendanceError.outcomeChanged }
            if hasUnrecordedOutcome(session.id, ledger: snapshot) {
                try requireCertainRecurringAttendees(for: live, in: db)
            }
            let preview = try groupAttendancePreview(attendeeIDs, guestCount: guestCount, useSmallerPackage: useSmallerPackage,
                                              in: live, snapshot: snapshot, appliesPrepaidSession: appliesPrepaidSession,
                                              appliesPersonalSessionFor: appliesPersonalSessionFor,
                                              additionalOwnSessions: additionalOwnSessions, selfChargingMembers: selfChargingMembers,
                                              selfChargingDropIns: selfChargingDropIns,
                                              reassignPayerTo: reassignPayerTo, recordedChoiceID: recordedChoiceID, db: db)
            let counts = includesMatchingSessions ? matchingCredit(for: preview, in: live, snapshot: snapshot) : [:]
            return (preview, counts)
        }
    }

    private func matchingCredit(for preview: GroupAttendancePreview, in session: GroupAttendanceSession,
                                snapshot: LedgerSnapshot) -> [UUID: DayAttendanceCredit] {
        guard snapshot.tracksPayments, let decision = preview.operation.decision, !decision.wasRecordedWithPaymentsOff else { return [:] }
        let duration = session.appointment.time.duration
        var counts: [UUID: DayAttendanceCredit] = [:]
        for id in decision.attendeeIDs where decision.attendeePayments[id] != .noCharge {
            let count = snapshot.matchingPersonalSessions(for: id, duration: duration, headcount: 1, excluding: session.id)
            counts[id] = DayAttendanceCredit(quarterUnits: 4 * count, headcount: 1)
        }
        if let payer = decision.payerID ?? preview.operation.soloHostID {
            if decision.billedHeadcount > 0 {
                let reserved = decision.attendeePayments.values.compactMap(\.purchaseID)
                let count = snapshot.matchingPersonalSessions(for: payer, duration: duration,
                    headcount: decision.billedHeadcount, excluding: session.id, reserving: reserved)
                counts[payer] = DayAttendanceCredit(quarterUnits: 4 * count, headcount: decision.billedHeadcount)
            } else {
                counts.removeValue(forKey: payer)
            }
        }
        return counts
    }

    public func saveGroupAttendance(_ preview: GroupAttendancePreview, in session: GroupAttendanceSession,
                                    id: UUID = UUID()) throws -> GroupAttendanceSaveResult {
        try db.write { db in
            try applyGroupAttendance(preview, in: session, id: id, in: db)
        }
    }

    /// Replace who came to one saved visit. Turning attendance off clears it and returns the session.
    /// An empty roster records a no-show. Adding someone changes only this date and applies the session that fits.
    public func saveAttendanceRoster(for appointment: Appointment, present: Set<UUID>, guests: Int,
                                     recording: Bool) throws {
        guard guests >= 0 else { throw AttendanceError.invalidEntry }
        try db.write { db in
            guard let booking = try bookingStates(in: db).first(where: { $0.id == appointment.id })
            else { throw ScheduleError.appointmentUnavailable }
            guard booking.time == appointment.time, booking.clientID == appointment.client.id,
                  booking.group == appointment.group else { throw AttendanceError.outcomeChanged }
            var snapshot = try ledgerSnapshot(db)
            if !recording {
                try clearAttendanceRoster(booking, snapshot: snapshot, in: db)
                return
            }
            let solo = snapshot.outcomes[booking.id]
            let group = snapshot.groupAttendance.reviews[booking.id]
            let hostOnly = present == [booking.clientID] && guests == 0 && booking.group == nil
            let nobody = present.isEmpty && guests == 0
            if group?.decision == nil, let decision = solo?.decision, booking.group == nil, hostOnly || nobody {
                let kind: AttendanceKind = nobody ? .noShow : .attended
                if decision.kind != kind {
                    try applyAttendanceCorrection(appointmentID: booking.id, expectedHeads: solo?.headIDs ?? [],
                                                  replacement: AttendanceInput(kind), note: "Corrected attendance", in: db)
                }
                return
            }
            if group?.decision == nil, solo?.decision != nil, booking.group == nil {
                try applyAttendanceCorrection(appointmentID: booking.id, expectedHeads: solo?.headIDs ?? [],
                                              replacement: nil, note: "Corrected attendance", in: db)
                snapshot = try ledgerSnapshot(db)
            }
            let session = try groupAttendanceSession(for: appointment, snapshot: snapshot, allowsClearingOverlap: true, in: db)
            let preview = try groupAttendancePreview(present, guestCount: guests, useSmallerPackage: nil, in: session,
                                                     snapshot: snapshot, appliesPrepaidSession: false,
                                                     additionalOwnSessions: [], db: db)
            _ = try applyGroupAttendance(preview, in: session, id: UUID(), in: db)
        }
    }

    private func clearAttendanceRoster(_ booking: BookingState, snapshot: LedgerSnapshot, in db: Database) throws {
        if snapshot.groupAttendance.reviews[booking.id]?.decision != nil {
            let appointment = try appointment(for: booking, in: db)
            let session = try groupAttendanceSession(for: appointment, snapshot: snapshot, allowsClearingOverlap: true, in: db)
            let preview = try groupAttendancePreview(nil, guestCount: 0, useSmallerPackage: nil, in: session,
                                                     snapshot: snapshot, appliesPrepaidSession: false,
                                                     additionalOwnSessions: [], db: db)
            _ = try applyGroupAttendance(preview, in: session, id: UUID(), in: db)
        } else if snapshot.outcomes[booking.id]?.decision != nil {
            try applyAttendanceCorrection(appointmentID: booking.id, expectedHeads: snapshot.outcomes[booking.id]?.headIDs ?? [],
                                          replacement: nil, note: "Cleared attendance", in: db)
        }
    }

    private func appointment(for booking: BookingState, in db: Database) throws -> Appointment {
        guard let time = booking.time else { throw AttendanceError.appointmentNotEligible }
        return Appointment(id: booking.id, client: try Self.client(withID: booking.clientID, in: db),
                           time: time, group: booking.group)
    }

    func applyGroupAttendance(_ preview: GroupAttendancePreview, in session: GroupAttendanceSession,
                              id: UUID, in db: Database) throws -> GroupAttendanceSaveResult {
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
        if hasUnrecordedOutcome(session.id, ledger: snapshot) {
            try requireCertainRecurringAttendees(for: live, in: db)
            try requireAvailableForAttendance(live.appointment.time, in: db)
        }
        let current = try groupAttendancePreview(operation.decision?.attendeeIDs,
                                                 guestCount: operation.decision?.guestCount ?? 0,
                                                 useSmallerPackage: preview.useSmallerPackage, in: live,
                                                 snapshot: snapshot, appliesPrepaidSession: preview.appliesPrepaidSession,
                                                 appliesPersonalSessionFor: preview.appliesPersonalSessionFor,
                                                 additionalOwnSessions: preview.additionalOwnSessions,
                                                 selfChargingMembers: preview.selfChargingMembers,
                                                 selfChargingDropIns: preview.selfChargingDropIns,
                                                 reassignPayerTo: preview.reassignPayerTo,
                                                 recordedChoiceID: preview.recordedChoiceID, db: db)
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
        guard let saved = try ledgerSnapshot(db).groupAttendance.reviews[session.id],
              saved.headIDs.contains(id), !saved.hasPendingOperations else { throw AttendanceError.outcomeChanged }
        return .recorded(saved)
    }

    private func storedGroupOperation(_ operation: GroupAttendanceOperation, for session: GroupAttendanceSession,
                                      bookingHeads: Set<UUID>) -> GroupAttendanceOperation {
        guard session.standingVisit != nil else { return operation }
        return GroupAttendanceOperation(appointmentID: operation.appointmentID, roster: operation.roster,
                                        scheduled: operation.scheduled, bookingHeads: bookingHeads,
                                        predecessors: operation.predecessors, decision: operation.decision,
                                        overageResolution: operation.overageResolution, soloHostID: operation.soloHostID,
                                        reassignedPayer: operation.reassignedPayer,
                                        dropInPaymentResolution: operation.dropInPaymentResolution,
                                        keptDropInPaymentID: operation.keptDropInPaymentID)
    }

    private func liveGroupAttendanceSession(_ session: GroupAttendanceSession, snapshot: LedgerSnapshot, in db: Database)
        throws -> GroupAttendanceSession {
        if let visit = session.standingVisit { return try standingGroupAttendanceSession(for: visit, snapshot: snapshot, in: db) }
        return try groupAttendanceSession(for: session.appointment, snapshot: snapshot, allowsClearingOverlap: true, in: db)
    }

    private func standingGroupAttendanceSession(for selected: StandingVisit, snapshot: LedgerSnapshot? = nil,
                                                in db: Database) throws -> GroupAttendanceSession {
        guard let time = selected.time, AttendanceKind.attended.canRecord(for: time, at: now()) else {
            throw AttendanceError.appointmentNotEligible
        }
        let plan = try plannedAttendeesReview(for: .proposal(selected), ledger: snapshot, in: db)
        let appointment = Appointment(id: selected.id, client: selected.slot.client, time: time, group: selected.slot.group?.roster)
        return GroupAttendanceSession(appointment: appointment, bookingHeads: [], review: nil,
                                      scheduledDropIns: plan.dropIns, plannedAway: plan.away, standingVisit: selected)
    }

    func groupAttendanceSession(for appointment: Appointment, snapshot: LedgerSnapshot,
                                bookings: [BookingState]? = nil, allowsClearingOverlap: Bool = false, in db: Database) throws
        -> GroupAttendanceSession {
        let bookings = try bookings ?? bookingStates(in: db)
        guard let booking = bookings.first(where: { $0.id == appointment.id }),
              booking.canEdit,
              let time = booking.time, AttendanceKind.attended.canRecord(for: time, at: now())
        else { throw AttendanceError.appointmentNotEligible }
        guard time == appointment.time, booking.group == appointment.group, booking.clientID == appointment.client.id else {
            throw AttendanceError.outcomeChanged
        }
        if booking.group == nil, try snapshot.heldAttendanceReviewPurchasesByVisit[booking.id] != nil
            || terminalAttendanceClearReview(for: booking, snapshot: snapshot, in: db) != nil
            || PracticeSoloAttendanceClearDelivery.blocksUnsupportedSuccessor(snapshot.outcomes[booking.id]?.headIDs ?? [], in: db) {
            throw AttendanceError.outcomeNeedsReview
        }
        if booking.group == nil, snapshot.outcomes[booking.id]?.decision != nil || snapshot.hasPendingOutcome(booking.id) {
            throw AttendanceError.outcomeChanged
        }
        let roster = appointment.group ?? .solo(appointment.client)
        let review = snapshot.groupAttendance.reviews[booking.id]
        let requiresClearingOverlap = !booking.overlappingBookingIDs.isEmpty
        if requiresClearingOverlap {
            guard allowsClearingOverlap, review?.decision != nil, review?.needsReview == false else {
                throw AttendanceError.appointmentNotEligible
            }
        }
        if try groupAttendanceMoveReview(for: booking, snapshot: snapshot, in: db) != nil {
            throw AttendanceError.outcomeNeedsReview
        }
        if let settled = review?.settled, settled.decision != nil,
           settled.scheduled != time || (booking.group != nil && settled.roster != roster) {
            guard GroupAttendanceMoveEvidence.sameSubject(settled, group: booking.group, clientID: booking.clientID),
                  let compared = GroupAttendanceMoveEvidence.review(inheritedBy: settled, entries: snapshot.byID),
                  compared.bookingTime == time, Set(compared.bookingHeads) == booking.headIDs
            else { throw AttendanceError.outcomeNeedsReview }
        }
        let planned = try plannedAttendance(for: booking, roster: roster, bookings: bookings, in: db)
        return GroupAttendanceSession(appointment: appointment, bookingHeads: booking.headIDs, review: review,
                                      scheduledDropIns: planned.dropIns, plannedAway: planned.away,
                                      requiresClearingOverlappingBooking: requiresClearingOverlap)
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
                                additionalOwnSessions: Set<UUID>, selfChargingMembers: Set<UUID>? = nil,
                                selfChargingDropIns: Set<UUID>? = nil,
                                reassignPayerTo: UUID? = nil, recordedChoiceID: UUID? = nil, db: Database) throws
        -> GroupAttendancePreview {
        if session.requiresClearingOverlappingBooking {
            guard attendees == nil, guestCount == 0, useSmallerPackage == nil, !appliesPrepaidSession,
                  appliesPersonalSessionFor == nil, additionalOwnSessions.isEmpty, selfChargingMembers?.isEmpty != false,
                  selfChargingDropIns?.isEmpty != false, reassignPayerTo == nil, recordedChoiceID == nil
            else { throw AttendanceError.appointmentNotEligible }
        }
        let roster = session.roster
        let previous = session.review?.decision
        let keepsPaymentsOff = previous?.wasRecordedWithPaymentsOff == true ||
            (!snapshot.tracksPayments && previous?.hasRecordedBilling != true)
        var affectedClients = Set(roster.members.map(\.id)).union(attendees ?? [])
        affectedClients.insert(session.appointment.client.id)
        if let reassignPayerTo { affectedClients.insert(reassignPayerTo) }
        if !keepsPaymentsOff,
           let disputed = affectedClients.intersection(snapshot.conflictedProfileIDs).sorted(by: { $0.uuidString < $1.uuidString }).first {
            throw PracticeRevisionConflict.client(disputed)
        }
        let soloHost = session.appointment.group == nil ? session.appointment.client.id : nil
        guard session.review?.hasPendingOperations != true else { throw AttendanceError.outcomeNeedsReview }
        if let recordedChoiceID {
            guard let choice = session.review?.recordedChoices.first(where: { $0.id == recordedChoiceID }),
                  choice.decision?.attendeeIDs == attendees, (choice.decision?.guestCount ?? 0) == guestCount
            else { throw AttendanceError.outcomeChanged }
            let decision = choice.decision
            if choice.reservesPrepaidSession {
                guard let purchaseID = decision?.purchaseID, let record = snapshot.credits.records[purchaseID],
                      snapshot.remainingCredit(in: record, excluding: session.id) > 0
                else { throw AttendanceError.outcomeNeedsReview }
            }
            let operation = GroupAttendanceOperation(appointmentID: session.id, roster: roster,
                scheduled: session.appointment.time, bookingHeads: session.bookingHeads,
                predecessors: session.review?.headIDs ?? [], decision: decision,
                keptDropInPaymentID: choice.isPaymentChoice ? choice.id : nil)
            return try GroupAttendancePreview(operation: operation,
                previousPackage: package(for: previous, snapshot: snapshot),
                previousOwnerName: paymentOwnerName(previous, snapshot: snapshot, db: db),
                selectedPackage: package(for: decision, snapshot: snapshot), smallerPackage: nil,
                selectedOwnerName: paymentOwnerName(decision, snapshot: snapshot, db: db),
                appliesPrepaidSession: false, appliesPersonalSessionFor: nil, useSmallerPackage: nil,
                additionalOwnSessions: [], selfChargingMembers: nil, reassignPayerTo: nil, recordedChoiceID: recordedChoiceID)
        }
        if session.review?.requiresPaymentChoice == true ||
            snapshot.groupAttendance.paymentHolds[session.id] != nil {
            throw AttendanceError.outcomeNeedsReview
        }
        if let candidate = reassignPayerTo {
            let choices = try alternateGroupPayers(in: session, db: db)
            guard choices.contains(where: { $0.id == candidate }), let previous else { throw AttendanceError.outcomeChanged }
            let decision = GroupAttendanceDecision(attendeeIDs: previous.attendeeIDs, purchaseID: nil,
                                                   guestCount: previous.guestCount ?? 0, attendeePayments: previous.attendeePayments,
                                                   payerID: candidate, noChargeGuestCount: previous.noChargeGuestCount)
            let operation = GroupAttendanceOperation(appointmentID: session.id, roster: roster,
                                                    scheduled: session.appointment.time, bookingHeads: session.bookingHeads,
                                                    predecessors: session.review?.headIDs ?? [], decision: decision, reassignedPayer: true)
            return try GroupAttendancePreview(operation: operation, previousPackage: nil,
                                              previousOwnerName: previous.payerID.map { try Self.client(withID: $0, in: db).name },
                                              selectedPackage: nil, smallerPackage: nil,
                                              selectedOwnerName: Self.client(withID: candidate, in: db).name,
                                              appliesPrepaidSession: false, appliesPersonalSessionFor: nil, useSmallerPackage: nil,
                                              additionalOwnSessions: [], selfChargingMembers: nil, reassignPayerTo: candidate,
                                              recordedChoiceID: nil)
        }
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
        if attendees?.isEmpty == true, guestCount == 0,
           !AttendanceKind.noShow.canRecord(for: session.appointment.time, at: now()) {
            throw AttendanceError.noShowBeforeStart
        }
        let attendingDropIns = (attendees ?? []).subtracting(roster.members.map(\.id))
        guard additionalOwnSessions.isSubset(of: attendingDropIns),
              selfChargingDropIns?.isSubset(of: attendingDropIns) != false else {
            throw AttendanceError.invalidEntry
        }
        guard selfChargingMembers?.isSubset(of: (attendees ?? []).intersection(roster.members.map(\.id))) != false,
              soloHost == nil || selfChargingMembers?.isEmpty != false else { throw AttendanceError.invalidEntry }
        if keepsPaymentsOff {
            let decision = attendees.map {
                GroupAttendanceDecision(attendeeIDs: $0, purchaseID: nil, guestCount: guestCount,
                    attendeePayments: Dictionary(uniqueKeysWithValues: $0.map { ($0, .noCharge) }),
                    noChargeGuestCount: guestCount, wasRecordedWithPaymentsOff: true)
            }
            let operation = GroupAttendanceOperation(appointmentID: session.id, roster: roster,
                scheduled: session.appointment.time, bookingHeads: session.bookingHeads,
                predecessors: session.review?.headIDs ?? [], decision: decision, soloHostID: soloHost)
            return GroupAttendancePreview(operation: operation, previousPackage: nil, previousOwnerName: nil,
                selectedPackage: nil, smallerPackage: nil, selectedOwnerName: nil, appliesPrepaidSession: false,
                appliesPersonalSessionFor: nil, useSmallerPackage: useSmallerPackage,
                additionalOwnSessions: additionalOwnSessions, selfChargingMembers: selfChargingMembers,
                selfChargingDropIns: selfChargingDropIns,
                reassignPayerTo: nil, recordedChoiceID: nil)
        }
        let duration = session.appointment.time.duration
        let priorPurchase = previous?.purchaseID.flatMap { snapshot.byID[$0] }
        let legacyGroupCredit = soloHost == nil && previous?.payerID == nil && priorPurchase != nil && priorPurchase?.clientID == nil
        let savedPayer = previous?.payerID ?? (soloHost == nil ? priorPurchase?.clientID : nil)
        let group = try soloHost == nil && !legacyGroupCredit && savedPayer == nil && attendees != nil
            ? groupForBilling(roster.id, in: db) : nil
        let payer = try savedPayer ?? group.flatMap { try defaultGroupPayer($0, on: session.appointment.time.civilDate, in: db)?.id }
        if let payer, snapshot.conflictedProfileIDs.contains(payer) { throw PracticeRevisionConflict.client(payer) }
        let payments = groupAttendeePayments(attendees ?? [], in: session, snapshot: snapshot,
                                             applyingPersonalSessionFor: appliesPersonalSessionFor, additionalOwnSessions: additionalOwnSessions,
                                             selfChargingMembers: selfChargingMembers, selfChargingDropIns: selfChargingDropIns,
                                             payerID: payer)
        let noChargeGuests = min(previous?.noChargeGuestCount ?? 0, guestCount)
        let headcount = attendees.map { $0.count + guestCount - payments.count - noChargeGuests } ?? 0
        let keepsGroupPayment = !appliesPrepaidSession && (appliesPersonalSessionFor != nil ||
            (useSmallerPackage == nil && previous?.billedHeadcount == headcount && session.review?.needsReview != true))
        if headcount > 0, soloHost == nil, !legacyGroupCredit, payer == nil, !keepsGroupPayment {
            throw ClientGroupError.chooseGroupOwner
        }
        let purchases = (soloHost ?? payer).map { snapshot.soloPurchases[$0, default: []] }
            ?? (legacyGroupCredit ? snapshot.groupPurchases.filter { $0.purchase.groupID == roster.id } : [])
        let remaining: (GroupPurchaseRecord) -> Int = { record in
            snapshot.remainingCredit(in: record, excluding: session.id) - payments.values.count { $0.purchaseID == record.id }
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
                                               overage: previous.overage, attendeePayments: payments, payerID: previous.payerID,
                                               noChargeGuestCount: noChargeGuests, upgrade: previous.upgrade)
            }
            if !appliesPrepaidSession, useSmallerPackage == nil, let previous,
               previous.billedHeadcount == headcount, session.review?.needsReview != true {
                return GroupAttendanceDecision(attendeeIDs: attendees, purchaseID: previous.purchaseID, guestCount: guestCount,
                                               overage: previous.overage, attendeePayments: payments, payerID: previous.payerID,
                                               noChargeGuestCount: noChargeGuests, upgrade: previous.upgrade)
            }
            if useSmallerPackage == true, let smaller {
                return GroupAttendanceDecision(attendeeIDs: attendees, purchaseID: smaller.id, guestCount: guestCount,
                                               overage: .open(coveredPeople: smaller.purchase.package.people), attendeePayments: payments,
                                               payerID: payer, noChargeGuestCount: noChargeGuests)
            }
            return GroupAttendanceDecision(attendeeIDs: attendees, purchaseID: record?.id, guestCount: guestCount,
                                           attendeePayments: payments, payerID: previous?.payerID ?? (headcount > 0 ? payer : nil),
                                           noChargeGuestCount: noChargeGuests)
        }
        // Keep the history and package shape when correcting presence without
        // changing the payment on a visit whose new booked duration differs.
        let historical = session.review?.settled.flatMap { settled -> GroupAttendanceOperation? in
            guard let previous, let proposed,
                  settled.scheduled.duration != session.appointment.time.duration,
                  previous.purchaseID == proposed.purchaseID, previous.payerID == proposed.payerID,
                  previous.attendeePayments == proposed.attendeePayments,
                  previous.billedHeadcount == proposed.billedHeadcount, previous.upgrade == proposed.upgrade,
                  previous.overage == proposed.overage,
                  let reviewed = GroupAttendanceMoveEvidence.review(inheritedBy: settled, entries: snapshot.byID),
                  reviewed.bookingTime == session.appointment.time, Set(reviewed.bookingHeads) == session.bookingHeads else { return nil }
            return settled
        }
        let operation = GroupAttendanceOperation(appointmentID: session.id, roster: roster,
                                                scheduled: historical?.scheduled ?? session.appointment.time,
                                                bookingHeads: historical?.bookingHeads ?? session.bookingHeads,
                                                predecessors: session.review?.headIDs ?? [],
                                                decision: proposed, soloHostID: soloHost)
        return try GroupAttendancePreview(operation: operation,
                                      previousPackage: package(for: previous, snapshot: snapshot),
                                      previousOwnerName: paymentOwnerName(previous, snapshot: snapshot, db: db),
                                      selectedPackage: package(for: proposed, snapshot: snapshot),
                                      smallerPackage: smaller?.purchase.package,
                                      selectedOwnerName: paymentOwnerName(proposed, snapshot: snapshot, db: db),
                                      appliesPrepaidSession: appliesPrepaidSession,
                                      appliesPersonalSessionFor: appliesPersonalSessionFor, useSmallerPackage: useSmallerPackage,
                                      additionalOwnSessions: additionalOwnSessions, selfChargingMembers: selfChargingMembers,
                                      selfChargingDropIns: selfChargingDropIns,
                                      reassignPayerTo: nil, recordedChoiceID: nil)
    }

    func alternateGroupPayers(in session: GroupAttendanceSession, db: Database) throws -> [Client] {
        guard let groupID = session.appointment.group?.id, session.review?.needsReview == false,
              let decision = session.review?.decision, decision.needsPayment,
              let group = try groupForBilling(groupID, in: db) else { return [] }
        let today = AppointmentTime.dayKey(now(), in: StandingSlot.weekCalendar(in: timeZone))
        return group.members.filter { $0.id != decision.payerID && $0.isActive(on: today) }
    }

    func groupForBilling(_ groupID: UUID, in db: Database) throws -> ClientGroup? {
        try GroupRecords.groups(in: db).first { $0.id == groupID }
            ?? GroupRecords.disbandedGroups(in: db).first { $0.id == groupID }
    }

    func defaultGroupPayer(_ group: ClientGroup, on date: String, in db: Database) throws -> Client? {
        guard let owner = group.owner else { return nil }
        if owner.isActive(on: date) { return owner }
        return try GroupRecords.isDisbanded(group.id, in: db) ? owner : nil
    }

    private func groupAttendeePayments(_ attendees: Set<UUID>, in session: GroupAttendanceSession,
                                       snapshot: LedgerSnapshot, applyingPersonalSessionFor applying: UUID?,
                                       additionalOwnSessions: Set<UUID>, selfChargingMembers: Set<UUID>?,
                                       selfChargingDropIns: Set<UUID>?, payerID: UUID?)
        -> [UUID: GroupAttendeePayment] {
        let previous = session.review?.decision
        let ownSessions = Set(session.scheduledDropIns.compactMap { dropIn -> UUID? in
            guard dropIn.usesOwnSessions, case .client(let id) = dropIn.person else { return nil }
            return id
        }).union(additionalOwnSessions)
        return attendees.reduce(into: [:]) { payments, clientID in
            let recorded = previous?.attendeePayments[clientID]
            let selfCharging = session.roster.members.contains { $0.id == clientID } ? selfChargingMembers : selfChargingDropIns
            if let applying, applying != clientID {
                payments[clientID] = recorded
            } else if let selfCharging, recorded != .noCharge, previous?.attendeeIDs.contains(clientID) != true ||
                        (recorded != nil) != selfCharging.contains(clientID) {
                if previous?.attendeeIDs.contains(clientID) != true && snapshot.noChargeClientIDs.contains(clientID) {
                    payments[clientID] = .noCharge
                } else if selfCharging.contains(clientID), clientID != payerID {
                    payments[clientID] = personalSession(for: clientID, in: session, snapshot: snapshot)
                }
            } else if previous?.attendeeIDs.contains(clientID) == true {
                switch recorded {
                case .needsPayment where applying == clientID:
                    payments[clientID] = personalSession(for: clientID, in: session, snapshot: snapshot,
                                                         reserving: previous?.purchaseID)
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
                                 snapshot: LedgerSnapshot, reserving reservedID: UUID? = nil) -> GroupAttendeePayment {
        let purchase = GroupPurchaseRecord.eligiblePurchase(in: snapshot.soloPurchases[clientID, default: []],
            ownerID: clientID, duration: session.appointment.time.duration, headcount: 1) { record in
                snapshot.remainingCredit(in: record, excluding: session.id) - (record.id == reservedID ? 1 : 0)
            }
        return purchase.map { .prepaid($0.id) } ?? .needsPayment
    }

    func packageOwnerName(_ purchaseID: UUID?, snapshot: LedgerSnapshot, in db: Database) throws -> String? {
        guard let id = purchaseID, let owner = snapshot.byID[id]?.clientID else { return nil }
        return try Self.client(withID: owner, in: db).name
    }

    private func paymentOwnerName(_ decision: GroupAttendanceDecision?, snapshot: LedgerSnapshot, db: Database) throws -> String? {
        if let payerID = decision?.payerID { return try Self.client(withID: payerID, in: db).name }
        return try packageOwnerName(decision?.purchaseID, snapshot: snapshot, in: db)
    }

    private func package(for decision: GroupAttendanceDecision?, snapshot: LedgerSnapshot) -> GroupPackage? {
        decision?.purchaseID.flatMap { snapshot.credits.records[$0]?.purchase.package }
    }
}
