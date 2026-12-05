import Foundation
import GRDB
import SlotItDomain

public struct GroupOwnerEligibilityConflict: Equatable, Identifiable, Sendable {
    public struct AffectedGroup: Equatable, Identifiable, Sendable {
        public struct OwnerOption: Equatable, Identifiable, Sendable {
            public let id: UUID
            public let name: String
        }

        public let id: UUID
        public let name: String
        public let eligibleOwners: [OwnerOption]
        public let isFoundingOwner: Bool
        let observedHeads: [UUID]
    }

    public enum Choice: Equatable, Sendable {
        case keepTransfer
        case keepArchive(owners: [UUID: UUID])
    }

    public let id: UUID
    public let clientID: UUID
    public let clientName: String
    public let archiveDate: String
    public let affectedGroups: [AffectedGroup]
    let archiveRevisionID: UUID
    let profileHeads: [UUID]
    let decisionHeads: [UUID]
}

struct GroupOwnerEligibilityWitness: Equatable, Codable {
    let ownerID: UUID
    let profileHeads: [UUID]
    let civilDate: String
    let profileChoices: [UUID]?
    let groupChoices: [UUID]?

    static func capture(ownerID: UUID, on date: String, for groupID: UUID? = nil, in db: Database) throws -> Self {
        let profileChoices = try PracticeGroupOwnerEligibilitySync.activeProfileChoices(ownerID, in: db)
        let groupChoices = try groupID.map { try PracticeGroupOwnerEligibilitySync.activeGroupChoices($0, in: db) } ?? []
        return try Self(ownerID: ownerID, profileHeads: PracticeGroupOwnerEligibilitySync.profileHeads(ownerID, in: db), civilDate: date,
                        profileChoices: profileChoices.isEmpty ? nil : profileChoices, groupChoices: groupChoices.isEmpty ? nil : groupChoices)
    }

    func isReady(in db: Database) throws -> Bool {
        guard try PracticeGroupOwnerEligibilitySync.profileWitnesses(profileHeads, clientID: ownerID, in: db),
              let reversedDates = try PracticeGroupOwnerEligibilitySync.observedReversedDates(profileChoices ?? [], clientID: ownerID, in: db),
              try PracticeGroupOwnerEligibilitySync.choiceWitnesses(groupChoices ?? [], in: db) else { return false }
        let profile = try ClientProfileConflictRecords.historicalProfile(for: ownerID, at: Set(profileHeads), in: db)
        let dates = profile.details.archivePeriods?.filter { $0.restoredFrom != nil || !reversedDates.contains($0.archivedFrom) } ?? []
        let witnessed = Client(id: ownerID, name: profile.client.name, activeFrom: profile.client.activeFrom,
                              inactiveFrom: profile.client.inactiveFrom, archivePeriods: dates,
                              hasProfileConflict: profile.client.hasProfileConflict)
        guard witnessed.isActive(on: civilDate) else { throw PracticeSyncImportError.unsupportedPayload }
        return true
    }
}

struct GroupOwnerArchiveWitness: Equatable, Codable {
    struct Group: Equatable, Codable {
        let id: UUID
        let heads: [UUID]
        let ownerChoices: [UUID]?
    }

    let civilDate: String
    let groups: [Group]
    let priorTransferChoices: [UUID]?

    static func capture(_ clientID: UUID, date: String, in db: Database) throws -> Self {
        let groups = try GroupRecords.groups(in: db).filter { $0.members.contains { $0.id == clientID } }
        let prior = try PracticeGroupOwnerEligibilitySync.activeProfileChoices(clientID, archiveDate: date, in: db)
        return try Self(civilDate: date, groups: groups.map {
            let choices = try PracticeGroupOwnerEligibilitySync.activeGroupChoices($0.id, in: db)
            return try Group(id: $0.id, heads: GroupRecords.headIDs(for: $0.id, in: db).sorted(by: GroupMetadataHistory.less),
                             ownerChoices: choices.isEmpty ? nil : choices)
        }, priorTransferChoices: prior.isEmpty ? nil : prior)
    }

