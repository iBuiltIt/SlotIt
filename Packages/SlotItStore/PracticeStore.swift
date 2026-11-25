import Foundation
import GRDB
import SlotItDomain

public final class PracticeStore {
    private let db: DatabaseQueue
    private let now: () -> Date
    public let timeZone: TimeZone

    public init(url: URL, initialTimeZone: TimeZone = .current, now: @escaping () -> Date = Date.init) throws {
        self.now = now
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
        migrator.registerMigration("appointment-outbox") { db in
            try db.execute(sql: """
                CREATE TABLE appointment_outbox (
                    op_id TEXT PRIMARY KEY NOT NULL REFERENCES appointment_op(id)
                );
                INSERT INTO appointment_outbox SELECT id FROM appointment_op;
                """)
        }
        migrator.registerMigration("client-schedule-records", migrate: ClientScheduleRecords.migrate)
        migrator.registerMigration("trainer-block-records", migrate: TrainerBlockRecords.migrate)
        migrator.registerMigration(PracticeDataRecords.migration, migrate: PracticeDataRecords.migrate)
        let needsBackup = try db.read { db in
            try db.tableExists("practice") && !migrator.appliedIdentifiers(db).contains(PracticeDataRecords.migration)
        }
        if needsBackup { try Self.backUpBeforeMigration(db, at: url) }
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
        try addClientProfile(name: name).client
    }

    @discardableResult
    public func addClientProfile(name: String, details: ClientDetails = ClientDetails()) throws -> ClientProfile {
        let profile = try makeProfile(clientID: UUID(), name: name, details: details)
        try db.write { db in
            try db.execute(sql: "INSERT INTO client_revision (id, client_id, name) VALUES (?, ?, ?)",
                           arguments: [profile.revisionID, profile.client.id, profile.client.name])
            try PracticeDataRecords.append(profile, in: db)
        }
        return profile
    }

    public func clientProfile(id: UUID) throws -> ClientProfile {
        try db.read { try PracticeDataRecords.profile(for: id, in: $0) }
    }

    @discardableResult
    public func updateClientProfile(clientID: UUID, expectedRevisionID: UUID, name: String,
                                    details: ClientDetails) throws -> ClientProfile {
        let profile = try makeProfile(clientID: clientID, name: name, details: details)
        return try db.write { db in
            let current = try PracticeDataRecords.profile(for: clientID, in: db)
            if current.client == profile.client, current.details == profile.details { return current }
            guard current.revisionID == expectedRevisionID else { throw ScheduleError.clientProfileChanged }
            try PracticeDataRecords.append(profile, replacing: current.revisionID, in: db)
            let retainedFiles = Set(details.references.filter { $0.target == .desktopFile }.map(\.id))
            for reference in current.details.references where reference.target == .desktopFile && !retainedFiles.contains(reference.id) {
                try db.execute(sql: "DELETE FROM client_file_location WHERE client_id = ? AND reference_id = ?",
                               arguments: [clientID, reference.id])
            }
            return profile
        }
    }

    public func clientFileLocation(clientID: UUID, referenceID: UUID) throws -> URL? {
        try db.read { db in
            let url = try String.fetchOne(db, sql: "SELECT url FROM client_file_location WHERE client_id = ? AND reference_id = ?",
                                          arguments: [clientID, referenceID])
            return url.flatMap { URL(string: $0) }
        }
    }

    public func setClientFileLocation(_ url: URL?, clientID: UUID, referenceID: UUID) throws {
        guard url.map({ $0.isFileURL && $0.path.hasPrefix("/") }) ?? true else { throw ScheduleError.invalidReference }
        try db.write { db in
            let profile = try PracticeDataRecords.profile(for: clientID, in: db)
            guard profile.details.references.contains(where: { $0.id == referenceID && $0.target == .desktopFile })
            else { throw ScheduleError.invalidReference }
            if let url {
                try db.execute(sql: """
                    INSERT INTO client_file_location (client_id, reference_id, url) VALUES (?, ?, ?)
                    ON CONFLICT (client_id, reference_id) DO UPDATE SET url = excluded.url
                    """, arguments: [clientID, referenceID, url.absoluteString])
            } else {
                try db.execute(sql: "DELETE FROM client_file_location WHERE client_id = ? AND reference_id = ?",
                               arguments: [clientID, referenceID])
            }
        }
    }

