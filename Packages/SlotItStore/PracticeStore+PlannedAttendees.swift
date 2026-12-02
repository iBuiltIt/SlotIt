import Foundation
import GRDB
import SlotItDomain

public enum PlannedAttendeesError: Error, Equatable {
    case visitChanged, invalidAttendee
}

public enum PlannedAttendeesTarget: Equatable, Sendable {
    case booking(Appointment)
    case proposal(StandingVisit)

    public var id: UUID {
        switch self {
        case .booking(let appointment): appointment.id
        case .proposal(let visit): visit.id
        }
    }
}

public struct PlannedAttendeesReview: Equatable, Identifiable, Sendable {
    public let target: PlannedAttendeesTarget
    public let group: GroupRoster
    public let time: AppointmentTime
    public let oneTimeDropIns: [PlannedDropIn]
    public let recurringPlans: [ScheduledDropInPlan]
    public let standingStart: StandingBookingStart?
    public let removedRecurring: Set<UUID>
    public var recurringDropIns: [PlannedDropIn] { recurringDropIns(staging: [], removing: removedRecurring) }
    public var dropIns: [PlannedDropIn] { dropIns(including: oneTimeDropIns) }
    public var id: UUID { target.id }
    public var away: Set<PlannedAttendeeID> { storedAway.intersection(attendeeIDs) }

    public func dropIns(including oneTime: [PlannedDropIn]) -> [PlannedDropIn] {
        PlannedDropIn.attendees(oneTime: oneTime, recurring: recurringDropIns, roster: group)
    }

    public func recurringDropIns(staging plans: [ScheduledDropInPlan], removing removed: Set<UUID>) -> [PlannedDropIn] {
        let edited = Set(plans.map(\.id))
        return (recurringPlans.filter { !edited.contains($0.id) } + plans).compactMap { plan in
            guard !removed.contains(plan.id), let visit = plan.visits.first(where: { $0.id == id }) else { return nil }
            return plan.attendee(on: visit)
        }
    }

    fileprivate var attendeeIDs: Set<PlannedAttendeeID> { attendeeIDs(including: oneTimeDropIns) }

    fileprivate func attendeeIDs(including oneTime: [PlannedDropIn]) -> Set<PlannedAttendeeID> {
        Set(group.members.map { .client($0.id) } + dropIns(including: oneTime).map(\.attendeeID))
    }
    fileprivate let storedAway: Set<PlannedAttendeeID>
    fileprivate let revisionID: UUID?
    fileprivate let bookingHeads: Set<UUID>
}

public struct PlannedAttendeesHistoryState: Equatable, Sendable {
    fileprivate let review: PlannedAttendeesReview
    fileprivate let originalRevisionID: UUID?

    public static func == (lhs: Self, rhs: Self) -> Bool {
        let a = lhs.review
        let b = rhs.review
        return lhs.originalRevisionID == rhs.originalRevisionID &&
            a.target == b.target && a.group == b.group && a.time == b.time &&
            a.storedAway == b.storedAway &&
            a.oneTimeDropIns == b.oneTimeDropIns && a.removedRecurring == b.removedRecurring &&
            a.recurringPlans == b.recurringPlans && a.standingStart == b.standingStart
    }
}

public struct DayAttendeePlans: Sendable {
    public let away: [UUID: Set<PlannedAttendeeID>]
    public let dropIns: [UUID: [PlannedDropIn]]
    public let conflicts: Set<UUID>
}

public struct PlannedAttendeeRevision: Equatable, Sendable {
    public let id: UUID
    public let away: Set<PlannedAttendeeID>
    public let dropIns: [PlannedDropIn]
    public let removedRecurring: Set<UUID>

    init(_ row: Row) throws {
        id = row["id"]
        away = try PlannedAttendeeRecords.decodeAway(row)
        dropIns = try PlannedAttendeeRecords.decodeDropIns(row)
        removedRecurring = try PlannedAttendeeRecords.decodeRemovals(row)
    }

    func hasSamePlan(as other: Self) -> Bool {
        away == other.away && dropIns == other.dropIns && removedRecurring == other.removedRecurring
    }
}

enum PlannedAttendeeRecords {
    static let migration = "planned-attendees"
    static let dropInMigration = "one-time-planned-drop-ins"
    static let removalMigration = "planned-attendee-occurrence-removals"

