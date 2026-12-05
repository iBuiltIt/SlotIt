import Foundation
import GRDB
import SlotItDomain

public struct RecurringAttendeeEditConflict: Equatable, Identifiable, Sendable {
    public struct Alternative: Equatable, Identifiable, Sendable {
        public let id: UUID
        public let effectiveDate: String
        public let ending: ScheduledDropIn.Ending
        public let usesOwnSessions: Bool
        public var honorsUndo: Bool? = nil
        public var isRedo = false
    }

    public let id: UUID
    public let seriesID: UUID
    public let person: DropInPerson
    public let date: String
    public let alternatives: [Alternative]
}

extension PracticeStore {
    public func recurringAttendeeEditConflicts() throws -> [RecurringAttendeeEditConflict] {
        try db.read { db in
            guard let binding = try PracticeSoloPrepaidAttendanceSyncInbox.acceptedBinding(in: db) else { return [] }
            return try PracticeRecurringAttendeeChanges.reviews(for: binding, zone: timeZone, in: db)
        }
    }

    @discardableResult
    public func resolveRecurringAttendeeEdit(_ review: RecurringAttendeeEditConflict, choosing selection: UUID,
                                             id: UUID = UUID()) throws -> UUID {
        try db.write { db in
            guard let binding = try PracticeSoloPrepaidAttendanceSyncInbox.acceptedBinding(in: db) else {
                throw ScheduledDropInError.scheduleChanged
            }
            return try PracticeRecurringAttendeeChanges.resolve(review, choosing: selection, id: id, for: binding,
                                                               zone: timeZone, in: db)
        }
    }
}

enum PracticeRecurringAttendeeChanges {
    static let stopWitnessMigration = "recurring-attendee-stop-history-witness"

    static func migrateStopWitness(_ db: Database) throws {
        try db.execute(sql: "ALTER TABLE scheduled_drop_in_history ADD COLUMN observed_stop_id TEXT")
    }

    static let compatibleRevisionMigration = "recurring-attendee-compatible-revisions"

    static func migrateCompatibleRevisions(_ db: Database) throws {
        try db.execute(sql: """
            ALTER TABLE scheduled_drop_in_revision ADD COLUMN merged_with_id TEXT REFERENCES scheduled_drop_in_revision(id);
            ALTER TABLE scheduled_drop_in_revision ADD COLUMN selected_id TEXT REFERENCES scheduled_drop_in_revision(id);
            ALTER TABLE scheduled_drop_in_revision ADD COLUMN observed_undo_id TEXT;
            ALTER TABLE scheduled_drop_in_revision ADD COLUMN honors_undo INTEGER CHECK (honors_undo IN (0, 1));
            """)
    }

    enum Kind: String, CaseIterable {
        case revision = "recurring-attendee-revision-v1"
        case history = "recurring-attendee-history-v1"

        var table: String {
            switch self {
            case .revision: "scheduled_drop_in_revision"
            case .history: "scheduled_drop_in_history"
            }
        }

        var outbox: String { "\(table)_outbox" }
    }

    struct Change: Codable, Equatable {
        let schedule: UUID
        let previous: UUID?
        var fromDate: String?
        var visitCount: Int?
        var endDate: String?
        var ownSessions: Bool?
        var subject: String?
        var visible: Bool?
        var observedStop: UUID?
        var mergedWith: UUID?
        var selected: UUID?
        var observedUndo: UUID?
        var honorsUndo: Bool?

        var storedSubject: DatabaseValue {
            if let id = subject.flatMap(UUID.init(uuidString:)) { return id.databaseValue }
            return subject.databaseValue
        }

        init(schedule: UUID, previous: UUID?, fromDate: String? = nil, visitCount: Int? = nil, endDate: String? = nil,
             ownSessions: Bool? = nil, subject: String? = nil, visible: Bool? = nil, observedStop: UUID? = nil,
             mergedWith: UUID? = nil, selected: UUID? = nil, observedUndo: UUID? = nil, honorsUndo: Bool? = nil) {
            self.schedule = schedule
            self.previous = previous
            self.fromDate = fromDate
            self.visitCount = visitCount
            self.endDate = endDate
            self.ownSessions = ownSessions
            self.subject = subject
            self.visible = visible
            self.observedStop = observedStop
            self.mergedWith = mergedWith
            self.selected = selected
            self.observedUndo = observedUndo
            self.honorsUndo = honorsUndo
        }

        func validate(as kind: Kind, id: UUID, zone: TimeZone) throws {
            func validDate(_ date: String) -> Bool {
                (try? AppointmentTime(civilDate: date, minuteOfDay: 720, zone: zone, duration: 1)) != nil
            }
            guard schedule != id, previous != id, observedStop != id, observedUndo != id
            else { throw PracticeSyncImportError.unsupportedPayload }
            switch kind {
            case .revision:
                guard let fromDate, validDate(fromDate), subject == nil, visible == nil, observedStop == nil,
                      (visitCount == nil) != (endDate == nil), visitCount.map({ $0 > 0 }) != false,
                      endDate.map({ validDate($0) && $0 >= fromDate }) != false
                else { throw PracticeSyncImportError.unsupportedPayload }
                if let mergedWith, let selected {
                    guard let previous, previous.uuidString < mergedWith.uuidString, id != mergedWith,
                          observedUndo == nil, honorsUndo == nil,
                          selected == previous || selected == mergedWith else { throw PracticeSyncImportError.unsupportedPayload }
                } else if mergedWith != nil || selected != nil { throw PracticeSyncImportError.unsupportedPayload }
                if let observedUndo {
                    guard let previous, previous != observedUndo, honorsUndo != nil else { throw PracticeSyncImportError.unsupportedPayload }
                } else if honorsUndo != nil { throw PracticeSyncImportError.unsupportedPayload }
            case .history:
                guard let subject, fromDate == nil, visitCount == nil, ownSessions == nil, mergedWith == nil, selected == nil,
                      observedUndo == nil, honorsUndo == nil else {
                    throw PracticeSyncImportError.unsupportedPayload
                }
                if subject == "stop" {
                    guard visible == nil, endDate.map(validDate) != false else { throw PracticeSyncImportError.unsupportedPayload }
                } else {
                    guard (subject == "plan" || UUID(uuidString: subject)?.uuidString == subject), visible != nil, endDate == nil,
                          observedStop == nil
                    else { throw PracticeSyncImportError.unsupportedPayload }
                }
            }
        }

        func entry(_ id: UUID, kind: Kind, binding: PracticeSyncBinding) throws -> PracticeSyncStoredOperation {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            let payload = String(decoding: try encoder.encode(self), as: UTF8.self)
            return .init(operation: .init(id: id, recordType: kind.rawValue, payloadJSON: payload),
                         address: binding.address(for: id), isBaseline: false)
        }

        static func decode(_ entry: PracticeSyncStoredOperation, kind: Kind, zone: TimeZone) throws -> Self {
            try decode(entry.operation, kind: kind, zone: zone)
        }

        static func decode(_ operation: PracticeSyncOperation, kind: Kind, zone: TimeZone) throws -> Self {
            guard let change = try? JSONDecoder().decode(Self.self, from: Data(operation.payloadJSON.utf8))
            else { throw PracticeSyncImportError.unsupportedPayload }
            try change.validate(as: kind, id: operation.id, zone: zone)
            return change
        }
    }

