import Foundation
import GRDB
import SlotItDomain

public enum PracticeRevisionConflict: LocalizedError, Equatable {
    case client(UUID)
    case attendees(UUID)
    case headsChanged

    public var errorDescription: String? {
        switch self {
        case .client: "Resolve the conflicting client profiles before using this information."
        case .attendees: "Resolve the conflicting attendee plans before using this roster."
        case .headsChanged: "The available revisions changed. Review them again."
        }
    }
}

// Most edits have a single parent, recorded in predecessor_id. A resolution
// keeps the selected head there and names the other observed heads separately.
enum RevisionStream: CaseIterable {
    case profile, attendees

    var table: String { self == .profile ? "client_profile_op" : "planned_attendees_revision" }
    var subject: String { self == .profile ? "client_id" : "visit_id" }
    var parents: String { self == .profile ? "client_profile_parent" : "planned_attendees_parent" }
    var heads: String { self == .profile ? "client_profile_head" : "planned_attendees_head" }
    private var fields: String {
        self == .profile ? "name, active_from, inactive_from, details" : "away, drop_ins, removed_recurring"
    }

    static func migrate(_ db: Database) throws {
        for stream in allCases {
            let table = stream.table, parents = stream.parents
            try db.execute(sql: """
                CREATE TABLE \(parents) (
                    revision_id TEXT NOT NULL REFERENCES \(table)(id),
                    parent_id TEXT NOT NULL REFERENCES \(table)(id),
                    PRIMARY KEY (revision_id, parent_id),
                    CHECK (revision_id <> parent_id)
                );
                CREATE INDEX \(parents)_inverse ON \(parents)(parent_id);
                CREATE INDEX \(table)_predecessor ON \(table)(predecessor_id);
                CREATE VIEW \(stream.heads) AS
                    SELECT r.* FROM \(table) r
                    WHERE NOT EXISTS (SELECT 1 FROM \(table) child WHERE child.predecessor_id = r.id)
                      AND NOT EXISTS (SELECT 1 FROM \(parents) p WHERE p.parent_id = r.id);
                """)
        }
        // Keep a stable identity for existing bookings when profile heads
        // disagree. Scheduling and pricing must check the conflict flag.
        try db.execute(sql: """
            CREATE VIEW client_profile_state AS
                SELECT c.client_id, c.id AS root_id,
                       (SELECT id FROM client_profile_head h WHERE h.client_id = c.client_id
                        ORDER BY id LIMIT 1) AS first_id FROM client_revision c;
            DROP VIEW current_client;
            """)
        try createProfileSnapshotViews(profile: "current_client", dispute: "client_profile_dispute", in: db)
    }

    static func createProfileSnapshotViews(profile: String, dispute: String, in db: Database) throws {
        try db.execute(sql: """
            CREATE VIEW \(dispute) AS
                SELECT s.client_id FROM client_profile_state s JOIN client_profile_op a ON a.id = s.first_id
                WHERE EXISTS (SELECT 1 FROM client_profile_head b WHERE b.client_id = a.client_id AND b.id <> a.id
                    AND (a.name IS NOT b.name OR a.active_from IS NOT b.active_from
                         OR a.inactive_from IS NOT b.inactive_from OR
                         (a.details <> b.details AND (
                            EXISTS (SELECT fullkey, type, CASE WHEN type IN ('integer','real')
                                        THEN CAST(a.details AS TEXT) -> fullkey ELSE atom END
                                    FROM json_tree(CAST(a.details AS TEXT))
                                    EXCEPT SELECT fullkey, type, CASE WHEN type IN ('integer','real')
                                        THEN CAST(b.details AS TEXT) -> fullkey ELSE atom END
                                    FROM json_tree(CAST(b.details AS TEXT)))
                            OR EXISTS (SELECT fullkey, type, CASE WHEN type IN ('integer','real')
                                        THEN CAST(b.details AS TEXT) -> fullkey ELSE atom END
                                    FROM json_tree(CAST(b.details AS TEXT))
                                    EXCEPT SELECT fullkey, type, CASE WHEN type IN ('integer','real')
                                        THEN CAST(a.details AS TEXT) -> fullkey ELSE atom END
                                    FROM json_tree(CAST(a.details AS TEXT)))
                         ))));
            CREATE VIEW \(profile) AS
                SELECT p.id AS revision_id, p.client_id, p.name, p.active_from, p.inactive_from, p.details,
                       d.client_id IS NOT NULL AS has_profile_conflict
                FROM client_profile_state s LEFT JOIN \(dispute) d ON d.client_id = s.client_id
                JOIN client_profile_op p ON p.id = CASE WHEN d.client_id IS NULL THEN s.first_id ELSE s.root_id END;
            """)
    }

    func headIDs(for subjectID: UUID, in db: Database) throws -> Set<UUID> {
        try Set(UUID.fetchAll(db, sql: "SELECT id FROM \(heads) WHERE \(subject) = ?", arguments: [subjectID]))
    }

    func attach(_ otherParents: Set<UUID>, to revision: UUID, in db: Database) throws {
        for parent in otherParents {
            try db.execute(sql: "INSERT INTO \(parents) (revision_id, parent_id) VALUES (?, ?)", arguments: [revision, parent])
        }
    }

