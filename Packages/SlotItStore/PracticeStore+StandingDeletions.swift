import Foundation
import GRDB
import SlotItDomain

public struct StandingDeletionPreview: Equatable, Identifiable, Sendable {
    public struct Visit: Equatable, Identifiable, Sendable {
        public enum Disposition: Equatable, Sendable {
            case cancel, keepAttendance, needsReview
        }

        public let id: UUID
        public let times: [AppointmentTime]
        public let isConfirmed: Bool
        public let wasMoved: Bool
        public var hasNote: Bool { note?.text != nil }
        public var hasAttendeeChanges: Bool { attendees != nil || !recurringAttendees.isEmpty || disputedAttendees }
        public let disposition: Disposition
        fileprivate let revisionIDs: Set<UUID>
        fileprivate let note: SessionNote?
        fileprivate let attendees: PlannedAttendeeRevision?
        fileprivate let recurringAttendees: [PlannedDropIn]
        fileprivate let disputedAttendees: Bool
    }

    fileprivate struct KeptVisit: Equatable, Sendable {
        let target: PlannedAttendeesTarget
        let occurrence: StandingVisit
        let time: AppointmentTime
        let booking: BookingState?
        let isContinuation: Bool
    }

    public let slot: StandingSlot
    public var id: UUID { slot.id }
    public let effectiveDate: String
    public let keepsEarlierRepeats: Bool
    public let visits: [Visit]
    public var keptTime: AppointmentTime? { kept?.time }
    public var canDelete: Bool { !visits.contains { $0.disposition == .needsReview } }
    public var cancelledIDs: Set<UUID> { Set(visits.filter { $0.disposition == .cancel }.map(\.id)) }

    fileprivate let series: [StandingSlot]
    fileprivate let kept: KeptVisit?
}

enum StandingDeletions {
    static let migration = "standing-series-deletion"
    static let seriesEndReason = "Repeating schedule ended"

