import Foundation
import GRDB
import SlotItDomain

public enum PracticeWeeklyScheduleSyncSubject: Hashable, Sendable {
    case clientAvailability(clientID: UUID, weekday: Int)
    case practiceHours(weekday: Int)
}

public enum PracticeWeeklyScheduleField: String, Codable, Hashable, CaseIterable, Sendable {
    case availabilityWindow, preferredWindow, practiceHours
}

public enum PracticeWeeklyScheduleValue: Equatable, Sendable {
    case availability(clientID: UUID, WeeklyAvailability)
    case hours(weekday: Int, windows: [Range<Int>])

    public var subject: PracticeWeeklyScheduleSyncSubject {
        switch self {
        case .availability(let clientID, let schedule): .clientAvailability(clientID: clientID, weekday: schedule.weekday)
        case .hours(let weekday, _): .practiceHours(weekday: weekday)
        }
    }

    public func windows(for field: PracticeWeeklyScheduleField) -> [Range<Int>] {
        switch (self, field) {
        case (.availability(_, let schedule), .availabilityWindow): [schedule.window]
        case (.availability(_, let schedule), .preferredWindow): schedule.preference.map { [$0] } ?? []
        case (.hours(_, let windows), .practiceHours): windows
        default: []
        }
    }
}

struct PracticeWeeklyScheduleSyncRevision {
    static let availabilityType = "client-weekly-availability-v1"
    static let hoursType = "practice-hours-revision-v1"
    static let recordTypes: Set<String> = [availabilityType, hoursType]
    static let migration = "practice-weekly-schedule-causality"

    typealias Value = PracticeWeeklyScheduleValue

    static func migrate(_ db: Database) throws {
        try db.execute(sql: "ALTER TABLE client_schedule_op ADD COLUMN weekly_wire TEXT")
        try db.execute(sql: "ALTER TABLE practice_hours_op ADD COLUMN weekly_wire TEXT")
    }

    private struct Window: Codable {
        let start: Int
        let end: Int

        init(_ range: Range<Int>) {
            start = range.lowerBound
            end = range.upperBound
        }

        var range: Range<Int> {
            get throws {
                guard start >= 0, end <= 1440, start < end else { throw PracticeSyncImportError.unsupportedPayload }
                return start..<end
            }
        }
    }

    private struct Availability: Codable {
        let clientID: UUID
        let weekday: Int
        let window: Window
        let preference: Window?
        let predecessorID: UUID?
        let additionalParents: [UUID]?
        let writing: [PracticeWeeklyScheduleField]?
    }

    private struct Hours: Codable {
        let weekday: Int
        let windows: [Window]
        let predecessorID: UUID?
        let additionalParents: [UUID]?
        let writing: [PracticeWeeklyScheduleField]?
    }

    let id: UUID
    let predecessors: Set<UUID>
    let value: Value
    let writing: Set<PracticeWeeklyScheduleField>?
    var predecessorID: UUID? { predecessors.min { $0.uuidString < $1.uuidString } }
    var subject: PracticeWeeklyScheduleSyncSubject { value.subject }

    init(id: UUID, predecessors: Set<UUID>, value: Value, writing: Set<PracticeWeeklyScheduleField>? = nil) {
        self.id = id
        self.predecessors = predecessors
        self.value = value
        self.writing = writing
    }

    init(id: UUID, predecessorID: UUID?, value: Value) {
        self.init(id: id, predecessors: predecessorID.map { [$0] } ?? [], value: value)
    }

    func entry(binding: PracticeSyncBinding) throws -> PracticeSyncStoredOperation {
        PracticeSyncStoredOperation(operation: try operation(), address: binding.address(for: id), isBaseline: false)
    }

