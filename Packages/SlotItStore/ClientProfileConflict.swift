import CryptoKit
import Foundation
import GRDB
import SlotItDomain

public enum ClientProfileConflictField: Hashable, Sendable {
    case name, firstName, lastName, phone, email, nickname, birthday, notes, pricePlan, sessionLength, noCharge
    case addressLine1, addressLine2, city, postalCode
    case activeFrom, inactiveFrom, archivePeriods, eligibility
    case reference(UUID), referenceLabel(UUID), referenceTarget(UUID)
    case unknownDetails

    fileprivate static let fixed: [Self] = [
        .name, .firstName, .lastName, .phone, .email, .nickname, .birthday, .notes, .pricePlan, .sessionLength, .noCharge,
        .addressLine1, .addressLine2, .city, .postalCode, .activeFrom, .inactiveFrom, .archivePeriods,
        .eligibility, .unknownDetails
    ]

    // Keep the aggregate writers current so a later removal or invalid date
    // range can be compared against the actual agreed effect.
    fileprivate var writtenFields: Set<Self> {
        switch self {
        case .eligibility: [self, .activeFrom, .inactiveFrom]
        case .activeFrom, .inactiveFrom: [self, .eligibility]
        case .reference(let id): [self, .referenceLabel(id), .referenceTarget(id)]
        case .referenceLabel(let id), .referenceTarget(let id): [self, .reference(id)]
        default: [self]
        }
    }

    var changesEligibility: Bool {
        switch self {
        case .eligibility, .activeFrom, .inactiveFrom, .archivePeriods: true
        default: false
        }
    }

    var requiresFieldReview: Bool {
        switch self {
        case .name, .firstName, .lastName, .phone: true
        default: false
        }
    }
}

extension ClientProfileConflictField: Codable {
    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        let key = try container.decode(String.self)
        if let field = Self.fixed.first(where: { $0.wireKey == key }) {
            self = field
            return
        }
        let parts = key.split(separator: ":", maxSplits: 1)
        if parts.count == 2, let id = UUID(uuidString: String(parts[1])) {
            switch parts[0] {
            case "reference": self = .reference(id); return
            case "referenceLabel": self = .referenceLabel(id); return
            case "referenceTarget": self = .referenceTarget(id); return
            default: break
            }
        }
        throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid client profile field")
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(wireKey)
    }

    private var wireKey: String {
        switch self {
        case .name: "name"
        case .firstName: "firstName"
        case .lastName: "lastName"
        case .phone: "phone"
        case .email: "email"
        case .nickname: "nickname"
        case .birthday: "birthday"
        case .notes: "notes"
        case .pricePlan: "pricePlan"
        case .sessionLength: "sessionLength"
        case .noCharge: "noCharge"
        case .addressLine1: "addressLine1"
        case .addressLine2: "addressLine2"
        case .city: "city"
        case .postalCode: "postalCode"
        case .activeFrom: "activeFrom"
        case .inactiveFrom: "inactiveFrom"
        case .archivePeriods: "archivePeriods"
        case .eligibility: "eligibility"
        case .reference(let id): "reference:\(id.uuidString)"
        case .referenceLabel(let id): "referenceLabel:\(id.uuidString)"
        case .referenceTarget(let id): "referenceTarget:\(id.uuidString)"
        case .unknownDetails: "unknownDetails"
        }
    }
}

public struct ClientProfileFieldReview: Equatable, Sendable {
    public struct Option: Equatable, Sendable {
        public let revisionID: UUID
        public let value: String?
        public let sourceRevisionIDs: [UUID]
        public let firstName: String?
        public let lastName: String?
        public let referenceLabel: String?
        public let archivePeriods: [ClientArchivePeriod]?
        public let activeFrom: String?
        public let inactiveFrom: String?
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
    let scope: ClientProfileConflictField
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
        let disputes = graph.disputes(in: projection.frontier)
        let fields = disputes.filter { $0 != .unknownDetails }.map { field in
            let options = graph.projection.alternatives(for: field, in: projection.frontier).compactMap { sources in
                graph.snapshots[sources[0]]?.option(for: field, sources: sources)
            }
            return ClientProfileFieldReview(field: field, options: options, observedHeads: heads)
        }
        let unknown = graph.projection.alternatives(for: .unknownDetails, in: projection.frontier)
        let whole = try !disputes.contains(.unknownDetails) ? [] : unknown.map {
            try graph.project(heads, choosing: (.unknownDetails, $0[0]), revisionID: $0[0], in: db).profile
        }
        return ClientProfileConflictReviewSnapshot(profile: projection.profile, fieldReviews: fields,
                                                   wholeProfileAlternatives: whole, observedHeads: heads)
    }

