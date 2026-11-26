import Foundation
import GRDB
import SlotItDomain

enum GroupRecords {
    static let migration = "client-groups"
    static let membershipMigration = "client-group-membership-history"

    static func migrateMembership(_ db: Database) throws {
        try db.execute(sql: """
            ALTER TABLE client_group_member ADD COLUMN added_revision_id TEXT REFERENCES client_group_revision(id);
            UPDATE client_group_member SET added_revision_id = (
                SELECT id FROM client_group_revision revision
                WHERE revision.group_id = client_group_member.group_id AND revision.predecessor_id IS NULL
            );
            """)
    }

    static func migrate(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE client_group (id TEXT PRIMARY KEY NOT NULL);
            CREATE TABLE client_group_member (
                client_id TEXT PRIMARY KEY NOT NULL REFERENCES client_revision(client_id),
                group_id TEXT NOT NULL REFERENCES client_group(id),
                position INTEGER NOT NULL,
                UNIQUE(group_id, position)
            );
            CREATE TABLE client_group_revision (
                id TEXT PRIMARY KEY NOT NULL,
                group_id TEXT NOT NULL REFERENCES client_group(id),
                predecessor_id TEXT UNIQUE REFERENCES client_group_revision(id),
                defaults BLOB NOT NULL
            );
            CREATE UNIQUE INDEX client_group_initial_revision
                ON client_group_revision(group_id) WHERE predecessor_id IS NULL;
            ALTER TABLE standing_slot ADD COLUMN group_id TEXT REFERENCES client_group(id);
            ALTER TABLE appointment_op ADD COLUMN group_roster BLOB;
            CREATE TABLE client_group_outbox (
                revision_id TEXT UNIQUE REFERENCES client_group_revision(id),
                standing_id TEXT UNIQUE REFERENCES standing_slot(id),
                CHECK ((revision_id IS NULL) <> (standing_id IS NULL))
            );
            """)
    }

    static func groups(in db: Database) throws -> [ClientGroup] {
        let members = try Row.fetchAll(db, sql: """
            SELECT membership.group_id, current_client.* FROM client_group_member membership
            JOIN current_client ON current_client.client_id = membership.client_id
            ORDER BY membership.position
            """)
        var byGroup: [UUID: [Client]] = [:]
        for row in members { byGroup[row["group_id"], default: []].append(try PracticeDataRecords.client(row)) }
        return try Row.fetchAll(db, sql: """
            SELECT revision.* FROM client_group_revision revision
            WHERE NOT EXISTS (SELECT 1 FROM client_group_revision child WHERE child.predecessor_id = revision.id)
            """).map { row in
                let id: UUID = row["group_id"]
                return ClientGroup(id: id, revisionID: row["id"], members: byGroup[id, default: []],
                                   defaults: try JSONDecoder().decode(GroupDefaults.self, from: row["defaults"]))
            }
    }

    static func appendRevision(_ defaults: GroupDefaults, groupID: UUID, predecessor: UUID?,
                               adding memberIDs: [UUID], at firstPosition: Int, in db: Database) throws {
        let id = UUID()
        try db.execute(sql: "INSERT INTO client_group_revision VALUES (?, ?, ?, ?)",
                       arguments: [id, groupID, predecessor, try JSONEncoder().encode(defaults)])
        for (offset, clientID) in memberIDs.enumerated() {
            try db.execute(sql: """
                INSERT INTO client_group_member (client_id, group_id, position, added_revision_id) VALUES (?, ?, ?, ?)
                """, arguments: [clientID, groupID, firstPosition + offset, id])
        }
        try db.execute(sql: "INSERT INTO client_group_outbox (revision_id) VALUES (?)", arguments: [id])
    }

    static func isRepeatAddition(_ memberIDs: [UUID], current: UUID, after predecessor: UUID,
                                 in db: Database) throws -> Bool {
        guard try UUID.fetchOne(db, sql: "SELECT predecessor_id FROM client_group_revision WHERE id = ?",
                                arguments: [current]) == predecessor else { return false }
        return try UUID.fetchAll(db, sql: """
            SELECT client_id FROM client_group_member WHERE added_revision_id = ? ORDER BY position
            """, arguments: [current]) == memberIDs
    }

    static func hasRecordedRoster(_ roster: GroupRoster, in db: Database) throws -> Bool {
        let rows = try Row.fetchAll(db, sql: """
            SELECT client_id, added_revision_id FROM client_group_member WHERE group_id = ? ORDER BY position
            """, arguments: [roster.id])
        let count = roster.members.count
        guard count >= 2, count <= rows.count,
              rows.prefix(count).map({ $0["client_id"] as UUID }) == roster.members.map(\.id) else { return false }
        // A roster must include everyone added by the same revision.
        return count == rows.count || (rows[count - 1]["added_revision_id"] as UUID?) != (rows[count]["added_revision_id"] as UUID?)
    }
}

extension PracticeStore {
    public func clientGroups() throws -> [ClientGroup] {
        try db.read { try GroupRecords.groups(in: $0) }
    }

    @discardableResult
    public func createClientGroup(memberIDs: [UUID], defaults: GroupDefaults) throws -> ClientGroup {
        try db.write { db in
            guard Set(memberIDs).count == memberIDs.count else { throw ClientGroupError.selectMembers }
            try defaults.validate(pricing: sessionPricing(in: db).settings, memberCount: memberIDs.count)
            try validateNewMembers(memberIDs, in: db)
            let id = UUID()
            try db.execute(sql: "INSERT INTO client_group VALUES (?)", arguments: [id])
            try GroupRecords.appendRevision(defaults, groupID: id, predecessor: nil,
                                            adding: memberIDs, at: 0, in: db)
            return try clientGroup(id, in: db)
        }
    }

    @discardableResult
    public func updateGroupDefaults(groupID: UUID, expectedRevisionID: UUID, defaults: GroupDefaults,
                                    adding memberIDs: [UUID] = []) throws -> ClientGroup {
        try db.write { db in
            let current = try clientGroup(groupID, in: db)
            if current.defaults == defaults {
                if memberIDs.isEmpty { return current }
                if try GroupRecords.isRepeatAddition(memberIDs, current: current.revisionID,
                                                     after: expectedRevisionID, in: db) { return current }
            }
            guard current.revisionID == expectedRevisionID else { throw ClientGroupError.groupChanged }
            guard Set(memberIDs).count == memberIDs.count else { throw ClientGroupError.selectMembers }
            try defaults.validate(pricing: sessionPricing(in: db).settings,
                                  memberCount: current.members.count + memberIDs.count)
            try validateNewMembers(memberIDs, in: db)
            try GroupRecords.appendRevision(defaults, groupID: groupID, predecessor: current.revisionID,
                                            adding: memberIDs, at: current.members.count, in: db)
            return try clientGroup(groupID, in: db)
        }
    }

    private func validateNewMembers(_ memberIDs: [UUID], in db: Database) throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let today = AppointmentTime.dayKey(now(), in: calendar)
        for id in memberIDs {
            let client = try Self.client(withID: id, in: db)
            guard client.isActive(on: today) else { throw ClientGroupError.memberUnavailable }
            guard try !Self.hasClientGroup(id, in: db) else { throw ClientGroupError.memberAlreadyGrouped }
            let hasSoloStandingSlot = try Bool.fetchOne(db, sql: """
                SELECT EXISTS (SELECT 1 FROM standing_slot WHERE client_id = ? AND group_id IS NULL)
                """, arguments: [id]) == true
            guard !hasSoloStandingSlot else { throw ClientGroupError.memberHasStandingAppointments }
        }
    }

    @discardableResult
    public func addGroupStandingSlot(groupID: UUID, expectedRevisionID: UUID, startingAt time: AppointmentTime) throws -> StandingSlot {
        guard time.zone == timeZone else { throw ScheduleError.invalidTime }
        return try db.write { db in
            let group = try clientGroup(groupID, in: db)
            guard group.revisionID == expectedRevisionID else { throw ClientGroupError.groupChanged }
            guard let first = group.members.first, group.members.allSatisfy({ $0.isActive(on: time.civilDate) })
            else { throw ClientGroupError.memberUnavailable }
            if let existing = try standingSlots(in: db, for: first.id).first(where: {
                $0.group?.id == group.id && $0.firstTime == time
            }) {
                return existing
            }
            // Legacy booking rows retain a required client link. The group owns this slot.
            let slot = StandingSlot(id: UUID(), client: first, firstTime: time, group: group)
            try db.execute(sql: """
                INSERT INTO standing_slot (id, client_id, first_date, minute_of_day, duration, group_id)
                VALUES (?, ?, ?, ?, ?, ?)
                """, arguments: [slot.id, first.id, time.civilDate, time.minuteOfDay, time.duration, groupID])
            try db.execute(sql: "INSERT INTO client_group_outbox (standing_id) VALUES (?)", arguments: [slot.id])
            return slot
        }
    }

    func clientGroup(_ id: UUID, in db: Database) throws -> ClientGroup {
        guard let group = try GroupRecords.groups(in: db).first(where: { $0.id == id })
        else { throw ClientGroupError.groupChanged }
        return group
    }

    static func hasClientGroup(_ id: UUID, in db: Database) throws -> Bool {
        try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM client_group_member WHERE client_id = ?)",
                          arguments: [id]) == true
    }
}
