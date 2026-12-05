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
    public let hasDisputedAssignments: Bool
    public var canDisband: Bool { unassigned.isEmpty && !hasDisputedAssignments && !visits.contains(where: \.needsReview) }
}

extension PracticeStore {
    public func previewGroupDisband(groupID: UUID) throws -> GroupDisbandPreview {
        try db.read { db in
            try groupDisband(groupID, bookings: bookingStates(in: db), ledger: ledgerSnapshot(db), in: db)
        }
    }

    public func disbandGroup(_ preview: GroupDisbandPreview, id: UUID = UUID()) throws {
        try db.write { db in
            if let prior = try PracticeGroupSync.stored(id, in: db), prior.groupID == preview.group.id,
               prior.members.isEmpty, GroupMetadataHistory.token(for: prior.groupID, heads: prior.parents) == preview.group.revisionID {
                return
            }

            let recordedAt = now()
            let bookings = try bookingStates(in: db)
            let ledger = try ledgerSnapshot(db)
            let latest = try groupDisband(preview.group.id, bookings: bookings, ledger: ledger, in: db)
            guard latest == preview else { throw BookingError.appointmentChanged }
            guard latest.canDisband else { throw ClientGroupError.groupDisbandNeedsReview }
            let cancelling = Set(latest.visits.map(\.id))
            var cancellations: [GroupDisbandEffects.Cancellation] = []
            for booking in bookings where cancelling.contains(booking.id) {
                guard let operation = try cancel(booking, reason: GroupRecords.disbandReason, checkedLedger: ledger,
                                                 publishIndependently: false, in: db) else {
                    throw BookingError.appointmentChanged
                }
                cancellations.append(try .init(operation: PracticeBookingSyncWire.envelope(for: operation),
                    confirmations: booking.confirmationIDs.sorted(by: GroupMetadataHistory.less)))
            }
            let ends = latest.repeats.sorted { GroupMetadataHistory.less($0.id, $1.id) }.map {
                GroupDisbandEffects.RepeatEnd(id: UUID(), standingID: $0.id, effectiveDate: $0.firstRemovedDate)
            }
            for end in ends {
                try appendStandingEnd(end.standingID, before: end.effectiveDate, id: end.id,
                                      publishIndependently: false, in: db)
            }
            let credit = GroupDisbandCredit.capture(groupID: latest.group.id, entries: ledger.entries, applied: ledger.credits.applied)
            let effects = GroupDisbandEffects(recordedAt: recordedAt, ends: ends,
                cancellations: cancellations.sorted { GroupMetadataHistory.less($0.operation.id, $1.operation.id) },
                creditAssignments: credit.assignments, credit: credit)
            try effects.validate(groupID: latest.group.id, revisionID: id, zone: timeZone)
            try GroupRecords.appendRevision(latest.group.defaults, groupID: latest.group.id,
                                            predecessor: latest.group.revisionID, adding: [],
                                            replacingRoster: true, ownerID: latest.group.ownerID, id: id,
                                            disband: effects, in: db)
        }
    }

    func requireCurrentDisbandEffects(_ effects: GroupDisbandEffects, for groupID: UUID, in db: Database) throws {
        let review = try groupDisband(groupID, bookings: bookingStates(in: db), ledger: ledgerSnapshot(db),
                                     asOf: effects.recordedAt, in: db)
        let openedRepeats = Dictionary(uniqueKeysWithValues: review.repeats.map { ($0.id, $0.firstRemovedDate) })
        let savedRepeats = Dictionary(uniqueKeysWithValues: effects.ends.map { ($0.standingID, $0.effectiveDate) })
        guard review.canDisband, openedRepeats == savedRepeats, effects.cancellations.count == review.visits.count else {
            throw ClientGroupError.groupDisbandNeedsReview
        }
        let visits = Dictionary(uniqueKeysWithValues: review.visits.map { ($0.id, $0) })
        for saved in effects.cancellations {
            let cancelled = try PracticeBookingSyncWire.booking(saved.operation)
            guard let visit = visits[cancelled.appointmentID], visit.times == [cancelled.time],
                  visit.revisionIDs == cancelled.predecessors.union(saved.confirmations) else {
                throw ClientGroupError.groupDisbandNeedsReview
            }
        }
    }

    private func groupDisband(_ groupID: UUID, bookings: [BookingState], ledger: LedgerSnapshot,
                              asOf recordedAt: Date? = nil, in db: Database)
        throws -> GroupDisbandPreview {
        let group = try clientGroup(groupID, in: db)
        let currentTime = recordedAt ?? now()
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
        return .init(group: group, repeats: repeats, visits: visits, unassigned: unassigned,
                     hasDisputedAssignments: ledger.groupCreditAssignmentConflicts.contains { $0.groupID == groupID })
    }
}

extension GroupRecords {
    static let disbandReason = "Group disbanded"
}
