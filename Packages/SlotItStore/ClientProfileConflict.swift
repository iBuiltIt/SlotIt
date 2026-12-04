import CryptoKit
import Foundation
import GRDB
import SlotItDomain

public enum ClientProfileConflictField: String, CaseIterable, Hashable, Sendable {
    case name, phone

    var revisionField: ClientProfileRevisionField { self == .name ? .name : .phone }
}

public struct ClientProfileFieldReview: Equatable, Sendable {
    public struct Option: Equatable, Sendable {
        public let revisionID: UUID
        public let value: String?
        public let sourceRevisionIDs: [UUID]
        public let firstName: String?
        public let lastName: String?
    }

    public let field: ClientProfileConflictField
    public let options: [Option]
    public let observedHeads: Set<UUID>
}

public struct ClientProfileConflictReviewSnapshot: Equatable, Sendable {
    public let profile: ClientProfile
    public let fieldReviews: [ClientProfileFieldReview]
    public let wholeProfileAlternatives: [ClientProfile]
    public let observedHeads: Set<UUID>
}

/// The operation's parent edges identify the heads reviewed on the writer.
/// Writers of individual values may be ancestors of those heads.
struct ClientProfileChoiceEvidence: Codable, Equatable {
    enum Scope: String, Codable {
        case name, phone, other

        var fields: Set<ClientProfileRevisionField> {
            switch self {
            case .name: [.name]
            case .phone: [.phone]
            case .other: [.other]
            }
        }
    }

    let scope: Scope
    let chosen: UUID
    let reviewed: [UUID]
}

enum ClientProfileConflictRecords {
    static let migration = "client-profile-field-choices"
    static let choiceTable = "client_profile_choice"
    static let projectionTable = "client_profile_projection"