    func isReady(clientID: UUID, in db: Database) throws -> Bool {
        guard let dates = try PracticeGroupOwnerEligibilitySync.observedReversedDates(priorTransferChoices ?? [], clientID: clientID, in: db)
        else { return false }
        guard dates.isEmpty || dates == [civilDate] else { throw PracticeSyncImportError.unsupportedPayload }
        for group in groups {
            let choices = group.ownerChoices ?? []
            guard try PracticeGroupOwnerEligibilitySync.groupWitnesses(group.heads, groupID: group.id, in: db),
                  try PracticeGroupOwnerEligibilitySync.choiceWitnesses(choices, in: db) else { return false }
            let history = try GroupMetadataHistory(groupID: group.id, in: db)
            guard let structure = history.visibleStructure(for: Set(group.heads)),
                  try PracticeGroupOwnerEligibilitySync.historicalOwner(group.id, rawOwner: structure.ownerID,
                                                                       choices: choices, in: db) != clientID else {
                throw PracticeProfileSyncError.inactiveGroupOwner(clientID)
            }
        }
        return true
    }
}

enum PracticeGroupOwnerEligibilitySync {
    static let recordType = "group-owner-eligibility-choice-v1"
    static let migration = "group-owner-eligibility-choices"
    static let table = "group_owner_eligibility_choice"
    static let outbox = "group_owner_eligibility_outbox"
    static let rawProfiles = "group_owner_eligibility_raw_client"
    private static let headsView = "group_owner_eligibility_choice_head"
    private static let ancestryView = "group_owner_eligibility_choice_ancestry"
    private static let effectiveView = "group_owner_eligibility_effective_choice"

    private struct Wire: Codable {
        struct Group: Codable {
            let id: UUID
            let heads: [UUID]
            let owner: GroupOwnerEligibilityWitness?
        }
        struct Decision: Equatable, Codable {
            struct Owner: Equatable, Codable {
                let groupID: UUID
                let ownerID: UUID
            }
            let keepTransfer: Bool
            let owners: [Owner]
        }
        let clientID: UUID
        let archiveID: UUID
        let archiveDate: String
        let profileHeads: [UUID]
        let parents: [UUID]
        let groups: [Group]
        let decision: Decision

        func payload() throws -> String {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            return String(decoding: try encoder.encode(self), as: UTF8.self)
        }

        static func decode(_ payload: String, id: UUID, zone: TimeZone) throws -> Self {
            guard let wire = try? JSONDecoder().decode(Self.self, from: Data(payload.utf8)),
                  !wire.parents.contains(id), !wire.profileHeads.isEmpty, !wire.groups.isEmpty,
                  wire.parents == Array(Set(wire.parents)).sorted(by: GroupMetadataHistory.less),
                  wire.profileHeads == Array(Set(wire.profileHeads)).sorted(by: GroupMetadataHistory.less),
                  wire.groups.map(\.id) == Array(Set(wire.groups.map(\.id))).sorted(by: GroupMetadataHistory.less),
                  wire.groups.allSatisfy({ !$0.heads.isEmpty && $0.heads == Array(Set($0.heads)).sorted(by: GroupMetadataHistory.less) }),
                  (try? AppointmentTime(civilDate: wire.archiveDate, minuteOfDay: 720, zone: zone, duration: 1)) != nil,
                  wire.decision.owners.map(\.groupID) == Array(Set(wire.decision.owners.map(\.groupID))).sorted(by: GroupMetadataHistory.less),
                  wire.decision.owners.allSatisfy({ $0.ownerID != wire.clientID }),
                  wire.groups.allSatisfy({ group in
                      wire.decision.keepTransfer ? group.owner == nil : group.owner.map { owner in
                          wire.decision.owners.contains { $0.groupID == group.id && $0.ownerID == owner.ownerID }
                      } == true
                  })
            else { throw PracticeSyncImportError.unsupportedPayload }
            return wire
        }
    }