    func operation() throws -> PracticeSyncOperation {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let type: String
        let payload: Data
        let additionalParents = predecessors.filter { $0 != predecessorID }.sorted { $0.uuidString < $1.uuidString }
        let additional = additionalParents.isEmpty ? nil : additionalParents
        let fields = writing?.sorted { $0.rawValue < $1.rawValue }
        switch value {
        case .availability(let clientID, let schedule):
            type = Self.availabilityType
            payload = try encoder.encode(Availability(clientID: clientID, weekday: schedule.weekday,
                window: Window(schedule.window), preference: schedule.preference.map(Window.init), predecessorID: predecessorID,
                additionalParents: additional, writing: fields))
        case .hours(let weekday, let windows):
            type = Self.hoursType
            payload = try encoder.encode(Hours(weekday: weekday, windows: windows.map(Window.init), predecessorID: predecessorID,
                                               additionalParents: additional, writing: fields))
        }
        return PracticeSyncOperation(id: id, recordType: type, payloadJSON: String(decoding: payload, as: UTF8.self))
    }

    static func decode(_ entry: PracticeSyncStoredOperation) throws -> Self {
        try decode(entry.operation)
    }

    static func decode(_ op: PracticeSyncOperation) throws -> Self {
        let decoder = JSONDecoder()
        let raw = Data(op.payloadJSON.utf8)
        let revision: Self
        switch op.recordType {
        case availabilityType:
            guard let payload = try? decoder.decode(Availability.self, from: raw),
                  let schedule = try? WeeklyAvailability(weekday: payload.weekday,
                      window: payload.window.range, preference: payload.preference?.range),
                  payload.writing?.contains(.practiceHours) != true else { throw PracticeSyncImportError.unsupportedPayload }
            revision = Self(id: op.id, predecessors: try parents(payload.predecessorID, payload.additionalParents),
                            value: .availability(clientID: payload.clientID, schedule), writing: try fields(payload.writing))
        case hoursType:
            guard let payload = try? decoder.decode(Hours.self, from: raw),
                  let windows = try? payload.windows.map({ try $0.range }),
                  let hours = try? PracticeHours(overrides: [payload.weekday: windows]),
                  hours.windows(on: payload.weekday) == windows,
                  payload.writing == nil || payload.writing == [.practiceHours]
            else { throw PracticeSyncImportError.unsupportedPayload }
            revision = Self(id: op.id, predecessors: try parents(payload.predecessorID, payload.additionalParents),
                            value: .hours(weekday: payload.weekday, windows: windows), writing: try fields(payload.writing))
        default: throw PracticeSyncImportError.unsupportedStream(op.recordType)
        }
        guard !revision.predecessors.contains(op.id) else {
            throw PracticeSyncImportError.unsupportedPayload
        }
        return revision
    }

    private static func parents(_ predecessor: UUID?, _ additional: [UUID]?) throws -> Set<UUID> {
        let ids = (predecessor.map { [$0] } ?? []) + (additional ?? [])
        guard Set(ids).count == ids.count else { throw PracticeSyncImportError.unsupportedPayload }
        return Set(ids)
    }

    private static func fields(_ fields: [PracticeWeeklyScheduleField]?) throws -> Set<PracticeWeeklyScheduleField>? {
        guard let fields else { return nil }
        let unique = Set(fields)
        guard !unique.isEmpty, unique.count == fields.count else { throw PracticeSyncImportError.unsupportedPayload }
        return unique
    }

    func insert(keeping wire: String? = nil, in db: Database) throws {
        switch value {
        case .availability(let clientID, let schedule):
            let change = ClientScheduleRecords.Change.setAvailability(weekday: schedule.weekday, window: schedule.window,
                                                                       preference: schedule.preference)
            try db.execute(sql: "INSERT INTO client_schedule_op (id, client_id, payload, weekly_wire) VALUES (?, ?, ?, ?)",
                           arguments: [id, clientID, try JSONEncoder().encode(change), wire])
        case .hours(let weekday, let windows):
            try db.execute(sql: "INSERT INTO practice_hours_op (id, weekday, windows, predecessor_id, weekly_wire) VALUES (?, ?, ?, ?, ?)",
                           arguments: [id, weekday, try JSONEncoder().encode(windows), predecessorID, wire])
        }
    }