    static func historicalProfile(for clientID: UUID, at heads: Set<UUID>, in db: Database) throws -> ClientProfile {
        try History(clientID: clientID, in: db).project(heads, in: db).profile
    }

    struct ReversalDraft {
        let name: String
        let details: ClientDetails
        let raw: Data
        let predecessor: UUID?
        let locations: [UUID: ClientFileLocation]
    }

    static func reversalDraft(to target: ClientProfileSnapshot, from expected: ClientProfileSnapshot,
                              current: ClientProfileSnapshot,
                              original: (before: ClientProfileSnapshot, after: ClientProfileSnapshot),
                              in db: Database) throws -> ReversalDraft {
        let clientID = current.profile.client.id
        guard [target, expected, original.before, original.after].allSatisfy({ $0.profile.client.id == clientID }) else {
            throw ScheduleError.clientProfileChanged
        }
        let history = try History(clientID: clientID, in: db)
        let heads = try RevisionStream.profile.headIDs(for: clientID, in: db)
        let currentContext = history.context(at: heads)
        let priorID = expected.authoredRevisionID ?? expected.profile.revisionID
        let before = try Snapshot(original.before, in: db)
        let after = try Snapshot(original.after, in: db)
        let destination = try Snapshot(target, in: db)
        let confirmed = try Snapshot(expected, in: db)
        let live = try Snapshot(current, in: db)
        let fields = before.editedFields(comparedTo: after)
        let changes = Set(fields.flatMap(\.writtenFields))
        let disputes = currentContext.disputes()
        let priorContext = history.context(at: [priorID])
        let reversesOriginal = fields.allSatisfy { destination.values[$0] == before.values[$0] && confirmed.values[$0] == after.values[$0] }
        let repeatsOriginal = fields.allSatisfy { destination.values[$0] == after.values[$0] && confirmed.values[$0] == before.values[$0] }
        guard reversesOriginal || repeatsOriginal,
              let previousWrite = history.snapshots[priorID],
              let firstWrite = history.snapshots[after.id], firstWrite.choice == nil,
              fields.allSatisfy({ firstWrite.values[$0] == after.values[$0] &&
                  previousWrite.values[$0] == confirmed.values[$0] && live.values[$0] == confirmed.values[$0] &&
                  currentContext.frontier[$0] == priorContext.frontier[$0] }),
              disputes.allSatisfy({ !changes.contains($0) }) else { throw ScheduleError.clientProfileChanged }
        let locationKeys = Set(original.before.fileLocations.keys).union(original.after.fileLocations.keys).filter {
            original.before.fileLocations[$0] != original.after.fileLocations[$0]
        }
        guard locationKeys.allSatisfy({ current.fileLocations[$0] == expected.fileLocations[$0] }) else {
            throw ScheduleError.clientProfileChanged
        }
        var locations = current.fileLocations
        for id in locationKeys { locations[id] = target.fileLocations[id] }
        let overrides = Dictionary(uniqueKeysWithValues: changes.map { ($0, destination) })
        let predecessor = disputes.isEmpty ? nil : priorID
        let context = predecessor == nil ? currentContext : priorContext
        guard context.disputes().isEmpty else { throw ScheduleError.clientProfileChanged }
        let draft = try context.materialize(choosing: nil, overriding: overrides, in: db)
        return .init(name: draft.name, details: draft.details, raw: draft.raw, predecessor: predecessor, locations: locations)
    }

    static func archiveOrigin(for clientID: UUID, on date: String, at heads: Set<UUID>,
                              among witnesses: Set<UUID>, in db: Database) throws -> UUID? {
        let history = try History(clientID: clientID, in: db)
        let frontier = history.projection.frontier(for: heads)
        let alternatives = history.projection.alternatives(for: .archivePeriods, in: frontier)
        guard alternatives.count == 1, let writer = alternatives.first?.first else { return nil }
        let period = ClientArchivePeriod(archivedFrom: date)
        var pending = [writer]
        var visited: Set<UUID> = []
        while let id = pending.popLast() {
            guard visited.insert(id).inserted, let snapshot = history.snapshots[id],
                  snapshot.details.archivePeriods?.contains(period) == true else { continue }
            if witnesses.contains(id) { return id }
            if let choice = snapshot.choice, choice.scope == .archivePeriods {
                pending.append(choice.chosen)
            } else {
                pending.append(contentsOf: snapshot.parents.sorted(by: ordered).reversed())
            }
        }
        return nil
    }

