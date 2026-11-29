import Foundation
import GRDB
import SlotItDomain

public struct GroupScheduleHandover: Equatable, Sendable {
    public let clientID: UUID
    public let slots: [StandingSlot]
    public let effectiveDay: Date
    public let effectiveDate: String
}

public struct GroupEditReceipt: Equatable, Sendable {
    public struct Revision: Equatable, Sendable {
        public let groupID: UUID
        public let revisionID: UUID
        public let defaults: GroupDefaults
        public let memberIDs: [UUID]
        public let ownerID: UUID?

        init(_ group: ClientGroup) {
            groupID = group.id
            revisionID = group.revisionID
            defaults = group.defaults
            memberIDs = group.members.map(\.id)
            ownerID = group.ownerID
        }
    }

    public var before: Revision
    public var after: Revision
}

enum GroupRecords {
    static let migration = "client-groups"
    static let membershipMigration = "client-group-membership-history"
    static let rosterMigration = "client-group-revision-rosters"
    static let handoverMigration = "client-group-schedule-handover"
    static let ownershipMigration = "group-ownership-and-overlapping-memberships"

    static func migrateOwnership(_ db: Database) throws {
        try db.execute(sql: """
            ALTER TABLE client_group_revision ADD COLUMN owner_id TEXT REFERENCES client_revision(client_id);
            CREATE TABLE group_membership (
                group_id TEXT NOT NULL REFERENCES client_group(id),
                client_id TEXT NOT NULL REFERENCES client_revision(client_id),
                position INTEGER NOT NULL,
                added_revision_id TEXT REFERENCES client_group_revision(id),
                PRIMARY KEY (group_id, client_id),
                UNIQUE (group_id, position)
            );
            INSERT INTO group_membership (group_id, client_id, position, added_revision_id)
                SELECT group_id, client_id, position, added_revision_id FROM client_group_member;
            DROP TABLE client_group_member;
            ALTER TABLE group_membership RENAME TO client_group_member;
            CREATE INDEX client_group_memberships_by_client ON client_group_member(client_id);
            """)
    }

