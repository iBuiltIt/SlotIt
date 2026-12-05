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
        public let disposition: Disposition
        fileprivate let revisionIDs: Set<UUID>
    }

    public let slot: StandingSlot
    public var id: UUID { slot.id }
    public let effectiveDate: String
    public let keepsEarlierRepeats: Bool
    public let visits: [Visit]
    public var canDelete: Bool { !visits.contains { $0.disposition == .needsReview } }
    public var cancelledIDs: Set<UUID> { Set(visits.filter { $0.disposition == .cancel }.map(\.id)) }

    fileprivate let series: [StandingSlot]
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

    public func saveStandingDeletion(_ preview: StandingDeletionPreview, id: UUID,
                                     capture: ((StandingEditReceipt) -> Void)? = nil) throws -> [StandingSlot] {
        try writeStandingEdit(capture) { db, capture in
            let slots = try standingSlots(in: db)
            let saved: Bool?
            if preview.keepsEarlierRepeats {
                saved = try Bool.fetchOne(db, sql: """
                    SELECT EXISTS (SELECT 1 FROM standing_slot_end
                    WHERE id = ? AND standing_id = ? AND effective_date = ? AND revision_id IS NULL)
                    """, arguments: [id, preview.slot.id, preview.effectiveDate])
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
            guard try standingDeletion(slotID: preview.slot.id, from: cutoff,
                                       slots: slots, bookings: bookings, ledger: ledger) == preview
            else { throw BookingError.appointmentChanged }
            guard preview.canDelete else { throw BookingError.unresolvedConflict }
            let cancellations = preview.cancelledIDs
            let seriesID = preview.slot.seriesID
            let before = try standingEditBefore(seriesID: seriesID, bookings: cancellations,
                                                capture: capture, in: db)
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
                try appendStandingEnd(preview.slot.id, before: preview.effectiveDate, id: id, in: db)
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

    private func standingDeletion(slotID: UUID, from cutoff: String? = nil, slots: [StandingSlot],
                                  bookings: [BookingState], ledger: LedgerSnapshot)
        throws -> StandingDeletionPreview {
        guard let slot = slots.first(where: { $0.id == slotID }), slot.deletedOn == nil
        else { throw BookingError.appointmentChanged }
        let series = slots.filter { $0.seriesID == slot.seriesID }
        let slotIDs = Set(series.map(\.id))
        let currentTime = now()
        let today = AppointmentTime.dayKey(currentTime, in: StandingSlot.weekCalendar(in: timeZone))
        let effectiveDate = cutoff ?? today
        let visits: [StandingDeletionPreview.Visit] = try bookings.compactMap { booking in
            let times = booking.occupiedTimes.sorted { $0.start < $1.start }
            guard times.contains(where: { $0.civilDate >= effectiveDate && (cutoff == nil || $0.end > currentTime) }),
                  booking.heads.contains(where: { $0.standingSlotID.map(slotIDs.contains) == true })
            else { return nil }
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
                         disposition: disposition, revisionIDs: booking.headIDs.union(booking.confirmationIDs))
        }.sorted { ($0.times[0].start, $0.id.uuidString) < ($1.times[0].start, $1.id.uuidString) }
        return StandingDeletionPreview(slot: slot, effectiveDate: effectiveDate, keepsEarlierRepeats: cutoff != nil,
                                       visits: visits, series: series)
    }
}