    static func appendChoice(_ choice: ClientProfileChoiceEvidence, for clientID: UUID, observing heads: Set<UUID>,
                             id: UUID, zone: TimeZone, in db: Database) throws {
        let history = try History(clientID: clientID, in: db)
        let selected = try history.project(heads, choosing: (choice.scope, choice.chosen), revisionID: id, in: db)
        try selected.profile.details.validate(in: zone)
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

    static func singleChoice(for clientID: UUID, choosing chosen: UUID, observing heads: Set<UUID>,
                             in db: Database) throws -> ClientProfileChoiceEvidence {
        guard try RevisionStream.profile.headIDs(for: clientID, in: db) == heads else {
            throw PracticeRevisionConflict.headsChanged
        }
        let history = try History(clientID: clientID, in: db)
        let frontier = history.projection.frontier(for: heads)
        let disputes = history.disputes(in: frontier)
        guard disputes.count == 1, let field = disputes.first, !field.requiresFieldReview,
              history.projection.alternatives(for: field, in: frontier).contains(where: { $0.first == chosen }) else {
            throw PracticeRevisionConflict.headsChanged
        }
        return ClientProfileChoiceEvidence(scope: field, chosen: chosen, reviewed: frontier[field].sorted(by: ordered))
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
        let choice = ClientProfileChoiceEvidence(scope: review.field, chosen: chosen,
            reviewed: review.options.flatMap(\.sourceRevisionIDs).sorted { $0.uuidString < $1.uuidString })
        try db.write { db in
            if try ClientProfileConflictRecords.savedChoice(id, for: clientID, evidence: choice,
                                                           heads: review.observedHeads, in: db) { return }
            guard try ClientProfileConflictRecords.review(for: clientID, in: db).fieldReviews.contains(review)
            else { throw PracticeRevisionConflict.headsChanged }
            try ClientProfileConflictRecords.appendChoice(choice, for: clientID, observing: review.observedHeads,
                                                          id: id, zone: timeZone, in: db)
            try validateResolvedProfileOwner(clientID, in: db)
        }
    }

    func validateResolvedProfileOwner(_ clientID: UUID, in db: Database) throws {
        let profile = try PracticeDataRecords.profileForDisplay(for: clientID, in: db)
        let today = AppointmentTime.dayKey(now(), in: sessionCalendar)
        guard profile.client.isArchived(on: today) || profile.client.activeFrom.map({ $0 > today }) == true,
              try GroupRecords.groups(in: db).contains(where: { $0.ownerID == clientID }) else { return }
        let review = try ClientProfileConflictRecords.review(for: clientID, in: db)
        if !review.fieldReviews.contains(where: { $0.field.changesEligibility }) {
            throw ClientGroupError.transferGroupOwnershipFirst
        }
    }
}

private extension ClientProfileConflictRecords {
    typealias Field = ClientProfileConflictField
    typealias Projection = RevisionFieldProjection<Field, Value>

    enum Value: Equatable {
        case text(String?)
        case plan(UUID?)
        case duration(Int?)
        case noCharge(Bool)
        case dates(String?, String?)
        case archives([ClientArchivePeriod])
        case reference(ClientReference)
        case target(ClientReference.Target)
        case unknown(Set<JSONPart>)
    }

    struct JSONPart: Hashable {
        let path: String
        let type: String
        let value: DatabaseValue
    }

    struct Snapshot {
        let id: UUID
        let name: String
        let raw: Data
        let details: ClientDetails
        let parents: Set<UUID>
        let choice: ClientProfileChoiceEvidence?
        let values: [Field: Value]
        let references: [UUID: ClientReference]

        init(_ snapshot: ClientProfileSnapshot, in db: Database) throws {
            id = snapshot.profile.revisionID
            name = snapshot.profile.client.name
            raw = snapshot.rawDetails
            details = snapshot.profile.details
            parents = []
            choice = nil
            references = Dictionary(uniqueKeysWithValues: details.references.map { ($0.id, $0) })
            values = try Self.values(name: name, details: details, raw: raw, in: db)
        }