    static func enroll(_ id: UUID, kind: Kind, zone: TimeZone, in db: Database) throws {
        guard let bytes = try Data.fetchOne(db, sql: "SELECT state FROM practice_sync_state WHERE id = 1"),
              let binding = try JSONDecoder().decode(PracticeSyncInitializationState.self, from: bytes).acceptedBinding
        else { return }
        try PracticeBookingSync.requireActiveBinding(binding, in: db)
        guard let change = try stored(id, kind: kind, in: db), try PracticeBookingSync.variants(for: id, in: db).isEmpty
        else { throw PracticeSyncError.operationIdentityCollision }
        try change.validate(as: kind, id: id, zone: zone)
        try PracticeBookingSync.remember(change.entry(id, kind: kind, binding: binding), asQuarantined: false, in: db)
    }

    static func pending(for binding: PracticeSyncBinding, in db: Database) throws -> [PracticeSyncStoredOperation] {
        try Kind.allCases.flatMap { kind in
            let ids = try UUID.fetchAll(db, sql: """
                SELECT pending.op_id FROM \(kind.outbox) pending
                JOIN \(kind.table) change ON change.id = pending.op_id
                WHERE NOT EXISTS(SELECT 1 FROM scheduled_drop_in_outbox root WHERE root.op_id = change.schedule_id)
                ORDER BY change.rowid
                """)
            return try ids.compactMap { id -> PracticeSyncStoredOperation? in
                guard let change = try stored(id, kind: kind, in: db),
                      try !PracticeBookingSync.isQuarantined(id, in: db),
                      try !PracticeBookingSync.isQuarantined(change.schedule, in: db) else { return nil }
                let expected = try change.entry(id, kind: kind, binding: binding)
                return try PracticeBookingSync.variants(for: id, in: db).contains(expected) ? expected : nil
            }
        }
    }

    static func hasOnlyLinkedStopHistory(_ id: UUID, for schedule: UUID, binding: PracticeSyncBinding, in db: Database) throws -> Bool {
        let ids = try UUID.fetchAll(db, sql: """
            SELECT history.id FROM scheduled_drop_in_history history
            LEFT JOIN scheduled_drop_in_history_outbox pending ON pending.op_id = history.id
            WHERE history.schedule_id = ? AND (history.subject = 'stop' OR pending.op_id IS NOT NULL)
            """, arguments: [schedule])
        guard !ids.isEmpty else { return false }
        return try ids.allSatisfy { historyID in
            guard let change = try stored(historyID, kind: .history, in: db), change.observedStop == id,
                  change.subject == "stop", try !PracticeBookingSync.isQuarantined(historyID, in: db) else { return false }
            return try PracticeBookingSync.variants(for: historyID, in: db) == [change.entry(historyID, kind: .history, binding: binding)]
        }
    }

