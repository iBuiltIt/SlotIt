import Foundation
import GRDB
import SlotItDomain

public enum PlannedAttendeesError: Error, Equatable {
    case visitChanged, invalidAttendee
}

public enum PlannedAttendeesTarget: Equatable, Sendable {
    case booking(Appointment)
    case proposal(StandingVisit)

    public var id: UUID {
        switch self {
        case .booking(let appointment): appointment.id
        case .proposal(let visit): visit.id
        }
    }
}

public struct PlannedAttendeesReview: Equatable, Identifiable, Sendable {
    public let target: PlannedAttendeesTarget
    public let group: GroupRoster
    public let time: AppointmentTime
    public let oneTimeDropIns: [PlannedDropIn]
    public let recurringPlans: [ScheduledDropInPlan]
    public let standingStart: StandingBookingStart?
    public let removedRecurring: Set<UUID>
    public var recurringDropIns: [PlannedDropIn] { recurringDropIns(staging: [], removing: removedRecurring) }
    public var dropIns: [PlannedDropIn] { dropIns(including: oneTimeDropIns) }
    public var id: UUID { target.id }
    public var away: Set<PlannedAttendeeID> { storedAway.intersection(attendeeIDs) }

    public func dropIns(including oneTime: [PlannedDropIn]) -> [PlannedDropIn] {
        PlannedDropIn.attendees(oneTime: oneTime, recurring: recurringDropIns, roster: group)
    }

    public func recurringDropIns(staging plans: [ScheduledDropInPlan], removing removed: Set<UUID>) -> [PlannedDropIn] {
        let edited = Set(plans.map(\.id))
        return (recurringPlans.filter { !edited.contains($0.id) } + plans).compactMap { plan in
            guard !removed.contains(plan.id), let visit = plan.visits.first(where: { $0.id == id }) else { return nil }
            return plan.attendee(on: visit)
        }
    }

    fileprivate var attendeeIDs: Set<PlannedAttendeeID> { attendeeIDs(including: oneTimeDropIns) }

    fileprivate func attendeeIDs(including oneTime: [PlannedDropIn]) -> Set<PlannedAttendeeID> {
        Set(group.members.map { .client($0.id) } + dropIns(including: oneTime).map(\.attendeeID))
    }
    fileprivate let storedAway: Set<PlannedAttendeeID>
    fileprivate let revisionID: UUID?
    fileprivate let bookingHeads: Set<UUID>
}

public struct PlannedAttendeesHistoryState: Equatable, Sendable {
    fileprivate let review: PlannedAttendeesReview
    fileprivate let originalRevisionID: UUID?

    public static func == (lhs: Self, rhs: Self) -> Bool {
        let a = lhs.review
        let b = rhs.review
        return lhs.originalRevisionID == rhs.originalRevisionID &&
            a.target == b.target && a.group == b.group && a.time == b.time &&
            a.storedAway == b.storedAway &&
            a.oneTimeDropIns == b.oneTimeDropIns && a.removedRecurring == b.removedRecurring &&
            a.recurringPlans == b.recurringPlans && a.standingStart == b.standingStart
    }
}

public struct DayAttendeePlans: Sendable {
    public let away: [UUID: Set<PlannedAttendeeID>]
    public let dropIns: [UUID: [PlannedDropIn]]
    public let conflicts: Set<UUID>
}

public struct PlannedAttendeeRevision: Equatable, Sendable {
    public let id: UUID
    public let away: Set<PlannedAttendeeID>
    public let dropIns: [PlannedDropIn]
    public let removedRecurring: Set<UUID>

    init(_ row: Row) throws {
        id = row["id"]
        away = try PlannedAttendeeRecords.decodeAway(row)
        dropIns = try PlannedAttendeeRecords.decodeDropIns(row)
        removedRecurring = try PlannedAttendeeRecords.decodeRemovals(row)
    }