    static func migrate(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE standing_series_deletion (
                id TEXT PRIMARY KEY NOT NULL,
                series_id TEXT NOT NULL UNIQUE REFERENCES standing_slot(id),
                effective_date TEXT NOT NULL
            );
            CREATE TABLE standing_series_deletion_outbox (
                op_id TEXT PRIMARY KEY NOT NULL REFERENCES standing_series_deletion(id)
            );
            """)
    }
}

extension PracticeStore {
    public func previewStandingDeletion(slotID: UUID) throws -> StandingDeletionPreview {
        try db.read { db in
            let slots = try standingSlots(in: db)
            let ledger = try ledgerSnapshot(db)
            return try standingDeletion(slotID: slotID, slots: slots, bookings: bookingStates(in: db), ledger: ledger)
        }
    }

    public func previewStandingSeriesEnd(slotID: UUID, from day: Date) throws -> StandingDeletionPreview {
        let cutoff = AppointmentTime.dayKey(day, in: StandingSlot.weekCalendar(in: timeZone))
        return try db.read { db in
            try standingDeletion(slotID: slotID, from: cutoff, slots: standingSlots(in: db),
                                 bookings: bookingStates(in: db), ledger: ledgerSnapshot(db))
        }
    }

    public func previewKeepingOnly(_ target: PlannedAttendeesTarget, from occurrence: StandingVisit)
        throws -> StandingDeletionPreview {
        try db.read { db in
            try keepingOnly(target, from: occurrence, slots: standingSlots(in: db),
                            bookings: bookingStates(in: db), ledger: ledgerSnapshot(db), in: db)
        }
    }

    public func saveStandingDeletion(_ preview: StandingDeletionPreview, id: UUID,
                                     capture: ((StandingEditReceipt) -> Void)? = nil) throws -> [StandingSlot] {
        try writeStandingEdit(capture) { db, capture in
            let slots = try standingSlots(in: db)
            let saved: Bool?
            if preview.keepsEarlierRepeats {
                saved = try Bool.fetchOne(db, sql: """
                    SELECT EXISTS (SELECT 1 FROM standing_slot_end
                    WHERE id = ? AND standing_id = ? AND effective_date = ? AND revision_id IS NULL
                      AND kept_appointment_id IS ?)
                    """, arguments: [id, preview.slot.id, preview.effectiveDate, preview.kept?.target.id])
            } else {
                saved = try Bool.fetchOne(db, sql: """
                SELECT EXISTS (SELECT 1 FROM standing_series_deletion
                WHERE id = ? AND series_id = ? AND effective_date = ?)
                """, arguments: [id, preview.slot.seriesID, preview.effectiveDate])
            }
            if saved == true { return slots }

            let bookings = try bookingStates(in: db)
            let ledger = try ledgerSnapshot(db)
            let cutoff = preview.keepsEarlierRepeats ? preview.effectiveDate : nil
            let reviewed = if let kept = preview.kept {
                try keepingOnly(kept.target, from: kept.occurrence, slots: slots, bookings: bookings, ledger: ledger, in: db)
            } else {
                try standingDeletion(slotID: preview.slot.id, from: cutoff, slots: slots, bookings: bookings, ledger: ledger)
            }
            guard reviewed == preview else { throw BookingError.appointmentChanged }
            guard preview.canDelete else { throw BookingError.unresolvedConflict }
            let cancellations = preview.cancelledIDs
            let seriesID = preview.slot.seriesID
            let proposal: StandingVisit?
            if case .proposal(let visit) = preview.kept?.target { proposal = visit } else { proposal = nil }
            let changedBookings = cancellations.union(proposal.map { [$0.id] } ?? [])
            let before = try standingEditBefore(seriesID: seriesID, bookings: changedBookings,
                                                capture: capture, in: db)
            if let proposal { _ = try commit(proposal, requireSelectedTime: true, in: db) }
            var effects = [id]
            var bookingChanges: [BookingOperation] = []
            for booking in bookings where cancellations.contains(booking.id) {
                let reason = preview.keepsEarlierRepeats ? StandingDeletions.seriesEndReason : "Weekly appointment deleted"
                try cancel(booking, reason: reason, checkedLedger: ledger, in: db)
                let history = try BookingRecords.operations(in: db, appointmentID: booking.id)
                guard let saved = history.first(where: {
                    $0.kind == .cancel && $0.predecessors == booking.headIDs && $0.reason == reason
                }) else { throw BookingError.invalidOperation }
                bookingChanges.append(saved)
            }
            if preview.keepsEarlierRepeats {
                try appendStandingEnd(preview.slot.id, before: preview.effectiveDate, id: id,
                                      keeping: preview.kept?.target.id, in: db)
                for slot in preview.series where slot.id != preview.slot.id &&
                    slot.endsBefore.map({ preview.effectiveDate < $0 }) != false {
                    let effect = UUID()
                    try appendStandingEnd(slot.id, before: preview.effectiveDate, id: effect, in: db)
                    effects.append(effect)
                }
            } else {
                try db.execute(sql: "INSERT INTO standing_series_deletion VALUES (?, ?, ?)",
                               arguments: [id, preview.slot.seriesID, preview.effectiveDate])
                try db.execute(sql: "INSERT INTO standing_series_deletion_outbox VALUES (?)", arguments: [id])
            }
            if preview.keepsEarlierRepeats {
                try PracticeStandingCommandSync.enrollEnd(seriesID: seriesID, effects: effects, bookingChanges: bookingChanges,
                                                          zone: timeZone, in: db)
            } else {
                try PracticeStandingCommandSync.enrollDeletion(id, seriesID: seriesID, date: preview.effectiveDate,
                                                                bookingChanges: bookingChanges, zone: timeZone, in: db)
            }
            try captureStandingEdit(seriesID: seriesID, effects: effects, before: before, capture: capture, in: db)
            return try standingSlots(in: db)
        }
    }

    private func keepingOnly(_ target: PlannedAttendeesTarget, from selected: StandingVisit,
                             slots: [StandingSlot], bookings: [BookingState], ledger: LedgerSnapshot, in db: Database)
        throws -> StandingDeletionPreview {
        let occurrence = try matchingStandingVisit(selected, slots: slots, in: db)
        let booking = bookings.first { $0.id == target.id }
        let time: AppointmentTime
        let isContinuation: Bool
        switch target {
        case .booking(let appointment):
            guard let booking, booking.canEdit, booking.overlappingBookingIDs.isEmpty,
                  booking.time == appointment.time, booking.group == appointment.group,
                  booking.clientID == appointment.client.id else { throw BookingError.appointmentChanged }
            isContinuation = occurrence.slot.continuingAppointmentID == appointment.id
            guard isContinuation
                ? firstContinuation(for: appointment, slots: slots) == occurrence
                : occurrence.id == appointment.id && occurrence.slot.keptAppointmentID != appointment.id
            else { throw BookingError.appointmentChanged }
            time = appointment.time
        case .proposal(let visit):
            guard booking == nil, visit == occurrence, let scheduled = occurrence.time
            else { throw BookingError.appointmentChanged }
            let review = try standingBookingPreview(occurrence, using: bookingValidation(slots: slots, bookings: bookings, in: db),
                                                    in: db)
            if let issue = review.issue { throw issue }
            time = scheduled
            isContinuation = false
        }
        guard time.start > now() else { throw BookingError.repeatConversionAlreadyStarted }
        try requireUnrecordedOutcome(target.id, ledger: ledger)
        let calendar = StandingSlot.weekCalendar(in: timeZone)
        let day = try AppointmentTime(civilDate: occurrence.civilDate, minuteOfDay: 720, zone: timeZone, duration: 1).start
        guard let cutoffDay = isContinuation ? day : calendar.date(byAdding: .day, value: 1, to: day)
        else { throw ScheduleError.invalidTime }
        let cutoff = AppointmentTime.dayKey(cutoffDay, in: calendar)
        let kept = StandingDeletionPreview.KeptVisit(target: target, occurrence: occurrence, time: time,
                                                     booking: booking, isContinuation: isContinuation)
        return try standingDeletion(slotID: occurrence.slot.id, from: cutoff, slots: slots, bookings: bookings,
                                    ledger: ledger, keeping: kept, in: db)
    }

    private func standingDeletion(slotID: UUID, from cutoff: String? = nil, slots: [StandingSlot],
                                  bookings: [BookingState], ledger: LedgerSnapshot,
                                  keeping kept: StandingDeletionPreview.KeptVisit? = nil, in db: Database? = nil)
        throws -> StandingDeletionPreview {
        guard let slot = slots.first(where: { $0.id == slotID }), slot.deletedOn == nil
        else { throw BookingError.appointmentChanged }
        let series = slots.filter { $0.seriesID == slot.seriesID }
        let segments = Dictionary(uniqueKeysWithValues: series.map { ($0.id, $0) })
        let currentTime = now()
        let today = AppointmentTime.dayKey(currentTime, in: StandingSlot.weekCalendar(in: timeZone))
        let effectiveDate = cutoff ?? today
        let selectedCycle = try kept.map {
            let day = try AppointmentTime(civilDate: $0.occurrence.civilDate, minuteOfDay: 720,
                                          zone: timeZone, duration: 1).start
            return $0.occurrence.slot.cycleIndex(on: day)
        }
        let notes = try db.map { try SessionNoteRecords.current(in: $0) } ?? [:]
        let attendeePlans = try db.map { try PlannedAttendeeRecords.plans(in: $0) }
        let recurringAttendees = try db.map { try recurringDropIns(in: $0) } ?? [:]
        let visits: [StandingDeletionPreview.Visit] = try bookings.compactMap { booking in
            let times = booking.occupiedTimes.sorted { $0.start < $1.start }
            if let kept, let selectedCycle {
                guard booking.id != kept.target.id, times.contains(where: { $0.start > currentTime }),
                      try booking.heads.contains(where: { head in
                          guard let segment = head.standingSlotID.flatMap({ segments[$0] }),
                                let date = head.occurrenceDate else { return false }
                          let day = try AppointmentTime(civilDate: date, minuteOfDay: 720, zone: timeZone, duration: 1).start
                          let cycle = segment.cycleIndex(on: day)
                          return kept.isContinuation ? cycle >= selectedCycle : cycle > selectedCycle
                      }) else { return nil }
            } else {
                guard times.contains(where: { $0.civilDate >= effectiveDate && (cutoff == nil || $0.end > currentTime) }),
                      booking.heads.contains(where: { $0.standingSlotID.flatMap { segments[$0] } != nil })
                else { return nil }
            }
            let disposition: StandingDeletionPreview.Visit.Disposition
            if !booking.canEdit || (cutoff != nil && !booking.overlappingBookingIDs.isEmpty) {
                disposition = .needsReview
            } else {
                do {
                    try requireUnrecordedOutcome(booking.id, ledger: ledger)
                    disposition = .cancel
                } catch BookingError.visitHasRecordedOutcome {
                    disposition = booking.time?.civilDate == today ? .keepAttendance : .needsReview
                }
            }
            return .init(id: booking.id, times: times, isConfirmed: booking.phase == .confirmed,
                         wasMoved: booking.heads.contains { $0.kind == .move }, disposition: disposition,
                         revisionIDs: booking.headIDs.union(booking.confirmationIDs), note: notes[booking.id],
                         attendees: attendeePlans?.settled[booking.id], recurringAttendees: recurringAttendees[booking.id] ?? [],
                         disputedAttendees: attendeePlans?.conflicts.contains(booking.id) == true)
        }.sorted { ($0.times[0].start, $0.id.uuidString) < ($1.times[0].start, $1.id.uuidString) }
        return StandingDeletionPreview(slot: slot, effectiveDate: effectiveDate, keepsEarlierRepeats: cutoff != nil,
                                       visits: visits, series: series, kept: kept)
    }
}