        func editedFields(comparedTo other: Snapshot) -> Set<Field> {
            Set(values.keys).union(other.values.keys).filter { field in
                switch field {
                case .eligibility: false
                case .reference(let id): (references[id] == nil) != (other.references[id] == nil)
                default: values[field] != other.values[field]
                }
            }
        }

        init(row: Row, relatedParents: [UUID], in db: Database) throws {
            id = row["id"]
            name = row["name"]
            raw = row["details"]
            details = try JSONDecoder().decode(ClientDetails.self, from: raw)
            let primary: UUID? = row["predecessor_id"]
            parents = Set(relatedParents + (primary.map { [$0] } ?? []))
            let evidence: Data? = row["evidence"]
            choice = try evidence.map { try JSONDecoder().decode(ClientProfileChoiceEvidence.self, from: $0) }
            references = Dictionary(details.references.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            guard references.count == details.references.count else { throw ScheduleError.invalidReference }
            values = try Self.values(name: name, details: details, raw: raw, in: db)
        }

        static func address(of details: ClientDetails) -> ClientAddress {
            details.postalAddress ?? ClientAddress(line1: details.address ?? "")
        }

        static func nameFromParts(_ details: ClientDetails) -> String {
            [details.firstName, details.lastName].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " ")
        }

        static func values(name: String, details: ClientDetails, raw: Data, in db: Database) throws -> [Field: Value] {
            let address = address(of: details)
            var values: [Field: Value] = [
                .name: .text(name == nameFromParts(details) ? nil : name),
                .firstName: .text(details.firstName), .lastName: .text(details.lastName),
                .phone: .text(details.phone), .email: .text(details.email), .nickname: .text(details.nickname),
                .birthday: .text(details.birthday), .notes: .text(details.notes), .pricePlan: .plan(details.soloPricingPlanID),
                .sessionLength: .duration(details.soloSessionLength), .noCharge: .noCharge(details.noCharge == true),
                .addressLine1: .text(address.line1), .addressLine2: .text(address.line2),
                .city: .text(address.city), .postalCode: .text(address.postalCode),
                .activeFrom: .text(details.activeFrom), .inactiveFrom: .text(details.inactiveFrom),
                .archivePeriods: .archives(details.archivePeriods ?? []),
                .eligibility: .dates(details.activeFrom, details.inactiveFrom),
                .unknownDetails: .unknown(try jsonParts(raw, in: db).subtracting(jsonParts(JSONEncoder().encode(details), in: db)))
            ]
            for reference in details.references {
                values[.reference(reference.id)] = .reference(reference)
                values[.referenceLabel(reference.id)] = .text(reference.label)
                values[.referenceTarget(reference.id)] = .target(reference.target)
            }
            return values
        }

        func option(for field: Field, sources: [UUID]) -> ClientProfileFieldReview.Option {
            let value: String?
            switch values[field] {
            case .text(let text): value = field == .name ? name : text
            case .plan(let id): value = id?.uuidString
            case .duration(let minutes): value = minutes.map { "\($0) minutes" }
            case .noCharge(let noCharge): value = noCharge ? "No Charge" : "Usual charges"
            case .dates, .archives, .unknown, nil: value = nil
            case .reference(let reference): value = "\(reference.label) · \(Self.targetLabel(reference.target))"
            case .target(let target): value = Self.targetLabel(target)
            }
            let referenceID: UUID?
            switch field {
            case .reference(let id), .referenceLabel(let id), .referenceTarget(let id): referenceID = id
            default: referenceID = nil
            }
            return ClientProfileFieldReview.Option(revisionID: id, value: value, sourceRevisionIDs: sources,
                firstName: field == .name ? details.firstName : nil, lastName: field == .name ? details.lastName : nil,
                referenceLabel: referenceID.flatMap { references[$0]?.label },
                archivePeriods: field == .archivePeriods ? details.archivePeriods ?? [] : nil,
                activeFrom: field == .eligibility ? details.activeFrom : nil,
                inactiveFrom: field == .eligibility ? details.inactiveFrom : nil)
        }

        private static func targetLabel(_ target: ClientReference.Target) -> String {
            switch target {
            case .desktopFile: "On the Mac where it was linked"
            case .web(let url): url.absoluteString
            }
        }

        private static func jsonParts(_ raw: Data, in db: Database) throws -> Set<JSONPart> {
            let json = String(decoding: raw, as: UTF8.self)
            let rows = try Row.fetchAll(db, sql: """
                SELECT fullkey, type, CASE WHEN type IN ('integer','real') THEN ? -> fullkey ELSE atom END AS value
                FROM json_tree(?)
                """, arguments: [json, json])
            return Set(rows.map { JSONPart(path: $0["fullkey"], type: $0["type"], value: $0["value"]) })
        }
    }