    static func migrate(_ db: Database) throws {
        try db.execute(sql: """
            ALTER TABLE client_profile_op ADD COLUMN owner_archive_witness BLOB;
            ALTER TABLE client_group_revision ADD COLUMN owner_eligibility_witness BLOB;
            CREATE TABLE \(table) (
                id TEXT PRIMARY KEY NOT NULL,
                client_id TEXT NOT NULL REFERENCES client_revision(client_id),
                archive_id TEXT NOT NULL REFERENCES client_profile_op(id),
                archive_date TEXT NOT NULL,
                payload TEXT NOT NULL
            );
            CREATE INDEX group_owner_eligibility_archive ON \(table)(client_id, archive_date);
            CREATE TABLE \(outbox) (op_id TEXT PRIMARY KEY NOT NULL REFERENCES \(table)(id));
            CREATE VIEW \(headsView) AS
                SELECT candidate.* FROM \(table) candidate
                WHERE NOT EXISTS (
                    SELECT 1 FROM \(table) successor, json_each(successor.payload, '$.parents') parent
                    WHERE successor.client_id = candidate.client_id AND successor.archive_date = candidate.archive_date
                      AND \(PracticeStandingCommandProjection.normalizedID("candidate.id")) = lower(replace(parent.value, '-', ''))
                );
            CREATE VIEW \(ancestryView) AS
                WITH RECURSIVE history(descendant_id, ancestor_id) AS (
                    SELECT id, id FROM \(table)
                    UNION
                    SELECT history.descendant_id, predecessor.id FROM history
                    JOIN \(table) current ON current.id = history.ancestor_id
                    JOIN json_each(current.payload, '$.parents') parent
                    JOIN \(table) predecessor ON \(PracticeStandingCommandProjection.normalizedID("predecessor.id")) = lower(replace(parent.value, '-', ''))
                ) SELECT * FROM history;
            CREATE VIEW \(effectiveView) AS
                WITH common AS (
                    SELECT candidate.* FROM \(table) candidate WHERE NOT EXISTS (
                        SELECT 1 FROM \(headsView) head
                        WHERE head.client_id = candidate.client_id AND head.archive_date = candidate.archive_date
                          AND NOT EXISTS (SELECT 1 FROM \(ancestryView) ancestry
                                          WHERE ancestry.descendant_id = head.id AND ancestry.ancestor_id = candidate.id)
                    )
                ), common_heads AS (
                    SELECT candidate.* FROM common candidate WHERE NOT EXISTS (
                        SELECT 1 FROM common successor JOIN \(ancestryView) relation ON relation.descendant_id = successor.id
                        WHERE successor.id != candidate.id AND relation.ancestor_id = candidate.id
                    )
                ), current_agreement AS (
                    SELECT head.* FROM \(headsView) head
                    WHERE \(PracticeStandingCommandProjection.normalizedID("head.id")) = (
                        SELECT MIN(\(PracticeStandingCommandProjection.normalizedID("other.id"))) FROM \(headsView) other
                        WHERE other.client_id = head.client_id AND other.archive_date = head.archive_date
                        HAVING COUNT(DISTINCT json_extract(other.payload, '$.decision')) = 1
                    )
                ) SELECT * FROM current_agreement UNION ALL
                SELECT prior.* FROM common_heads prior WHERE NOT EXISTS (
                    SELECT 1 FROM current_agreement result WHERE result.client_id = prior.client_id AND result.archive_date = prior.archive_date
                ) AND \(PracticeStandingCommandProjection.normalizedID("prior.id")) = (
                    SELECT MIN(\(PracticeStandingCommandProjection.normalizedID("other.id"))) FROM common_heads other
                    WHERE other.client_id = prior.client_id AND other.archive_date = prior.archive_date
                    HAVING COUNT(DISTINCT json_extract(other.payload, '$.decision')) = 1
                );
            DROP VIEW current_client;
            CREATE VIEW \(rawProfiles) AS
                SELECT revision_id, client_id, name, active_from, inactive_from, details, has_profile_conflict
                FROM client_profile_projection
                UNION ALL
                SELECT revision_id, client_id, name, active_from, inactive_from, details, has_profile_conflict
                FROM client_profile_snapshot base
                WHERE NOT EXISTS (SELECT 1 FROM client_profile_projection p WHERE p.client_id = base.client_id);
            CREATE VIEW current_client AS
                SELECT revision_id, client_id, name, active_from, inactive_from,
                    CAST(CASE WHEN NOT EXISTS (
                        SELECT 1 FROM \(effectiveView) picked
                        WHERE picked.client_id = base.client_id AND json_extract(picked.payload, '$.decision.keepTransfer')
                    ) OR json_type(CAST(details AS TEXT), '$.archivePeriods') IS NULL THEN details ELSE (
                        SELECT CASE WHEN count(*) = 0 THEN json_remove(CAST(base.details AS TEXT), '$.archivePeriods')
                            ELSE json_set(CAST(base.details AS TEXT), '$.archivePeriods', json_group_array(json(period.value))) END
                        FROM json_each(CAST(base.details AS TEXT), '$.archivePeriods') period
                        WHERE json_extract(period.value, '$.restoredFrom') IS NOT NULL OR NOT EXISTS (
                            SELECT 1 FROM \(effectiveView) picked WHERE picked.client_id = base.client_id
                              AND json_extract(picked.payload, '$.decision.keepTransfer')
                              AND picked.archive_date = json_extract(period.value, '$.archivedFrom')
                              AND NOT EXISTS (
                                SELECT 1 FROM client_profile_op later,
                                  json_each(CAST(later.owner_archive_witness AS TEXT), '$.priorTransferChoices') observed
                                JOIN \(table) previously_picked ON \(PracticeStandingCommandProjection.normalizedID("previously_picked.id")) = lower(replace(observed.value, '-', ''))
                                WHERE later.client_id = base.client_id AND previously_picked.archive_id = picked.archive_id
                                  AND json_extract(CAST(later.owner_archive_witness AS TEXT), '$.civilDate') = picked.archive_date
                              )
                        )
                    ) END AS BLOB) AS details, has_profile_conflict FROM \(rawProfiles) base;
            """)
    }

