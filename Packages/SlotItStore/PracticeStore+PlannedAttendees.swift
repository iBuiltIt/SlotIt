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
    public let dropIns: [PlannedDropIn]
    public var id: UUID { target.id }
    public var away: Set<PlannedAttendeeID> { storedAway.intersection(attendeeIDs) }

    fileprivate var attendeeIDs: Set<PlannedAttendeeID> {
        Set(group.members.map { .client($0.id) } + dropIns.map(\.attendeeID))
    }
    fileprivate let storedAway: Set<PlannedAttendeeID>
    fileprivate let revisionID: UUID?
    fileprivate let bookingHeads: Set<UUID>
}

enum PlannedAttendeeRecords {
    static let migration = "planned-attendees"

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

    static func current(for visitID: UUID, in db: Database) throws -> (id: UUID?, away: Set<PlannedAttendeeID>) {
        guard let row = try Row.fetchOne(db, sql: """
            SELECT id, away FROM planned_attendees_revision WHERE visit_id = ? ORDER BY rowid DESC LIMIT 1
            """, arguments: [visitID]) else { return (nil, []) }
        return (row["id"], try decodeAway(row))
    }

    static func decodeAway(_ row: Row) throws -> Set<PlannedAttendeeID> {
        try JSONDecoder().decode(Set<PlannedAttendeeID>.self, from: row["away"])
    }
}

extension PracticeStore {
    public func plannedAttendeeAbsences() throws -> [UUID: Set<PlannedAttendeeID>] {
        try db.read { db in
            try Row.fetchAll(db, sql: """
                SELECT revision.visit_id, revision.away FROM planned_attendees_revision revision
                WHERE revision.rowid IN (SELECT MAX(rowid) FROM planned_attendees_revision GROUP BY visit_id)
                """).reduce(into: [:]) { result, row in
                    let away = try PlannedAttendeeRecords.decodeAway(row)
                    if !away.isEmpty { result[row["visit_id"]] = away }
                }
        }
    }

    public func reviewPlannedAttendees(for target: PlannedAttendeesTarget) throws -> PlannedAttendeesReview {
        try db.read { try plannedAttendeesReview(for: target, in: $0) }
    }

    public func savePlannedAttendees(_ away: Set<PlannedAttendeeID>, review: PlannedAttendeesReview, id: UUID) throws {
        guard away.isSubset(of: review.attendeeIDs) else { throw PlannedAttendeesError.invalidAttendee }
        let desired = away.union(review.storedAway.subtracting(review.attendeeIDs))
        try db.write { db in
            if let saved = try Row.fetchOne(db, sql: "SELECT * FROM planned_attendees_revision WHERE id = ?", arguments: [id]) {
                guard saved["visit_id"] as UUID == review.id, saved["predecessor_id"] as UUID? == review.revisionID,
                      try PlannedAttendeeRecords.decodeAway(saved) == desired else {
                    throw PlannedAttendeesError.visitChanged
                }
                return
            }
            guard try plannedAttendeesReview(for: review.target, in: db) == review else {
                throw PlannedAttendeesError.visitChanged
            }
            guard desired != review.storedAway else { return }
            try db.execute(sql: "INSERT INTO planned_attendees_revision VALUES (?, ?, ?, ?)",
                           arguments: [id, review.id, review.revisionID, try JSONEncoder().encode(desired)])
            try db.execute(sql: "INSERT INTO planned_attendees_outbox VALUES (?)", arguments: [id])
        }
    }

    private func plannedAttendeesReview(for target: PlannedAttendeesTarget, in db: Database) throws
        -> PlannedAttendeesReview {
        let bookings = try bookingStates(in: db)
        let booking = bookings.first { $0.id == target.id }
        let group: GroupRoster
        let time: AppointmentTime
        let seriesID: UUID?
        switch target {
        case .booking(let appointment):
            guard let booking, booking.canEdit,
                  booking.time == appointment.time, booking.group == appointment.group, let roster = booking.group
            else { throw PlannedAttendeesError.visitChanged }
            group = roster
            time = appointment.time
            seriesID = try standingSeriesID(for: booking, in: db)
        case .proposal(let visit):
            guard booking == nil, let slot = try standingSlots(in: db).first(where: { $0.id == visit.slot.id }),
                  let scheduled = visit.time, slot.visit(on: scheduled.start) == visit, let roster = visit.slot.group?.roster
            else { throw PlannedAttendeesError.visitChanged }
            group = roster
            time = scheduled
            seriesID = slot.seriesID
        }
        try requireUnrecordedOutcome(target.id, ledger: ledgerSnapshot(db))
        let dropIns = try seriesID.map {
            try plannedDropIns(in: db, bookingStates: bookings, seriesID: $0)[target.id, default: []]
        } ?? []
        let saved = try PlannedAttendeeRecords.current(for: target.id, in: db)
        return PlannedAttendeesReview(target: target, group: group, time: time, dropIns: dropIns, storedAway: saved.away,
                                      revisionID: saved.id, bookingHeads: booking?.headIDs ?? [])
    }

    func standingSeriesID(for booking: BookingState, in db: Database) throws -> UUID? {
        guard let slotID = booking.heads.first?.standingSlotID else { return nil }
        return try UUID.fetchOne(db, sql: "SELECT series_id FROM standing_slot_revision WHERE replacement_id = ?",
                                 arguments: [slotID]) ?? slotID
    }
}