    struct History {
        let clientID: UUID
        let rootID: UUID
        let snapshots: [UUID: Snapshot]
        let referenceIDs: [UUID]
        let projection: Projection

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
            let allReferences = Set(history.flatMap { $0.references.keys }).sorted(by: ordered)
            var graph = Projection(fields: Field.fixed + allReferences.flatMap {
                [.reference($0), .referenceLabel($0), .referenceTarget($0)]
            })
            var dependencies = Dictionary(uniqueKeysWithValues: history.map { ($0.id, $0.parents.count) })
            var children: [UUID: [UUID]] = [:]
            for node in history {
                for parent in node.parents { children[parent, default: []].append(node.id) }
            }
            var pending = [root]
            var applied = 0
            var seenReferences: Set<UUID> = []
            var orderedReferences: [UUID] = []
            while let id = pending.popLast(), let node = byID[id] {
                if let choice = node.choice {
                    let context = Context(root: root, snapshots: byID, references: allReferences,
                                          graph: graph, frontier: graph.frontier(for: node.parents))
                    guard context.disputes().contains(choice.scope),
                          choice.reviewed == context.frontier[choice.scope].sorted(by: ordered),
                          graph.alternatives(for: choice.scope, in: context.frontier).contains(where: { $0.first == choice.chosen })
                    else { throw PracticeProfileSyncError.invalidAncestry(id) }
                    let selected = try context.materialize(choosing: (choice.scope, choice.chosen), in: db)
                    guard try node.values == Snapshot.values(name: selected.name, details: selected.details, raw: selected.raw, in: db)
                    else { throw PracticeProfileSyncError.invalidAncestry(id) }
                } else if strict.contains(id) {
                    let context = Context(root: root, snapshots: byID, references: allReferences,
                                          graph: graph, frontier: graph.frontier(for: node.parents))
                    guard context.disputes().isEmpty else { throw PracticeProfileSyncError.invalidAncestry(id) }
                }
                graph.append(id, parents: node.parents, values: node.values, writing: node.choice?.scope.writtenFields)
                applied += 1
                orderedReferences.append(contentsOf: node.details.references.map(\.id).filter { seenReferences.insert($0).inserted })
                for child in children[id, default: []].sorted(by: ordered).reversed() {
                    dependencies[child, default: 0] -= 1
                    if dependencies[child] == 0 { pending.append(child) }
                }
            }
            guard applied == history.count else { throw PracticeProfileSyncError.invalidAncestry(root) }
            projection = graph
            referenceIDs = orderedReferences
        }

        func disputes(in frontier: Projection.Frontier) -> [Field] {
            Context(root: rootID, snapshots: snapshots, references: referenceIDs,
                    graph: projection, frontier: frontier).disputes()
        }

        func context(at heads: Set<UUID>) -> Context {
            Context(root: rootID, snapshots: snapshots, references: referenceIDs,
                    graph: projection, frontier: projection.frontier(for: heads))
        }