    static func acknowledge(_ entries: [PracticeSyncStoredOperation], for binding: PracticeSyncBinding, in db: Database) throws {
        for entry in entries {
            try PracticeBookingSync.requireAddress(entry, for: binding)
            let id = entry.operation.id
            guard let kind = Kind(rawValue: entry.operation.recordType),
                  try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM \(kind.outbox) WHERE op_id = ?)", arguments: [id]) == true,
                  let change = try stored(id, kind: kind, in: db) else { continue }
            guard try change.entry(id, kind: kind, binding: binding) == entry else { throw PracticeSyncError.operationIdentityCollision }
            guard try !PracticeBookingSync.isQuarantined(id, in: db) else { continue }
            try db.execute(sql: "DELETE FROM \(kind.outbox) WHERE op_id = ?", arguments: [id])
        }
    }

    static func remember(_ entries: [PracticeSyncStoredOperation], for binding: PracticeSyncBinding, zone: TimeZone,
                         in db: Database) throws {
        for entry in entries {
            try PracticeBookingSync.requireAddress(entry, for: binding)
            guard let kind = Kind(rawValue: entry.operation.recordType) else { throw PracticeSyncImportError.unsupportedPayload }
            let id = entry.operation.id
            _ = try Change.decode(entry, kind: kind, zone: zone)
            guard id != binding.practiceID else { throw PracticeSyncError.operationIdentityCollision }
            if kind == .revision, try Bool.fetchOne(db, sql: """
                SELECT EXISTS (SELECT 1 FROM scheduled_drop_in_revision WHERE id = ? AND merged_with_id IS NOT NULL AND selected_id IS NULL)
                """, arguments: [id]) == true { throw PracticeSyncError.operationIdentityCollision }
            let variants = try PracticeBookingSync.variants(for: id, in: db)
            if variants.contains(entry) { continue }
            if let rival = variants.first {
                try PracticeBookingSync.quarantine(entry, and: rival, for: binding, in: db)
                continue
            }
            if let existing = try stored(id, kind: kind, in: db) {
                let prior = try existing.entry(id, kind: kind, binding: binding)
                if prior != entry {
                    try PracticeBookingSync.quarantine(entry, and: prior, for: binding, in: db)
                    continue
                }
            } else if try PracticeStore.containsBaselineOperationID(id, in: db) {
                throw PracticeSyncError.operationIdentityCollision
            }
            try PracticeBookingSync.remember(entry, asQuarantined: false, in: db)
        }
    }

    static func applyReady(for binding: PracticeSyncBinding, zone: TimeZone, in db: Database) throws {
        var waiting: [(PracticeSyncStoredOperation, Kind, Change)] = []
        for kind in Kind.allCases {
            waiting += try unprojected(kind, in: db).map { bytes in
                let entry = try JSONDecoder().decode(PracticeSyncStoredOperation.self, from: bytes)
                try PracticeBookingSync.requireAddress(entry, for: binding)
                return (entry, kind, try Change.decode(entry, kind: kind, zone: zone))
            }
        }
        while !waiting.isEmpty {
            var held: [(PracticeSyncStoredOperation, Kind, Change)] = []
            var merged: Set<UUID> = []
            for (entry, kind, change) in waiting {
                if try merged.contains(entry.operation.id) || stored(entry.operation.id, kind: kind, in: db) != nil { continue }
                if let undo = change.observedUndo {
                    if try applyUndoDecision(entry.operation.id, change: change, observing: undo, for: binding, zone: zone, in: db) {
                        merged.insert(undo)
                    } else { held.append((entry, kind, change)) }
                    continue
                }
                if let chosen = change.selected {
                    if try applyChoice(entry.operation.id, change: change, selected: chosen, for: binding, zone: zone, in: db) {
                        if let first = change.previous { merged.insert(first) }
                        if let second = change.mergedWith { merged.insert(second) }
                    } else {
                        held.append((entry, kind, change))
                    }
                    continue
                }
                let competitors = waiting.filter { other, otherKind, otherChange in
                    other.operation.id != entry.operation.id && kind == otherKind && change.schedule == otherChange.schedule
                        && change.previous == otherChange.previous && change.subject == otherChange.subject
                        && (kind != .revision || change != otherChange)
                }
                let isReady = try ready(change, kind: kind, in: db)
                if competitors.isEmpty && isReady {
                    try insert(entry.operation.id, change: change, kind: kind, in: db)
                    continue
                }
                if kind == .revision, competitors.count <= 1,
                   let partner = try mergeConcurrentRevision(entry.operation.id, change: change,
                       waiting: isReady ? competitors.first.map { ($0.0.operation.id, $0.2) } : nil,
                       in: db) {
                    merged.insert(partner)
                    continue
                }
                held.append((entry, kind, change))
            }
            held = try held.filter { item in
                try !merged.contains(item.0.operation.id) && stored(item.0.operation.id, kind: item.1, in: db) == nil
            }
            guard held.count < waiting.count else { return }
            waiting = held
        }
    }

    private static func mergeConcurrentRevision(_ id: UUID, change: Change, waiting: (UUID, Change)?,
                                                in db: Database) throws -> UUID? {
        let applied = try Row.fetchAll(db, sql: """
            SELECT id FROM scheduled_drop_in_revision WHERE schedule_id = ? AND previous_id IS ?
            """, arguments: [change.schedule, change.previous]).map { try $0.decode(UUID.self, forColumn: "id") }
        let peer: (UUID, Change)
        if let waiting, applied.isEmpty {
            peer = waiting
        } else {
            guard waiting == nil, applied.count == 1, let otherID = applied.first,
                  try isCurrentRevision(otherID, for: change.schedule, in: db),
                  try !PracticeBookingSync.isQuarantined(otherID, in: db),
                  let other = try stored(otherID, kind: .revision, in: db) else { return nil }
            peer = (otherID, other)
        }
        guard let combined = try compatibleRevision((id, change), peer, in: db) else { return nil }
        guard try Bool.fetchOne(db, sql: """
            SELECT EXISTS (
                SELECT 1 FROM scheduled_drop_in_history WHERE subject IN (?, ?)
                UNION ALL
                SELECT 1 FROM practice_sync_received receipt
                WHERE (json_extract(CAST(receipt.envelope AS TEXT), '$.operation.recordType') = ?
                    AND lower(json_extract(json_extract(CAST(receipt.envelope AS TEXT), '$.operation.payloadJSON'), '$.subject')) IN (?, ?))
                  OR (json_extract(CAST(receipt.envelope AS TEXT), '$.operation.recordType') = ?
                    AND lower(json_extract(json_extract(CAST(receipt.envelope AS TEXT), '$.operation.payloadJSON'), '$.previous')) IN (?, ?))
            )
            """, arguments: [id, peer.0, Kind.history.rawValue, id.uuidString.lowercased(), peer.0.uuidString.lowercased(),
                              Kind.revision.rawValue, id.uuidString.lowercased(), peer.0.uuidString.lowercased()]) != true else { return nil }
        if try PracticeStore.containsBaselineOperationID(combined.id, in: db) ||
            !PracticeBookingSync.variants(for: combined.id, in: db).isEmpty {
            throw PracticeSyncError.operationIdentityCollision
        }
        try insert(id, change: change, kind: .revision, in: db)
        if applied.isEmpty { try insert(peer.0, change: peer.1, kind: .revision, in: db) }
        try insert(combined.id, change: combined.change, kind: .revision, mergedWith: combined.other, in: db)
        return peer.0
    }

    private static func isCurrentRevision(_ id: UUID, for schedule: UUID, in db: Database) throws -> Bool {
        try activeRevision(for: schedule, in: db) == id
    }

    private static func activeRevision(for schedule: UUID, in db: Database) throws -> UUID? {
        guard let series = try UUID.fetchOne(db, sql: "SELECT series_id FROM scheduled_drop_in WHERE id = ?", arguments: [schedule])
        else { return nil }
        return try ScheduledDropIns.revisions(in: db, seriesID: series)[schedule]?.last?.id
    }

    private typealias Branch = (UUID, Change)

    private static func reviewChoice(_ left: Branch, _ right: Branch, selected: UUID,
                                     staged: [UUID: Change] = [:], in db: Database) throws -> Change? {
        guard left.1.schedule == right.1.schedule, selected == left.0 || selected == right.0 else { return nil }
        let picked = selected == left.0 ? left.1 : right.1
        if left.1.fromDate != right.1.fromDate {
            // A count starts at its own cutoff and skips excluded occurrences.
            // Keep the selected range and payer together when these cuts differ.
            if let payer = picked.ownSessions, try canChooseCountedSibling(left.1, right.1, in: db) {
                return choiceKeeping(picked, payer: payer, from: left, and: right, selected: selected)
            }
            guard let range = try datedRange(for: left.1, and: right.1, in: db) else { return nil }
            if range.laterPayerFollowsEarlierEnding, !range.shorteningKeepsTheLaterPayer, let payer = picked.ownSessions {
                return choiceKeeping(picked, payer: payer, from: left, and: right, selected: selected)
            }
            guard range.earlier.endDate != range.baseEnd, range.later.endDate != range.baseEnd,
                  range.earlier.endDate != range.later.endDate,
                  let payer = range.earlier.ownSessions, range.later.ownSessions == payer
            else { return nil }
            return choiceKeeping(picked, payer: payer, from: left, and: right, selected: selected)
        }
        let opposingUndoChoices = left.1.observedUndo != nil && left.1.observedUndo == right.1.observedUndo
            && left.1.honorsUndo != right.1.honorsUndo
        let differentEndings = (left.1.visitCount, left.1.endDate) != (right.1.visitCount, right.1.endDate)
        guard let commonCutoff = try commonCutoff(for: left, and: right, staged: staged, in: db),
              differentEndings || opposingUndoChoices,
              let leftPayer = left.1.ownSessions, let rightPayer = right.1.ownSessions,
              let source = try PracticeRecurringAttendeeWire.Plan.installed(left.1.schedule, in: db),
              let cutoff = left.1.fromDate, cutoff >= source.startDate,
              source.clientID != nil || (!leftPayer && !rightPayer) else { return nil }
        let payer: Bool
        if opposingUndoChoices { payer = picked.ownSessions == true }
        else if leftPayer == rightPayer { payer = leftPayer }
        else if let base = try baseValues(for: commonCutoff, in: db),
                let merged = merge(base: base.payer, left: leftPayer, right: rightPayer) { payer = merged }
        else { return nil }
        return choiceKeeping(picked, payer: payer, from: left, and: right, selected: selected)
    }

    private static func canChooseCountedSibling(_ left: Change, _ right: Change, in db: Database) throws -> Bool {
        guard left.visitCount != nil || right.visitCount != nil,
              left.previous == right.previous, left.mergedWith == nil, right.mergedWith == nil,
              left.observedUndo == nil, right.observedUndo == nil,
              let leftDate = left.fromDate, let rightDate = right.fromDate,
              let leftPayer = left.ownSessions, let rightPayer = right.ownSessions,
              let source = try PracticeRecurringAttendeeWire.Plan.installed(left.schedule, in: db),
              min(leftDate, rightDate) >= source.startDate,
              source.clientID != nil || (!leftPayer && !rightPayer) else { return false }
        guard let baseID = left.previous else { return true }
        guard let base = try stored(baseID, kind: .revision, in: db), base.schedule == left.schedule,
              let baseDate = base.fromDate else { return false }
        return baseDate <= min(leftDate, rightDate)
    }

    private static func choiceKeeping(_ picked: Change, payer: Bool, from left: Branch, and right: Branch,
                                      selected: UUID) -> Change {
        let parents = [left.0, right.0].sorted { $0.uuidString < $1.uuidString }
        return Change(schedule: picked.schedule, previous: parents[0], fromDate: picked.fromDate, visitCount: picked.visitCount,
                      endDate: picked.endDate, ownSessions: payer, mergedWith: parents[1], selected: selected)
    }

    private static func commonCutoff(for left: Branch, and right: Branch, staged: [UUID: Change], in db: Database) throws -> Change? {
        if left.1.previous == right.1.previous, left.1.mergedWith == right.1.mergedWith { return left.1 }
        let decision = left.1.selected == nil ? right : left
        let newcomer = left.1.selected == nil ? left : right
        guard newcomer.1.selected == nil, decision.1.selected != nil,
              let first = decision.1.previous, let second = decision.1.mergedWith, newcomer.0 != first, newcomer.0 != second,
              let before = try stored(first, kind: .revision, in: db) ?? staged[first],
              let after = try stored(second, kind: .revision, in: db) ?? staged[second],
              before.schedule == newcomer.1.schedule, after.schedule == newcomer.1.schedule,
              before.selected == nil, after.selected == nil,
              before.previous == newcomer.1.previous, after.previous == newcomer.1.previous,
              before.fromDate == newcomer.1.fromDate, after.fromDate == newcomer.1.fromDate
        else { return nil }
        return newcomer.1
    }

    private static func verifiedOriginalParents(of change: Change, staged: [UUID: Change], in db: Database) throws -> [Branch]? {
        guard let first = change.previous, let second = change.mergedWith, let chosen = change.selected,
              let left = try stored(first, kind: .revision, in: db) ?? staged[first],
              let right = try stored(second, kind: .revision, in: db) ?? staged[second],
              left.selected == nil, right.selected == nil, left.observedUndo == nil, right.observedUndo == nil,
              try !PracticeBookingSync.isQuarantined(first, in: db), try !PracticeBookingSync.isQuarantined(second, in: db),
              try reviewChoice((first, left), (second, right), selected: chosen, in: db) == change
        else { return nil }
        return [(first, left), (second, right)]
    }

    private static func pendingBranches(for binding: PracticeSyncBinding, zone: TimeZone, in db: Database) throws -> [Branch] {
        try unprojected(.revision, in: db).map { bytes in
            let entry = try JSONDecoder().decode(PracticeSyncStoredOperation.self, from: bytes)
            try PracticeBookingSync.requireAddress(entry, for: binding)
            return (entry.operation.id, try Change.decode(entry, kind: .revision, zone: zone))
        }
    }

    static func reviews(for binding: PracticeSyncBinding, zone: TimeZone, in db: Database) throws -> [RecurringAttendeeEditConflict] {
        let staged = Dictionary(grouping: try pendingBranches(for: binding, zone: zone, in: db), by: { $0.1.schedule })
        let edits: [RecurringAttendeeEditConflict] = try staged.keys.sorted { $0.uuidString < $1.uuidString }.compactMap { id in
            guard let pending = staged[id], let plan = try PracticeRecurringAttendeeWire.Plan.installed(id, in: db),
                  let pair = try reviewPair(for: id, staged: pending, in: db),
                  let date = [pair.0.1.fromDate, pair.1.1.fromDate].compactMap({ $0 }).min()
            else { return nil }
            let evidence = Dictionary(uniqueKeysWithValues: pending)
            let alternatives = try [pair.0, pair.1].sorted { $0.0.uuidString < $1.0.uuidString }.map { id, _ in
                guard let outcome = try reviewChoice(pair.0, pair.1, selected: id, staged: evidence, in: db)
                else { throw PracticeSyncImportError.unsupportedPayload }
                let candidate = id == pair.0.0 ? pair.0.1 : pair.1.1
                let isRedo = try candidate.observedUndo.flatMap { try stored($0, kind: .history, in: db)?.visible } == true
                return try alternative(id, outcome: outcome, honorsUndo: candidate.honorsUndo, isRedo: isRedo)
            }
            return .init(id: id, seriesID: plan.seriesID, person: plan.clientID.map(DropInPerson.client) ?? .guest,
                         date: date, alternatives: alternatives)
        }
        return try edits + lateUndoReviews(for: binding, zone: zone, in: db).map(\.review)
    }

    private static func alternative(_ id: UUID, outcome: Change, honorsUndo: Bool? = nil, isRedo: Bool = false)
        throws -> RecurringAttendeeEditConflict.Alternative {
        let ending: ScheduledDropIn.Ending
        if let count = outcome.visitCount { ending = .visits(count) }
        else if let through = outcome.endDate { ending = .through(through) }
        else { throw PracticeSyncImportError.unsupportedPayload }
        guard let effectiveDate = outcome.fromDate else { throw PracticeSyncImportError.unsupportedPayload }
        return .init(id: id, effectiveDate: effectiveDate, ending: ending, usesOwnSessions: outcome.ownSessions == true,
                     honorsUndo: honorsUndo ?? outcome.honorsUndo, isRedo: isRedo)
    }

    private struct LateUndoReview {
        let review: RecurringAttendeeEditConflict
        let changes: [UUID: Change]
    }

    private static func lateUndoReviews(for binding: PracticeSyncBinding, zone: TimeZone, in db: Database) throws -> [LateUndoReview] {
        let activeEdits = try Set(pendingBranches(for: binding, zone: zone, in: db).filter { $0.1.observedUndo == nil }.map { $0.1.schedule })
        let staged = try unprojected(.history, in: db).map { data -> Branch in
            let entry = try JSONDecoder().decode(PracticeSyncStoredOperation.self, from: data)
            try PracticeBookingSync.requireAddress(entry, for: binding)
            return (entry.operation.id, try Change.decode(entry, kind: .history, zone: zone))
        }
        let grouped = Dictionary(grouping: staged, by: { $0.1.schedule })
        return try grouped.keys.sorted { $0.uuidString < $1.uuidString }.compactMap { schedule in
            guard !activeEdits.contains(schedule), let pending = grouped[schedule], pending.count == 1, let undo = pending.first,
                  let active = try activeRevision(for: schedule, in: db),
                  let plan = try PracticeRecurringAttendeeWire.Plan.installed(schedule, in: db),
                  let applied = try undoDecision(at: active, observing: undo, honoring: true, in: db),
                  let kept = try undoDecision(at: active, observing: undo, honoring: false, in: db), let date = kept.fromDate
            else { return nil }
            let review = RecurringAttendeeEditConflict(id: schedule, seriesID: plan.seriesID,
                person: plan.clientID.map(DropInPerson.client) ?? .guest, date: date,
                alternatives: [try alternative(active, outcome: kept, isRedo: undo.1.visible == true),
                               try alternative(undo.0, outcome: applied, isRedo: undo.1.visible == true)])
            return LateUndoReview(review: review, changes: [active: kept, undo.0: applied])
        }
    }

    private static func undoDecision(at previous: UUID, observing undo: Branch, honoring: Bool, in db: Database) throws -> Change? {
        guard let showing = undo.1.visible, let target = undo.1.subject.flatMap(UUID.init(uuidString:)),
              let current = try stored(previous, kind: .revision, in: db), current.schedule == undo.1.schedule,
              try !PracticeBookingSync.isQuarantined(previous, in: db), try !PracticeBookingSync.isQuarantined(undo.0, in: db)
        else { return nil }
        if showing {
            guard let originalUndoID = current.observedUndo, originalUndoID == undo.1.previous,
                  let originalUndo = try stored(originalUndoID, kind: .history, in: db), originalUndo.visible == false,
                  originalUndo.subject == undo.1.subject, originalUndo.schedule == current.schedule,
                  try !PracticeBookingSync.isQuarantined(originalUndoID, in: db),
                  let reviewedID = current.previous, let reviewed = try stored(reviewedID, kind: .revision, in: db)
            else { return nil }
            return historyDecision(observing: undo.0, from: previous, outcome: honoring ? reviewed : current, honoring: honoring)
        }
        guard undo.1.previous == nil,
              let first = current.previous,
              let second = try UUID.fetchOne(db, sql: "SELECT merged_with_id FROM scheduled_drop_in_revision WHERE id = ?", arguments: [previous]),
              target == first || target == second,
              let remaining = try stored(target == first ? second : first, kind: .revision, in: db),
              remaining.selected == nil, remaining.fromDate == current.fromDate
        else { return nil }
        return historyDecision(observing: undo.0, from: previous, outcome: honoring ? remaining : current, honoring: honoring)
    }

    private static func historyDecision(observing id: UUID, from previous: UUID, outcome: Change, honoring: Bool) -> Change {
        Change(schedule: outcome.schedule, previous: previous, fromDate: outcome.fromDate,
                      visitCount: outcome.visitCount, endDate: outcome.endDate, ownSessions: outcome.ownSessions,
                      observedUndo: id, honorsUndo: honoring)
    }

    private static func reviewPair(for schedule: UUID, staged: [Branch], in db: Database) throws -> (Branch, Branch)? {
        let currentID = try activeRevision(for: schedule, in: db)
        let evidence = Dictionary(uniqueKeysWithValues: staged)
        let consumed = try Set(staged.flatMap { try verifiedOriginalParents(of: $0.1, staged: evidence, in: db)?.map(\.0) ?? [] })
        var candidates = staged.filter { !consumed.contains($0.0) }
        if candidates.count == 1, let currentID, let current = try stored(currentID, kind: .revision, in: db) {
            if !consumed.contains(currentID) { candidates.append((currentID, current)) }
        }
        guard candidates.count == 2 else { return nil }
        let left = candidates[0]
        let right = candidates[1]
        guard currentID == left.0 || currentID == right.0 || isBothBranchesBase(currentID, left: left, right: right),
              try !PracticeBookingSync.isQuarantined(left.0, in: db), try !PracticeBookingSync.isQuarantined(right.0, in: db),
              try !hasHistoryFor(left.0, right.0, in: db),
              try reviewChoice(left, right, selected: left.0, staged: evidence, in: db) != nil
        else { return nil }
        return (left, right)
    }

    private static func isBothBranchesBase(_ current: UUID?, left: Branch, right: Branch) -> Bool {
        guard left.1.selected == nil else { return false }
        return current == left.1.previous && current == right.1.previous
    }

    static func resolve(_ review: RecurringAttendeeEditConflict, choosing selection: UUID, id: UUID,
                        for binding: PracticeSyncBinding, zone: TimeZone, in db: Database) throws -> UUID {
        try PracticeBookingSync.requireActiveBinding(binding, in: db)
        if let already = try stored(id, kind: .revision, in: db) {
            let intended = already.observedUndo == nil ? already.selected : (already.honorsUndo == true ? already.observedUndo : already.previous)
            guard intended == selection, already.schedule == review.id,
                  Set([already.previous, already.mergedWith ?? already.observedUndo].compactMap { $0 }) == Set(review.alternatives.map(\.id)),
                  try PracticeBookingSync.variants(for: id, in: db) == [already.entry(id, kind: .revision, binding: binding)]
            else { throw PracticeSyncError.operationIdentityCollision }
            return id
        }
        let choice: Change
        if let undo = try lateUndoReviews(for: binding, zone: zone, in: db).first(where: { $0.review == review }),
           let candidate = undo.changes[selection] { choice = candidate }
        else {
            let staged = try pendingBranches(for: binding, zone: zone, in: db).filter { $0.1.schedule == review.id }
            guard try reviews(for: binding, zone: zone, in: db).contains(review),
                  let pair = try reviewPair(for: review.id, staged: staged, in: db),
                  let candidate = try reviewChoice(pair.0, pair.1, selected: selection,
                      staged: Dictionary(uniqueKeysWithValues: staged), in: db)
            else { throw ScheduledDropInError.scheduleChanged }
            choice = candidate
        }
        guard id != binding.practiceID, try !PracticeStore.containsBaselineOperationID(id, in: db),
              try PracticeBookingSync.variants(for: id, in: db).isEmpty else { throw PracticeSyncError.operationIdentityCollision }
        if let undo = choice.observedUndo {
            guard try applyUndoDecision(id, change: choice, observing: undo, for: binding, zone: zone, in: db)
            else { throw ScheduledDropInError.scheduleChanged }
        } else {
            guard try applyChoice(id, change: choice, selected: selection, for: binding, zone: zone, in: db)
            else { throw ScheduledDropInError.scheduleChanged }
        }
        try db.execute(sql: "INSERT INTO scheduled_drop_in_revision_outbox VALUES (?)", arguments: [id])
        try enroll(id, kind: .revision, zone: zone, in: db)
        return id
    }

    private static func applyUndoDecision(_ id: UUID, change: Change, observing undoID: UUID, for binding: PracticeSyncBinding,
                                          zone: TimeZone, in db: Database) throws -> Bool {
        guard let previous = change.previous, let honor = change.honorsUndo, try !PracticeBookingSync.isQuarantined(undoID, in: db)
        else { return false }
        let installed = try stored(undoID, kind: .history, in: db)
        let undo: Change
        if let installed { undo = installed }
        else {
            guard let received = try PracticeBookingSync.variants(for: undoID, in: db).first,
                  received.operation.recordType == Kind.history.rawValue else { return false }
            try PracticeBookingSync.requireAddress(received, for: binding)
            undo = try Change.decode(received, kind: .history, zone: zone)
        }
        guard try undoDecision(at: previous, observing: (undoID, undo), honoring: honor, in: db) == change
        else { throw PracticeSyncImportError.unsupportedPayload }
        let active = try activeRevision(for: change.schedule, in: db)
        if active != previous {
            guard let active, try stored(active, kind: .revision, in: db) == change else { return false }
        }
        if installed == nil { try insert(undoID, change: undo, kind: .history, in: db) }
        try insert(id, change: change, kind: .revision, in: db)
        return true
    }

    static func validateUndoDecision(_ id: UUID, observing undoID: UUID, in db: Database) throws {
        guard let saved = try stored(id, kind: .revision, in: db), let previous = saved.previous, let honor = saved.honorsUndo,
              let undo = try stored(undoID, kind: .history, in: db),
              try undoDecision(at: previous, observing: (undoID, undo), honoring: honor, in: db) == saved
        else { throw PracticeSyncImportError.unsupportedPayload }
    }

    private static func applyChoice(_ id: UUID, change: Change, selected: UUID, for binding: PracticeSyncBinding,
                                    zone: TimeZone, in db: Database) throws -> Bool {
        guard let first = change.previous, let second = change.mergedWith,
              let left = try knownBranch(first, for: binding, zone: zone, in: db),
              let right = try knownBranch(second, for: binding, zone: zone, in: db) else { return false }
        let pending = try pendingBranches(for: binding, zone: zone, in: db)
        let evidence = Dictionary(uniqueKeysWithValues: pending)
        guard let expected = try reviewChoice((first, left), (second, right), selected: selected, staged: evidence, in: db)
        else { return false }
        guard expected == change else { throw PracticeSyncImportError.unsupportedPayload }
        let equivalent = try UUID.fetchOne(db, sql: """
            SELECT revision.id FROM scheduled_drop_in_revision revision
            WHERE revision.schedule_id = ? AND revision.previous_id = ? AND revision.merged_with_id = ? AND revision.selected_id = ?
              AND NOT EXISTS(SELECT 1 FROM practice_sync_received receipt WHERE receipt.op_id = revision.id AND receipt.quarantined)
            LIMIT 1
            """, arguments: [change.schedule, first, second, selected])
        if let equivalent, try stored(equivalent, kind: .revision, in: db) == change {
            try insert(id, change: change, kind: .revision, in: db)
            return true
        }
        let current = try activeRevision(for: change.schedule, in: db)
        guard current == first || current == second || isBothBranchesBase(current, left: (first, left), right: (second, right))
        else { return false }
        let alreadyReviewed = try [left, right].flatMap { try verifiedOriginalParents(of: $0, staged: evidence, in: db)?.map(\.0) ?? [] }
        let covered = Set(alreadyReviewed).union([first, second, id])
        guard try !hasHistoryFor(first, second, in: db),
              !pending.contains(where: { otherID, other in
                  !covered.contains(otherID) && other.schedule == change.schedule
                      && other.previous == left.previous && other.mergedWith == left.mergedWith
              }) else { return false }
        var missing: [Branch] = []
        for (sourceID, source) in [(first, left), (second, right)] where try stored(sourceID, kind: .revision, in: db) == nil {
            if let chosen = source.selected {
                if let a = source.previous, let b = source.mergedWith,
                   let priorA = try stored(a, kind: .revision, in: db), let priorB = try stored(b, kind: .revision, in: db) {
                    guard try reviewChoice((a, priorA), (b, priorB), selected: chosen, in: db) == source else { return false }
                    missing.append((sourceID, source))
                    continue
                }
                guard let parents = try verifiedOriginalParents(of: source, staged: evidence, in: db),
                      try !hasHistoryFor(parents[0].0, parents[1].0, in: db) else { return false }
                for (parentID, parent) in parents where try stored(parentID, kind: .revision, in: db) == nil {
                    guard try revisionHasParent(parent, in: db) else { return false }
                    if !missing.contains(where: { $0.0 == parentID }) { missing.append((parentID, parent)) }
                }
            } else if let undoID = source.observedUndo, let honor = source.honorsUndo {
                guard let previous = source.previous, let undo = try stored(undoID, kind: .history, in: db),
                      try undoDecision(at: previous, observing: (undoID, undo), honoring: honor, in: db) == source else { return false }
            } else if try !revisionHasParent(source, in: db) {
                return false
            }
            missing.append((sourceID, source))
        }
        for (sourceID, source) in missing {
            try insert(sourceID, change: source, kind: .revision, in: db)
        }
        try insert(id, change: change, kind: .revision, in: db)
        return true
    }

    private static func revisionHasParent(_ change: Change, in db: Database) throws -> Bool {
        guard let previous = change.previous else { return true }
        return try stored(previous, kind: .revision, in: db)?.schedule == change.schedule
            && !PracticeBookingSync.isQuarantined(previous, in: db)
    }

    private static func hasHistoryFor(_ first: UUID, _ second: UUID, in db: Database) throws -> Bool {
        try Bool.fetchOne(db, sql: """
            SELECT EXISTS (
                SELECT 1 FROM scheduled_drop_in_history WHERE subject IN (?, ?)
                UNION ALL
                SELECT 1 FROM practice_sync_received receipt
                WHERE json_extract(CAST(receipt.envelope AS TEXT), '$.operation.recordType') = ?
                  AND lower(json_extract(json_extract(CAST(receipt.envelope AS TEXT), '$.operation.payloadJSON'), '$.subject')) IN (?, ?)
            )
            """, arguments: [first, second, Kind.history.rawValue, first.uuidString.lowercased(), second.uuidString.lowercased()]) == true
    }

    private static func knownBranch(_ id: UUID, for binding: PracticeSyncBinding, zone: TimeZone, in db: Database) throws -> Change? {
        guard try !PracticeBookingSync.isQuarantined(id, in: db) else { return nil }
        if let applied = try stored(id, kind: .revision, in: db) { return applied }
        guard let entry = try PracticeBookingSync.variants(for: id, in: db).first, entry.operation.recordType == Kind.revision.rawValue
        else { return nil }
        try PracticeBookingSync.requireAddress(entry, for: binding)
        return try Change.decode(entry, kind: .revision, zone: zone)
    }

    private static func compatibleRevision(_ left: (UUID, Change), _ right: (UUID, Change), in db: Database)
        throws -> (id: UUID, change: Change, other: UUID)? {
        let base = left.1
        let incoming = right.1
        if base.fromDate != incoming.fromDate {
            guard let range = try datedRange(for: base, and: incoming, in: db) else { return nil }
            if range.earlier.endDate == range.later.endDate, range.earlier.ownSessions == range.later.ownSessions,
               range.earlier.ownSessions == range.basePayer {
                return mergedRevision(left, right, date: range.earlier.fromDate, ending: (nil, range.earlier.endDate),
                                      payer: range.basePayer)
            }
            // Before the later payer cutoff, a shortening that still reaches
            // that date leaves the shared plan intact. Start the merged suffix
            // at the payer cutoff and keep only the surviving dated visits.
            if range.shorteningKeepsTheLaterPayer, let payer = range.later.ownSessions {
                return mergedRevision(left, right, date: range.later.fromDate, ending: (nil, range.earlier.endDate),
                                      payer: payer)
            }
            // An earlier payer-only edit and a later ending-only edit update
            // different parts of one dated range. The later endpoint cannot
            // remove visits before either author expected the change.
            guard range.earlier.endDate == range.baseEnd, range.earlier.ownSessions != range.basePayer,
                  range.later.endDate != range.baseEnd, range.later.ownSessions == range.basePayer,
                  let payer = range.earlier.ownSessions else { return nil }
            return mergedRevision(left, right, date: range.earlier.fromDate, ending: (nil, range.later.endDate), payer: payer)
        }
        guard base.schedule == incoming.schedule, base.previous == incoming.previous, base.fromDate == incoming.fromDate,
              let values = try baseValues(for: base, in: db)
        else { return nil }
        guard let leftPayer = base.ownSessions, let rightPayer = incoming.ownSessions,
              values.isClient || (!leftPayer && !rightPayer),
              let ending = merge(base: values.ending, left: (base.visitCount, base.endDate), right: (incoming.visitCount, incoming.endDate)),
              let payer = merge(base: values.payer, left: leftPayer, right: rightPayer),
              (ending != (base.visitCount, base.endDate) || payer != leftPayer),
              (ending != (incoming.visitCount, incoming.endDate) || payer != rightPayer)
        else { return nil }
        return mergedRevision(left, right, date: base.fromDate, ending: ending, payer: payer)
    }

    private static func mergedRevision(_ left: Branch, _ right: Branch, date: String?, ending: (Int?, String?), payer: Bool)
        -> (id: UUID, change: Change, other: UUID) {
        let parents = [left.0, right.0].sorted { $0.uuidString < $1.uuidString }
        let id = ScheduleIdentity.version5(namespace: left.1.schedule,
            name: "recurring-attendee-merge-v1/" + parents.map(\.uuidString).joined(separator: "/"))
        return (id, Change(schedule: left.1.schedule, previous: parents[0], fromDate: date,
                           visitCount: ending.0, endDate: ending.1, ownSessions: payer), parents[1])
    }

    private struct DatedRange {
        let earlier: Change
        let later: Change
        let baseEnd: String
        let basePayer: Bool

        var laterPayerFollowsEarlierEnding: Bool {
            earlier.endDate != baseEnd && earlier.ownSessions == basePayer && later.endDate == baseEnd &&
                later.ownSessions.map { $0 != basePayer } == true
        }

        var shorteningKeepsTheLaterPayer: Bool {
            guard laterPayerFollowsEarlierEnding, let end = earlier.endDate, let payerStarts = later.fromDate else { return false }
            return payerStarts <= end && end < baseEnd
        }
    }

    private static func datedRange(for left: Change, and right: Change, in db: Database) throws -> DatedRange? {
        guard left.schedule == right.schedule, left.previous == right.previous,
              left.mergedWith == nil, right.mergedWith == nil, left.observedUndo == nil, right.observedUndo == nil,
              left.endDate != nil, right.endDate != nil, let leftDate = left.fromDate, let rightDate = right.fromDate,
              leftDate != rightDate, let plan = try PracticeRecurringAttendeeWire.Plan.installed(left.schedule, in: db),
              min(leftDate, rightDate) >= plan.startDate,
              plan.clientID != nil || (left.ownSessions == false && right.ownSessions == false) else { return nil }
        let baseEnd: String?
        let basePayer: Bool?
        if let previous = left.previous {
            guard let prior = try stored(previous, kind: .revision, in: db), prior.schedule == left.schedule,
                  let previousDate = prior.fromDate, previousDate <= min(leftDate, rightDate)
            else { return nil }
            baseEnd = prior.endDate
            basePayer = prior.ownSessions
        } else {
            baseEnd = plan.endDate
            basePayer = plan.usesOwnSessions
        }
        guard let baseEnd, let basePayer, max(leftDate, rightDate) <= baseEnd else { return nil }
        return .init(earlier: leftDate < rightDate ? left : right, later: leftDate < rightDate ? right : left,
                     baseEnd: baseEnd, basePayer: basePayer)
    }

    private static func baseValues(for change: Change, in db: Database) throws -> (ending: (Int?, String?), payer: Bool, isClient: Bool)? {
        guard let root = try Row.fetchOne(db, sql: "SELECT * FROM scheduled_drop_in WHERE id = ?", arguments: [change.schedule])
        else { return nil }
        let client = (root["client_id"] as UUID?) != nil
        if let previous = change.previous {
            guard let prior = try stored(previous, kind: .revision, in: db), prior.fromDate == change.fromDate,
                  let payer = prior.ownSessions else { return nil }
            return ((prior.visitCount, prior.endDate), payer, client)
        }
        guard change.fromDate == (try root.decode(String.self, forColumn: "start_date")) else { return nil }
        return ((try root.decode(forColumn: "visit_count"), try root.decode(forColumn: "end_date")),
                try root.decode(forColumn: "own_sessions"), client)
    }

    private static func merge(base: (Int?, String?), left: (Int?, String?), right: (Int?, String?)) -> (Int?, String?)? {
        if left == right || right == base { return left }
        if left == base { return right }
        return nil
    }

    private static func merge(base: Bool, left: Bool, right: Bool) -> Bool? {
        if left == right || right == base { return left }
        return left == base ? right : nil
    }

    static func validateMerge(_ id: UUID, first: UUID?, second: UUID, in db: Database) throws {
        guard let first, let left = try stored(first, kind: .revision, in: db),
              let right = try stored(second, kind: .revision, in: db),
              let result = try stored(id, kind: .revision, in: db)
        else { throw PracticeSyncImportError.unsupportedPayload }
        if let selected = result.selected {
            guard try reviewChoice((first, left), (second, right), selected: selected, in: db) == result
            else { throw PracticeSyncImportError.unsupportedPayload }
            return
        }
        guard let combined = try compatibleRevision((first, left), (second, right), in: db),
              combined.id == id, combined.change == result, combined.other == second
        else { throw PracticeSyncImportError.unsupportedPayload }
    }

    static func isMergeParticipant(_ id: UUID, in db: Database) throws -> Bool {
        try Bool.fetchOne(db, sql: """
            SELECT EXISTS (SELECT 1 FROM scheduled_drop_in_revision WHERE merged_with_id IS NOT NULL
                AND ? IN (id, previous_id, merged_with_id))
            """, arguments: [id]) == true
    }

    static func portableChanges(zone: TimeZone, in db: Database) throws -> [PracticeSyncOperation] {
        let staged = try Kind.allCases.flatMap { kind in
            try unprojected(kind, includingQuarantined: true, in: db).map { data in
                let entry = try JSONDecoder().decode(PracticeSyncStoredOperation.self, from: data)
                return (entry, kind, try Change.decode(entry, kind: kind, zone: zone))
            }
        }
        if staged.isEmpty { return [] }
        guard let binding = try PracticeSoloPrepaidAttendanceSyncInbox.acceptedBinding(in: db)
        else { throw RecurringAttendeeReplayError.portableEvidenceRequired }
        var stagedByID: [UUID: (Kind, Change)] = [:]
        for (entry, kind, change) in staged {
            try PracticeBookingSync.requireAddress(entry, for: binding)
            let id = entry.operation.id
            guard stagedByID.updateValue((kind, change), forKey: id) == nil,
                  try !PracticeBookingSync.isQuarantined(id, in: db),
                  try !PracticeBookingSync.isQuarantined(change.schedule, in: db)
            else { throw RecurringAttendeeReplayError.portableEvidenceRequired }
        }
        func require(_ id: UUID, kind: Kind, sameSchedule: UUID) throws -> Change {
            let dependency: Change?
            if let staged = stagedByID[id], staged.0 == kind { dependency = staged.1 }
            else { dependency = try stored(id, kind: kind, in: db) }
            guard let dependency, dependency.schedule == sameSchedule, try !PracticeBookingSync.isQuarantined(id, in: db)
            else { throw RecurringAttendeeReplayError.portableEvidenceRequired }
            return dependency
        }
        var causalParents: [UUID: Set<UUID>] = [:]
        for (entry, kind, change) in staged {
            guard let plan = try PracticeRecurringAttendeeWire.Plan.installed(change.schedule, in: db)
            else { throw RecurringAttendeeReplayError.portableEvidenceRequired }
            var parents = Set([change.previous, change.mergedWith].compactMap { $0 })
            for id in parents {
                guard try require(id, kind: kind, sameSchedule: change.schedule).subject == change.subject
                else { throw RecurringAttendeeReplayError.portableEvidenceRequired }
            }
            if kind == .revision {
                guard let fromDate = change.fromDate, fromDate >= plan.startDate, change.ownSessions != true || plan.clientID != nil
                else { throw RecurringAttendeeReplayError.portableEvidenceRequired }
                if let undo = change.observedUndo {
                    _ = try require(undo, kind: .history, sameSchedule: change.schedule)
                    parents.insert(undo)
                }
            } else if change.subject == "stop" {
                let graph = try PracticeRecurringStopChoices.graph(for: change.schedule, in: db)
                guard change.observedStop.map({ graph.dates[$0] != nil }) ?? !graph.dates.isEmpty
                else { throw RecurringAttendeeReplayError.portableEvidenceRequired }
            } else if let revision = change.subject.flatMap(UUID.init(uuidString:)) {
                _ = try require(revision, kind: .revision, sameSchedule: change.schedule)
                parents.insert(revision)
            }
            causalParents[entry.operation.id] = parents
        }
        _ = try PracticeSessionNoteResolutionRecords.order(causalParents)
        return staged.map { $0.0.operation }
    }

    static func hasUnsettledChanges(for schedules: Set<UUID>, on date: String? = nil, zone: TimeZone, in db: Database) throws -> Bool {
        guard !schedules.isEmpty else { return false }
        if try PracticePortableVisitReviews.holdsRecurring(schedules, on: date, zone: zone, in: db) { return true }
        for kind in Kind.allCases {
            for bytes in try unprojected(kind, includingQuarantined: true, in: db) {
                let entry = try JSONDecoder().decode(PracticeSyncStoredOperation.self, from: bytes)
                guard let change = try? Change.decode(entry, kind: kind, zone: zone), schedules.contains(change.schedule) else { continue }
                if let date, let cutoff = change.fromDate, date < cutoff {
                    if kind == .revision, let id = try activeRevision(for: change.schedule, in: db),
                       let active = try stored(id, kind: .revision, in: db), let earlier = active.fromDate, date >= earlier,
                       try reviewChoice((id, active), (entry.operation.id, change), selected: id, in: db) != nil {
                        return true
                    }
                    continue
                }
                return true
            }
        }
        return false
    }

    private static func unprojected(_ kind: Kind, includingQuarantined: Bool = false, in db: Database) throws -> [Data] {
        try Data.fetchAll(db, sql: """
            SELECT received.envelope FROM practice_sync_received received
            WHERE json_extract(CAST(received.envelope AS TEXT), '$.operation.recordType') = ?
              AND ((? AND received.quarantined) OR (NOT received.quarantined
                  AND NOT EXISTS(SELECT 1 FROM \(kind.table) materialized WHERE materialized.id = received.op_id)))
            ORDER BY received.op_id
            """, arguments: [kind.rawValue, includingQuarantined])
    }

    private static func ready(_ change: Change, kind: Kind, in db: Database) throws -> Bool {
        guard let plan = try Row.fetchOne(db, sql: "SELECT series_id, client_id, start_date FROM scheduled_drop_in WHERE id = ?", arguments: [change.schedule]),
              try !PracticeBookingSync.isQuarantined(change.schedule, in: db) else { return false }
        let series: UUID = try plan.decode(forColumn: "series_id")
        if let previous = change.previous {
            guard let parent = try stored(previous, kind: kind, in: db),
                  try !PracticeBookingSync.isQuarantined(previous, in: db) else { return false }
            guard parent.schedule == change.schedule, parent.subject == change.subject else { throw PracticeSyncImportError.unsupportedPayload }
        }
        switch kind {
        case .revision:
            guard let start = change.fromDate, start >= (try plan.decode(String.self, forColumn: "start_date")),
                  change.ownSessions != true || (plan["client_id"] as UUID?) != nil
            else { throw PracticeSyncImportError.unsupportedPayload }
            let current = try ScheduledDropIns.revisions(in: db, seriesID: series)[change.schedule]?.last?.id
            if current == change.previous { return true }
            guard let current, let visible = try stored(current, kind: .revision, in: db) else { return false }
            if visible == change { return true }
            guard let previous = change.previous, let observed = try stored(previous, kind: .revision, in: db)
            else { return false }
            return visible == observed
        case .history:
            if change.subject == "stop" {
                let graph = try PracticeRecurringStopChoices.graph(for: change.schedule, in: db)
                guard !graph.dates.isEmpty else { return false }
                if let observedStop = change.observedStop {
                    guard graph.heads == [observedStop], try !PracticeBookingSync.isQuarantined(observedStop, in: db) else { return false }
                }
            }
            if let subject = change.subject.flatMap(UUID.init(uuidString:)) {
                guard let revision = try stored(subject, kind: .revision, in: db),
                      try !isMergeParticipant(subject, in: db) else { return false }
                guard revision.schedule == change.schedule else { throw PracticeSyncImportError.unsupportedPayload }
            }
            let current = try UUID.fetchOne(db, sql: """
                SELECT id FROM scheduled_drop_in_history WHERE schedule_id = ? AND subject = ? ORDER BY rowid DESC LIMIT 1
                """, arguments: [change.schedule, change.storedSubject])
            return current == change.previous
        }
    }

    private static func insert(_ id: UUID, change: Change, kind: Kind, mergedWith: UUID? = nil, in db: Database) throws {
        switch kind {
        case .revision:
            try db.execute(sql: """
                INSERT INTO scheduled_drop_in_revision
                    (id, schedule_id, previous_id, from_date, visit_count, end_date, own_sessions, merged_with_id, selected_id,
                     observed_undo_id, honors_undo)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """, arguments: [id, change.schedule, change.previous, change.fromDate, change.visitCount, change.endDate,
                                 change.ownSessions, change.mergedWith ?? mergedWith, change.selected, change.observedUndo, change.honorsUndo])
        case .history:
            try db.execute(sql: """
                INSERT INTO scheduled_drop_in_history (id, schedule_id, subject, previous_id, visible, effective_date, observed_stop_id)
                VALUES (?, ?, ?, ?, ?, ?, ?)
                """, arguments: [id, change.schedule, change.storedSubject, change.previous, change.visible, change.endDate, change.observedStop])
        }
    }

    private static func stored(_ id: UUID, kind: Kind, in db: Database) throws -> Change? {
        guard let row = try Row.fetchOne(db, sql: "SELECT * FROM \(kind.table) WHERE id = ?", arguments: [id]) else { return nil }
        switch kind {
        case .revision:
            let schedule: UUID = try row.decode(forColumn: "schedule_id")
            let previous: UUID? = try row.decode(forColumn: "previous_id")
            let fromDate: String = try row.decode(forColumn: "from_date")
            let visitCount: Int? = try row.decode(forColumn: "visit_count")
            let endDate: String? = try row.decode(forColumn: "end_date")
            let ownSessions: Bool? = try row.decode(forColumn: "own_sessions")
            let mergedWith: UUID? = try row.decode(forColumn: "merged_with_id")
            let selected: UUID? = try row.decode(forColumn: "selected_id")
            let observedUndo: UUID? = try row.decode(forColumn: "observed_undo_id")
            let honorsUndo: Bool? = try row.decode(forColumn: "honors_undo")
            return .init(schedule: schedule, previous: previous, fromDate: fromDate, visitCount: visitCount,
                         endDate: endDate, ownSessions: ownSessions, mergedWith: selected == nil ? nil : mergedWith,
                         selected: selected, observedUndo: observedUndo, honorsUndo: honorsUndo)
        case .history:
            let id = UUID.fromDatabaseValue(row["subject"])
            let subject: String = try id?.uuidString ?? row.decode(forColumn: "subject")
            return try .init(schedule: row.decode(forColumn: "schedule_id"), previous: row.decode(forColumn: "previous_id"),
                             endDate: row.decode(forColumn: "effective_date"), subject: subject,
                             visible: row.decode(forColumn: "visible"), observedStop: row.decode(forColumn: "observed_stop_id"))
        }
    }
}