    static func migrateScheduleHandover(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE client_group_schedule_handover (
                standing_id TEXT PRIMARY KEY NOT NULL REFERENCES standing_slot(id),
                revision_id TEXT NOT NULL REFERENCES client_group_revision(id),
                effective_date TEXT NOT NULL
            );
            """)
    }

    static func migrateRosters(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE client_group_revision_member (
                revision_id TEXT NOT NULL REFERENCES client_group_revision(id),
                client_id TEXT NOT NULL REFERENCES client_revision(client_id),
                position INTEGER NOT NULL,
                PRIMARY KEY (revision_id, position),
                UNIQUE (revision_id, client_id)
            );
            WITH RECURSIVE roster(revision_id, client_id, position) AS (
                SELECT added_revision_id, client_id, position FROM client_group_member
                UNION ALL
                SELECT child.id, roster.client_id, roster.position FROM roster
                JOIN client_group_revision child ON child.predecessor_id = roster.revision_id
            )
            INSERT INTO client_group_revision_member SELECT * FROM roster;
            """)
    }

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
            """).compactMap { row in
                let id: UUID = row["group_id"]
                guard let members = byGroup[id] else { return nil }
                return ClientGroup(id: id, revisionID: row["id"], members: members,
                                   defaults: try JSONDecoder().decode(GroupDefaults.self, from: row["defaults"]),
                                   ownerID: row["owner_id"])
            }
    }

    static func disbandedGroups(in db: Database) throws -> [ClientGroup] {
        let rows = try Row.fetchAll(db, sql: """
            WITH RECURSIVE disbanded(group_id, owner_id, revision_id) AS (
                SELECT terminal.group_id, terminal.owner_id, terminal.predecessor_id
                FROM client_group_revision terminal
                WHERE NOT EXISTS (SELECT 1 FROM client_group_revision child WHERE child.predecessor_id = terminal.id)
                  AND NOT EXISTS (SELECT 1 FROM client_group_member member WHERE member.group_id = terminal.group_id)
                UNION ALL
                SELECT disbanded.group_id, COALESCE(disbanded.owner_id, revision.owner_id), revision.predecessor_id
                FROM disbanded JOIN client_group_revision revision ON revision.id = disbanded.revision_id
                WHERE NOT EXISTS (SELECT 1 FROM client_group_revision_member member WHERE member.revision_id = revision.id)
            )
            SELECT disbanded.group_id, revision.id, revision.defaults, COALESCE(disbanded.owner_id, revision.owner_id) AS owner_id
            FROM disbanded JOIN client_group_revision revision ON revision.id = disbanded.revision_id
            WHERE EXISTS (SELECT 1 FROM client_group_revision_member member WHERE member.revision_id = revision.id)
            ORDER BY disbanded.group_id
            """)
        return try rows.map { row in
            let members = try Row.fetchAll(db, sql: """
                SELECT client.* FROM client_group_revision_member member
                JOIN current_client client ON client.client_id = member.client_id
                WHERE member.revision_id = ? ORDER BY member.position
                """, arguments: [row["id"] as UUID]).map(PracticeDataRecords.client)
            return ClientGroup(id: row["group_id"], revisionID: row["id"], members: members,
                               defaults: try JSONDecoder().decode(GroupDefaults.self, from: row["defaults"]),
                               ownerID: row["owner_id"])
        }
    }

    static func isDisbanded(_ groupID: UUID, in db: Database) throws -> Bool {
        try Bool.fetchOne(db, sql: """
            SELECT EXISTS (
                SELECT 1 FROM client_group WHERE id = ? AND NOT EXISTS (
                    SELECT 1 FROM client_group_member WHERE group_id = client_group.id
                )
            )
            """, arguments: [groupID]) == true
    }

    static func headID(for groupID: UUID, in db: Database) throws -> UUID? {
        try UUID.fetchOne(db, sql: """
            SELECT head.id FROM client_group_revision head WHERE head.group_id = ?
              AND NOT EXISTS (SELECT 1 FROM client_group_revision child WHERE child.predecessor_id = head.id)
            """, arguments: [groupID])
    }

    static func appendRevision(_ defaults: GroupDefaults, groupID: UUID, predecessor: UUID?,
                               adding memberIDs: [UUID], removing memberID: UUID? = nil,
                               replacingRoster: Bool = false, ownerID: UUID?, id: UUID = UUID(), in db: Database) throws {
        try db.execute(sql: "INSERT INTO client_group_revision (id, group_id, predecessor_id, defaults, owner_id) VALUES (?, ?, ?, ?, ?)",
                       arguments: [id, groupID, predecessor, try JSONEncoder().encode(defaults), ownerID])
        if replacingRoster {
            try db.execute(sql: "DELETE FROM client_group_member WHERE group_id = ?", arguments: [groupID])
        } else if let memberID {
            try db.execute(sql: "DELETE FROM client_group_member WHERE group_id = ? AND client_id = ?",
                           arguments: [groupID, memberID])
        }
        let firstPosition = try Int.fetchOne(db, sql: """
            SELECT COALESCE(MAX(position), -1) + 1 FROM client_group_member WHERE group_id = ?
            """, arguments: [groupID]) ?? 0
        for (offset, clientID) in memberIDs.enumerated() {
            try db.execute(sql: """
                INSERT INTO client_group_member (client_id, group_id, position, added_revision_id) VALUES (?, ?, ?, ?)
                """, arguments: [clientID, groupID, firstPosition + offset, id])
        }
        try db.execute(sql: """
            INSERT INTO client_group_revision_member
            SELECT ?, client_id, position FROM client_group_member WHERE group_id = ?
            """, arguments: [id, groupID])
        try db.execute(sql: "INSERT INTO client_group_outbox (revision_id) VALUES (?)", arguments: [id])
    }

    static func isRepeatChange(adding memberIDs: [UUID], removing memberID: UUID?, current: ClientGroup,
                               after predecessor: UUID, in db: Database) throws -> Bool {
        guard try UUID.fetchOne(db, sql: "SELECT predecessor_id FROM client_group_revision WHERE id = ?",
                                arguments: [current.revisionID]) == predecessor else { return false }
        let prior = try UUID.fetchAll(db, sql: """
            SELECT client_id FROM client_group_revision_member WHERE revision_id = ? ORDER BY position
            """, arguments: [predecessor])
        guard memberID.map(prior.contains) ?? true else { return false }
        return prior.filter { $0 != memberID } + memberIDs == current.members.map(\.id)
    }

    static func hasRecordedRoster(_ roster: GroupRoster, in db: Database) throws -> Bool {
        let rows = try Row.fetchAll(db, sql: """
            SELECT member.revision_id, member.client_id FROM client_group_revision_member member
            JOIN client_group_revision revision ON revision.id = member.revision_id
            WHERE revision.group_id = ? ORDER BY member.position
            """, arguments: [roster.id])
        let expected = roster.members.map(\.id)
        return Dictionary(grouping: rows, by: { $0["revision_id"] as UUID }).values.contains { revision in
            revision.map { $0["client_id"] as UUID } == expected
        }
    }

    static func hasRecordedMember(_ clientID: UUID, in groupID: UUID, db: Database) throws -> Bool {
        try Bool.fetchOne(db, sql: """
            SELECT EXISTS (
                SELECT 1 FROM client_group_revision_member member
                JOIN client_group_revision revision ON revision.id = member.revision_id
                WHERE revision.group_id = ? AND member.client_id = ?
            )
            """, arguments: [groupID, clientID]) == true
    }
}

extension PracticeStore {
    public func clientGroups() throws -> [ClientGroup] {
        try db.read { try GroupRecords.groups(in: $0) }
    }

    public func disbandedClientGroups() throws -> [ClientGroup] {
        try db.read { try GroupRecords.disbandedGroups(in: $0) }
    }

    public func suggestedGroupOwnerID(for groupID: UUID) throws -> UUID? {
        try db.read { db in
            try UUID.fetchOne(db, sql: """
                SELECT member.client_id FROM client_group_revision_member member
                JOIN client_group_revision revision ON revision.id = member.revision_id
                WHERE revision.group_id = ? AND revision.predecessor_id IS NULL AND member.position = 0
                """, arguments: [groupID])
        }
    }

    @discardableResult
    public func createClientGroup(memberIDs: [UUID], defaults: GroupDefaults,
                                  handingOver handover: GroupScheduleHandover? = nil) throws -> ClientGroup {
        try db.write { db in
            guard memberIDs.count >= 2, Set(memberIDs).count == memberIDs.count
            else { throw ClientGroupError.selectMembers }
            try defaults.validate(pricing: sessionPricing(in: db).settings, memberCount: memberIDs.count)
            if let handover {
                guard handover.clientID == memberIDs.first,
                      handover == (try groupScheduleHandover(for: handover.clientID, in: db))
                else { throw ClientGroupError.scheduleHandoverChanged }
            }
            try validateNewMembers(memberIDs, in: db)
            let id = UUID()
            try db.execute(sql: "INSERT INTO client_group VALUES (?)", arguments: [id])
            try GroupRecords.appendRevision(defaults, groupID: id, predecessor: nil,
                                            adding: memberIDs, ownerID: memberIDs.first, in: db)
            let group = try clientGroup(id, in: db)
            if let handover {
                for slot in handover.slots {
                    try db.execute(sql: "INSERT INTO client_group_schedule_handover VALUES (?, ?, ?)",
                                   arguments: [slot.id, group.revisionID, handover.effectiveDate])
                }
            }
            return group
        }
    }

    public func groupScheduleHandover(for clientID: UUID) throws -> GroupScheduleHandover? {
        try db.read { try groupScheduleHandover(for: clientID, in: $0) }
    }

    private func groupScheduleHandover(for clientID: UUID, in db: Database) throws -> GroupScheduleHandover? {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        guard let effectiveDay = calendar.dateInterval(of: .day, for: now())?.end
        else { throw ScheduleError.invalidTime }
        let slots = try soloSlotsForFutureSchedule(clientID: clientID, from: effectiveDay, in: db)
        guard !slots.isEmpty else { return nil }
        return GroupScheduleHandover(clientID: clientID, slots: slots, effectiveDay: effectiveDay,
                                     effectiveDate: AppointmentTime.dayKey(effectiveDay, in: calendar))
    }

    @discardableResult
    public func updateGroupDefaults(groupID: UUID, expectedRevisionID: UUID, defaults: GroupDefaults,
                                    adding memberIDs: [UUID] = [], removing memberID: UUID? = nil,
                                    recording: ((GroupEditReceipt) -> Void)? = nil) throws -> ClientGroup {
        let (saved, receipt): (ClientGroup, GroupEditReceipt?) = try db.write { db in
            let current = try clientGroup(groupID, in: db)
            if current.defaults == defaults {
                if memberIDs.isEmpty, memberID == nil { return (current, nil) }
                if try GroupRecords.isRepeatChange(adding: memberIDs, removing: memberID, current: current,
                                                   after: expectedRevisionID, in: db) { return (current, nil) }
            }
            guard current.revisionID == expectedRevisionID else { throw ClientGroupError.groupChanged }
            guard Set(memberIDs).count == memberIDs.count else { throw ClientGroupError.selectMembers }
            if let memberID {
                guard current.members.contains(where: { $0.id == memberID }) else { throw ClientGroupError.groupChanged }
                guard current.members.count > 1 else { throw ClientGroupError.keepGroupMember }
                guard current.ownerID != memberID else { throw ClientGroupError.transferGroupOwnershipFirst }
            }
            guard Set(memberIDs).isDisjoint(with: current.members.map(\.id)) else { throw ClientGroupError.selectMembers }
            let memberCount = current.members.filter { $0.id != memberID }.count + memberIDs.count
            try defaults.validate(pricing: sessionPricing(in: db).settings,
                                  memberCount: memberCount)
            try validateNewMembers(memberIDs, in: db)
            try GroupRecords.appendRevision(defaults, groupID: groupID, predecessor: current.revisionID,
                                            adding: memberIDs, removing: memberID, ownerID: current.ownerID, in: db)
            let saved = try clientGroup(groupID, in: db)
            return (saved, .init(before: .init(current), after: .init(saved)))
        }
        if let receipt { recording?(receipt) }
        return saved
    }

    public func transferGroupOwnership(groupID: UUID, expectedRevisionID: UUID, to ownerID: UUID,
                                       id: UUID = UUID(), recording: ((GroupEditReceipt) -> Void)? = nil) throws -> ClientGroup {
        let (saved, receipt): (ClientGroup, GroupEditReceipt?) = try db.write { db in
            let active = try GroupRecords.groups(in: db).first { $0.id == groupID }
            guard let current = try active ?? GroupRecords.disbandedGroups(in: db).first(where: { $0.id == groupID }),
                  let headID = try GroupRecords.headID(for: groupID, in: db) else { throw ClientGroupError.groupChanged }
            if current.ownerID == ownerID, headID == id { return (current, nil) }
            guard current.revisionID == expectedRevisionID else { throw ClientGroupError.groupChanged }
            if current.ownerID == ownerID { return (current, nil) }
            guard active != nil || current.ownerID == nil else { throw ClientGroupError.groupChanged }
            guard current.members.contains(where: { $0.id == ownerID }) else { throw ClientGroupError.chooseGroupOwner }
            try validateNewMembers([ownerID], in: db)
            try GroupRecords.appendRevision(current.defaults, groupID: groupID, predecessor: headID,
                                            adding: [], ownerID: ownerID, id: id, in: db)
            if active == nil, let saved = try GroupRecords.disbandedGroups(in: db).first(where: { $0.id == groupID }) {
                return (saved, nil)
            }
            let saved = try clientGroup(groupID, in: db)
            return (saved, .init(before: .init(current), after: .init(saved)))
        }
        if let receipt { recording?(receipt) }
        return saved
    }

    public func restoreGroupEdit(_ target: GroupEditReceipt.Revision, ifCurrent expected: GroupEditReceipt.Revision)
        throws -> (group: ClientGroup, revision: GroupEditReceipt.Revision) {
        guard target.groupID == expected.groupID else { throw ClientGroupError.groupChanged }
        return try db.write { db in
            let current = try clientGroup(expected.groupID, in: db)
            guard GroupEditReceipt.Revision(current) == expected else { throw ClientGroupError.groupChanged }
            let memberIDs = Set(expected.memberIDs)
            try validateNewMembers(target.memberIDs.filter { !memberIDs.contains($0) }, in: db)
            if let ownerID = target.ownerID, ownerID != expected.ownerID { try validateNewMembers([ownerID], in: db) }
            if target.defaults != expected.defaults || target.memberIDs != expected.memberIDs {
                try target.defaults.validate(pricing: sessionPricing(in: db).settings, memberCount: target.memberIDs.count)
            }
            try GroupRecords.appendRevision(target.defaults, groupID: current.id, predecessor: current.revisionID,
                                            adding: target.memberIDs, replacingRoster: true, ownerID: target.ownerID, in: db)
            let saved = try clientGroup(current.id, in: db)
            return (saved, .init(saved))
        }
    }

    private func validateNewMembers(_ memberIDs: [UUID], in db: Database) throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let today = AppointmentTime.dayKey(now(), in: calendar)
        for id in memberIDs {
            let client = try Self.client(withID: id, in: db)
            guard client.isActive(on: today) else { throw ClientGroupError.memberUnavailable }
        }
    }

    private func soloSlotsForFutureSchedule(clientID: UUID, from day: Date, in db: Database) throws -> [StandingSlot] {
        try standingSlots(in: db, for: clientID).filter { $0.group == nil && $0.hasVisits(onOrAfter: day) }
    }

    @discardableResult
    public func addGroupStandingSlot(groupID: UUID, expectedRevisionID: UUID, startingAt time: AppointmentTime,
                                     recurrence: StandingRecurrence = .weekly,
                                     capture: ((StandingEditReceipt) -> Void)? = nil) throws -> StandingSlot {
        guard time.zone == timeZone else { throw ScheduleError.invalidTime }
        return try writeStandingEdit(capture) { db, capture in
            let group = try clientGroup(groupID, in: db)
            guard group.revisionID == expectedRevisionID else { throw ClientGroupError.groupChanged }
            guard let first = group.members.first, group.members.allSatisfy({ $0.isActive(on: time.civilDate) })
            else { throw ClientGroupError.memberUnavailable }
            if let existing = try standingSlots(in: db, for: first.id).first(where: {
                $0.group?.id == group.id && $0.firstTime == time && $0.recurrence == recurrence &&
                    $0.hasVisits(onOrAfter: time.start)
            }) {
                return existing
            }
            // Legacy booking rows retain a required client link. The group owns this slot.
            let slot = StandingSlot(id: UUID(), client: first, firstTime: time, group: group, recurrence: recurrence)
            let before = try standingEditBefore(seriesID: slot.id, capture: capture, in: db)
            try db.execute(sql: """
                INSERT INTO standing_slot (id, client_id, first_date, minute_of_day, duration, group_id, recurrence)
                VALUES (?, ?, ?, ?, ?, ?, ?)
                """, arguments: [slot.id, first.id, time.civilDate, time.minuteOfDay, time.duration, groupID,
                                  recurrence.rawValue])
            try db.execute(sql: "INSERT INTO client_group_outbox (standing_id) VALUES (?)", arguments: [slot.id])
            try captureStandingEdit(seriesID: slot.id, effects: [slot.id], before: before, capture: capture, in: db)
            return slot
        }
    }

    func clientGroup(_ id: UUID, in db: Database) throws -> ClientGroup {
        guard let group = try GroupRecords.groups(in: db).first(where: { $0.id == id })
        else { throw ClientGroupError.groupChanged }
        return group
    }

}
