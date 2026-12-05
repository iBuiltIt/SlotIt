import Foundation
import GRDB
import SlotItDomain

enum BookingRecords {
    static let migration = "booking-lifecycle"

    static func migrate(_ db: Database) throws {
        try db.execute(sql: """
            DROP INDEX standing_occurrence;
            CREATE INDEX standing_occurrence ON appointment_op(standing_id, occurrence_date);
            ALTER TABLE appointment_op ADD COLUMN kind TEXT NOT NULL DEFAULT 'create';
            ALTER TABLE appointment_op ADD COLUMN reason TEXT;
            ALTER TABLE appointment_op ADD COLUMN chosen_operation_id TEXT;
            UPDATE appointment_op SET kind = 'move' WHERE predecessor_id IS NOT NULL;
            CREATE TABLE appointment_parent (
                child_id TEXT NOT NULL REFERENCES appointment_op(id),
                parent_id TEXT NOT NULL,
                PRIMARY KEY (child_id, parent_id)
            );
            INSERT INTO appointment_parent SELECT id, predecessor_id FROM appointment_op WHERE predecessor_id IS NOT NULL;
            UPDATE appointment_op
            SET standing_id = (
                SELECT root.standing_id FROM appointment_op root
                WHERE root.appointment_id = appointment_op.appointment_id AND root.predecessor_id IS NULL
            ),
            occurrence_date = (
                SELECT root.occurrence_date FROM appointment_op root
                WHERE root.appointment_id = appointment_op.appointment_id AND root.predecessor_id IS NULL
            )
            WHERE predecessor_id IS NOT NULL;
            """)
    }

    static func operations(in db: Database, appointmentID: UUID? = nil, groupOnly: Bool = false) throws
        -> [BookingOperation] {
        let links = try Row.fetchAll(db, sql: """
            SELECT child_id, parent_id FROM appointment_parent JOIN appointment_op ON id = child_id
            WHERE (? IS NULL OR appointment_id = ?) AND (NOT ? OR group_roster IS NOT NULL)
            """, arguments: [appointmentID, appointmentID, groupOnly])
        var predecessors: [UUID: Set<UUID>] = [:]
        for row in links {
            predecessors[row["child_id"], default: []].insert(row["parent_id"])
        }
        return try Row.fetchAll(db, sql: """
            SELECT appointment_op.*, context.outcome_heads AS observed_outcome_heads, context.shared_clear FROM appointment_op
            LEFT JOIN \(AttendanceMoveRecords.contextTable) context ON context.booking_op_id = appointment_op.id
            WHERE (? IS NULL OR appointment_id = ?) AND (NOT ? OR group_roster IS NOT NULL)
            ORDER BY created_at, id
            """, arguments: [appointmentID, appointmentID, groupOnly]).map { row in
            guard let zone = TimeZone(identifier: row["time_zone"]),
                  let kind = BookingOperation.Kind(rawValue: row["kind"])
            else { throw BookingError.invalidOperation }
            let id: UUID = row["id"]
            let rosterData: Data? = row["group_roster"]
            let outcomeHeads: Data? = row["observed_outcome_heads"]
            let sharedClear: Bool? = row["shared_clear"]
            return BookingOperation(
                id: id, appointmentID: row["appointment_id"], clientID: row["client_id"], kind: kind,
                time: try AppointmentTime(civilDate: row["civil_date"], minuteOfDay: row["minute_of_day"],
                                          zone: zone, duration: row["duration"]),
                predecessors: predecessors[id, default: []], standingSlotID: row["standing_id"],
                occurrenceDate: row["occurrence_date"], reason: row["reason"],
                chosenOperationID: row["chosen_operation_id"],
                recordedAt: Date(timeIntervalSince1970: row["created_at"]),
                group: try rosterData.map { try JSONDecoder().decode(GroupRoster.self, from: $0) },
                observedOutcomeHeads: try outcomeHeads.map(AttendanceMoveRecords.decode), observesSharedAttendanceClear: sharedClear == true
            )
        }
    }

    static func append(_ operation: BookingOperation, pendingUpload: Bool, in db: Database) throws {
        let time = operation.time
        let rosterData = try operation.group.map { try JSONEncoder().encode($0) }
        try db.execute(sql: """
            INSERT INTO appointment_op (id, appointment_id, client_id, civil_date, minute_of_day,
                                        time_zone, duration, created_at, standing_id, occurrence_date, kind, reason,
                                        chosen_operation_id, group_roster)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """, arguments: [
                operation.id, operation.appointmentID, operation.clientID, time.civilDate, time.minuteOfDay,
                time.zone.identifier, time.duration, operation.recordedAt.timeIntervalSince1970,
                operation.standingSlotID, operation.occurrenceDate, operation.kind.rawValue, operation.reason, operation.chosenOperationID, rosterData
            ])
        for parent in operation.predecessors {
            try db.execute(sql: "INSERT INTO appointment_parent VALUES (?, ?)", arguments: [operation.id, parent])
        }
        if let heads = operation.observedOutcomeHeads {
            guard operation.kind.supportsAttendanceWitness(sharedClear: operation.observesSharedAttendanceClear),
                  (operation.group == nil && !operation.observesSharedAttendanceClear) || !heads.isEmpty,
                  (operation.standingSlotID == nil) == (operation.occurrenceDate == nil)
            else { throw BookingError.invalidOperation }
            try db.execute(sql: "INSERT INTO \(AttendanceMoveRecords.contextTable) (booking_op_id, outcome_heads, shared_clear) VALUES (?, ?, ?)",
                           arguments: [operation.id, try AttendanceMoveRecords.encode(heads), operation.observesSharedAttendanceClear])
        } else if operation.observesSharedAttendanceClear {
            throw BookingError.invalidOperation
        }
        if pendingUpload {
            try db.execute(sql: "INSERT INTO appointment_outbox (op_id) VALUES (?)", arguments: [operation.id])
        }
    }
}