    static func profileHeads(_ clientID: UUID, in db: Database) throws -> [UUID] {
        try RevisionStream.profile.headIDs(for: clientID, in: db).sorted(by: GroupMetadataHistory.less)
    }

    static func hasWitnessedArchive(_ clientID: UUID, on date: String, in db: Database) throws -> Bool {
        try Bool.fetchOne(db, sql: """
            SELECT EXISTS(SELECT 1 FROM client_profile_op archived JOIN current_client current ON current.client_id = archived.client_id,
                json_each(CAST(current.details AS TEXT), '$.archivePeriods') period
                WHERE archived.client_id = ? AND archived.owner_archive_witness IS NOT NULL
                  AND json_extract(CAST(archived.owner_archive_witness AS TEXT), '$.civilDate') = json_extract(period.value, '$.archivedFrom')
                  AND json_extract(period.value, '$.archivedFrom') <= ?
                  AND (json_extract(period.value, '$.restoredFrom') IS NULL OR json_extract(period.value, '$.restoredFrom') > ?))
            """, arguments: [clientID, date, date]) == true
    }

    static func profileWitnesses(_ ids: [UUID], clientID: UUID, in db: Database) throws -> Bool {
        try witnesses(ids, table: "client_profile_op", subject: "client_id", subjectID: clientID, in: db)
    }

    static func groupWitnesses(_ ids: [UUID], groupID: UUID, in db: Database) throws -> Bool {
        try witnesses(ids, table: "client_group_revision", subject: "group_id", subjectID: groupID, in: db)
    }

    private static func witnesses(_ ids: [UUID], table: String, subject: String, subjectID: UUID, in db: Database) throws -> Bool {
        guard !ids.isEmpty else { throw PracticeSyncImportError.unsupportedPayload }
        for id in ids {
            guard let stored = try UUID.fetchOne(db, sql: "SELECT \(subject) FROM \(table) WHERE id = ?", arguments: [id]),
                  try !PracticeBookingSync.isQuarantined(id, in: db) else { return false }
            guard stored == subjectID else { throw PracticeSyncImportError.unsupportedPayload }
        }
        return true
    }