    init(id: UUID, away: Set<PlannedAttendeeID>, dropIns: [PlannedDropIn], removedRecurring: Set<UUID>) {
        self.id = id
        self.away = away
        self.dropIns = dropIns
        self.removedRecurring = removedRecurring
    }

    func hasSamePlan(as other: Self) -> Bool {
        away == other.away && dropIns == other.dropIns && removedRecurring == other.removedRecurring
    }
}

public struct PlannedAttendeeFieldConflict: Equatable, Identifiable, Sendable {
    public enum Field: Codable, Hashable, Sendable {
        case away(PlannedAttendeeID)
        case dropIn(UUID)
        case removedRecurring(UUID)
    }

    public enum Value: Equatable, Sendable {
        case flag(Bool)
        case dropIn(PlannedDropIn?)
    }

    public struct Option: Equatable, Identifiable, Sendable {
        public let id: UUID
        public let value: Value
    }

    public let id: Field
    public let options: [Option]
    public let observedHeads: Set<UUID>
}

enum PlannedAttendeeRecords {
    static let migration = "planned-attendees"
    static let dropInMigration = "one-time-planned-drop-ins"
    static let removalMigration = "planned-attendee-occurrence-removals"

    static func migrate(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE planned_attendees_revision (
                id TEXT PRIMARY KEY NOT NULL,
                visit_id TEXT NOT NULL,
                predecessor_id TEXT REFERENCES planned_attendees_revision(id),
                away BLOB NOT NULL
            );
            CREATE INDEX planned_attendees_visit ON planned_attendees_revision(visit_id);
            CREATE TABLE planned_attendees_outbox (
                op_id TEXT PRIMARY KEY NOT NULL REFERENCES planned_attendees_revision(id)
            );
            """)
    }

    static func migrateDropIns(_ db: Database) throws {
        try db.execute(sql: "ALTER TABLE planned_attendees_revision ADD COLUMN drop_ins BLOB")
    }

    static func migrateRemovals(_ db: Database) throws {
        try db.execute(sql: "ALTER TABLE planned_attendees_revision ADD COLUMN removed_recurring BLOB")
    }

    static func current(for visitID: UUID, in db: Database) throws
        -> (id: UUID?, away: Set<PlannedAttendeeID>, dropIns: [PlannedDropIn], removedRecurring: Set<UUID>) {
        let rows = try Row.fetchAll(db, sql: "SELECT * FROM planned_attendees_head WHERE visit_id = ? ORDER BY id",
                                    arguments: [visitID])
        guard let first = try settled(rows, visitID: visitID, in: db) else { return (nil, [], [], []) }
        return (first.id, first.away, first.dropIns, first.removedRecurring)
    }

    private static func settled(_ rows: [Row], visitID: UUID, in db: Database) throws -> PlannedAttendeeRevision? {
        let heads = try rows.map(PlannedAttendeeRevision.init)
        guard let first = heads.first else { return nil }
        if rows.allSatisfy({ ($0["sync_choice"] as Data?) == nil }),
           heads.dropFirst().allSatisfy({ first.hasSamePlan(as: $0) }) { return first }
        guard rows.allSatisfy({ ($0["sync_target"] as Data?) != nil }) else {
            throw PracticeRevisionConflict.attendees(visitID)
        }
        return try projection(for: visitID, heads: heads, keeping: nil, in: db)
    }

    private typealias Field = PlannedAttendeeFieldConflict.Field
    private typealias Value = PlannedAttendeeFieldConflict.Value
    private typealias Graph = RevisionFieldProjection<Field, Value>

    private struct History {
        let graph: Graph
        let revisions: [UUID: PlannedAttendeeRevision]
        let fields: [Field]
        let empty: PlannedAttendeeRevision
    }

    private static func projection(for visitID: UUID, heads: [PlannedAttendeeRevision],
                                   keeping choice: PlannedAttendeeRevision?,
                                   scope: PracticePlannedAttendeeSync.Choice? = nil, in db: Database) throws -> PlannedAttendeeRevision {
        let history = try history(for: visitID, in: db)
        let frontier = history.graph.frontier(for: Set(heads.map(\.id)))
        var away: Set<PlannedAttendeeID> = []
        var dropIns: [UUID: PlannedDropIn] = [:]
        var removed: Set<UUID> = []
        for field in history.fields {
            let alternatives = history.graph.alternatives(for: field, in: frontier)
            let value: Value
            if alternatives.count > 1 {
                if let scope, field == scope.field {
                    value = Self.value(field, in: history.revisions[scope.source] ?? history.empty)
                } else {
                    guard let choice else { throw PracticeRevisionConflict.attendees(visitID) }
                    value = Self.value(field, in: choice)
                }
            } else {
                let source = alternatives.first?.first.flatMap { history.revisions[$0] } ?? history.empty
                value = Self.value(field, in: source)
            }
            switch (field, value) {
            case (.away(let attendee), .flag(true)): away.insert(attendee)
            case (.dropIn(let id), .dropIn(let guest?)): dropIns[id] = guest
            case (.removedRecurring(let id), .flag(true)): removed.insert(id)
            default: break
            }
        }
        let scopedSource = scope.flatMap { history.revisions[$0.source] }
        let ordered = [choice, scopedSource].compactMap { $0 } + heads
        let guests = ordered.flatMap(\.dropIns).compactMap { dropIns.removeValue(forKey: $0.id) }
        guard Set(guests.map(\.attendeeID)).count == guests.count else {
            throw PracticeRevisionConflict.attendees(visitID)
        }
        return .init(id: choice?.id ?? heads[0].id, away: away, dropIns: guests, removedRecurring: removed)
    }

    private static func history(for visitID: UUID, in db: Database) throws -> History {
        let rows = try Row.fetchAll(db, sql: "SELECT * FROM planned_attendees_revision WHERE visit_id = ?",
                                   arguments: [visitID])
        let revisions = try Dictionary(uniqueKeysWithValues: rows.map { row in
            (try row.decode(UUID.self, forColumn: "id"), try PlannedAttendeeRevision(row))
        })
        var parents = try Dictionary(uniqueKeysWithValues: rows.map { row -> (UUID, Set<UUID>) in
            let predecessor: UUID? = try row.decode(forColumn: "predecessor_id")
            return (try row.decode(forColumn: "id"), Set(predecessor.map { [$0] } ?? []))
        })
        for relation in try Row.fetchAll(db, sql: """
            SELECT relation.revision_id, relation.parent_id FROM planned_attendees_parent relation
            JOIN planned_attendees_revision revision ON revision.id = relation.revision_id WHERE revision.visit_id = ?
            """, arguments: [visitID]) {
            parents[relation["revision_id"], default: []].insert(relation["parent_id"])
        }
        let fields: Set<Field> = Set(revisions.values.flatMap { revision in
            revision.away.map(Field.away) + revision.dropIns.map { .dropIn($0.id) } +
                revision.removedRecurring.map(Field.removedRecurring)
        })
        let root = ScheduleIdentity.version5(namespace: visitID, name: "attendee-plan-before-first-save")
        let empty = PlannedAttendeeRevision(id: root, away: [], dropIns: [], removedRecurring: [])
        guard revisions[root] == nil else { throw PracticeSyncImportError.unsupportedPayload }
        let choices = try Dictionary(uniqueKeysWithValues: rows.compactMap { row -> (UUID, PracticePlannedAttendeeSync.Choice)? in
            guard let encoded: Data = try row.decode(forColumn: "sync_choice") else { return nil }
            return try (row.decode(forColumn: "id"), JSONDecoder().decode(PracticePlannedAttendeeSync.Choice.self, from: encoded))
        })
        var graph = Graph(fields: Array(fields))
        graph.append(root, parents: [], values: values(fields, in: empty))
        for id in try PracticeSessionNoteResolutionRecords.order(parents) {
            guard let revision = revisions[id], let edges = parents[id] else { throw PracticeSyncImportError.unsupportedPayload }
            let incoming = edges.isEmpty ? [root] : edges
            if let selected = choices[id] {
                let alternatives = graph.alternatives(for: selected.field, in: graph.frontier(for: incoming))
                guard alternatives.count > 1, alternatives.joined().contains(selected.source),
                      value(selected.field, in: revision) == value(selected.field, in: revisions[selected.source] ?? empty)
                else { throw PracticeSyncImportError.unsupportedPayload }
            }
            graph.append(id, parents: incoming, values: values(fields, in: revision), writing: choices[id].map { [$0.field] })
        }
        return History(graph: graph, revisions: revisions, fields: fields.sorted { key($0) < key($1) }, empty: empty)
    }

    private static func key(_ field: Field) -> String {
        switch field {
        case .away(.client(let id)): "away-client-\(id)"
        case .away(.guest(let id)): "away-guest-\(id)"
        case .dropIn(let id): "drop-in-\(id)"
        case .removedRecurring(let id): "removed-\(id)"
        }
    }

    static func fieldConflicts(for visitID: UUID, in db: Database) throws -> [PlannedAttendeeFieldConflict] {
        let rows = try Row.fetchAll(db, sql: "SELECT * FROM planned_attendees_head WHERE visit_id = ?", arguments: [visitID])
        guard !rows.isEmpty, rows.allSatisfy({ ($0["sync_target"] as Data?) != nil }) else { return [] }
        let heads = try Set(rows.map { try $0.decode(UUID.self, forColumn: "id") })
        let history = try history(for: visitID, in: db)
        let frontier = history.graph.frontier(for: heads)
        return history.fields.compactMap { field in
            let alternatives = history.graph.alternatives(for: field, in: frontier)
            guard alternatives.count > 1 else { return nil }
            let options = alternatives.compactMap { ids in
                ids.first.map { id in
                    PlannedAttendeeFieldConflict.Option(id: id, value: value(field, in: history.revisions[id] ?? history.empty))
                }
            }.sorted { $0.id.uuidString < $1.id.uuidString }
            return .init(id: field, options: options, observedHeads: heads)
        }
    }

    static func resolveField(_ expected: PlannedAttendeeFieldConflict, visitID: UUID, keeping selected: UUID, id: UUID, in db: Database) throws {
        let choice = PracticePlannedAttendeeSync.Choice(field: expected.id, source: selected)
        if let saved = try PracticePlannedAttendeeSync.storedChoice(for: id, in: db) {
            guard saved == choice, let wire = try PracticePlannedAttendeeSync.stored(id, in: db),
                  wire.visitID == visitID, wire.parents == expected.observedHeads else { throw PracticeRevisionConflict.headsChanged }
            return
        }
        let reviews = try fieldConflicts(for: visitID, in: db)
        guard reviews.contains(expected), expected.options.contains(where: { $0.id == selected }) else {
            throw PracticeRevisionConflict.headsChanged
        }
        let rows = try Row.fetchAll(db, sql: "SELECT * FROM planned_attendees_head WHERE visit_id = ? ORDER BY id", arguments: [visitID])
        let heads = try rows.map(PlannedAttendeeRevision.init)
        guard let primary = heads.first, let target = try PracticePlannedAttendeeSync.target(for: primary.id, in: db)
        else { throw PracticeRevisionConflict.headsChanged }
        let merged = try projection(for: visitID, heads: heads, keeping: primary, scope: choice, in: db)
        try append(id: id, visitID: visitID, after: primary.id, away: merged.away, dropIns: merged.dropIns,
                   removed: merged.removedRecurring, in: db)
        try PracticePlannedAttendeeSync.storeChoice(choice, for: id, in: db)
        try PracticePlannedAttendeeSync.setTarget(target, for: id, in: db)
    }

    static func resolve(_ visitID: UUID, choosing chosen: UUID, observed: Set<UUID>, id: UUID, in db: Database) throws {
        let rows = try Row.fetchAll(db, sql: "SELECT * FROM planned_attendees_head WHERE visit_id = ? ORDER BY id",
                                   arguments: [visitID])
        let heads = try rows.map(PlannedAttendeeRevision.init)
        if try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM planned_attendees_revision WHERE id = ?)", arguments: [id]) == true {
            let check = try Row.fetchOne(db, sql: "SELECT visit_id, predecessor_id FROM planned_attendees_revision WHERE id = ?",
                                         arguments: [id])
            let others = try Set(UUID.fetchAll(db, sql: "SELECT parent_id FROM planned_attendees_parent WHERE revision_id = ?",
                                              arguments: [id]))
            guard check?["visit_id"] as UUID? == visitID, check?["predecessor_id"] as UUID? == chosen,
                  others == observed.subtracting([chosen]) else { throw PracticeRevisionConflict.headsChanged }
            return
        }
        guard observed.count > 1, Set(heads.map(\.id)) == observed, let choice = heads.first(where: { $0.id == chosen }) else {
            throw PracticeRevisionConflict.headsChanged
        }
        guard rows.allSatisfy({ ($0["sync_target"] as Data?) != nil }) else {
            _ = try RevisionStream.attendees.resolve(visitID, choosing: chosen, observed: observed, id: id, in: db)
            if let target = try PracticePlannedAttendeeSync.target(for: chosen, in: db) {
                try PracticePlannedAttendeeSync.setTarget(target, for: id, in: db)
            }
            return
        }
        let merged = try projection(for: visitID, heads: heads, keeping: choice, in: db)
        try append(id: id, visitID: visitID, after: chosen, away: merged.away, dropIns: merged.dropIns,
                   removed: merged.removedRecurring, in: db)
        if let target = try PracticePlannedAttendeeSync.target(for: chosen, in: db) {
            try PracticePlannedAttendeeSync.setTarget(target, for: id, in: db)
        }
    }

    private static func values(_ fields: Set<Field>, in revision: PlannedAttendeeRevision) -> [Field: Value] {
        Dictionary(uniqueKeysWithValues: fields.map { ($0, value($0, in: revision)) })
    }

    private static func value(_ field: Field, in revision: PlannedAttendeeRevision) -> Value {
        switch field {
        case .away(let id): .flag(revision.away.contains(id))
        case .dropIn(let id): .dropIn(revision.dropIns.first { $0.id == id })
        case .removedRecurring(let id): .flag(revision.removedRecurring.contains(id))
        }
    }

    static func plans(in db: Database) throws -> (settled: [UUID: PlannedAttendeeRevision], conflicts: Set<UUID>) {
        let rows = try Row.fetchAll(db, sql: "SELECT * FROM planned_attendees_head ORDER BY id")
        var plans: [UUID: PlannedAttendeeRevision] = [:]
        var conflicts: Set<UUID> = []
        for (visitID, heads) in Dictionary(grouping: rows, by: { $0["visit_id"] as UUID }) {
            do { plans[visitID] = try settled(heads, visitID: visitID, in: db) }
            catch PracticeRevisionConflict.attendees { conflicts.insert(visitID) }
        }
        return (plans, conflicts)
    }

    static func originalRevisionID(_ id: UUID?, in db: Database) throws -> UUID? {
        guard let id, let restored = try Row.fetchOne(db, sql: """
            SELECT restored_id FROM planned_attendees_restoration WHERE id = ?
            """, arguments: [id]) else { return id }
        return restored["restored_id"]
    }

    static func append(id: UUID, visitID: UUID, after previous: UUID?, away: Set<PlannedAttendeeID>,
                       dropIns: [PlannedDropIn], removed: Set<UUID>, in db: Database) throws {
        let heads = try RevisionStream.attendees.headIDs(for: visitID, in: db)
        let encoded = try dropIns.isEmpty ? nil : JSONEncoder().encode(dropIns)
        let encodedRemovals = try removed.isEmpty ? nil : JSONEncoder().encode(removed)
        try db.execute(sql: """
            INSERT INTO planned_attendees_revision (id, visit_id, predecessor_id, away, drop_ins, removed_recurring)
            VALUES (?, ?, ?, ?, ?, ?)
            """,
                       arguments: [id, visitID, previous, try JSONEncoder().encode(away), encoded, encodedRemovals])
        if let previous { try RevisionStream.attendees.attach(heads.subtracting([previous]), to: id, in: db) }
        try db.execute(sql: "INSERT INTO planned_attendees_outbox VALUES (?)", arguments: [id])
    }

    static func decodeAway(_ row: Row) throws -> Set<PlannedAttendeeID> {
        try JSONDecoder().decode(Set<PlannedAttendeeID>.self, from: row["away"])
    }

    static func decodeDropIns(_ row: Row) throws -> [PlannedDropIn] {
        guard let data: Data = row["drop_ins"] else { return [] }
        return try JSONDecoder().decode([PlannedDropIn].self, from: data)
    }

    static func decodeRemovals(_ row: Row) throws -> Set<UUID> {
        guard let data: Data = row["removed_recurring"] else { return [] }
        return try JSONDecoder().decode(Set<UUID>.self, from: data)
    }
}

extension PracticeStore {
    public func plannedAttendeeAbsences() throws -> [UUID: Set<PlannedAttendeeID>] {
        try db.read { db in
            try PlannedAttendeeRecords.plans(in: db).settled.compactMapValues { $0.away.isEmpty ? nil : $0.away }
        }
    }

    public func reviewPlannedAttendees(for target: PlannedAttendeesTarget) throws -> PlannedAttendeesReview {
        try db.read { try plannedAttendeesReview(for: target, in: $0) }
    }

    @discardableResult
    public func savePlannedAttendees(_ away: Set<PlannedAttendeeID>, oneTimeDropIns: [PlannedDropIn]? = nil,
                                     recurringChanges: [ScheduledDropInPlan] = [], removedRecurring: Set<UUID>? = nil,
                                     endingRecurring: Set<UUID> = [], review: PlannedAttendeesReview, id: UUID)
        throws -> (before: PlannedAttendeesHistoryState, after: PlannedAttendeesHistoryState)? {
        let dropIns = oneTimeDropIns ?? review.oneTimeDropIns
        let removed = removedRecurring ?? review.removedRecurring
        let today = AppointmentTime.dayKey(now(), in: StandingSlot.weekCalendar(in: timeZone))
        let endedHere = review.time.civilDate >= today ? endingRecurring : []
        let recurring = review.recurringDropIns(staging: recurringChanges, removing: removed.union(endedHere))
        let planned = PlannedDropIn.attendees(oneTime: dropIns, recurring: recurring, roster: review.group)
        let regulars = Set(review.group.members.map { PlannedAttendeeID.client($0.id) })
        let attendeeIDs = regulars.union(planned.map(\.attendeeID))
        let expectedRecurringIDs = Set(review.recurringPlans.map(\.id) + recurringChanges.map(\.id))
        let endingPlans = review.recurringPlans.filter { endingRecurring.contains($0.id) }
        guard away.isSubset(of: attendeeIDs), Set(dropIns.map(\.id)).count == dropIns.count,
              Set(dropIns.map(\.attendeeID)).count == dropIns.count,
              removed.subtracting(review.removedRecurring).isSubset(of: expectedRecurringIDs),
              endingPlans.count == endingRecurring.count,
              endingPlans.allSatisfy({ $0.schedule.stoppedBefore == nil && $0.schedule.seriesID == review.standingStart?.slot.seriesID }),
              endingRecurring.isDisjoint(with: recurringChanges.map(\.id)),
              Set(recurringChanges.map(\.id)).count == recurringChanges.count,
              recurringChanges.allSatisfy({ plan in
                  plan.schedule.groupID == review.group.id && plan.schedule.seriesID == review.standingStart?.slot.seriesID &&
                  plan.visits.contains(where: { $0.id == review.id && $0.occurrenceDate == plan.draftStartDate })
              }) else { throw PlannedAttendeesError.invalidAttendee }
        let desired = away.union(review.storedAway.subtracting(review.attendeeIDs.union(attendeeIDs)))
        return try db.write { db in
            if let saved = try Row.fetchOne(db, sql: "SELECT * FROM planned_attendees_revision WHERE id = ?", arguments: [id]) {
                guard saved["visit_id"] as UUID == review.id, saved["predecessor_id"] as UUID? == review.revisionID,
                      try PlannedAttendeeRecords.decodeAway(saved) == desired,
                      try PlannedAttendeeRecords.decodeDropIns(saved) == dropIns,
                      try PlannedAttendeeRecords.decodeRemovals(saved) == removed else {
                    throw PlannedAttendeesError.visitChanged
                }
                for plan in recurringChanges { try saveScheduledDropIn(plan, in: db, requireExisting: true) }
                for plan in endingPlans { try endScheduledDropIn(plan.schedule, in: db, requireExisting: true) }
                return nil
            }
            guard try plannedAttendeesReview(for: review.target, in: db) == review else {
                throw PlannedAttendeesError.visitChanged
            }
            let originalRevision = try PlannedAttendeeRecords.originalRevisionID(review.revisionID, in: db)
            for dropIn in dropIns where !review.oneTimeDropIns.contains(where: { $0.id == dropIn.id && $0.person == dropIn.person }) {
                guard !regulars.contains(dropIn.attendeeID), !recurring.contains(where: { $0.attendeeID == dropIn.attendeeID }) else {
                    throw PlannedAttendeesError.invalidAttendee
                }
                if case .client(let id) = dropIn.person,
                   try !Self.client(withID: id, in: db).isActive(on: review.time.civilDate) {
                    throw PlannedAttendeesError.invalidAttendee
                }
            }
            for plan in recurringChanges {
                if !review.recurringPlans.contains(where: { $0.id == plan.id }),
                   case .client(let id) = plan.schedule.person,
                   try !Self.client(withID: id, in: db).isActive(on: review.time.civilDate) {
                    throw PlannedAttendeesError.invalidAttendee
                }
                try saveScheduledDropIn(plan, in: db)
            }
            for plan in endingPlans { try endScheduledDropIn(plan.schedule, in: db) }
            guard desired != review.storedAway || dropIns != review.oneTimeDropIns || removed != review.removedRecurring ||
                    !recurringChanges.isEmpty || !endingPlans.isEmpty else { return nil }
            try PlannedAttendeeRecords.append(id: id, visitID: review.id, after: review.revisionID,
                                              away: desired, dropIns: dropIns, removed: removed, in: db)
            try PracticePlannedAttendeeSync.setTarget(.init(review.target, bookingHeads: review.bookingHeads), for: id, in: db)
            let saved = try plannedAttendeesReview(for: review.target, in: db)
            return (.init(review: review, originalRevisionID: originalRevision),
                    .init(review: saved, originalRevisionID: id))
        }
    }

    public func restorePlannedAttendees(_ target: PlannedAttendeesHistoryState,
                                        ifCurrent expected: PlannedAttendeesHistoryState) throws -> PlannedAttendeesHistoryState {
        try db.write { db in
            let ledger = try ledgerSnapshot(db)
            let current = try plannedAttendeesReview(for: expected.review.target, ledger: ledger, in: db)
            let currentOrigin = try PlannedAttendeeRecords.originalRevisionID(current.revisionID, in: db)
            guard target.review.id == expected.review.id,
                  PlannedAttendeesHistoryState(review: current, originalRevisionID: currentOrigin) == expected
            else { throw PlannedAttendeesError.visitChanged }

            let desired = target.review
            try checkRecurringAttendeesHistory(desired.recurringPlans, from: current.recurringPlans, ledger: ledger)
            try restoreRecurringAttendees(desired.recurringPlans, from: current.recurringPlans, in: db)
            let id = UUID()
            try PlannedAttendeeRecords.append(id: id, visitID: current.id, after: current.revisionID,
                                              away: desired.storedAway, dropIns: desired.oneTimeDropIns,
                                              removed: desired.removedRecurring, in: db)
            try db.execute(sql: "INSERT INTO planned_attendees_restoration VALUES (?, ?)",
                           arguments: [id, target.originalRevisionID])
            try PracticePlannedAttendeeSync.setTarget(.init(current.target, bookingHeads: current.bookingHeads), for: id, in: db)
            let saved = try plannedAttendeesReview(for: current.target, ledger: ledger, in: db)
            let restored = PlannedAttendeesHistoryState(review: saved, originalRevisionID: target.originalRevisionID)
            guard restored == target else { throw PlannedAttendeesError.visitChanged }
            return restored
        }
    }

    func plannedAttendeesReview(for target: PlannedAttendeesTarget, ledger: LedgerSnapshot? = nil, in db: Database) throws
        -> PlannedAttendeesReview {
        let bookings = try bookingStates(in: db)
        let booking = bookings.first { $0.id == target.id }
        let group: GroupRoster
        let time: AppointmentTime
        let seriesID: UUID?
        let start: StandingBookingStart?
        switch target {
        case .booking(let appointment):
            guard let booking, booking.canEdit,
                  booking.time == appointment.time, booking.group == appointment.group, booking.clientID == appointment.client.id
            else { throw PlannedAttendeesError.visitChanged }
            group = booking.group ?? .solo(appointment.client)
            time = appointment.time
            seriesID = try standingSeriesID(for: booking, in: db)
            if let head = booking.heads.first, let slotID = head.standingSlotID, let date = head.occurrenceDate {
                let slots = try standingSlots(in: db)
                if !slots.contains(where: { $0.keptAppointmentID == appointment.id }),
                   let slot = slots.first(where: { $0.id == slotID && $0.deletedOn == nil }) {
                    start = StandingBookingStart(slot: slot, date: try AppointmentTime(civilDate: date, minuteOfDay: 720,
                                                                                     zone: timeZone, duration: 1).start)
                } else { start = nil }
            } else { start = nil }
        case .proposal(let visit):
            guard booking == nil, let slot = try standingSlots(in: db).first(where: { $0.id == visit.slot.id }),
                  let scheduled = visit.time, slot.visit(on: scheduled.start) == visit
            else { throw PlannedAttendeesError.visitChanged }
            group = visit.slot.group?.roster ?? .solo(visit.slot.client)
            time = scheduled
            seriesID = slot.seriesID
            start = slot.deletedOn == nil ? StandingBookingStart(slot: slot, date: scheduled.start) : nil
        }
        try requireUnrecordedOutcome(target.id, ledger: ledger ?? ledgerSnapshot(db))
        let recurring = try seriesID.map {
            try scheduledDropInPlans(in: db, seriesID: $0, bookingStates: bookings).filter { plan in
                plan.schedule.groupID == group.id
            }
        } ?? []
        let saved = try PlannedAttendeeRecords.current(for: target.id, in: db)
        return PlannedAttendeesReview(target: target, group: group, time: time, oneTimeDropIns: saved.dropIns,
                                      recurringPlans: recurring, standingStart: start, removedRecurring: saved.removedRecurring,
                                      storedAway: saved.away,
                                      revisionID: saved.id, bookingHeads: booking?.headIDs ?? [])
    }

    func standingSeriesID(for booking: BookingState, in db: Database) throws -> UUID? {
        guard let slotID = booking.heads.first?.standingSlotID else { return nil }
        return try UUID.fetchOne(db, sql: "SELECT series_id FROM standing_slot_revision WHERE replacement_id = ?",
                                 arguments: [slotID]) ?? slotID
    }
}
