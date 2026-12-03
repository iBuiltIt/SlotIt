import Foundation
import GRDB
import SlotItDomain

public enum SessionNoteError: Error, Equatable {
    case changed
}

public struct CalendarSessionNotes: Equatable, Sendable {
    public let current: [UUID: SessionNote]
    public let previous: [UUID: PreviousSessionNote]
    public let refreshAt: Date?
}

extension PracticeStore {
    func currentSessionNotes(in db: Database) throws -> [UUID: SessionNote] {
        try projectionCache?.refresh(in: db)
        if let cached = projectionCache?.notes { return cached }
        let notes = try SessionNoteRecords.current(in: db)
        projectionCache?.notes = notes
        return notes
    }

    public func calendarSessionNotes(for appointments: [Appointment], proposals: [StandingVisit]) throws -> CalendarSessionNotes {
        try db.read { db in
            let notes = try currentSessionNotes(in: db)
            let bookedIDs = Set(appointments.map(\.id))
            let visibleIDs = bookedIDs.union(proposals.map(\.id))
            let current = notes.filter { visibleIDs.contains($0.key) }
            guard notes.values.contains(where: { $0.text != nil }) else {
                return CalendarSessionNotes(current: current, previous: [:], refreshAt: nil)
            }

            let states = try bookingStates(in: db)
            let ledger = try ledgerSnapshot(db)
            let cutoff = now()
            let bookings = states.compactMap { state -> SessionNoteVisit? in
                guard let time = state.time else { return nil }
                if let group = ledger.groupAttendance.reviews[state.id]?.decision {
                    guard group.headcount > 0 else { return nil }
                } else if let outcome = ledger.outcomes[state.id]?.decision?.kind {
                    guard outcome == .attended else { return nil }
                }
                return SessionNoteVisit(id: state.id, time: time, clientID: state.clientID, groupID: state.group?.id)
            }
            let schedule = try standingSchedule(slots: standingSlots(in: db), states: states, in: db)
            let absences = try ClientScheduleRecords(in: db, zone: timeZone).absences.values.map(\.absence)
            let targets = bookings.filter { bookedIDs.contains($0.id) } + proposals.compactMap { visit in
                schedule.includesSessionNoteTarget(visit, during: absences) ? SessionNoteVisit(visit) : nil
            }
            let previous = SessionNoteVisit.previousNotes(for: targets, bookings: bookings, notes: notes,
                                                          schedule: schedule, absences: absences, asOf: cutoff)
            return CalendarSessionNotes(current: current, previous: previous.notes, refreshAt: previous.refreshAt)
        }
    }

    public func saveSessionNote(_ text: String, for bookingID: UUID, expectedRevisionID: UUID?,
                                completingDraft draftID: UUID? = nil, inBoundPractice binding: PracticeSyncBinding? = nil) throws {
        try db.write { db in
            if let binding { try PracticeBookingSync.requireActiveBinding(binding, in: db) }
            let current = try SessionNoteRecords.current(for: bookingID, in: db)[bookingID]
            guard let booking = try bookingStates(in: db).first(where: { $0.id == bookingID }),
                  booking.time != nil || current?.text != nil else { throw BookingError.appointmentChanged }
            if binding != nil {
                guard booking.canEdit, booking.overlappingBookingIDs.isEmpty,
                      try PracticeSessionNoteSyncInbox.hasReadyBooking(for: bookingID, in: db)
                else { throw BookingError.appointmentChanged }
            }
            try SessionNoteRecords.save(SessionNote.content(text), visitID: bookingID,
                                        current: current, expectedRevisionID: expectedRevisionID, in: db)
            try LocalPracticeDrafts.finish(draftID, kind: .sessionNote, in: db)
        }
    }

    public func bookStandingVisit(_ selected: StandingVisit, withSessionNote text: String,
                                  expectedRevisionID: UUID?, completingDraft draftID: UUID? = nil) throws -> Appointment {
        guard let text = SessionNote.content(text) else { throw BookingError.invalidOperation }
        return try db.write { db in
            let visit = try matchingStandingVisit(selected, in: db)
            let appointment = try commit(visit, requireSelectedTime: true, in: db)
            guard appointment.group == visit.slot.group?.roster else { throw BookingError.appointmentChanged }
            let current = try SessionNoteRecords.current(for: visit.id, in: db)[visit.id]
            try SessionNoteRecords.save(text, visitID: visit.id, current: current, expectedRevisionID: expectedRevisionID, in: db)
            try LocalPracticeDrafts.finish(draftID, kind: .sessionNote, in: db)
            return appointment
        }
    }
}

enum SessionNoteRecords {
    static let migration = "session-notes"

    static func migrate(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE session_note_op (
                id TEXT PRIMARY KEY NOT NULL,
                visit_id TEXT NOT NULL,
                predecessor_id TEXT REFERENCES session_note_op(id),
                body TEXT
            );
            CREATE INDEX session_note_visit ON session_note_op(visit_id);
            CREATE INDEX session_note_predecessor ON session_note_op(predecessor_id);
            CREATE TABLE session_note_outbox (
                op_id TEXT PRIMARY KEY NOT NULL REFERENCES session_note_op(id)
            );
            """)
    }

    static func current(for visitID: UUID? = nil, in db: Database) throws -> [UUID: SessionNote] {
        let condition = visitID == nil ? "" : "AND op.visit_id = ?"
        let arguments: StatementArguments = visitID.map { [$0] } ?? []
        let rows = try Row.fetchAll(db, sql: """
            SELECT id, visit_id, body FROM session_note_op AS op
            WHERE NOT EXISTS (SELECT 1 FROM session_note_op WHERE predecessor_id = op.id)
              AND NOT EXISTS (SELECT 1 FROM session_note_resolution_parent WHERE parent_id = op.id) \(condition)
            """, arguments: arguments)
        var notes: [UUID: SessionNote] = [:]
        for row in rows {
            let id: UUID = row["visit_id"]
            guard notes[id] == nil else { throw SessionNoteError.changed }
            notes[id] = SessionNote(revisionID: row["id"], text: row["body"])
        }
        return notes
    }

    static func save(_ text: String?, visitID: UUID, current: SessionNote?, expectedRevisionID: UUID?, in db: Database) throws {
        guard current?.text != text else { return }
        guard current?.revisionID == expectedRevisionID else { throw SessionNoteError.changed }
        let binding = try PracticeSessionNoteSyncOutbox.prepareLocalEdit(visitID: visitID, in: db)
        let id = UUID()
        try db.execute(sql: "INSERT INTO session_note_op VALUES (?, ?, ?, ?)",
                       arguments: [id, visitID, expectedRevisionID, text])
        try db.execute(sql: "INSERT INTO session_note_outbox VALUES (?)", arguments: [id])
        if let binding {
            let wire = PracticeSessionNoteSyncWire(visitID: visitID, predecessorID: expectedRevisionID, body: text)
            try PracticeSessionNoteSyncOutbox.enroll(wire, id: id, binding: binding, in: db)
        }
    }
}