    func retain(_ entry: PracticeSyncStoredOperation, in db: Database) throws {
        switch subject {
        case .clientAvailability:
            try db.execute(sql: "UPDATE client_schedule_op SET weekly_wire = ? WHERE id = ?",
                           arguments: [entry.operation.payloadJSON, id])
        case .practiceHours:
            try db.execute(sql: "UPDATE practice_hours_op SET weekly_wire = ?, predecessor_id = ? WHERE id = ?",
                           arguments: [entry.operation.payloadJSON, predecessorID, id])
        }
    }
}

public struct PracticeWeeklyScheduleConflict: Equatable, Identifiable, Sendable {
    public struct Option: Equatable, Sendable {
        public let revisions: Set<UUID>
        public let windows: [Range<Int>]
    }

    public struct ID: Hashable, Sendable {
        public let subject: PracticeWeeklyScheduleSyncSubject
        public let field: PracticeWeeklyScheduleField
    }

    public let id: ID
    public let options: [Option]
    public let observedRevisions: Set<UUID>
}

extension PracticeWeeklyScheduleSyncSubject {
    var fields: Set<PracticeWeeklyScheduleField> {
        switch self {
        case .clientAvailability: [.availabilityWindow, .preferredWindow]
        case .practiceHours: [.practiceHours]
        }
    }
}

struct PracticeWeeklyScheduleSyncHistory {
    private(set) var revisions: [UUID: PracticeWeeklyScheduleSyncRevision] = [:]
    private(set) var exactWire: [UUID: PracticeSyncOperation] = [:]
    private(set) var exceptions: Set<UUID> = []
    private var projections: [PracticeWeeklyScheduleSyncSubject: WeeklyScheduleRevisionProjection<PracticeWeeklyScheduleField>] = [:]

    init(in db: Database, includesAvailability: Bool = true, includesHours: Bool = true) throws {
        let decoder = JSONDecoder()
        if includesAvailability {
            for row in try Row.fetchAll(db, sql: "SELECT id, client_id, payload, weekly_wire FROM client_schedule_op ORDER BY sequence") {
                let id: UUID = try row.decode(forColumn: "id")
                let change = try decoder.decode(ClientScheduleRecords.Change.self, from: row["payload"])
                if case .setAvailability(let weekday, let window, let preference) = change {
                    let availability = try WeeklyAvailability(weekday: weekday, window: window, preference: preference)
                    let value = PracticeWeeklyScheduleValue.availability(clientID: row["client_id"], availability)
                    try read(id: id, value: value, wire: row["weekly_wire"], type: PracticeWeeklyScheduleSyncRevision.availabilityType)
                } else {
                    let wire: String? = row["weekly_wire"]
                    guard wire == nil else { throw PracticeSyncImportError.unsupportedPayload }
                    exceptions.insert(id)
                }
            }
        }
        if includesHours {
            for row in try Row.fetchAll(db, sql: "SELECT id, weekday, predecessor_id, windows, weekly_wire FROM practice_hours_op ORDER BY sequence") {
                let weekday: Int = row["weekday"]
                let windows = try decoder.decode([Range<Int>].self, from: row["windows"])
                try read(id: row["id"], value: .hours(weekday: weekday, windows: windows), wire: row["weekly_wire"],
                         type: PracticeWeeklyScheduleSyncRevision.hoursType, previous: row["predecessor_id"])
            }
        }
    }

    private mutating func read(id: UUID, value: PracticeWeeklyScheduleValue, wire: String?, type: String, previous: UUID? = nil) throws {
        guard let wire else {
            let parents = heads(for: value.subject)
            if let previous, !parents.contains(previous) { throw PracticeSyncImportError.unsupportedPayload }
            try add(.init(id: id, predecessors: parents, value: value))
            return
        }
        let operation = PracticeSyncOperation(id: id, recordType: type, payloadJSON: wire)
        let revision = try PracticeWeeklyScheduleSyncRevision.decode(operation)
        guard revision.value == value, type != PracticeWeeklyScheduleSyncRevision.hoursType || revision.predecessorID == previous
        else { throw PracticeSyncImportError.unsupportedPayload }
        try add(revision, exact: operation)
    }