    static func effectiveOwner(groupID: UUID, rawOwner: UUID?, in db: Database) throws -> UUID? {
        guard let rawOwner else { return nil }
        let selected = try activeGroupChoiceRows(groupID, rawOwner: rawOwner, in: db)
        let candidates = try Set(selected.flatMap { row -> [UUID] in
            let wire = try JSONDecoder().decode(Wire.self, from: Data((row["payload"] as String).utf8))
            return wire.decision.owners.filter { $0.groupID == groupID }.map(\.ownerID)
        })
        guard candidates.count == 1, let replacement = candidates.first,
              try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM client_group_member WHERE group_id = ? AND client_id = ?)",
                                arguments: [groupID, replacement]) == true else { return rawOwner }
        return replacement
    }

    private static func activeGroupChoiceRows(_ groupID: UUID, rawOwner: UUID, in db: Database) throws -> [Row] {
        try Row.fetchAll(db, sql: """
            SELECT choice.id, choice.payload FROM \(effectiveView) choice, json_each(choice.payload, '$.decision.owners') owner
            WHERE choice.client_id = ? AND lower(json_extract(owner.value, '$.groupID')) = lower(?)
              AND NOT EXISTS (SELECT 1 FROM client_group_revision revision,
                    json_each(CAST(revision.owner_eligibility_witness AS TEXT), '$.groupChoices') observed
                    JOIN \(ancestryView) ancestry ON ancestry.descendant_id = choice.id
                      AND \(PracticeStandingCommandProjection.normalizedID("ancestry.ancestor_id")) = lower(replace(observed.value, '-', ''))
                    JOIN \(table) prior ON prior.id = ancestry.ancestor_id
                    JOIN json_each(prior.payload, '$.decision.owners') prior_owner
                    WHERE revision.group_id = ? AND prior_owner.value = owner.value)
            """, arguments: [rawOwner, groupID.uuidString, groupID])
    }

    static func activeProfileChoices(_ clientID: UUID, in db: Database) throws -> [UUID] {
        try UUID.fetchAll(db, sql: "SELECT id FROM \(effectiveView) WHERE client_id = ? AND json_extract(payload, '$.decision.keepTransfer')",
                          arguments: [clientID]).sorted(by: GroupMetadataHistory.less)
    }

    static func activeProfileChoices(_ clientID: UUID, archiveDate: String, in db: Database) throws -> [UUID] {
        try UUID.fetchAll(db, sql: """
            SELECT id FROM \(effectiveView) WHERE client_id = ? AND archive_date = ? AND json_extract(payload, '$.decision.keepTransfer')
            """, arguments: [clientID, archiveDate]).sorted(by: GroupMetadataHistory.less)
    }

    static func activeGroupChoices(_ groupID: UUID, in db: Database) throws -> [UUID] {
        let history = try GroupMetadataHistory(groupID: groupID, in: db)
        guard let raw = history.projectedStructure(for: history.heads)?.ownerID else { return [] }
        return try activeGroupChoiceRows(groupID, rawOwner: raw, in: db).map { $0["id"] as UUID }.sorted(by: GroupMetadataHistory.less)
    }

    static func historicalOwner(_ groupID: UUID, rawOwner: UUID?, choices: [UUID], in db: Database) throws -> UUID? {
        let replacements = try Set(choices.map { id in
            guard let payload = try String.fetchOne(db, sql: "SELECT payload FROM \(table) WHERE id = ? AND client_id = ?",
                                                    arguments: [id, rawOwner]),
                  let selected = try JSONDecoder().decode(Wire.self, from: Data(payload.utf8))
                    .decision.owners.first(where: { $0.groupID == groupID }) else { throw PracticeSyncImportError.unsupportedPayload }
            return selected.ownerID
        })
        return replacements.count == 1 ? replacements.first : rawOwner
    }

    static func choiceWitnesses(_ ids: [UUID], in db: Database) throws -> Bool {
        try ids.allSatisfy { id in
            try !PracticeBookingSync.isQuarantined(id, in: db) &&
                Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM \(table) WHERE id = ?)", arguments: [id]) == true
        }
    }

    static func observedReversedDates(_ ids: [UUID], clientID: UUID, in db: Database) throws -> Set<String>? {
        guard try choiceWitnesses(ids, in: db) else { return nil }
        return try Set(ids.map { id in
            guard let date = try String.fetchOne(db, sql: """
                SELECT archive_date FROM \(table) WHERE id = ? AND client_id = ? AND json_extract(payload, '$.decision.keepTransfer')
                """, arguments: [id, clientID]) else { throw PracticeSyncImportError.unsupportedPayload }
            return date
        })
    }

    private static func reviewHeads(_ clientID: UUID, archiveDate: String, in db: Database) throws -> [UUID] {
        try UUID.fetchAll(db, sql: "SELECT id FROM \(headsView) WHERE client_id = ? AND archive_date = ?",
                          arguments: [clientID, archiveDate]).sorted(by: GroupMetadataHistory.less)
    }

    private static func archiveOrigin(_ clientID: UUID, on date: String, at heads: [UUID], in db: Database) throws -> UUID? {
        let witnesses = try Set(UUID.fetchAll(db, sql: """
            SELECT id FROM client_profile_op WHERE client_id = ?
              AND json_extract(CAST(owner_archive_witness AS TEXT), '$.civilDate') = ?
            """, arguments: [clientID, date]))
        guard !witnesses.isEmpty else { return nil }
        return try ClientProfileConflictRecords.archiveOrigin(for: clientID, on: date, at: Set(heads), among: witnesses, in: db)
    }

    static func reviews(on date: String, in db: Database) throws -> [GroupOwnerEligibilityConflict] {
        let groups = try GroupRecords.groups(in: db)
        let byOwner = Dictionary(grouping: groups, by: \.ownerID)
        return try byOwner.compactMap { owner, affected in
            guard let clientID = owner else { return nil }
            let current = try PracticeDataRecords.profileForDisplay(for: clientID, in: db)
            guard let period = current.details.archivePeriods?.last, period.restoredFrom == nil else { return nil }
            let nativeReview = try ClientProfileConflictRecords.review(for: clientID, in: db)
            guard !nativeReview.fieldReviews.contains(where: { $0.field.changesEligibility }) else { return nil }
            let profileHeads = try profileHeads(clientID, in: db)
            let archiveDate = period.archivedFrom
            guard let archiveID = try archiveOrigin(clientID, on: archiveDate, at: profileHeads, in: db) else { return nil }
            let id = ScheduleIdentity.version5(namespace: clientID, name: "owner-archive:\(archiveDate)")
            let heads = try reviewHeads(clientID, archiveDate: archiveDate, in: db)
            let affectedGroups = try affected.map { group in
                let history = try GroupMetadataHistory(groupID: group.id, in: db)
                return try GroupOwnerEligibilityConflict.AffectedGroup(id: group.id, name: group.roster.name,
                    eligibleOwners: group.members.filter { $0.id != clientID && $0.isActive(on: date) }.map { .init(id: $0.id, name: $0.name) },
                    isFoundingOwner: history.revisions[history.root]?.ownerID == clientID,
                    observedHeads: GroupRecords.headIDs(for: group.id, in: db).sorted(by: GroupMetadataHistory.less))
            }
            return .init(id: id, clientID: clientID, clientName: current.client.name, archiveDate: archiveDate,
                         affectedGroups: affectedGroups, archiveRevisionID: archiveID, profileHeads: profileHeads, decisionHeads: heads)
        }.sorted { ($0.archiveDate, $0.id.uuidString) < ($1.archiveDate, $1.id.uuidString) }
    }

    static func resolve(_ review: GroupOwnerEligibilityConflict, choice: GroupOwnerEligibilityConflict.Choice,
                        on date: String, zone: TimeZone, in db: Database) throws -> UUID {
        guard try reviews(on: date, in: db).contains(review) else { throw ClientGroupError.groupChanged }
        let groups = review.affectedGroups.sorted { GroupMetadataHistory.less($0.id, $1.id) }
        let inherited = try agreedDecision(for: review.decisionHeads, in: db)?.owners ?? []
        let scopes: [Wire.Group]
        let decision: Wire.Decision
        switch choice {
        case .keepTransfer:
            scopes = groups.map { .init(id: $0.id, heads: $0.observedHeads, owner: nil) }
            decision = .init(keepTransfer: true, owners: inherited)
        case .keepArchive(let owners):
            guard Set(owners.keys) == Set(groups.map(\.id)) else { throw ClientGroupError.chooseGroupOwner }
            scopes = try groups.map { group in
                guard let owner = owners[group.id], group.eligibleOwners.contains(where: { $0.id == owner })
                else { throw ClientGroupError.memberUnavailable }
                return try .init(id: group.id, heads: group.observedHeads, owner: .capture(ownerID: owner, on: date, in: db))
            }
            let replacements: [Wire.Decision.Owner] = scopes.compactMap { group in
                group.owner.map { .init(groupID: group.id, ownerID: $0.ownerID) }
            }
            decision = .init(keepTransfer: false, owners: merging(inherited, with: replacements))
        }
        let wire = Wire(clientID: review.clientID, archiveID: review.archiveRevisionID, archiveDate: review.archiveDate,
                        profileHeads: review.profileHeads, parents: review.decisionHeads, groups: scopes, decision: decision)
        let id = UUID()
        let payload = try wire.payload()
        _ = try Wire.decode(payload, id: id, zone: zone)
        guard try ready(wire, in: db) else { throw ClientGroupError.groupChanged }
        try insert(wire, id: id, payload: payload, in: db)
        try db.execute(sql: "INSERT INTO \(outbox) VALUES (?)", arguments: [id])
        if let binding = try PracticeSoloPrepaidAttendanceSyncInbox.acceptedBinding(in: db) {
            try PracticeBookingSync.requireActiveBinding(binding, in: db)
            try PracticeBookingSync.remember(entry(id, payload: payload, binding: binding), asQuarantined: false, in: db)
        }
        return id
    }

    private static func ready(_ wire: Wire, in db: Database) throws -> Bool {
        guard try profileWitnesses(wire.profileHeads + [wire.archiveID], clientID: wire.clientID, in: db) else { return false }
        guard try archiveOrigin(wire.clientID, on: wire.archiveDate, at: wire.profileHeads, in: db) == wire.archiveID else {
            throw PracticeSyncImportError.unsupportedPayload
        }
        for parent in wire.parents {
            guard let record = try Row.fetchOne(db, sql: "SELECT client_id, archive_date FROM \(table) WHERE id = ?", arguments: [parent]),
                  try !PracticeBookingSync.isQuarantined(parent, in: db) else { return false }
            guard wire.clientID == (record["client_id"] as UUID), wire.archiveDate == (record["archive_date"] as String)
            else { throw PracticeSyncImportError.unsupportedPayload }
        }
        for group in wire.groups {
            guard try groupWitnesses(group.heads, groupID: group.id, in: db),
                  try group.owner?.isReady(in: db) != false else { return false }
            let history = try GroupMetadataHistory(groupID: group.id, in: db)
            guard let observed = history.projectedStructure(for: Set(group.heads)), observed.ownerID == wire.clientID,
                  !observed.members.isEmpty,
                  group.owner.map({ witness in observed.members.contains { $0.clientID == witness.ownerID } }) != false
            else { throw PracticeSyncImportError.unsupportedPayload }
        }
        let inherited = try agreedDecision(for: wire.parents, in: db)?.owners ?? []
        let replacements: [Wire.Decision.Owner] = wire.groups.compactMap { group in
            group.owner.map { .init(groupID: group.id, ownerID: $0.ownerID) }
        }
        guard wire.decision.owners == merging(inherited, with: replacements) else { throw PracticeSyncImportError.unsupportedPayload }
        return true
    }

    private static func merging(_ prior: [Wire.Decision.Owner], with replacements: [Wire.Decision.Owner]) -> [Wire.Decision.Owner] {
        let replaced = Set(replacements.map(\.groupID))
        return (prior.filter { !replaced.contains($0.groupID) } + replacements).sorted { GroupMetadataHistory.less($0.groupID, $1.groupID) }
    }

    private static func agreedDecision(for heads: [UUID], in db: Database) throws -> Wire.Decision? {
        guard let first = heads.first else { return nil }
        func wire(_ id: UUID) throws -> Wire {
            guard let payload = try String.fetchOne(db, sql: "SELECT payload FROM \(table) WHERE id = ?", arguments: [id])
            else { throw PracticeSyncImportError.unsupportedPayload }
            return try JSONDecoder().decode(Wire.self, from: Data(payload.utf8))
        }
        let headDecisions = try heads.map { try wire($0).decision }
        if let first = headDecisions.first, headDecisions.allSatisfy({ $0 == first }) { return first }
        var common = try Set(UUID.fetchAll(db, sql: "SELECT ancestor_id FROM \(ancestryView) WHERE descendant_id = ?", arguments: [first]))
        for head in heads.dropFirst() {
            let ancestors = try UUID.fetchAll(db, sql: "SELECT ancestor_id FROM \(ancestryView) WHERE descendant_id = ?", arguments: [head])
            common.formIntersection(ancestors)
        }
        let predecessors = try common.flatMap { try wire($0).parents }
        let prior = try common.subtracting(predecessors).map { try wire($0).decision }
        guard let first = prior.first, prior.allSatisfy({ $0 == first }) else { return nil }
        return first
    }

    static func pending(for binding: PracticeSyncBinding, in db: Database) throws -> [PracticeSyncStoredOperation] {
        try PracticeBookingSync.requireActiveBinding(binding, in: db)
        let rows = try Row.fetchAll(db, sql: "SELECT saved.id, saved.payload FROM \(outbox) pending JOIN \(table) saved ON saved.id = pending.op_id ORDER BY saved.id")
        return try rows.compactMap { row in
            let id: UUID = row["id"]
            guard try !PracticeBookingSync.isQuarantined(id, in: db) else { return nil }
            return entry(id, payload: row["payload"], binding: binding)
        }
    }

    static func acknowledgeExact(_ receipts: [PracticeSyncStoredOperation], for binding: PracticeSyncBinding, in db: Database) throws {
        for receipt in receipts {
            try PracticeBookingSync.requireAddress(receipt, for: binding)
            let id = receipt.operation.id
            guard let payload = try String.fetchOne(db, sql: "SELECT saved.payload FROM \(outbox) pending JOIN \(table) saved ON saved.id = pending.op_id WHERE saved.id = ?", arguments: [id]) else { continue }
            guard entry(id, payload: payload, binding: binding) == receipt else { throw PracticeSyncError.operationIdentityCollision }
            if try !PracticeBookingSync.isQuarantined(id, in: db) {
                try db.execute(sql: "DELETE FROM \(outbox) WHERE op_id = ?", arguments: [id])
            }
        }
    }

    static func remember(_ entries: [PracticeSyncStoredOperation], for binding: PracticeSyncBinding, zone: TimeZone, in db: Database) throws {
        for receipt in entries {
            try PracticeBookingSync.requireAddress(receipt, for: binding)
            let id = receipt.operation.id
            _ = try Wire.decode(receipt.operation.payloadJSON, id: id, zone: zone)
            let variants = try PracticeBookingSync.variants(for: id, in: db)
            if variants.contains(receipt) { continue }
            if let prior = variants.first {
                try PracticeBookingSync.quarantine(prior, and: receipt, for: binding, in: db)
            } else if let payload = try String.fetchOne(db, sql: "SELECT payload FROM \(table) WHERE id = ?", arguments: [id]),
                      entry(id, payload: payload, binding: binding) != receipt {
                try PracticeBookingSync.quarantine(entry(id, payload: payload, binding: binding), and: receipt, for: binding, in: db)
            } else {
                guard id != binding.practiceID, try !PracticeStore.containsBaselineOperationID(id, in: db) else {
                    throw PracticeSyncError.operationIdentityCollision
                }
                try PracticeBookingSync.remember(receipt, asQuarantined: false, in: db)
            }
        }
    }

    static func applyReady(for binding: PracticeSyncBinding, zone: TimeZone, in db: Database) throws -> Int {
        let records = try Data.fetchAll(db, sql: """
            SELECT received.envelope FROM practice_sync_received received
            WHERE NOT quarantined AND json_extract(CAST(received.envelope AS TEXT), '$.operation.recordType') = ?
              AND NOT EXISTS (SELECT 1 FROM \(table) saved WHERE saved.id = received.op_id)
            """, arguments: [recordType]).map { try JSONDecoder().decode(PracticeSyncStoredOperation.self, from: $0) }
        var count = 0
        for record in records {
            try PracticeBookingSync.requireAddress(record, for: binding)
            let id = record.operation.id
            let payload = record.operation.payloadJSON
            let wire = try Wire.decode(payload, id: id, zone: zone)
            if try ready(wire, in: db) {
                try insert(wire, id: id, payload: payload, in: db)
                count += 1
            }
        }
        return count
    }

    static func requirePortableProjection(in db: Database) throws {
        let held = try Bool.fetchOne(db, sql: """
            SELECT EXISTS(SELECT 1 FROM practice_sync_received received
                WHERE json_extract(CAST(received.envelope AS TEXT), '$.operation.recordType') = ?
                  AND (quarantined OR NOT EXISTS(SELECT 1 FROM \(table) saved WHERE saved.id = received.op_id)))
            """, arguments: [recordType])
        guard held != true else { throw PracticeBackupError.groupChangesHeld }
    }

    static func validateRestoredChoices(zone: TimeZone, in db: Database) throws {
        for row in try Row.fetchAll(db, sql: "SELECT * FROM \(table)") {
            let wire = try Wire.decode(row["payload"], id: row["id"], zone: zone)
            guard wire.clientID == (row["client_id"] as UUID), wire.archiveID == (row["archive_id"] as UUID),
                  wire.archiveDate == (row["archive_date"] as String), try ready(wire, in: db) else {
                throw PracticeBackupError.damaged
            }
        }
    }

    private static func insert(_ wire: Wire, id: UUID, payload: String, in db: Database) throws {
        try db.execute(sql: "INSERT INTO \(table) VALUES (?, ?, ?, ?, ?)", arguments: [id, wire.clientID, wire.archiveID, wire.archiveDate, payload])
    }

    private static func entry(_ id: UUID, payload: String, binding: PracticeSyncBinding) -> PracticeSyncStoredOperation {
        .init(operation: .init(id: id, recordType: recordType, payloadJSON: payload), address: binding.address(for: id), isBaseline: false)
    }
}

extension PracticeStore {
    public func groupOwnerEligibilityConflicts() throws -> [GroupOwnerEligibilityConflict] {
        let date = AppointmentTime.dayKey(now(), in: sessionCalendar)
        return try db.read { try PracticeGroupOwnerEligibilitySync.reviews(on: date, in: $0) }
    }

    @discardableResult
    public func resolveGroupOwnerEligibilityConflict(_ review: GroupOwnerEligibilityConflict,
                                                     choice: GroupOwnerEligibilityConflict.Choice) throws -> UUID {
        let date = AppointmentTime.dayKey(now(), in: sessionCalendar)
        return try db.write { try PracticeGroupOwnerEligibilitySync.resolve(review, choice: choice, on: date, zone: timeZone, in: $0) }
    }
}
