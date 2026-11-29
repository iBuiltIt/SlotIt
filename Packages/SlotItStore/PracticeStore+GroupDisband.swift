import Foundation
import GRDB
import SlotItDomain

public struct GroupDisbandPreview: Equatable, Sendable {
    public struct Repeat: Identifiable, Equatable, Sendable {
        public var id: UUID { slot.id }
        public let slot: StandingSlot
        public let firstRemovedDate: String
    }

    public struct Visit: Identifiable, Equatable, Sendable {
        public let id: UUID
        public let times: [AppointmentTime]
        public let isLocked: Bool
        public let needsReview: Bool
        fileprivate let revisionIDs: Set<UUID>
    }

    public let group: ClientGroup
    public let repeats: [Repeat]
    public let visits: [Visit]
    public let unassigned: [GroupPackage: Int]
    public var canDisband: Bool { unassigned.isEmpty && !visits.contains(where: \.needsReview) }
}

extension PracticeStore {
    public func previewGroupDisband(groupID: UUID) throws -> GroupDisbandPreview {
        try db.read { db in
            try groupDisband(groupID, bookings: bookingStates(in: db), ledger: ledgerSnapshot(db), in: db)
        }
    }

    public func disbandGroup(_ preview: GroupDisbandPreview, id: UUID = UUID()) throws {
        try db.write { db in
            if try Bool.fetchOne(db, sql: """
                SELECT EXISTS (
                    SELECT 1 FROM client_group_revision revision
                    WHERE revision.id = ? AND revision.group_id = ? AND revision.predecessor_id = ?
                      AND NOT EXISTS (SELECT 1 FROM client_group_revision_member WHERE revision_id = revision.id)
                )
                """, arguments: [id, preview.group.id, preview.group.revisionID]) == true { return }

            let bookings = try bookingStates(in: db)
            let ledger = try ledgerSnapshot(db)
            let latest = try groupDisband(preview.group.id, bookings: bookings, ledger: ledger, in: db)
            guard latest == preview else { throw BookingError.appointmentChanged }
            guard latest.canDisband else { throw ClientGroupError.groupDisbandNeedsReview }
            let cancelling = Set(latest.visits.map(\.id))
            for booking in bookings where cancelling.contains(booking.id) {
                try cancel(booking, reason: GroupRecords.disbandReason, checkedLedger: ledger, in: db)
            }
            for repeatToEnd in latest.repeats {
                try appendStandingEnd(repeatToEnd.id, before: repeatToEnd.firstRemovedDate, in: db)
            }
            try GroupRecords.appendRevision(latest.group.defaults, groupID: latest.group.id,
                                            predecessor: latest.group.revisionID, adding: [],
                                            replacingRoster: true, ownerID: latest.group.ownerID, id: id, in: db)
        }
    }

    private func groupDisband(_ groupID: UUID, bookings: [BookingState], ledger: LedgerSnapshot, in db: Database)
        throws -> GroupDisbandPreview {
        let group = try clientGroup(groupID, in: db)
        let currentTime = now()
        let calendar = StandingSlot.weekCalendar(in: timeZone)
        let today = calendar.startOfDay(for: currentTime)
        guard let tomorrow = calendar.date(byAdding: .day, value: 1, to: today) else { throw ScheduleError.invalidTime }
        let repeats = try standingSlots(in: db).compactMap { slot -> GroupDisbandPreview.Repeat? in
            guard slot.group?.id == groupID else { return nil }
            let hasStarted = slot.visit(on: today)?.time.map { $0.start < currentTime } == true
            let nextDay = hasStarted ? tomorrow : today
            let handover = try slot.groupStartsOn.map {
                try AppointmentTime(civilDate: $0, minuteOfDay: 720, zone: timeZone, duration: 1).start
            }
            guard let first = slot.nextOccurrence(onOrAfter: max(nextDay, handover ?? nextDay)) else { return nil }
            return .init(slot: slot, firstRemovedDate: AppointmentTime.dayKey(first, in: calendar))
        }
        let visits = bookings.compactMap { booking -> GroupDisbandPreview.Visit? in
            let times = booking.occupiedTimes.sorted { $0.start < $1.start }
            guard booking.heads.contains(where: { $0.group?.id == groupID }),
                  times.contains(where: { $0.start >= currentTime }) else { return nil }
            let hasOutcome = (try? requireUnrecordedOutcome(booking.id, ledger: ledger)) == nil
            return .init(id: booking.id, times: times, isLocked: booking.phase == .confirmed,
                         needsReview: !booking.canEdit || !booking.overlappingBookingIDs.isEmpty || hasOutcome,
                         revisionIDs: booking.headIDs.union(booking.confirmationIDs))
        }.sorted { ($0.times[0].start, $0.id.uuidString) < ($1.times[0].start, $1.id.uuidString) }
        var unassigned: [GroupPackage: Int] = [:]
        for record in ledger.groupPurchases where record.purchase.groupID == groupID {
            let remaining = ledger.remainingCredit(in: record)
            if remaining > 0 { unassigned[record.purchase.package, default: 0] += remaining }
        }
        return .init(group: group, repeats: repeats, visits: visits, unassigned: unassigned)
    }
}

extension GroupRecords {
    static let disbandReason = "Group disbanded"
}