    mutating func add(_ revision: PracticeWeeklyScheduleSyncRevision, exact: PracticeSyncOperation? = nil) throws {
        guard revisions[revision.id] == nil, !exceptions.contains(revision.id),
              revision.predecessors.allSatisfy({ revisions[$0]?.subject == revision.subject }) else {
            throw PracticeSyncImportError.unsupportedPayload
        }
        revisions[revision.id] = revision
        exactWire[revision.id] = exact
        let fields = revision.subject.fields
        var projection = projections[revision.subject] ?? .init(fields: fields)
        let values = Dictionary(uniqueKeysWithValues: fields.map { ($0, revision.value.windows(for: $0)) })
        projection.append(revision.id, parents: revision.predecessors, values: values, writing: revision.writing)
        projections[revision.subject] = projection
    }

    var subjects: [PracticeWeeklyScheduleSyncSubject] {
        Array(projections.keys)
    }

    func heads(for subject: PracticeWeeklyScheduleSyncSubject) -> Set<UUID> {
        projections[subject]?.heads ?? []
    }

    func windows(for field: PracticeWeeklyScheduleField, of subject: PracticeWeeklyScheduleSyncSubject) -> [Range<Int>]? {
        guard let projection = projections[subject] else { return nil }
        if field == .practiceHours, let merged = mergedPracticeHours(in: projection, at: projection.heads) {
            return merged.windows
        }
        return projection.windows(for: field)
    }

    func availability(for subject: PracticeWeeklyScheduleSyncSubject) throws -> WeeklyAvailability? {
        guard case .clientAvailability(_, let weekday) = subject,
              let window = windows(for: .availabilityWindow, of: subject)?.first else { return nil }
        return try WeeklyAvailability(weekday: weekday, window: window, preference: windows(for: .preferredWindow, of: subject)?.first)
    }

    func conflicts(for subject: PracticeWeeklyScheduleSyncSubject) -> [PracticeWeeklyScheduleConflict] {
        guard let projection = projections[subject] else { return [] }
        return PracticeWeeklyScheduleField.allCases.compactMap { field in
            guard subject.fields.contains(field) else { return nil }
            let options = projection.alternatives(for: field)
            guard options.count > 1 else { return nil }
            let windows = if field == .practiceHours, let merged = mergedPracticeHours(in: projection, at: projection.heads) {
                merged.alternatives
            } else {
                options.map(\.windows)
            }
            guard !windows.isEmpty else { return nil }
            return PracticeWeeklyScheduleConflict(id: .init(subject: subject, field: field),
                options: zip(options, windows).map { option, value in .init(revisions: option.revisions, windows: value) },
                observedRevisions: projection.heads)
        }
    }

    private func mergedPracticeHours(in projection: WeeklyScheduleRevisionProjection<PracticeWeeklyScheduleField>,
                                     at heads: Set<UUID>) -> PracticeWeeklyScheduleSyncWindowMerge? {
        let options = projection.alternatives(for: .practiceHours, at: heads)
        guard options.count == 2 else { return nil }
        let writers = options.flatMap(\.revisions)
        guard let first = writers.first, let parents = revisions[first]?.predecessors, !parents.isEmpty,
              writers.allSatisfy({ revisions[$0]?.predecessors == parents }),
              let base = mergedPracticeHours(in: projection, at: parents)?.windows ?? projection.windows(for: .practiceHours, at: parents)
        else { return nil }
        return PracticeWeeklyScheduleSyncWindowMerge(base: base, left: options[0].windows, right: options[1].windows)
    }
}