    static func migrate(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE client_profile_choice (
                revision_id TEXT PRIMARY KEY NOT NULL REFERENCES client_profile_op(id),
                evidence BLOB NOT NULL
            );
            CREATE TABLE client_profile_projection (
                client_id TEXT PRIMARY KEY NOT NULL REFERENCES client_revision(client_id),
                revision_id TEXT NOT NULL, name TEXT NOT NULL, active_from TEXT, inactive_from TEXT,
                details BLOB NOT NULL, has_profile_conflict INTEGER NOT NULL
            );
            CREATE TRIGGER invalidate_client_profile_projection_after_insert AFTER INSERT ON client_profile_op
            BEGIN DELETE FROM client_profile_projection WHERE client_id = NEW.client_id; END;
            CREATE TRIGGER invalidate_client_profile_projection_after_update AFTER UPDATE ON client_profile_op
            BEGIN DELETE FROM client_profile_projection WHERE client_id IN (OLD.client_id, NEW.client_id); END;
            CREATE TRIGGER invalidate_client_profile_projection_after_delete AFTER DELETE ON client_profile_op
            BEGIN DELETE FROM client_profile_projection WHERE client_id = OLD.client_id; END;
            """)
        // Keep the single-revision path and the conservative snapshot
        // fallback for database histories without a refreshed projection.
        try db.execute(sql: "DROP VIEW current_client; DROP VIEW client_profile_dispute")
        try RevisionStream.createProfileSnapshotViews(profile: "client_profile_snapshot", dispute: "client_profile_snapshot_dispute", in: db)
        try db.execute(sql: """
            CREATE VIEW current_client AS
                SELECT revision_id, client_id, name, active_from, inactive_from, details, has_profile_conflict
                FROM client_profile_projection
                UNION ALL
                SELECT revision_id, client_id, name, active_from, inactive_from, details, has_profile_conflict
                FROM client_profile_snapshot s
                WHERE NOT EXISTS (SELECT 1 FROM client_profile_projection p WHERE p.client_id = s.client_id);
            CREATE VIEW client_profile_dispute AS SELECT client_id FROM current_client WHERE has_profile_conflict;
            """)
        try refreshAll(in: db)
    }

    static func evidence(for revision: UUID, in db: Database) throws -> ClientProfileChoiceEvidence? {
        try Data.fetchOne(db, sql: "SELECT evidence FROM client_profile_choice WHERE revision_id = ?", arguments: [revision])
            .map { try JSONDecoder().decode(ClientProfileChoiceEvidence.self, from: $0) }
    }

    static func record(_ choice: ClientProfileChoiceEvidence, for revision: UUID, in db: Database) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try db.execute(sql: "INSERT INTO client_profile_choice VALUES (?, ?)", arguments: [revision, try encoder.encode(choice)])
    }

    static func refreshAll(in db: Database) throws {
        let clients = try UUID.fetchAll(db, sql: """
            SELECT client_id FROM client_profile_head
            LEFT JOIN client_profile_choice choice ON choice.revision_id = client_profile_head.id
            GROUP BY client_id HAVING COUNT(*) > 1 OR COUNT(choice.revision_id) > 0
            """)
        for id in clients { try refresh(id, in: db) }
    }

    static func refresh(_ clientID: UUID, validating strictReceipts: Set<UUID> = [], in db: Database) throws {
        let heads = try RevisionStream.profile.headIDs(for: clientID, in: db)
        let needsProjection = try heads.count > 1 || heads.first.map { try evidence(for: $0, in: db) != nil } == true
        guard needsProjection || !strictReceipts.isEmpty else { return }
        let graph = try History(clientID: clientID, validating: strictReceipts, in: db)
        guard needsProjection else { return }
        let projected = try graph.project(heads, in: db)
        try db.execute(sql: """
            INSERT INTO client_profile_projection VALUES (?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(client_id) DO UPDATE SET revision_id=excluded.revision_id, name=excluded.name,
                active_from=excluded.active_from, inactive_from=excluded.inactive_from, details=excluded.details,
                has_profile_conflict=excluded.has_profile_conflict
            """, arguments: [clientID, projected.profile.revisionID, projected.profile.client.name,
                             projected.profile.client.activeFrom, projected.profile.client.inactiveFrom,
                             projected.raw, projected.profile.client.hasProfileConflict])
    }

    static func validateRestoredChoices(in db: Database) throws {
        let clients = try UUID.fetchAll(db, sql: """
            SELECT DISTINCT client_id FROM client_profile_choice choice JOIN client_profile_op op ON op.id = choice.revision_id
            """)
        for id in clients { _ = try History(clientID: id, in: db) }
    }

    static func review(for clientID: UUID, in db: Database) throws -> ClientProfileConflictReviewSnapshot {
        let heads = try RevisionStream.profile.headIDs(for: clientID, in: db)
        if heads.count == 1, let head = heads.first, try evidence(for: head, in: db) == nil {
            return try ClientProfileConflictReviewSnapshot(profile: PracticeDataRecords.profileForDisplay(for: clientID, in: db),
                                                           fieldReviews: [], wholeProfileAlternatives: [], observedHeads: heads)
        }
        let graph = try History(clientID: clientID, in: db)
        let projection = try graph.project(heads, in: db)
        let fields = ClientProfileConflictField.allCases.compactMap { field -> ClientProfileFieldReview? in
            let alternatives = graph.projection.alternatives(for: field.revisionField, in: projection.frontier)
            guard alternatives.count > 1 else { return nil }
            let options = alternatives.map { sources in
                let id = sources[0]
                return ClientProfileFieldReview.Option(revisionID: id, value: graph.snapshots[id]?.text(for: field),
                    sourceRevisionIDs: sources, firstName: field == .name ? graph.snapshots[id]?.details.firstName : nil,
                    lastName: field == .name ? graph.snapshots[id]?.details.lastName : nil)
            }
            return ClientProfileFieldReview(field: field, options: options, observedHeads: heads)
        }
        let other = graph.projection.alternatives(for: .other, in: projection.frontier)
        let whole = try other.count > 1 ? other.map {
            try graph.project(heads, choosing: [.other: $0[0]], revisionID: $0[0], in: db).profile
        } : []
        return ClientProfileConflictReviewSnapshot(profile: projection.profile, fieldReviews: fields,
                                                   wholeProfileAlternatives: whole, observedHeads: heads)
    }

    static func appendChoice(_ choice: ClientProfileChoiceEvidence, for clientID: UUID, observing heads: Set<UUID>,
                             id: UUID, in db: Database) throws {
        let history = try History(clientID: clientID, in: db)
        let overrides = Dictionary(uniqueKeysWithValues: choice.scope.fields.map { ($0, choice.chosen) })
        let selected = try history.project(heads, choosing: overrides, revisionID: id, in: db)
        guard let predecessor = (heads.contains(choice.chosen) ? choice.chosen : heads.min(by: ordered)) else {
            throw PracticeRevisionConflict.headsChanged
        }
        try db.execute(sql: """
            INSERT INTO client_profile_op (id, client_id, predecessor_id, name, active_from, inactive_from, details)
            VALUES (?, ?, ?, ?, ?, ?, ?)
            """, arguments: [id, clientID, predecessor, selected.profile.client.name,
                             selected.profile.client.activeFrom, selected.profile.client.inactiveFrom, selected.raw])
        try RevisionStream.profile.attach(heads.subtracting([predecessor]), to: id, in: db)
        try record(choice, for: id, in: db)
        try refresh(clientID, in: db)
        try db.execute(sql: "INSERT INTO practice_data_outbox (client_op_id) VALUES (?)", arguments: [id])
        try PracticeProfileSyncOutbox.enroll(id, in: db)
    }

    static func savedChoice(_ id: UUID, for clientID: UUID, evidence choice: ClientProfileChoiceEvidence,
                            heads: Set<UUID>, in db: Database) throws -> Bool {
        guard let wire = try PracticeProfileSyncWire.storedRevision(id, in: db) else { return false }
        guard wire.clientID == clientID, Set(wire.parents) == heads, wire.choice == choice else {
            throw PracticeRevisionConflict.headsChanged
        }
        return true
    }

    static func otherChoice(for clientID: UUID, choosing chosen: UUID, observing heads: Set<UUID>,
                            in db: Database) throws -> ClientProfileChoiceEvidence {
        guard try RevisionStream.profile.headIDs(for: clientID, in: db) == heads else {
            throw PracticeRevisionConflict.headsChanged
        }
        let history = try History(clientID: clientID, in: db)
        let frontier = history.projection.frontier(for: heads)
        let alternatives = history.projection.alternatives(for: .other, in: frontier)
        guard alternatives.count > 1, alternatives.contains(where: { $0.first == chosen }) else {
            throw PracticeRevisionConflict.headsChanged
        }
        return ClientProfileChoiceEvidence(scope: .other, chosen: chosen, reviewed: frontier[.other].sorted(by: ordered))
    }

    private static func ordered(_ lhs: UUID, _ rhs: UUID) -> Bool { lhs.uuidString < rhs.uuidString }
}

extension PracticeStore {
    public func clientProfileReview(for clientID: UUID) throws -> ClientProfileConflictReviewSnapshot {
        try db.read { try ClientProfileConflictRecords.review(for: clientID, in: $0) }
    }

    public func clientProfileFieldReviews(for clientID: UUID) throws -> [ClientProfileFieldReview] {
        try clientProfileReview(for: clientID).fieldReviews
    }

    public func resolveClientProfileField(_ clientID: UUID, choosing chosen: UUID, in review: ClientProfileFieldReview,
                                          id: UUID = UUID()) throws {
        guard review.options.contains(where: { $0.revisionID == chosen }) else { throw PracticeRevisionConflict.headsChanged }
        let choice = ClientProfileChoiceEvidence(scope: review.field == .name ? .name : .phone, chosen: chosen,
            reviewed: review.options.flatMap(\.sourceRevisionIDs).sorted { $0.uuidString < $1.uuidString })
        try db.write { db in
            if try ClientProfileConflictRecords.savedChoice(id, for: clientID, evidence: choice,
                                                           heads: review.observedHeads, in: db) { return }
            guard try ClientProfileConflictRecords.review(for: clientID, in: db).fieldReviews.contains(review)
            else { throw PracticeRevisionConflict.headsChanged }
            try ClientProfileConflictRecords.appendChoice(choice, for: clientID, observing: review.observedHeads, id: id, in: db)
            try validateResolvedProfileOwner(clientID, in: db)
        }
    }

    func validateResolvedProfileOwner(_ clientID: UUID, in db: Database) throws {
        let profile = try PracticeDataRecords.profileForDisplay(for: clientID, in: db)
        let today = AppointmentTime.dayKey(now(), in: sessionCalendar)
        if !profile.client.hasProfileConflict, !profile.client.isActive(on: today),
           try GroupRecords.groups(in: db).contains(where: { $0.ownerID == clientID }) {
            throw ClientGroupError.transferGroupOwnershipFirst
        }
    }
}

private extension ClientProfileConflictRecords {
    enum Value: Equatable {
        case name(String, first: String?, last: String?)
        case phone(String?)
        case other(String?, String?, [JSONPart])
    }

    struct JSONPart: Equatable {
        let path: String
        let type: String
        let value: DatabaseValue
    }

    struct Snapshot {
        let id: UUID
        let name: String
        let active: String?
        let inactive: String?
        let raw: Data
        let details: ClientDetails
        let parents: Set<UUID>
        let choice: ClientProfileChoiceEvidence?
        let values: ClientProfileRevisionProjection<Value>.Values
        let hasUnknownDetails: Bool

        init(row: Row, relatedParents: [UUID], in db: Database) throws {
            id = row["id"]
            name = row["name"]
            active = row["active_from"]
            inactive = row["inactive_from"]
            raw = row["details"]
            details = try JSONDecoder().decode(ClientDetails.self, from: raw)
            let primary: UUID? = row["predecessor_id"]
            parents = Set(relatedParents + (primary.map { [$0] } ?? []))
            let evidence: Data? = row["evidence"]
            choice = try evidence.map { try JSONDecoder().decode(ClientProfileChoiceEvidence.self, from: $0) }
            let residual = try Self.residual(raw, in: db)
            hasUnknownDetails = try residual != Self.residual(JSONEncoder().encode(details), in: db)
            values = .init(name: .name(name, first: details.firstName, last: details.lastName),
                           phone: .phone(details.phone), other: .other(active, inactive, residual))
        }

        func text(for field: ClientProfileConflictField) -> String? {
            switch field {
            case .name: name
            case .phone: details.phone
            }
        }

        private static func residual(_ raw: Data, in db: Database) throws -> [JSONPart] {
            try Row.fetchAll(db, sql: """
                SELECT fullkey, type, CASE WHEN type IN ('integer','real') THEN ? -> fullkey ELSE atom END AS value
                FROM json_tree(?)
                WHERE fullkey NOT IN ('$.firstName', '$.lastName', '$.phone')
                ORDER BY fullkey, type, value
                """, arguments: [String(decoding: raw, as: UTF8.self), String(decoding: raw, as: UTF8.self)])
                .map { JSONPart(path: $0["fullkey"], type: $0["type"], value: $0["value"]) }
        }
    }

    struct History {
        let clientID: UUID
        let rootID: UUID
        let snapshots: [UUID: Snapshot]
        let projection: ClientProfileRevisionProjection<Value>

        init(clientID: UUID, validating strict: Set<UUID> = [], in db: Database) throws {
            self.clientID = clientID
            guard let root = try UUID.fetchOne(db, sql: "SELECT id FROM client_revision WHERE client_id = ?", arguments: [clientID])
            else { throw ScheduleError.clientUnavailable }
            rootID = root
            let parentRows = try Row.fetchAll(db, sql: """
                SELECT parent.revision_id, parent.parent_id FROM client_profile_parent parent
                JOIN client_profile_op op ON op.id = parent.revision_id WHERE op.client_id = ?
                """, arguments: [clientID])
            var parents: [UUID: [UUID]] = [:]
            for row in parentRows { parents[row["revision_id"], default: []].append(row["parent_id"]) }
            let rows = try Row.fetchAll(db, sql: """
                SELECT op.*, choice.evidence FROM client_profile_op op
                LEFT JOIN client_profile_choice choice ON choice.revision_id = op.id WHERE op.client_id = ?
                """, arguments: [clientID])
            let history = try rows.map { try Snapshot(row: $0, relatedParents: parents[$0["id"], default: []], in: db) }
            let byID = Dictionary(uniqueKeysWithValues: history.map { ($0.id, $0) })
            snapshots = byID
            guard byID[root]?.parents.isEmpty == true else { throw PracticeProfileSyncError.invalidAncestry(root) }
            var graph = ClientProfileRevisionProjection<Value>()
            var dependencies = Dictionary(uniqueKeysWithValues: history.map { ($0.id, $0.parents.count) })
            var children: [UUID: [UUID]] = [:]
            for node in history {
                for parent in node.parents { children[parent, default: []].append(node.id) }
            }
            var pending = [root]
            var applied = 0
            while let id = pending.popLast(), let node = byID[id] {
                if let choice = node.choice {
                    let frontier = graph.frontier(for: node.parents)
                    for target in choice.scope.fields {
                        let alternatives = graph.alternatives(for: target, in: frontier)
                        guard alternatives.count > 1, choice.reviewed == frontier[target].sorted(by: ordered),
                              alternatives.contains(where: { $0.first == choice.chosen })
                        else { throw PracticeProfileSyncError.invalidAncestry(id) }
                    }
                    for field in ClientProfileRevisionField.allCases {
                        let source = choice.scope.fields.contains(field) ? choice.chosen :
                            graph.source(for: field, in: frontier, root: root)
                        guard node.values[field] == byID[source]?.values[field] else {
                            throw PracticeProfileSyncError.invalidAncestry(id)
                        }
                    }
                } else if strict.contains(id) {
                    let frontier = graph.frontier(for: node.parents)
                    guard ClientProfileRevisionField.allCases.allSatisfy({
                        graph.alternatives(for: $0, in: frontier).count <= 1
                    }) else { throw PracticeProfileSyncError.invalidAncestry(id) }
                }
                graph.append(id, parents: node.parents, values: node.values, writing: node.choice?.scope.fields,
                             retainingUnknownFields: node.hasUnknownDetails)
                applied += 1
                for child in children[id, default: []] {
                    dependencies[child, default: 0] -= 1
                    if dependencies[child] == 0 { pending.append(child) }
                }
            }
            guard applied == history.count else { throw PracticeProfileSyncError.invalidAncestry(root) }
            projection = graph
        }

        func project(_ heads: Set<UUID>, choosing selected: [ClientProfileRevisionField: UUID] = [:],
                     revisionID: UUID? = nil, in db: Database) throws
            -> (profile: ClientProfile, raw: Data, frontier: ClientProfileRevisionProjection<Value>.Frontier) {
            let frontier = projection.frontier(for: heads)
            func value(_ field: ClientProfileRevisionField) throws -> Snapshot {
                let source = selected[field] ?? projection.source(for: field, in: frontier, root: rootID)
                guard let snapshot = snapshots[source] else { throw PracticeRevisionConflict.headsChanged }
                return snapshot
            }
            let name = try value(.name)
            let phone = try value(.phone)
            let other = try value(.other)
            var details = other.details
            details.firstName = name.details.firstName
            details.lastName = name.details.lastName
            details.phone = phone.details.phone
            let raw = try ProfileDetailsJSON.encode(details, retainingRawFieldsFrom: other.raw, in: db)
            let hasConflict = ClientProfileRevisionField.allCases.contains {
                selected[$0] == nil && projection.alternatives(for: $0, in: frontier).count > 1
            }
            let client = Client(id: clientID, name: name.name, activeFrom: other.active, inactiveFrom: other.inactive,
                                archivePeriods: details.archivePeriods ?? [], nickname: details.nickname,
                                hasProfileConflict: hasConflict)
            return (ClientProfile(client: client, details: details, revisionID: revisionID ?? token(for: heads)), raw, frontier)
        }

        private func token(for heads: Set<UUID>) -> UUID {
            if heads.count == 1, let head = heads.first { return head }
            // Forms need one stable revision token. Sync and backup keep the
            // actual revisions and edges instead of storing this identifier.
            var bytes = Array(SHA256.hash(data: Data(heads.map(\.uuidString).sorted().joined().utf8)).prefix(16))
            bytes[6] = (bytes[6] & 0x0F) | 0x80
            bytes[8] = (bytes[8] & 0x3F) | 0x80
            return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                               bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
        }
    }
}
