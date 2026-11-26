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
    public let visits: [Visit]
    public var canDelete: Bool { !visits.contains { $0.disposition == .needsReview } }
    public var cancelledIDs: Set<UUID> { Set(visits.filter { $0.disposition == .cancel }.map(\.id)) }

    fileprivate let series: [StandingSlot]
}

enum StandingDeletions {
    static let migration = "standing-series-deletion"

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

    public func saveStandingDeletion(_ preview: StandingDeletionPreview, id: UUID) throws -> [StandingSlot] {
        try db.write { db in
            let slots = try standingSlots(in: db)
            if try Bool.fetchOne(db, sql: """
                SELECT EXISTS (SELECT 1 FROM standing_series_deletion
                WHERE id = ? AND series_id = ? AND effective_date = ?)
                """, arguments: [id, preview.slot.seriesID, preview.effectiveDate]) == true {
                return slots
            }

            let bookings = try bookingStates(in: db)
            let ledger = try ledgerSnapshot(db)
            guard try standingDeletion(slotID: preview.slot.id, slots: slots, bookings: bookings, ledger: ledger) == preview
            else { throw BookingError.appointmentChanged }
            guard preview.canDelete else { throw BookingError.unresolvedConflict }
            let cancellations = preview.cancelledIDs
            for booking in bookings where cancellations.contains(booking.id) {
                try cancel(booking, reason: "Weekly appointment deleted", checkedLedger: ledger, in: db)
            }
            try db.execute(sql: "INSERT INTO standing_series_deletion VALUES (?, ?, ?)",
                           arguments: [id, preview.slot.seriesID, preview.effectiveDate])
            try db.execute(sql: "INSERT INTO standing_series_deletion_outbox VALUES (?)", arguments: [id])
            return try standingSlots(in: db)
        }
    }

    private func standingDeletion(slotID: UUID, slots: [StandingSlot], bookings: [BookingState], ledger: LedgerSnapshot)
        throws -> StandingDeletionPreview {
        guard let slot = slots.first(where: { $0.id == slotID }), slot.deletedOn == nil
        else { throw BookingError.appointmentChanged }
        let series = slots.filter { $0.seriesID == slot.seriesID }
        let slotIDs = Set(series.map(\.id))
        let today = AppointmentTime.dayKey(now(), in: StandingSlot.weekCalendar(in: timeZone))
        let visits: [StandingDeletionPreview.Visit] = try bookings.compactMap { booking in
            let times = booking.occupiedTimes.sorted { $0.start < $1.start }
            guard times.contains(where: { $0.civilDate >= today }),
                  booking.heads.contains(where: { $0.standingSlotID.map(slotIDs.contains) == true })
            else { return nil }
            let disposition: StandingDeletionPreview.Visit.Disposition
            if !booking.canEdit {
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
        return StandingDeletionPreview(slot: slot, effectiveDate: today, visits: visits, series: series)
    }
}
