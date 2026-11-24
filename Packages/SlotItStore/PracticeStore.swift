import Foundation
import GRDB
import SlotItDomain

public final class PracticeStore {
    private let db: DatabaseQueue
    public let timeZone: TimeZone

    public init(url: URL, initialTimeZone: TimeZone = .current) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        db = try DatabaseQueue(path: url.path)
        try db.inDatabase { try $0.execute(sql: "PRAGMA journal_mode = WAL") }

        var migrator = DatabaseMigrator()
        migrator.registerMigration("first-calendar") { db in
            try db.execute(sql: """
                CREATE TABLE practice (id INTEGER PRIMARY KEY CHECK (id = 1), time_zone TEXT NOT NULL);
                CREATE TABLE client_revision (
                    id TEXT PRIMARY KEY NOT NULL,
                    client_id TEXT NOT NULL UNIQUE,
                    name TEXT NOT NULL
                );
                CREATE TABLE appointment_op (
                    id TEXT PRIMARY KEY NOT NULL,
                    appointment_id TEXT NOT NULL,
                    client_id TEXT NOT NULL REFERENCES client_revision(client_id),
                    predecessor_id TEXT UNIQUE REFERENCES appointment_op(id),
                    civil_date TEXT NOT NULL,
                    minute_of_day INTEGER NOT NULL,
                    time_zone TEXT NOT NULL,
                    duration INTEGER NOT NULL,
                    created_at REAL NOT NULL
                );
                CREATE INDEX appointment_history ON appointment_op(appointment_id);
                """)
        }
        migrator.registerMigration("standing-appointments") { db in
            try db.execute(sql: """
                CREATE TABLE standing_slot (
                    id TEXT PRIMARY KEY NOT NULL,
                    client_id TEXT NOT NULL REFERENCES client_revision(client_id),
                    first_date TEXT NOT NULL,
                    minute_of_day INTEGER NOT NULL,
                    duration INTEGER NOT NULL
                );
                ALTER TABLE appointment_op ADD COLUMN standing_id TEXT REFERENCES standing_slot(id);
                ALTER TABLE appointment_op ADD COLUMN occurrence_date TEXT;
                CREATE UNIQUE INDEX standing_occurrence ON appointment_op(standing_id, occurrence_date);
                """)
        }
        try migrator.migrate(db)
        let zoneID = try db.write { db in
            try db.execute(
                sql: "INSERT INTO practice VALUES (1, ?) ON CONFLICT(id) DO NOTHING",
                arguments: [initialTimeZone.identifier]
            )
            return try String.fetchOne(db, sql: "SELECT time_zone FROM practice WHERE id = 1")
        }
        guard let zoneID, let zone = TimeZone(identifier: zoneID) else { throw ScheduleError.invalidTime }
        timeZone = zone
    }

    @discardableResult
    public func addClient(name: String) throws -> Client {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw ScheduleError.missingClientName }
        let client = Client(id: UUID(), name: name)
        try db.write { db in
            try db.execute(sql: "INSERT INTO client_revision (id, client_id, name) VALUES (?, ?, ?)",
                           arguments: [UUID(), client.id, name])
        }
        return client
    }

    public func clients() throws -> [Client] {
        try db.read { db in
            try Row.fetchAll(db, sql: "SELECT client_id, name FROM client_revision").map(Self.client)
                .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        }
    }

    public func appointments() throws -> [Appointment] {
        try db.read { try Self.currentBookings($0).map(\.appointment) }
    }

    @discardableResult
    public func addStandingSlot(clientID: UUID, startingAt time: AppointmentTime) throws -> StandingSlot {
        guard time.zone == timeZone else { throw ScheduleError.invalidTime }
        return try db.write { db in
            let client = try Self.client(withID: clientID, in: db)
            let slot = StandingSlot(id: UUID(), client: client, firstTime: time)
            try db.execute(
                sql: "INSERT INTO standing_slot VALUES (?, ?, ?, ?, ?)",
                arguments: [slot.id, clientID, time.civilDate, time.minuteOfDay, time.duration]
            )
            return slot
        }
    }

    public func standingSlots() throws -> [StandingSlot] {
        try db.read { db in
            try Row.fetchAll(db, sql: """
                SELECT slot.*, client.name FROM standing_slot slot
                JOIN client_revision client ON client.client_id = slot.client_id
                """).map(standingSlot)
        }
    }

    @discardableResult
    public func bookStandingVisit(slotID: UUID, on day: Date) throws -> Appointment {
        try db.write { db in
            guard let row = try Row.fetchOne(db, sql: """
                SELECT slot.*, client.name FROM standing_slot slot
                JOIN client_revision client ON client.client_id = slot.client_id
                WHERE slot.id = ?
                """, arguments: [slotID]),
                  let visit = try standingSlot(row).visit(on: day)
            else { throw ScheduleError.standingVisitUnavailable }
            guard let time = visit.time else { throw ScheduleError.invalidTime }
            if let existing = try Self.currentBookings(db).first(where: { $0.appointment.id == visit.id }) {
                return existing.appointment
            }
            let appointment = Appointment(id: visit.id, client: visit.slot.client, time: time)
            try save(appointment, after: nil, occurrence: visit, in: db)
            return appointment
        }
    }

    @discardableResult
    public func book(clientID: UUID, at time: AppointmentTime) throws -> Appointment {
        try db.write { db in
            let client = try Self.client(withID: clientID, in: db)
            let appointment = Appointment(id: UUID(), client: client, time: time)
            try save(appointment, after: nil, in: db)
            return appointment
        }
    }

    @discardableResult
    public func move(appointmentID: UUID, to time: AppointmentTime) throws -> Appointment {
        try db.write { db in
            guard let current = try Self.currentBookings(db).first(where: { $0.appointment.id == appointmentID })
            else { throw ScheduleError.appointmentUnavailable }
            let appointment = Appointment(id: appointmentID, client: current.appointment.client, time: time)
            if current.appointment != appointment {
                try save(appointment, after: current.opID, in: db)
            }
            return appointment
        }
    }

    private func save(_ appointment: Appointment, after predecessor: UUID?,
                      occurrence: StandingVisit? = nil, in db: Database) throws {
        let time = appointment.time
        guard time.zone == timeZone else { throw ScheduleError.invalidTime }
        let conflict = try Self.currentBookings(db).map(\.appointment).first {
            $0.id != appointment.id && $0.time.overlaps(time)
        }
        if let conflict { throw ScheduleError.overlap(client: conflict.client.name) }
        try db.execute(
            sql: """
                INSERT INTO appointment_op (id, appointment_id, client_id, predecessor_id, civil_date,
                                            minute_of_day, time_zone, duration, created_at, standing_id,
                                            occurrence_date)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """,
            arguments: [UUID(), appointment.id, appointment.client.id, predecessor,
                        time.civilDate, time.minuteOfDay, time.zone.identifier, time.duration,
                        Date().timeIntervalSince1970, occurrence?.slot.id, occurrence?.civilDate]
        )
    }

    private func standingSlot(_ row: Row) throws -> StandingSlot {
        let time = try AppointmentTime(civilDate: row["first_date"], minuteOfDay: row["minute_of_day"],
                                       zone: timeZone, duration: row["duration"])
        return StandingSlot(id: row["id"], client: Self.client(row), firstTime: time)
    }

    private static func client(withID id: UUID, in db: Database) throws -> Client {
        guard let row = try Row.fetchOne(db, sql: "SELECT client_id, name FROM client_revision WHERE client_id = ?",
                                         arguments: [id])
        else { throw ScheduleError.clientUnavailable }
        return client(row)
    }

    private static func client(_ row: Row) -> Client {
        Client(id: row["client_id"], name: row["name"])
    }

    private static func currentBookings(_ db: Database) throws -> [(opID: UUID, appointment: Appointment)] {
        try Row.fetchAll(db, sql: """
            SELECT op.*, client.name FROM appointment_op op
            JOIN client_revision client ON client.client_id = op.client_id
            WHERE NOT EXISTS (SELECT 1 FROM appointment_op next WHERE next.predecessor_id = op.id)
            """).map { row in
            guard let zone = TimeZone(identifier: row["time_zone"]) else { throw ScheduleError.invalidTime }
            let time = try AppointmentTime(civilDate: row["civil_date"], minuteOfDay: row["minute_of_day"],
                                           zone: zone, duration: row["duration"])
            return (row["id"], Appointment(id: row["appointment_id"], client: client(row), time: time))
        }
        .sorted { $0.appointment.time.start < $1.appointment.time.start }
    }
}
