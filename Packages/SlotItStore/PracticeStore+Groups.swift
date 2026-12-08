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
    static let causalMetadataMigration = "client-group-causal-metadata"
    static let disbandEffectsMigration = "client-group-disband-effects"
    static let rosterEvidenceMigration = "client-group-roster-evidence"

    static func migrateRosterEvidence(_ db: Database) throws {
        try db.execute(sql: "ALTER TABLE client_group_revision ADD COLUMN roster_evidence BLOB")
    }

    static func migrateDisbandEffects(_ db: Database) throws {
        try db.execute(sql: "ALTER TABLE client_group_revision ADD COLUMN disband_effects BLOB")
    }

    static func migrateCausalMetadata(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE causal_group_revision (
                id TEXT PRIMARY KEY NOT NULL,
                group_id TEXT NOT NULL REFERENCES client_group(id),
                predecessor_id TEXT REFERENCES client_group_revision(id),
                defaults BLOB NOT NULL,
                owner_id TEXT REFERENCES client_revision(client_id),
                metadata_choice BLOB
            );
            INSERT INTO causal_group_revision (id, group_id, predecessor_id, defaults, owner_id)
                SELECT id, group_id, predecessor_id, defaults, owner_id FROM client_group_revision;
            DROP TABLE client_group_revision;
            ALTER TABLE causal_group_revision RENAME TO client_group_revision;
            CREATE UNIQUE INDEX client_group_initial_revision ON client_group_revision(group_id) WHERE predecessor_id IS NULL;
            CREATE INDEX client_group_revision_predecessor ON client_group_revision(predecessor_id);
            CREATE INDEX client_group_revision_by_group ON client_group_revision(group_id);
            CREATE TABLE client_group_parent (
                revision_id TEXT NOT NULL REFERENCES client_group_revision(id),
                parent_id TEXT NOT NULL REFERENCES client_group_revision(id),
                PRIMARY KEY (revision_id, parent_id),
                CHECK (revision_id <> parent_id)
            );
            CREATE INDEX client_group_parent_by_parent ON client_group_parent(parent_id);
            CREATE VIEW client_group_head AS
                SELECT revision.* FROM client_group_revision revision
                WHERE NOT EXISTS (SELECT 1 FROM client_group_revision child WHERE child.predecessor_id = revision.id)
                  AND NOT EXISTS (SELECT 1 FROM client_group_parent child WHERE child.parent_id = revision.id);
            """)
    }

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

    static func groups(in db: Database, applyingOwnerEligibility: Bool = true) throws -> [ClientGroup] {
        let members = try Row.fetchAll(db, sql: """
            SELECT membership.group_id, current_client.* FROM client_group_member membership
            JOIN current_client ON current_client.client_id = membership.client_id
            ORDER BY membership.position
            """)
        var byGroup: [UUID: [Client]] = [:]
        for row in members { byGroup[row["group_id"], default: []].append(try PracticeDataRecords.client(row)) }
        let grouped = Dictionary(grouping: try Row.fetchAll(db, sql: "SELECT * FROM client_group_head")) { $0["group_id"] as UUID }
        return try grouped.keys.sorted(by: GroupMetadataHistory.less).compactMap { id in
            guard let members = byGroup[id], let heads = grouped[id], let head = heads.first else { return nil }
            func visibleOwner(_ owner: UUID?) throws -> UUID? {
                guard applyingOwnerEligibility else { return owner }
                return try PracticeGroupOwnerEligibilitySync.effectiveOwner(groupID: id, rawOwner: owner, in: db)
            }
            let observations = try GroupDisbandProjection.creditObservations(groupID: id, in: db)
            if heads.count == 1, (head["metadata_choice"] as Data?) == nil, observations.isEmpty {
                return try ClientGroup(id: id, revisionID: head["id"], members: members,
                                   defaults: JSONDecoder().decode(GroupDefaults.self, from: head["defaults"]),
                                   ownerID: visibleOwner(head["owner_id"]))
            }
            let history = try GroupMetadataHistory(groupID: id, in: db)
            let review = history.disbandReview(for: observations)
            let source = review?.active ?? history.visibleStructureSource(for: history.heads)
            guard let source, let revision = history.revisions[source] else { throw ClientGroupError.groupChanged }
            return try ClientGroup(id: id, revisionID: GroupMetadataHistory.token(for: id, heads: history.heads),
                                   members: members, defaults: history.projectedDefaults(for: history.heads),
                                   ownerID: visibleOwner(revision.ownerID))
        }
    }

    static func disbandedGroups(in db: Database) throws -> [ClientGroup] {
        let rows = try Row.fetchAll(db, sql: """
            WITH RECURSIVE history(id, group_id, owner_id, defaults, prior_id) AS (
                SELECT revision.id, revision.group_id, revision.owner_id, revision.defaults,
                    COALESCE(selected.id, revision.predecessor_id)
                FROM client_group_revision revision LEFT JOIN client_group_revision selected
                  ON selected.group_id = revision.group_id
                 AND json_extract(CAST(revision.metadata_choice AS TEXT), '$.field') = 'members'
                 AND \(PracticeStandingCommandProjection.normalizedID("selected.id")) =
                     lower(replace(json_extract(CAST(revision.metadata_choice AS TEXT), '$.source'), '-', ''))
            ), disbanded(group_id, owner_id, defaults, revision_id) AS (
                SELECT terminal.group_id, terminal.owner_id, terminal.defaults, terminal.prior_id
                FROM client_group_head head JOIN history terminal ON terminal.id = head.id
                WHERE NOT EXISTS (SELECT 1 FROM client_group_member member WHERE member.group_id = terminal.group_id)
                  AND NOT EXISTS (SELECT 1 FROM client_group_revision_member member WHERE member.revision_id = terminal.id)
                UNION ALL
                SELECT disbanded.group_id, COALESCE(disbanded.owner_id, revision.owner_id), disbanded.defaults, revision.prior_id
                FROM disbanded JOIN history revision ON revision.id = disbanded.revision_id
                WHERE NOT EXISTS (SELECT 1 FROM client_group_revision_member member WHERE member.revision_id = revision.id)
            )
            SELECT disbanded.group_id, revision.id, disbanded.defaults, COALESCE(disbanded.owner_id, revision.owner_id) AS owner_id
            FROM disbanded JOIN history revision ON revision.id = disbanded.revision_id
            WHERE EXISTS (SELECT 1 FROM client_group_revision_member member WHERE member.revision_id = revision.id)
            ORDER BY disbanded.group_id, revision.id
            """)
        let grouped = Dictionary(grouping: rows) { $0["group_id"] as UUID }
        return try grouped.keys.sorted(by: GroupMetadataHistory.less).compactMap { groupID in
            guard let row = grouped[groupID]?.first else { return nil }
            let members = try Row.fetchAll(db, sql: """
                SELECT client.* FROM client_group_revision_member member
                JOIN current_client client ON client.client_id = member.client_id
                WHERE member.revision_id = ? ORDER BY member.position
                """, arguments: [row["id"] as UUID]).map(PracticeDataRecords.client)
            let history = try GroupMetadataHistory(groupID: groupID, in: db)
            return try ClientGroup(id: groupID, revisionID: row["id"], members: members,
                                   defaults: history.projectedDefaults(for: history.heads), ownerID: row["owner_id"])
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
        try UUID.fetchOne(db, sql: "SELECT id FROM client_group_head WHERE group_id = ? ORDER BY id", arguments: [groupID])
    }

    static func headIDs(for groupID: UUID, in db: Database) throws -> Set<UUID> {
        try Set(UUID.fetchAll(db, sql: "SELECT id FROM client_group_head WHERE group_id = ?", arguments: [groupID]))
    }

    static func insertRevisionRow(_ defaults: GroupDefaults, groupID: UUID, predecessor: UUID?,
                                  additional: [UUID], ownerID: UUID?, choice: GroupMetadataChoice?,
                                  disband: GroupDisbandEffects? = nil, rosterEvidence: GroupRosterEvidence? = nil,
                                  ownerEligibilityWitness: GroupOwnerEligibilityWitness? = nil,
                                  id: UUID, in db: Database) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try db.execute(sql: """
            INSERT INTO client_group_revision (id, group_id, predecessor_id, defaults, owner_id, metadata_choice, disband_effects, roster_evidence, owner_eligibility_witness)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
            """, arguments: [id, groupID, predecessor, try encoder.encode(defaults), ownerID,
                              try choice.map(encoder.encode), try disband.map(encoder.encode), try rosterEvidence.map(encoder.encode),
                              try ownerEligibilityWitness.map(encoder.encode)])
        for parent in additional {
            try db.execute(sql: "INSERT INTO client_group_parent VALUES (?, ?)", arguments: [id, parent])
        }
    }

    static func appendRevision(_ defaults: GroupDefaults, groupID: UUID, predecessor: UUID?,
                               adding memberIDs: [UUID], removing memberID: UUID? = nil,
                               replacingRoster: Bool = false, ownerID: UUID?, id: UUID = UUID(),
                               handovers: [PracticeGroupSync.Revision.Handover] = [], choice: GroupMetadataChoice? = nil,
                               disband: GroupDisbandEffects? = nil, rosterEvidence: GroupRosterEvidence? = nil,
                               ownerEligibilityWitness: GroupOwnerEligibilityWitness? = nil,
                               in db: Database) throws {
        let heads = try headIDs(for: groupID, in: db).sorted(by: GroupMetadataHistory.less)
        guard (predecessor == nil) == heads.isEmpty else { throw ClientGroupError.groupChanged }
        if let head = heads.first, choice == nil {
            let observations = try GroupDisbandProjection.creditObservations(groupID: groupID, in: db)
            let storedChoice = try Bool.fetchOne(db, sql: "SELECT metadata_choice IS NOT NULL FROM client_group_revision WHERE id = ?",
                                                 arguments: [head]) == true
            if heads.count > 1 || storedChoice || !observations.isEmpty {
                guard try GroupMetadataHistory(groupID: groupID, in: db).review(for: groupID, creditObservations: observations).fields.isEmpty
                else { throw ClientGroupError.groupChanged }
            }
        }
        var authoredOwner = ownerID
        if !heads.isEmpty, ownerEligibilityWitness == nil,
           let rawOwner = try GroupMetadataHistory(groupID: groupID, in: db).projectedStructure(for: Set(heads))?.ownerID,
           rawOwner != memberID,
           !replacingRoster || memberIDs.isEmpty || memberIDs.contains(rawOwner),
           try PracticeGroupOwnerEligibilitySync.effectiveOwner(groupID: groupID, rawOwner: rawOwner, in: db) == ownerID {
            authoredOwner = rawOwner
        }
        try insertRevisionRow(defaults, groupID: groupID, predecessor: heads.first, additional: Array(heads.dropFirst()),
                              ownerID: authoredOwner, choice: choice, disband: disband, rosterEvidence: rosterEvidence,
                              ownerEligibilityWitness: ownerEligibilityWitness, id: id, in: db)
        let current = try replacingRoster ? UUID.fetchAll(db, sql: """
            SELECT client_id FROM client_group_member WHERE group_id = ? ORDER BY position
            """, arguments: [groupID]) : []
        let reinstate = replacingRoster && current != memberIDs
        if reinstate {
            try db.execute(sql: "DELETE FROM client_group_member WHERE group_id = ?", arguments: [groupID])
        } else if let memberID {
            try db.execute(sql: "DELETE FROM client_group_member WHERE group_id = ? AND client_id = ?",
                           arguments: [groupID, memberID])
        }
        let firstPosition = try Int.fetchOne(db, sql: """
            SELECT COALESCE(MAX(position), -1) + 1 FROM client_group_member WHERE group_id = ?
            """, arguments: [groupID]) ?? 0
        for (offset, clientID) in (replacingRoster && !reinstate ? [] : memberIDs).enumerated() {
            try db.execute(sql: """
                INSERT INTO client_group_member (client_id, group_id, position, added_revision_id) VALUES (?, ?, ?, ?)
                """, arguments: [clientID, groupID, firstPosition + offset, id])
        }
        try db.execute(sql: """
            INSERT INTO client_group_revision_member
            SELECT ?, client_id, position FROM client_group_member WHERE group_id = ?
            """, arguments: [id, groupID])
        for handover in handovers {
            try db.execute(sql: "INSERT INTO client_group_schedule_handover VALUES (?, ?, ?)",
                           arguments: [handover.standingID, id, handover.effectiveDate])
        }
        try db.execute(sql: "INSERT INTO client_group_outbox (revision_id) VALUES (?)", arguments: [id])
        try PracticeGroupSync.enroll(id, in: db)
    }

    static func isRepeatChange(adding memberIDs: [UUID], removing memberID: UUID?, current: ClientGroup,
                               after predecessor: UUID, in db: Database) throws -> Bool {
        guard let revision = try PracticeGroupSync.stored(current.revisionID, in: db), !revision.parents.isEmpty,
              GroupMetadataHistory.token(for: current.id, heads: revision.parents) == predecessor else { return false }
        let history = try GroupMetadataHistory(groupID: current.id, in: db)
        guard let prior = history.projectedStructure(for: revision.parents)?.members.map(\.clientID) else { return false }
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

    static func requireSettledRoster(_ groupID: UUID, in db: Database) throws {
        guard try hasSettledRoster(groupID, in: db) else { throw ClientGroupError.groupChanged }
    }

    static func hasSettledRoster(_ groupID: UUID, in db: Database) throws -> Bool {
        let heads = try headIDs(for: groupID, in: db)
        let observations = try GroupDisbandProjection.creditObservations(groupID: groupID, in: db)
        guard heads.count > 1 || !observations.isEmpty else { return true }
        let history = try GroupMetadataHistory(groupID: groupID, in: db)
        return history.projectedStructure(for: heads) != nil && history.disbandReview(for: observations) == nil
    }
}

extension PracticeStore {
    public struct GroupSchedulingOptions: Sendable {
        public let group: ClientGroup?
        public let pricing: SessionPricing?
        public let defaultDuration: Int?
    }

    public func groupSchedulingOptions(clientID: UUID, groupID: UUID?) throws -> GroupSchedulingOptions {
        try db.read { db in
            let group = try groupID.map { try clientGroup($0, in: db) }
            let profile = try PracticeDataRecords.profile(for: clientID, in: db)
            let ledger = try ledgerSnapshot(db)
            let duration = group?.defaults.duration ?? profile.details.soloSessionLength
            guard ledger.tracksPayments else {
                return GroupSchedulingOptions(group: group, pricing: nil, defaultDuration: duration ?? 60)
            }
            let pricing = try sessionPricing(from: ledger).settings
            let preferred = duration ?? pricing.durations.first
            return GroupSchedulingOptions(group: group, pricing: pricing,
                defaultDuration: pricing.durations.first { $0 == preferred })
        }
    }

    public func clientGroups() throws -> [ClientGroup] {
        try db.read { try GroupRecords.groups(in: $0) }
    }

    public func reviewGroupMetadata(for groupID: UUID) throws -> GroupMetadataReview? {
        try db.read { db in
            let heads = try GroupRecords.headIDs(for: groupID, in: db)
            guard let head = heads.first else { return nil }
            let observations = try GroupDisbandProjection.creditObservations(groupID: groupID, in: db)
            let storedChoice = try Bool.fetchOne(db, sql: "SELECT metadata_choice IS NOT NULL FROM client_group_revision WHERE id = ?",
                                                 arguments: [head]) == true
            guard heads.count > 1 || storedChoice || !observations.isEmpty else { return nil }
            let review = try GroupMetadataHistory(groupID: groupID, in: db)
                .review(for: groupID, creditObservations: observations, now: now())
            return review.fields.isEmpty ? nil : review
        }
    }

    public func resolveGroupMetadata(_ groupID: UUID, choosing source: UUID, in review: GroupMetadataReview.FieldReview,
                                     id: UUID = UUID()) throws {
        try db.write { db in
            var choice = GroupMetadataChoice(field: review.field, source: source,
                reviewed: review.options.flatMap(\.sourceIDs).sorted(by: GroupMetadataHistory.less))
            if let stored = try PracticeGroupSync.stored(id, in: db) {
                guard stored.groupID == groupID, stored.parents == review.observedHeads,
                      stored.metadataChoice?.field == choice.field, stored.metadataChoice?.source == choice.source,
                      stored.metadataChoice?.reviewed == choice.reviewed
                else { throw ClientGroupError.groupChanged }
                return
            }
            let history = try GroupMetadataHistory(groupID: groupID, in: db)
            let observations = try GroupDisbandProjection.creditObservations(groupID: groupID, in: db)
            let disbandReview = history.disbandReview(for: observations)
            let visible = disbandReview?.active ?? history.visibleStructureSource(for: history.heads)
            let current = try history.review(for: groupID, creditObservations: observations, now: now())
            guard current.fields.contains(review), let option = review.options.first(where: { $0.id == source }), let visible,
                  let structure = history.revisions[visible], !structure.members.isEmpty
            else { throw ClientGroupError.groupChanged }
            if review.field == .members {
                let disbandID = disbandReview?.evidenceSource(for: source) ?? history.originalDisbandID(for: source)
                if history.revisions[source]?.members.isEmpty == true {
                    guard let effects = history.originalDisband(for: source) else { throw ClientGroupError.groupChanged }
                    guard option.disbandDetails?.hasStartedVisit != true else { throw ClientGroupError.groupDisbandNeedsReview }
                    try requireCurrentDisbandEffects(effects, for: groupID, in: db)
                }
                if let disbandID, let initial = history.revisions[disbandID]?.disband?.credit,
                   disbandReview != nil || !observations.isSubset(of: initial.observations) {
                    let ledger = try ledgerSnapshot(db)
                    let credit = GroupDisbandCredit.capture(groupID: groupID, entries: ledger.entries, applied: ledger.credits.applied)
                    let alternatives = disbandReview?.disbands.filter { $0 != disbandID }
                    choice.disbandCredit = .init(disbandID: disbandID, credit: credit,
                                                  otherDisbands: alternatives?.isEmpty == false ? alternatives : nil)
                }
            }
            try PracticeGroupSync.authorChoice(choice, for: groupID, from: history, id: id, in: db)
        }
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
            let ledger = try ledgerSnapshot(db)
            let pricing = try ledger.tracksPayments ? sessionPricing(from: ledger).settings : nil
            try defaults.validate(pricing: pricing, memberCount: memberIDs.count)
            if let handover {
                guard handover.clientID == memberIDs.first,
                      handover == (try groupScheduleHandover(for: handover.clientID, in: db))
                else { throw ClientGroupError.scheduleHandoverChanged }
            }
            try validateNewMembers(memberIDs, in: db)
            let id = UUID()
            try db.execute(sql: "INSERT INTO client_group VALUES (?)", arguments: [id])
            let handovers = handover.map { handover in
                handover.slots.map { PracticeGroupSync.Revision.Handover(standingID: $0.id, effectiveDate: handover.effectiveDate) }
            } ?? []
            let today = AppointmentTime.dayKey(now(), in: sessionCalendar)
            let witness = try memberIDs.first.map { try GroupOwnerEligibilityWitness.capture(ownerID: $0, on: today, in: db) }
            try GroupRecords.appendRevision(defaults, groupID: id, predecessor: nil,
                                            adding: memberIDs, ownerID: memberIDs.first, handovers: handovers,
                                            ownerEligibilityWitness: witness, in: db)
            return try clientGroup(id, in: db)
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
            let ledger = try ledgerSnapshot(db)
            let pricing = try ledger.tracksPayments ? sessionPricing(from: ledger) : nil
            try defaults.validate(pricing: pricing?.settings, memberCount: memberCount)
            try validateNewMembers(memberIDs, in: db)
            let pureEdit = memberID == nil ? !memberIDs.isEmpty : memberIDs.isEmpty
            let evidence = if let pricing, pureEdit, defaults == current.defaults,
                              let source = try PracticeGroupSync.stored(current.revisionID, in: db),
                              memberID.map({ $0 != source.ownerID }) != false {
                try GroupRosterEvidence.ordinaryEdit(memberID == nil ? .addition : .removal, pricing: pricing.settings,
                                                     revisionID: pricing.revisionID, in: db)
            } else {
                nil as GroupRosterEvidence?
            }
            try GroupRecords.appendRevision(defaults, groupID: groupID, predecessor: current.revisionID,
                                            adding: memberIDs, removing: memberID, ownerID: current.ownerID,
                                            rosterEvidence: evidence, in: db)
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
            let witness = try GroupOwnerEligibilityWitness.capture(ownerID: ownerID,
                on: AppointmentTime.dayKey(now(), in: sessionCalendar), for: groupID, in: db)
            try GroupRecords.appendRevision(current.defaults, groupID: groupID, predecessor: headID,
                                            adding: [], ownerID: ownerID, id: id, ownerEligibilityWitness: witness, in: db)
            if active == nil, let saved = try GroupRecords.disbandedGroups(in: db).first(where: { $0.id == groupID }) {
                return (saved, nil)
            }
            let saved = try clientGroup(groupID, in: db)
            return (saved, .init(before: .init(current), after: .init(saved)))
        }
        if let receipt { recording?(receipt) }
        return saved
    }

    public func restoreGroupEdit(_ target: GroupEditReceipt.Revision, ifCurrent expected: GroupEditReceipt.Revision,
                                 originalEdit: GroupEditReceipt? = nil)
        throws -> (group: ClientGroup, revision: GroupEditReceipt.Revision) {
        guard target.groupID == expected.groupID else { throw ClientGroupError.groupChanged }
        return try db.write { db in
            let current = try clientGroup(expected.groupID, in: db)
            let latest = GroupEditReceipt.Revision(current)
            let defaults: GroupDefaults
            let memberIDs: [UUID]
            let ownerID: UUID?
            if let originalEdit {
                let before = originalEdit.before, after = originalEdit.after
                guard before.groupID == current.id, after.groupID == current.id else { throw ClientGroupError.groupChanged }
                let changesName = before.defaults.name != after.defaults.name
                let changesDuration = before.defaults.duration != after.defaults.duration
                let changesStructure = before.memberIDs != after.memberIDs || before.ownerID != after.ownerID ||
                    before.defaults.planID != after.defaults.planID
                guard !changesName || latest.defaults.name == expected.defaults.name,
                      !changesDuration || latest.defaults.duration == expected.defaults.duration,
                      !changesStructure || (latest.memberIDs == expected.memberIDs && latest.ownerID == expected.ownerID &&
                                            latest.defaults.planID == expected.defaults.planID)
                else { throw ClientGroupError.groupChanged }
                defaults = .init(planID: changesStructure ? target.defaults.planID : latest.defaults.planID,
                                 duration: changesDuration ? target.defaults.duration : latest.defaults.duration,
                                 name: changesName ? target.defaults.name : latest.defaults.name)
                memberIDs = changesStructure ? target.memberIDs : latest.memberIDs
                ownerID = changesStructure ? target.ownerID : latest.ownerID
            } else {
                guard latest == expected else { throw ClientGroupError.groupChanged }
                defaults = target.defaults
                memberIDs = target.memberIDs
                ownerID = target.ownerID
            }
            let currentMembers = Set(latest.memberIDs)
            try validateNewMembers(memberIDs.filter { !currentMembers.contains($0) }, in: db)
            if let ownerID, ownerID != latest.ownerID { try validateNewMembers([ownerID], in: db) }
            if defaults != latest.defaults || memberIDs != latest.memberIDs {
                let ledger = try ledgerSnapshot(db)
                let pricing = try ledger.tracksPayments ? sessionPricing(from: ledger).settings : nil
                try defaults.validate(pricing: pricing, memberCount: memberIDs.count)
            }
            let witness = try ownerID.flatMap { ownerID in
                ownerID == latest.ownerID ? nil : try GroupOwnerEligibilityWitness.capture(ownerID: ownerID,
                    on: AppointmentTime.dayKey(now(), in: sessionCalendar), for: current.id, in: db)
            }
            try GroupRecords.appendRevision(defaults, groupID: current.id, predecessor: current.revisionID,
                                            adding: memberIDs, replacingRoster: true, ownerID: ownerID,
                                            ownerEligibilityWitness: witness, in: db)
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
            let slot = try newGroupStandingSlot(groupID: groupID, expectedRevisionID: expectedRevisionID,
                                                startingAt: time, recurrence: recurrence, id: UUID(), in: db)
            if let existing = try standingSlots(in: db, for: slot.client.id).first(where: {
                $0.group?.id == groupID && $0.firstTime == time && $0.recurrence == recurrence &&
                    $0.hasVisits(onOrAfter: time.start)
            }) {
                return existing
            }
            let before = try standingEditBefore(seriesID: slot.id, capture: capture, in: db)
            try insertStandingSlot(slot, in: db)
            try captureStandingEdit(seriesID: slot.id, effects: [slot.id], before: before, capture: capture, in: db)
            return slot
        }
    }

    func newGroupStandingSlot(groupID: UUID, expectedRevisionID: UUID, startingAt time: AppointmentTime,
                              recurrence: StandingRecurrence, id: UUID, in db: Database) throws -> StandingSlot {
        let group = try clientGroup(groupID, in: db)
        guard group.revisionID == expectedRevisionID else { throw ClientGroupError.groupChanged }
        try GroupRecords.requireSettledRoster(groupID, in: db)
        guard let first = group.members.first, group.members.allSatisfy({ $0.isActive(on: time.civilDate) })
        else { throw ClientGroupError.memberUnavailable }
        return StandingSlot(id: id, client: first, firstTime: time, group: group, recurrence: recurrence)
    }

    func clientGroup(_ id: UUID, in db: Database) throws -> ClientGroup {
        guard let group = try GroupRecords.groups(in: db).first(where: { $0.id == id })
        else { throw ClientGroupError.groupChanged }
        return group
    }

}