    @discardableResult
    func resolve(_ subjectID: UUID, choosing chosen: UUID, observed: Set<UUID>, id: UUID, in db: Database) throws -> Bool {
        guard observed.count > 1, observed.contains(chosen) else { throw PracticeRevisionConflict.headsChanged }
        let other = observed.subtracting([chosen])
        if let saved = try Row.fetchOne(db, sql: "SELECT \(subject), predecessor_id FROM \(table) WHERE id = ?", arguments: [id]) {
            let savedParents = try Set(UUID.fetchAll(db, sql: "SELECT parent_id FROM \(parents) WHERE revision_id = ?", arguments: [id]))
            // An ordinary edit that observed equivalent heads could also name
            // these parents. Verify the payload before accepting a retry.
            let copied = try Bool.fetchOne(db, sql: """
                SELECT EXISTS(SELECT \(fields) FROM \(table) WHERE id = ?
                              INTERSECT SELECT \(fields) FROM \(table) WHERE id = ?)
                """, arguments: [id, chosen])
            guard saved[subject] as UUID == subjectID, saved["predecessor_id"] as UUID? == chosen,
                  savedParents == other, copied == true else { throw PracticeRevisionConflict.headsChanged }
            return false
        }
        guard try headIDs(for: subjectID, in: db) == observed else { throw PracticeRevisionConflict.headsChanged }
        try db.execute(sql: """
            INSERT INTO \(table) (id, \(subject), predecessor_id, \(fields))
            SELECT ?, \(subject), id, \(fields) FROM \(table) WHERE id = ?
            """, arguments: [id, chosen])
        try attach(other, to: id, in: db)
        switch self {
        case .profile:
            try db.execute(sql: "INSERT INTO practice_data_outbox (client_op_id) VALUES (?)", arguments: [id])
            try PracticeProfileSyncOutbox.enroll(id, in: db)
        case .attendees: try db.execute(sql: "INSERT INTO planned_attendees_outbox (op_id) VALUES (?)", arguments: [id])
        }
        return true
    }

    func validateHistory(in db: Database) throws {
        let revisions = try Row.fetchAll(db, sql: "SELECT id, \(subject) FROM \(table)")
        let subjects: [UUID: UUID] = Dictionary(uniqueKeysWithValues: revisions.map { ($0["id"], $0[subject]) })
        let edges = try Row.fetchAll(db, sql: """
            SELECT id AS child, predecessor_id AS parent FROM \(table) WHERE predecessor_id IS NOT NULL
            UNION ALL SELECT revision_id, parent_id FROM \(parents)
            """)
        var dependencies: [UUID: Int] = [:]
        var children: [UUID: [UUID]] = [:]
        for edge in edges {
            let child: UUID = edge["child"], parent: UUID = edge["parent"]
            guard let owner = subjects[child], owner == subjects[parent] else { throw PracticeBackupError.damaged }
            dependencies[child, default: 0] += 1
            children[parent, default: []].append(child)
        }
        var ready = subjects.keys.filter { dependencies[$0] == nil }
        var visited = 0
        while let id = ready.popLast() {
            visited += 1
            for child in children[id, default: []] {
                dependencies[child, default: 0] -= 1
                if dependencies[child] == 0 { ready.append(child) }
            }
        }
        guard visited == revisions.count else { throw PracticeBackupError.damaged }
    }
}

extension PracticeStore {
    public func clientProfileHeads(for clientID: UUID) throws -> [ClientProfile] {
        try db.read { db in
            try Row.fetchAll(db, sql: """
                SELECT *, id AS revision_id FROM client_profile_head WHERE client_id = ? ORDER BY id
                """, arguments: [clientID]).map(PracticeDataRecords.profile)
        }
    }

    public func resolveClientProfile(_ clientID: UUID, choosing chosen: UUID, observedHeads: Set<UUID>, id: UUID = UUID()) throws {
        try db.write { db in
            if let saved = try PracticeProfileSyncWire.storedRevision(id, in: db) {
                guard saved.clientID == clientID, saved.choice?.chosen == chosen, saved.choice?.scope.requiresFieldReview == false,
                      Set(saved.parents) == observedHeads else { throw PracticeRevisionConflict.headsChanged }
                return
            }
            let choice = try ClientProfileConflictRecords.singleChoice(for: clientID, choosing: chosen,
                                                                      observing: observedHeads, in: db)
            try ClientProfileConflictRecords.appendChoice(choice, for: clientID, observing: observedHeads,
                                                          id: id, zone: timeZone, in: db)
            try validateResolvedProfileOwner(clientID, in: db)
        }
    }

    public func plannedAttendeeHeads(for visitID: UUID) throws -> [PlannedAttendeeRevision] {
        try db.read { db in
            try Row.fetchAll(db, sql: "SELECT * FROM planned_attendees_head WHERE visit_id = ? ORDER BY id",
                             arguments: [visitID]).map(PlannedAttendeeRevision.init)
        }
    }

    public func resolvePlannedAttendees(_ visitID: UUID, choosing chosen: UUID, observedHeads: Set<UUID>, id: UUID = UUID()) throws {
        try db.write { db in
            try PlannedAttendeeRecords.resolve(visitID, choosing: chosen, observed: observedHeads, id: id, in: db)
        }
    }

    public func plannedAttendeeFieldConflicts(for visitID: UUID) throws -> [PlannedAttendeeFieldConflict] {
        try db.read { try PlannedAttendeeRecords.fieldConflicts(for: visitID, in: $0) }
    }

    public func resolvePlannedAttendeeField(_ field: PlannedAttendeeFieldConflict, for visitID: UUID,
                                            keeping choice: UUID, id: UUID = UUID()) throws {
        try db.write { try PlannedAttendeeRecords.resolveField(field, visitID: visitID, keeping: choice, id: id, in: $0) }
    }
}