    private func makeProfile(clientID: UUID, name: String, details: ClientDetails) throws -> ClientProfile {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw ScheduleError.missingClientName }
        try details.validate(in: timeZone)
        let client = Client(id: clientID, name: name, activeFrom: details.activeFrom, inactiveFrom: details.inactiveFrom)
        return ClientProfile(client: client, details: details, revisionID: UUID())
    }

    public func practiceHours() throws -> PracticeHours {
        try db.read { try PracticeDataRecords.hours(in: $0) }
    }

    public func setPracticeHours(weekday: Int, windows: [Range<Int>]) throws {
        let windows = try PracticeHours(overrides: [weekday: windows]).windows(on: weekday)
        try db.write { db in
            let current = try PracticeDataRecords.hours(in: db)
            guard current.windows(on: weekday) != windows else { return }
            try PracticeDataRecords.appendHours(weekday: weekday, windows: windows, in: db)
        }
    }

    public func clients() throws -> [Client] {
        try db.read { db in
            try Row.fetchAll(db, sql: "SELECT * FROM current_client").map(PracticeDataRecords.client)
                .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        }
    }

    public func appointments(for clientID: UUID? = nil) throws -> [Appointment] {
        try db.read { try Self.currentBookings($0, for: clientID).map(\.appointment) }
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

    public func standingSlots(for clientID: UUID? = nil) throws -> [StandingSlot] {
        try db.read { try standingSlots(in: $0, for: clientID) }
    }

    @discardableResult
    public func saveClientAbsence(clientID: UUID, firstDate: String, lastDate: String,
                                  id: UUID = UUID()) throws -> ClientAbsenceRecord {
        let absence = try ClientAbsenceRecord(
            id: id, clientID: clientID, firstDate: firstDate, lastDate: lastDate, zone: timeZone
        )
        try appendAbsence(absence, change: .addAbsence(firstDate: firstDate, lastDate: lastDate))
        return absence
    }

    @discardableResult
    public func saveClientAbsence(clientID: UUID, civilDate: String, localMinutes: Range<Int>,
                                  id: UUID = UUID()) throws -> ClientAbsenceRecord {
        let absence = try ClientAbsenceRecord(
            id: id, clientID: clientID, civilDate: civilDate, localMinutes: localMinutes, zone: timeZone
        )
        try appendAbsence(absence, change: .addPartialDayAbsence(civilDate: civilDate, localMinutes: localMinutes))
        return absence
    }

    private func appendAbsence(_ absence: ClientAbsenceRecord, change: ClientScheduleRecords.Change) throws {
        try db.write { db in
            let clientID = absence.absence.clientID
            _ = try Self.client(withID: clientID, in: db)
            try ClientScheduleRecords.append(change, clientID: clientID, id: absence.id, in: db)
        }
    }

    public func withdrawClientAbsence(id: UUID) throws {
        try db.write { db in
            let records = try ClientScheduleRecords(in: db, zone: timeZone)
            guard let record = records.absences[id] else { return }
            try ClientScheduleRecords.append(.withdrawAbsence(id), clientID: record.absence.clientID, in: db)
        }
    }

    public func clientAbsences(for clientID: UUID) throws -> [ClientAbsenceRecord] {
        try db.read { db in
            let records = try ClientScheduleRecords(in: db, zone: timeZone)
            return records.absences.values.filter { $0.absence.clientID == clientID }.sorted {
                let lhs = $0.absence.interval
                let rhs = $1.absence.interval
                return (lhs.lowerBound, lhs.upperBound, $0.id.uuidString) < (rhs.lowerBound, rhs.upperBound, $1.id.uuidString)
            }
        }
    }

    public func setWeeklyAvailability(_ availability: WeeklyAvailability, for clientID: UUID) throws {
        try db.write { db in
            _ = try Self.client(withID: clientID, in: db)
            let records = try ClientScheduleRecords(in: db, zone: timeZone)
            guard records.availability[clientID]?[availability.weekday] != availability else { return }
            let change = ClientScheduleRecords.Change.setAvailability(
                weekday: availability.weekday, window: availability.window, preference: availability.preference
            )
            try ClientScheduleRecords.append(change, clientID: clientID, in: db)
        }
    }

    public func weeklyAvailability(for clientID: UUID) throws -> [WeeklyAvailability] {
        try db.read { db in
            let records = try ClientScheduleRecords(in: db, zone: timeZone)
            return records.availability[clientID]?.values.sorted { $0.weekday < $1.weekday } ?? []
        }
    }

    public func appointmentsNeedingAbsenceReview() throws -> [Appointment] {
        let asOf = now()
        return try db.read { db in
            let records = try ClientScheduleRecords(in: db, zone: timeZone)
            return try Self.currentBookings(db).map(\.appointment).filter { appointment in
                appointment.time.end > asOf && records.absences.values.contains {
                    $0.absence.overlaps(clientID: appointment.client.id, time: appointment.time)
                }
            }
        }
    }

    @discardableResult
    public func saveTrainerBlock(civilDate: String, localMinutes: Range<Int>, id: UUID = UUID()) throws -> TrainerBlock {
        let block = try TrainerBlock(id: id, civilDate: civilDate, localMinutes: localMinutes, zone: timeZone)
        try db.write { try TrainerBlockRecords.add(block, in: $0) }
        return block
    }

    public func withdrawTrainerBlock(id: UUID) throws {
        try db.write { try TrainerBlockRecords.withdraw(id: id, in: $0) }
    }

    public func trainerBlocks() throws -> [TrainerBlock] {
        try db.read { try TrainerBlockRecords.active(in: $0, zone: timeZone) }
    }

    public func appointmentsNeedingTrainerBlockReview() throws -> [Appointment] {
        let asOf = now()
        return try db.read { db in
            let blocks = try TrainerBlockRecords.active(in: db, zone: timeZone)
            return try Self.currentBookings(db).map(\.appointment).filter { appointment in
                appointment.time.end > asOf && blocks.contains { $0.overlaps(appointment.time) }
            }
        }
    }

    public func appointmentsNeedingPracticeHoursReview() throws -> [Appointment] {
        let asOf = now()
        return try db.read { db in
            let hours = try PracticeDataRecords.hours(in: db)
            return try Self.currentBookings(db).map(\.appointment).filter {
                $0.time.end > asOf && !hours.allows($0.time)
            }
        }
    }

    public func appointmentsNeedingClientActivityReview() throws -> [Appointment] {
        let asOf = now()
        return try db.read { db in
            try Self.currentBookings(db).map(\.appointment).filter {
                $0.time.end > asOf && !$0.client.isActive(on: $0.time.civilDate)
            }
        }
    }

    public func projectedStandingVisits(on day: Date, during absence: ClientAbsence? = nil) throws -> [StandingVisit] {
        try readStandingSchedule { schedule, absences in
            schedule.visits(on: day, during: absences + (absence.map { [$0] } ?? []))
        }
    }

    public func standingVisitsNeedingNewTime(on day: Date) throws -> [StandingVisit] {
        try readStandingSchedule { schedule, absences in
            schedule.visitsNeedingNewTime(on: day, during: absences)
        }
    }

    private func readStandingSchedule<T>(_ read: (StandingSchedule, [ClientAbsence]) -> T) throws -> T {
        try db.read { db in
            let schedule = StandingSchedule(
                slots: try standingSlots(in: db), bookings: try Self.currentBookings(db).map(\.appointment),
                trainerBlocks: try TrainerBlockRecords.active(in: db, zone: timeZone),
                practiceHours: try PracticeDataRecords.hours(in: db)
            )
            let records = try ClientScheduleRecords(in: db, zone: timeZone)
            return read(schedule, records.absences.values.map(\.absence))
        }
    }

    public func previewVacancyMoves(on days: [Date], for request: VacancyRequest) throws -> [VacancySuggestion] {
        try previewVacancyMoves(on: days) { _, _ in
            { schedule, day, now in schedule.vacancySuggestion(on: day, for: request, asOf: now) }
        }
    }

    public func previewVacancyMoves(on days: [Date], movingSlotID: UUID) throws -> [VacancySuggestion] {
        try previewVacancyMoves(on: days) { db, slots in
            try savedVacancyRules(movingSlotID: movingSlotID, slots: slots, in: db)
        }
    }

    private typealias VacancyRules = (StandingSchedule, Date, Date) -> VacancySuggestion?

    private func previewVacancyMoves(on days: [Date],
                                     rules: (Database, [StandingSlot]) throws -> VacancyRules) throws -> [VacancySuggestion] {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let distinctDays = Set(days.map { calendar.startOfDay(for: $0) }).sorted()
        let asOf = now()
        return try db.read { db in
            let slots = try standingSlots(in: db)
            let suggest = try rules(db, slots)
            let schedule = StandingSchedule(
                slots: slots, bookings: try Self.currentBookings(db).map(\.appointment),
                trainerBlocks: try TrainerBlockRecords.active(in: db, zone: timeZone),
                practiceHours: try PracticeDataRecords.hours(in: db)
            )
            return distinctDays.compactMap { suggest(schedule, $0, asOf) }
        }
    }

    public func acceptVacancyMoves(_ selected: [VacancySuggestion], for request: VacancyRequest) throws -> [Appointment] {
        try acceptVacancyMoves(selected, movingSlotID: request.movingSlotID) { _, _ in
            { schedule, day, now in schedule.vacancySuggestion(on: day, for: request, asOf: now) }
        }
    }

    public func acceptVacancyMoves(_ selected: [VacancySuggestion], movingSlotID: UUID) throws -> [Appointment] {
        try acceptVacancyMoves(selected, movingSlotID: movingSlotID) { db, slots in
            try savedVacancyRules(movingSlotID: movingSlotID, slots: slots, in: db)
        }
    }

    private func acceptVacancyMoves(_ selected: [VacancySuggestion], movingSlotID: UUID,
                                    rules: (Database, [StandingSlot]) throws -> VacancyRules) throws -> [Appointment] {
        guard !selected.isEmpty else { return [] }
        return try db.write { db in
            let asOf = now()
            let slots = try standingSlots(in: db)
            let suggest = try rules(db, slots)
            let blocks = try TrainerBlockRecords.active(in: db, zone: timeZone)
            let hours = try PracticeDataRecords.hours(in: db)
            var bookings = try Self.currentBookings(db).map(\.appointment)
            return try selected.map { suggestion in
                let visit = suggestion.original
                guard visit.slot.id == movingSlotID else { throw VacancyError.suggestionUnavailable }
                if let booked = bookings.first(where: { $0.id == visit.id && $0.time == suggestion.destination }) {
                    return booked
                }
                let schedule = StandingSchedule(slots: slots, bookings: bookings, trainerBlocks: blocks, practiceHours: hours)
                guard let refreshed = suggest(schedule, suggestion.destination.start, asOf),
                      refreshed.original.id == visit.id, refreshed.original.time == visit.time,
                      refreshed.vacantVisit.id == suggestion.vacantVisit.id,
                      refreshed.destination == suggestion.destination
                else { throw VacancyError.suggestionUnavailable }
                let appointment = Appointment(id: visit.id, client: refreshed.original.slot.client, time: refreshed.destination)
                try save(appointment, after: nil, occurrence: refreshed.original, in: db)
                bookings.append(appointment)
                return appointment
            }
        }
    }

    private func savedVacancyRules(movingSlotID: UUID, slots: [StandingSlot], in db: Database) throws -> VacancyRules {
        let records = try ClientScheduleRecords(in: db, zone: timeZone)
        let clientID = slots.first { $0.id == movingSlotID }?.client.id
        let availability = clientID.flatMap { records.availability[$0] } ?? [:]
        let absences = records.absences.values.map(\.absence)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return { schedule, day, now in
            guard let weekly = availability[calendar.component(.weekday, from: day)] else { return nil }
            return schedule.vacancySuggestion(on: day, movingSlotID: movingSlotID, absences: absences,
                                              availability: weekly.window, preference: weekly.preference, asOf: now)
        }
    }

    @discardableResult
    public func bookStandingVisit(slotID: UUID, on day: Date) throws -> Appointment {
        try db.write { db in
            guard let row = try Row.fetchOne(db, sql: """
                SELECT slot.*, client.name, client.active_from, client.inactive_from FROM standing_slot slot
                JOIN current_client client ON client.client_id = slot.client_id
                WHERE slot.id = ?
                """, arguments: [slotID]),
                  let visit = try standingSlot(row).visit(on: day)
            else { throw ScheduleError.standingVisitUnavailable }
            guard let time = visit.time else { throw ScheduleError.invalidTime }
            if let existing = try Self.currentBookings(db).first(where: { $0.appointment.id == visit.id }) {
                return existing.appointment
            }
            let records = try ClientScheduleRecords(in: db, zone: timeZone)
            guard !records.absences.values.contains(where: { $0.absence.overlaps(clientID: visit.slot.client.id, time: time) })
            else { throw ScheduleError.standingVisitUnavailable }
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
        guard appointment.client.isActive(on: time.civilDate) else { throw ScheduleError.clientInactive }
        let blocks = try TrainerBlockRecords.active(in: db, zone: timeZone)
        guard !blocks.contains(where: { $0.overlaps(time) }) else { throw ScheduleError.trainerBlocked }
        guard try PracticeDataRecords.hours(in: db).allows(time) else { throw ScheduleError.outsidePracticeHours }
        let conflict = try Self.currentBookings(db).map(\.appointment).first {
            $0.id != appointment.id && $0.time.overlaps(time)
        }
        if let conflict { throw ScheduleError.overlap(client: conflict.client.name) }
        let opID = UUID()
        try db.execute(
            sql: """
                INSERT INTO appointment_op (id, appointment_id, client_id, predecessor_id, civil_date,
                                            minute_of_day, time_zone, duration, created_at, standing_id,
                                            occurrence_date)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """,
            arguments: [opID, appointment.id, appointment.client.id, predecessor,
                        time.civilDate, time.minuteOfDay, time.zone.identifier, time.duration,
                        now().timeIntervalSince1970, occurrence?.slot.id, occurrence?.civilDate]
        )
        try db.execute(sql: "INSERT INTO appointment_outbox (op_id) VALUES (?)", arguments: [opID])
    }

    private func standingSlots(in db: Database, for clientID: UUID? = nil) throws -> [StandingSlot] {
        try Row.fetchAll(db, sql: """
            SELECT slot.*, client.name, client.active_from, client.inactive_from FROM standing_slot slot
            JOIN current_client client ON client.client_id = slot.client_id
            WHERE (? IS NULL OR slot.client_id = ?)
            """, arguments: [clientID, clientID]).map(standingSlot)
    }

    private func standingSlot(_ row: Row) throws -> StandingSlot {
        let time = try AppointmentTime(civilDate: row["first_date"], minuteOfDay: row["minute_of_day"],
                                       zone: timeZone, duration: row["duration"])
        return StandingSlot(id: row["id"], client: PracticeDataRecords.client(row), firstTime: time)
    }

    private static func client(withID id: UUID, in db: Database) throws -> Client {
        guard let row = try Row.fetchOne(db, sql: "SELECT * FROM current_client WHERE client_id = ?",
                                         arguments: [id])
        else { throw ScheduleError.clientUnavailable }
        return PracticeDataRecords.client(row)
    }

    private static func currentBookings(_ db: Database, for clientID: UUID? = nil) throws -> [(opID: UUID, appointment: Appointment)] {
        try Row.fetchAll(db, sql: """
            SELECT op.*, client.name, client.active_from, client.inactive_from FROM appointment_op op
            JOIN current_client client ON client.client_id = op.client_id
            WHERE NOT EXISTS (SELECT 1 FROM appointment_op next WHERE next.predecessor_id = op.id)
            AND (? IS NULL OR op.client_id = ?)
            """, arguments: [clientID, clientID]).map { row in
            guard let zone = TimeZone(identifier: row["time_zone"]) else { throw ScheduleError.invalidTime }
            let time = try AppointmentTime(civilDate: row["civil_date"], minuteOfDay: row["minute_of_day"],
                                           zone: zone, duration: row["duration"])
            return (row["id"], Appointment(id: row["appointment_id"], client: PracticeDataRecords.client(row), time: time))
        }
        .sorted { $0.appointment.time.start < $1.appointment.time.start }
    }

    private static func backUpBeforeMigration(_ source: DatabaseQueue, at url: URL) throws {
        let backup = url.deletingLastPathComponent().appendingPathComponent(
            "\(url.lastPathComponent).before-client-profiles-and-hours.\(UUID().uuidString).sqlite"
        )
        let files = FileManager.default
        guard files.createFile(atPath: backup.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        do {
            let destination = try DatabaseQueue(path: backup.path)
            try source.backup(to: destination)
            // Finish with a self-contained backup that can be opened read-only.
            try destination.inDatabase { try $0.execute(sql: "PRAGMA journal_mode = DELETE") }
        } catch {
            try? files.removeItem(at: backup)
            throw error
        }
    }
}
