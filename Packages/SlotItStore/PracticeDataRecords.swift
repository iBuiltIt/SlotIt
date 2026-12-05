import Foundation
import GRDB
import SlotItDomain

enum PracticeDataRecords {
    static let migration = "client-profiles-and-practice-hours"

    static func migrate(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE client_profile_op (
                sequence INTEGER PRIMARY KEY,
                id TEXT NOT NULL UNIQUE,
                client_id TEXT NOT NULL REFERENCES client_revision(client_id),
                predecessor_id TEXT REFERENCES client_profile_op(id),
                name TEXT NOT NULL,
                active_from TEXT,
                inactive_from TEXT,
                details BLOB NOT NULL
            );
            CREATE INDEX client_profile_history ON client_profile_op(client_id, sequence);
            CREATE VIEW current_client AS
                SELECT profile.id AS revision_id, profile.client_id, profile.name,
                       profile.active_from, profile.inactive_from, profile.details
                FROM client_revision client JOIN client_profile_op profile
                ON profile.sequence = (
                    SELECT latest.sequence FROM client_profile_op latest
                    WHERE latest.client_id = client.client_id ORDER BY latest.sequence DESC LIMIT 1
                );
            CREATE TABLE practice_hours_op (
                sequence INTEGER PRIMARY KEY,
                id TEXT NOT NULL UNIQUE,
                weekday INTEGER NOT NULL CHECK (weekday BETWEEN 1 AND 7),
                predecessor_id TEXT REFERENCES practice_hours_op(id),
                windows BLOB NOT NULL
            );
            CREATE INDEX practice_hours_history ON practice_hours_op(weekday, sequence);
            CREATE TABLE practice_data_outbox (
                client_op_id TEXT UNIQUE REFERENCES client_profile_op(id),
                hours_op_id TEXT UNIQUE REFERENCES practice_hours_op(id),
                CHECK ((client_op_id IS NULL) != (hours_op_id IS NULL))
            );
            CREATE TABLE client_file_location (
                client_id TEXT NOT NULL REFERENCES client_revision(client_id),
                reference_id TEXT NOT NULL,
                url TEXT NOT NULL,
                PRIMARY KEY (client_id, reference_id)
            );
            """)
        try db.execute(sql: """
            INSERT INTO client_profile_op (id, client_id, name, details)
            SELECT id, client_id, name, ? FROM client_revision
            """, arguments: [try JSONEncoder().encode(ClientDetails())])
        try db.execute(sql: "INSERT INTO practice_data_outbox (client_op_id) SELECT id FROM client_profile_op")
    }

    static func profile(for clientID: UUID, in db: Database) throws -> ClientProfile {
        let row = try currentProfileRow(for: clientID, in: db)
        guard row["has_profile_conflict"] as Bool == false else { throw PracticeRevisionConflict.client(clientID) }
        return try profile(row)
    }

    static func profileForDisplay(for clientID: UUID, in db: Database) throws -> ClientProfile {
        try profile(currentProfileRow(for: clientID, in: db))
    }

    private static func currentProfileRow(for clientID: UUID, in db: Database) throws -> Row {
        guard let row = try Row.fetchOne(db, sql: "SELECT * FROM current_client WHERE client_id = ?", arguments: [clientID])
        else { throw ScheduleError.clientUnavailable }
        return row
    }

    static func profile(_ row: Row) throws -> ClientProfile {
        let details = try JSONDecoder().decode(ClientDetails.self, from: row["details"])
        return ClientProfile(client: client(row, details: details), details: details, revisionID: row["revision_id"])
    }

    static func client(_ row: Row) throws -> Client {
        try client(row, details: JSONDecoder().decode(ClientDetails.self, from: row["details"]))
    }

    private static func client(_ row: Row, details: ClientDetails) -> Client {
        Client(id: row["client_id"], name: row["name"], activeFrom: row["active_from"],
               inactiveFrom: row["inactive_from"], archivePeriods: details.archivePeriods ?? [], nickname: details.nickname,
               hasProfileConflict: row.hasColumn("has_profile_conflict") && row["has_profile_conflict"])
    }

    static func append(_ profile: ClientProfile, replacing predecessor: UUID? = nil, retaining rawDetails: Data? = nil,
                       ownerArchiveWitness: GroupOwnerArchiveWitness? = nil, observing authoredParent: UUID? = nil,
                       in db: Database) throws {
        var parents: Set<UUID> = []
        var primary: UUID?
        let details: Data
        if let predecessor {
            let clientID = profile.client.id
            parents = try authoredParent.map { [$0] } ?? RevisionStream.profile.headIDs(for: clientID, in: db)
            primary = parents.contains(predecessor) ? predecessor : parents.min { $0.uuidString < $1.uuidString }
            guard primary != nil,
                  let raw = try rawDetails ?? Data.fetchOne(db, sql: "SELECT details FROM current_client WHERE client_id = ?",
                                                            arguments: [clientID])
            else { throw ScheduleError.clientProfileChanged }
            var authored = profile.details
            let current = try profileForDisplay(for: clientID, in: db)
            if authoredParent == nil, current.details.archivePeriods == authored.archivePeriods,
               let rawEligibility = try Row.fetchOne(db, sql: "SELECT * FROM \(PracticeGroupOwnerEligibilitySync.rawProfiles) WHERE client_id = ?",
                                                     arguments: [clientID]) {
                authored.archivePeriods = try PracticeDataRecords.profile(rawEligibility).details.archivePeriods
            }
            details = try ProfileDetailsJSON.encode(authored, retainingRawFieldsFrom: raw, in: db)
        } else {
            details = try JSONEncoder().encode(profile.details)
        }
        try db.execute(sql: """
            INSERT INTO client_profile_op (id, client_id, predecessor_id, name, active_from, inactive_from, details, owner_archive_witness)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?)
            """, arguments: [profile.revisionID, profile.client.id, primary, profile.client.name, profile.details.activeFrom,
                              profile.details.inactiveFrom, details, try ownerArchiveWitness.map(JSONEncoder().encode)])
        if let primary { try RevisionStream.profile.attach(parents.subtracting([primary]), to: profile.revisionID, in: db) }
        try db.execute(sql: "INSERT INTO practice_data_outbox (client_op_id) VALUES (?)", arguments: [profile.revisionID])
        try PracticeProfileSyncOutbox.enroll(profile.revisionID, in: db)
    }

    static func assignUnassignedPricePlans(to defaultPlanID: @autoclosure () throws -> UUID?, in db: Database) throws {
        let rows = try Row.fetchAll(db, sql: """
            SELECT * FROM current_client WHERE NOT has_profile_conflict AND json_extract(CAST(details AS TEXT), '$.soloPricingPlanID') IS NULL
            """)
        guard !rows.isEmpty, let planID = try defaultPlanID() else { return }
        for row in rows {
            let current = try profile(row)
            var details = current.details
            details.soloPricingPlanID = planID
            let assigned = ClientProfile(client: current.client, details: details, revisionID: UUID())
            try append(assigned, replacing: current.revisionID, in: db)
        }
    }

    static func hours(in db: Database) throws -> PracticeHours {
        let history = try PracticeWeeklyScheduleSyncHistory(in: db, includesAvailability: false)
        var overrides: [Int: [Range<Int>]] = [:]
        for subject in history.subjects {
            guard case .practiceHours(let weekday) = subject else { continue }
            overrides[weekday] = history.windows(for: .practiceHours, of: subject)
        }
        return try PracticeHours(overrides: overrides)
    }

    static func appendHours(weekday: Int, windows: [Range<Int>], in db: Database) throws {
        let enrollment = try PracticeWeeklyScheduleSyncOutbox.prepareHours(weekday: weekday, windows: windows, in: db)
        let id = UUID()
        try db.execute(sql: """
            INSERT INTO practice_hours_op (id, weekday, windows, predecessor_id)
            VALUES (?, ?, ?, (SELECT id FROM practice_hours_op WHERE weekday = ? ORDER BY sequence DESC LIMIT 1))
            """, arguments: [id, weekday, try JSONEncoder().encode(windows), weekday])
        try db.execute(sql: "INSERT INTO practice_data_outbox (hours_op_id) VALUES (?)", arguments: [id])
        try enrollment?.enroll(id, in: db)
    }
}