    static func migrate(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE planned_attendees_revision (
                id TEXT PRIMARY KEY NOT NULL,
                visit_id TEXT NOT NULL,
                predecessor_id TEXT REFERENCES planned_attendees_revision(id),
                away BLOB NOT NULL
            );
            CREATE INDEX planned_attendees_visit ON planned_attendees_revision(visit_id);
            CREATE TABLE planned_attendees_outbox (
                op_id TEXT PRIMARY KEY NOT NULL REFERENCES planned_attendees_revision(id)
            );
            """)
    }

    static func migrateDropIns(_ db: Database) throws {
        try db.execute(sql: "ALTER TABLE planned_attendees_revision ADD COLUMN drop_ins BLOB")
    }

    static func migrateRemovals(_ db: Database) throws {
        try db.execute(sql: "ALTER TABLE planned_attendees_revision ADD COLUMN removed_recurring BLOB")
    }

    static func current(for visitID: UUID, in db: Database) throws
        -> (id: UUID?, away: Set<PlannedAttendeeID>, dropIns: [PlannedDropIn], removedRecurring: Set<UUID>) {
        let rows = try Row.fetchAll(db, sql: "SELECT * FROM planned_attendees_head WHERE visit_id = ? ORDER BY id",
                                    arguments: [visitID])
        guard let first = try settled(rows, visitID: visitID) else { return (nil, [], [], []) }
        return (first.id, first.away, first.dropIns, first.removedRecurring)
    }

    private static func settled(_ rows: [Row], visitID: UUID) throws -> PlannedAttendeeRevision? {
        guard let first = try rows.first.map(PlannedAttendeeRevision.init) else { return nil }
        for row in rows.dropFirst() where try !first.hasSamePlan(as: PlannedAttendeeRevision(row)) {
            throw PracticeRevisionConflict.attendees(visitID)
        }
        return first
    }

    static func plans(in db: Database) throws -> (settled: [UUID: PlannedAttendeeRevision], conflicts: Set<UUID>) {
        let rows = try Row.fetchAll(db, sql: "SELECT * FROM planned_attendees_head ORDER BY id")
        var plans: [UUID: PlannedAttendeeRevision] = [:]
        var conflicts: Set<UUID> = []
        for (visitID, heads) in Dictionary(grouping: rows, by: { $0["visit_id"] as UUID }) {
            do { plans[visitID] = try settled(heads, visitID: visitID) }
            catch PracticeRevisionConflict.attendees { conflicts.insert(visitID) }
        }
        return (plans, conflicts)
    }

    static func originalRevisionID(_ id: UUID?, in db: Database) throws -> UUID? {
        guard let id, let restored = try Row.fetchOne(db, sql: """
            SELECT restored_id FROM planned_attendees_restoration WHERE id = ?
            """, arguments: [id]) else { return id }
        return restored["restored_id"]
    }

    static func append(id: UUID, visitID: UUID, after previous: UUID?, away: Set<PlannedAttendeeID>,
                       dropIns: [PlannedDropIn], removed: Set<UUID>, in db: Database) throws {
        let heads = try RevisionStream.attendees.headIDs(for: visitID, in: db)
        let encoded = try dropIns.isEmpty ? nil : JSONEncoder().encode(dropIns)
        let encodedRemovals = try removed.isEmpty ? nil : JSONEncoder().encode(removed)
        try db.execute(sql: "INSERT INTO planned_attendees_revision VALUES (?, ?, ?, ?, ?, ?)",
                       arguments: [id, visitID, previous, try JSONEncoder().encode(away), encoded, encodedRemovals])
        if let previous { try RevisionStream.attendees.attach(heads.subtracting([previous]), to: id, in: db) }
        try db.execute(sql: "INSERT INTO planned_attendees_outbox VALUES (?)", arguments: [id])
    }

    static func decodeAway(_ row: Row) throws -> Set<PlannedAttendeeID> {
        try JSONDecoder().decode(Set<PlannedAttendeeID>.self, from: row["away"])
    }

    static func decodeDropIns(_ row: Row) throws -> [PlannedDropIn] {
        guard let data: Data = row["drop_ins"] else { return [] }
        return try JSONDecoder().decode([PlannedDropIn].self, from: data)
    }

    static func decodeRemovals(_ row: Row) throws -> Set<UUID> {
        guard let data: Data = row["removed_recurring"] else { return [] }
        return try JSONDecoder().decode(Set<UUID>.self, from: data)
    }
}

extension PracticeStore {
    public func plannedAttendeeAbsences() throws -> [UUID: Set<PlannedAttendeeID>] {
        try db.read { db in
            try PlannedAttendeeRecords.plans(in: db).settled.compactMapValues { $0.away.isEmpty ? nil : $0.away }
        }
    }

    public func reviewPlannedAttendees(for target: PlannedAttendeesTarget) throws -> PlannedAttendeesReview {
        try db.read { try plannedAttendeesReview(for: target, in: $0) }
    }

    @discardableResult
    public func savePlannedAttendees(_ away: Set<PlannedAttendeeID>, oneTimeDropIns: [PlannedDropIn]? = nil,
                                     recurringChanges: [ScheduledDropInPlan] = [], removedRecurring: Set<UUID>? = nil,
                                     endingRecurring: Set<UUID> = [], review: PlannedAttendeesReview, id: UUID)
        throws -> (before: PlannedAttendeesHistoryState, after: PlannedAttendeesHistoryState)? {
        let dropIns = oneTimeDropIns ?? review.oneTimeDropIns
        let removed = removedRecurring ?? review.removedRecurring
        let today = AppointmentTime.dayKey(now(), in: StandingSlot.weekCalendar(in: timeZone))
        let endedHere = review.time.civilDate >= today ? endingRecurring : []
        let recurring = review.recurringDropIns(staging: recurringChanges, removing: removed.union(endedHere))
        let planned = PlannedDropIn.attendees(oneTime: dropIns, recurring: recurring, roster: review.group)
        let regulars = Set(review.group.members.map { PlannedAttendeeID.client($0.id) })
        let attendeeIDs = regulars.union(planned.map(\.attendeeID))
        let expectedRecurringIDs = Set(review.recurringPlans.map(\.id) + recurringChanges.map(\.id))
        let endingPlans = review.recurringPlans.filter { endingRecurring.contains($0.id) }
        guard away.isSubset(of: attendeeIDs), Set(dropIns.map(\.id)).count == dropIns.count,
              Set(dropIns.map(\.attendeeID)).count == dropIns.count,
              removed.subtracting(review.removedRecurring).isSubset(of: expectedRecurringIDs),
              endingPlans.count == endingRecurring.count,
              endingPlans.allSatisfy({ $0.schedule.stoppedBefore == nil && $0.schedule.seriesID == review.standingStart?.slot.seriesID }),
              endingRecurring.isDisjoint(with: recurringChanges.map(\.id)),
              Set(recurringChanges.map(\.id)).count == recurringChanges.count,
              recurringChanges.allSatisfy({ plan in
                  plan.schedule.groupID == review.group.id && plan.schedule.seriesID == review.standingStart?.slot.seriesID &&
                  plan.visits.contains(where: { $0.id == review.id && $0.occurrenceDate == plan.draftStartDate })
              }) else { throw PlannedAttendeesError.invalidAttendee }
        let desired = away.union(review.storedAway.subtracting(review.attendeeIDs.union(attendeeIDs)))
        return try db.write { db in
            if let saved = try Row.fetchOne(db, sql: "SELECT * FROM planned_attendees_revision WHERE id = ?", arguments: [id]) {
                guard saved["visit_id"] as UUID == review.id, saved["predecessor_id"] as UUID? == review.revisionID,
                      try PlannedAttendeeRecords.decodeAway(saved) == desired,
                      try PlannedAttendeeRecords.decodeDropIns(saved) == dropIns,
                      try PlannedAttendeeRecords.decodeRemovals(saved) == removed else {
                    throw PlannedAttendeesError.visitChanged
                }
                for plan in recurringChanges { try saveScheduledDropIn(plan, in: db, requireExisting: true) }
                for plan in endingPlans { try endScheduledDropIn(plan.schedule, in: db, requireExisting: true) }
                return nil
            }
            guard try plannedAttendeesReview(for: review.target, in: db) == review else {
                throw PlannedAttendeesError.visitChanged
            }
            let originalRevision = try PlannedAttendeeRecords.originalRevisionID(review.revisionID, in: db)
            for dropIn in dropIns where !review.oneTimeDropIns.contains(where: { $0.id == dropIn.id && $0.person == dropIn.person }) {
                guard !regulars.contains(dropIn.attendeeID), !recurring.contains(where: { $0.attendeeID == dropIn.attendeeID }) else {
                    throw PlannedAttendeesError.invalidAttendee
                }
                if case .client(let id) = dropIn.person,
                   try !Self.client(withID: id, in: db).isActive(on: review.time.civilDate) {
                    throw PlannedAttendeesError.invalidAttendee
                }
            }
            for plan in recurringChanges {
                if !review.recurringPlans.contains(where: { $0.id == plan.id }),
                   case .client(let id) = plan.schedule.person,
                   try !Self.client(withID: id, in: db).isActive(on: review.time.civilDate) {
                    throw PlannedAttendeesError.invalidAttendee
                }
                try saveScheduledDropIn(plan, in: db)
            }
            for plan in endingPlans { try endScheduledDropIn(plan.schedule, in: db) }
            guard desired != review.storedAway || dropIns != review.oneTimeDropIns || removed != review.removedRecurring ||
                    !recurringChanges.isEmpty || !endingPlans.isEmpty else { return nil }
            try PlannedAttendeeRecords.append(id: id, visitID: review.id, after: review.revisionID,
                                              away: desired, dropIns: dropIns, removed: removed, in: db)
            let saved = try plannedAttendeesReview(for: review.target, in: db)
            return (.init(review: review, originalRevisionID: originalRevision),
                    .init(review: saved, originalRevisionID: id))
        }
    }

    public func restorePlannedAttendees(_ target: PlannedAttendeesHistoryState,
                                        ifCurrent expected: PlannedAttendeesHistoryState) throws -> PlannedAttendeesHistoryState {
        try db.write { db in
            let ledger = try ledgerSnapshot(db)
            let current = try plannedAttendeesReview(for: expected.review.target, ledger: ledger, in: db)
            let currentOrigin = try PlannedAttendeeRecords.originalRevisionID(current.revisionID, in: db)
            guard target.review.id == expected.review.id,
                  PlannedAttendeesHistoryState(review: current, originalRevisionID: currentOrigin) == expected
            else { throw PlannedAttendeesError.visitChanged }

            let desired = target.review
            try checkRecurringAttendeesHistory(desired.recurringPlans, from: current.recurringPlans, ledger: ledger)
            try restoreRecurringAttendees(desired.recurringPlans, from: current.recurringPlans, in: db)
            let id = UUID()
            try PlannedAttendeeRecords.append(id: id, visitID: current.id, after: current.revisionID,
                                              away: desired.storedAway, dropIns: desired.oneTimeDropIns,
                                              removed: desired.removedRecurring, in: db)
            try db.execute(sql: "INSERT INTO planned_attendees_restoration VALUES (?, ?)",
                           arguments: [id, target.originalRevisionID])
            let saved = try plannedAttendeesReview(for: current.target, ledger: ledger, in: db)
            let restored = PlannedAttendeesHistoryState(review: saved, originalRevisionID: target.originalRevisionID)
            guard restored == target else { throw PlannedAttendeesError.visitChanged }
            return restored
        }
    }

    func plannedAttendeesReview(for target: PlannedAttendeesTarget, ledger: LedgerSnapshot? = nil, in db: Database) throws
        -> PlannedAttendeesReview {
        let bookings = try bookingStates(in: db)
        let booking = bookings.first { $0.id == target.id }
        let group: GroupRoster
        let time: AppointmentTime
        let seriesID: UUID?
        let start: StandingBookingStart?
        switch target {
        case .booking(let appointment):
            guard let booking, booking.canEdit,
                  booking.time == appointment.time, booking.group == appointment.group, booking.clientID == appointment.client.id
            else { throw PlannedAttendeesError.visitChanged }
            group = booking.group ?? .solo(appointment.client)
            time = appointment.time
            seriesID = try standingSeriesID(for: booking, in: db)
            if let head = booking.heads.first, let slotID = head.standingSlotID, let date = head.occurrenceDate,
               let slot = try standingSlots(in: db).first(where: { $0.id == slotID && $0.deletedOn == nil }) {
                start = StandingBookingStart(slot: slot, date: try AppointmentTime(civilDate: date, minuteOfDay: 720,
                                                                                 zone: timeZone, duration: 1).start)
            } else { start = nil }
        case .proposal(let visit):
            guard booking == nil, let slot = try standingSlots(in: db).first(where: { $0.id == visit.slot.id }),
                  let scheduled = visit.time, slot.visit(on: scheduled.start) == visit
            else { throw PlannedAttendeesError.visitChanged }
            group = visit.slot.group?.roster ?? .solo(visit.slot.client)
            time = scheduled
            seriesID = slot.seriesID
            start = slot.deletedOn == nil ? StandingBookingStart(slot: slot, date: scheduled.start) : nil
        }
        try requireUnrecordedOutcome(target.id, ledger: ledger ?? ledgerSnapshot(db))
        let recurring = try seriesID.map {
            try scheduledDropInPlans(in: db, seriesID: $0, bookingStates: bookings).filter { plan in
                plan.schedule.groupID == group.id
            }
        } ?? []
        let saved = try PlannedAttendeeRecords.current(for: target.id, in: db)
        return PlannedAttendeesReview(target: target, group: group, time: time, oneTimeDropIns: saved.dropIns,
                                      recurringPlans: recurring, standingStart: start, removedRecurring: saved.removedRecurring,
                                      storedAway: saved.away,
                                      revisionID: saved.id, bookingHeads: booking?.headIDs ?? [])
    }

    func standingSeriesID(for booking: BookingState, in db: Database) throws -> UUID? {
        guard let slotID = booking.heads.first?.standingSlotID else { return nil }
        return try UUID.fetchOne(db, sql: "SELECT series_id FROM standing_slot_revision WHERE replacement_id = ?",
                                 arguments: [slotID]) ?? slotID
    }
}