        func project(_ heads: Set<UUID>, choosing selected: (Field, UUID)? = nil,
                     revisionID: UUID? = nil, in db: Database) throws
            -> (profile: ClientProfile, raw: Data, frontier: Projection.Frontier) {
            let frontier = projection.frontier(for: heads)
            let context = Context(root: rootID, snapshots: snapshots, references: referenceIDs,
                                  graph: projection, frontier: frontier)
            let selectedProfile = try context.materialize(choosing: selected, in: db)
            let details = selectedProfile.details
            let client = Client(id: clientID, name: selectedProfile.name, activeFrom: details.activeFrom,
                                inactiveFrom: details.inactiveFrom, archivePeriods: details.archivePeriods ?? [],
                                nickname: details.nickname,
                                hasProfileConflict: context.disputes().contains { $0 != selected?.0 })
            return (ClientProfile(client: client, details: details, revisionID: revisionID ?? token(for: heads)),
                    selectedProfile.raw, frontier)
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

    struct Context {
        let root: UUID
        let snapshots: [UUID: Snapshot]
        let references: [UUID]
        let graph: Projection
        let frontier: Projection.Frontier

        func disputes() -> [Field] {
            let linkedDates = hasDateConflict()
            var fields = Field.fixed.filter { field in
                switch field {
                case .eligibility: linkedDates
                case .activeFrom, .inactiveFrom: !linkedDates && hasDispute(field)
                default: hasDispute(field)
                }
            }
            for id in references {
                if hasRemovalConflict(id) {
                    fields.append(.reference(id))
                } else {
                    fields.append(contentsOf: [.referenceLabel(id), .referenceTarget(id)].filter(hasDispute))
                }
            }
            return fields
        }

        func materialize(choosing selected: (Field, UUID)?, overriding: [Field: Snapshot] = [:], in db: Database) throws
            -> (name: String, details: ClientDetails, raw: Data) {
            func source(_ field: Field) throws -> Snapshot {
                if let override = overriding[field] { return override }
                let revision = selected.flatMap { $0.0.writtenFields.contains(field) ? $0.1 : nil } ??
                    graph.source(for: field, in: frontier, root: root)
                guard let snapshot = snapshots[revision] else { throw PracticeRevisionConflict.headsChanged }
                return snapshot
            }
            let name = try source(.name)
            let base = try source(.unknownDetails)
            var details = base.details
            details.firstName = try source(.firstName).details.firstName
            details.lastName = try source(.lastName).details.lastName
            details.phone = try source(.phone).details.phone
            details.email = try source(.email).details.email
            details.nickname = try source(.nickname).details.nickname
            details.birthday = try source(.birthday).details.birthday
            details.notes = try source(.notes).details.notes
            details.soloPricingPlanID = try source(.pricePlan).details.soloPricingPlanID
            details.soloSessionLength = try source(.sessionLength).details.soloSessionLength
            details.noCharge = try source(.noCharge).details.noCharge
            details.archivePeriods = try source(.archivePeriods).details.archivePeriods
            if hasDateConflict() {
                let eligibility = try source(.eligibility).details
                details.activeFrom = eligibility.activeFrom
                details.inactiveFrom = eligibility.inactiveFrom
            } else {
                details.activeFrom = try source(.activeFrom).details.activeFrom
                details.inactiveFrom = try source(.inactiveFrom).details.inactiveFrom
            }
            let line1 = try source(.addressLine1).details
            let address = try ClientAddress(line1: Snapshot.address(of: line1).line1,
                                            line2: Snapshot.address(of: source(.addressLine2).details).line2,
                                            city: Snapshot.address(of: source(.city).details).city,
                                            postalCode: Snapshot.address(of: source(.postalCode).details).postalCode)
            if address == Snapshot.address(of: line1) {
                details.address = line1.address
                details.postalAddress = line1.postalAddress
            } else {
                details.address = nil
                details.postalAddress = address
            }
            details.references = try references.compactMap { id in
                let reference = try source(.reference(id)).references[id]
                if hasRemovalConflict(id) { return reference }
                let label = try source(.referenceLabel(id)).references[id]?.label
                let target = try source(.referenceTarget(id)).references[id]?.target
                if let label, let target { return ClientReference(id: id, label: label, target: target) }
                guard let fallback = reference ?? options(.reference(id)).compactMap({ $0.references[id] }).first
                else { return nil }
                return ClientReference(id: id, label: label ?? fallback.label, target: target ?? fallback.target)
            }
            let composedName = Snapshot.nameFromParts(details)
            let displayedName = name.name == Snapshot.nameFromParts(name.details) && !composedName.isEmpty ? composedName : name.name
            return (displayedName, details, try ProfileDetailsJSON.encode(details, retainingRawFieldsFrom: base.raw, in: db))
        }

        private func hasDispute(_ field: Field) -> Bool {
            graph.alternatives(for: field, in: frontier).count > 1
        }

        private func options(_ field: Field) -> [Snapshot] {
            graph.alternatives(for: field, in: frontier).compactMap { snapshots[$0[0]] }
        }

        private func hasRemovalConflict(_ id: UUID) -> Bool {
            let candidates = options(.reference(id))
            return candidates.contains { $0.references[id] == nil } && candidates.contains { $0.references[id] != nil }
        }

        private func hasDateConflict() -> Bool {
            let starts = options(.activeFrom).compactMap(\.details.activeFrom)
            let ends = options(.inactiveFrom).compactMap(\.details.inactiveFrom)
            guard let lastStart = starts.max(), let firstEnd = ends.min(), lastStart >= firstEnd else { return false }
            return hasDispute(.eligibility)
        }
    }
}
