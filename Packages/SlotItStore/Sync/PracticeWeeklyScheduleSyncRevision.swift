import Foundation
import GRDB
import SlotItDomain

public enum PracticeWeeklyScheduleSyncSubject: Hashable, Sendable {
    case clientAvailability(clientID: UUID, weekday: Int)
    case practiceHours(weekday: Int)
}

struct PracticeWeeklyScheduleSyncRevision {
    static let availabilityType = "client-weekly-availability-v1"
    static let hoursType = "practice-hours-revision-v1"

    enum Value {
        case availability(clientID: UUID, WeeklyAvailability)
        case hours(weekday: Int, windows: [Range<Int>])

        var subject: PracticeWeeklyScheduleSyncSubject {
            switch self {
            case .availability(let clientID, let schedule): .clientAvailability(clientID: clientID, weekday: schedule.weekday)
            case .hours(let weekday, _): .practiceHours(weekday: weekday)
            }
        }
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
    }

    private struct Hours: Codable {
        let weekday: Int
        let windows: [Window]
        let predecessorID: UUID?
    }

    let id: UUID
    let predecessorID: UUID?
    let value: Value
    var subject: PracticeWeeklyScheduleSyncSubject { value.subject }

    func entry(binding: PracticeSyncBinding) throws -> PracticeSyncStoredOperation {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let type: String
        let payload: Data
        switch value {
        case .availability(let clientID, let schedule):
            type = Self.availabilityType
            payload = try encoder.encode(Availability(clientID: clientID, weekday: schedule.weekday,
                window: Window(schedule.window), preference: schedule.preference.map(Window.init), predecessorID: predecessorID))
        case .hours(let weekday, let windows):
            type = Self.hoursType
            payload = try encoder.encode(Hours(weekday: weekday, windows: windows.map(Window.init), predecessorID: predecessorID))
        }
        let operation = PracticeSyncOperation(id: id, recordType: type, payloadJSON: String(decoding: payload, as: UTF8.self))
        return PracticeSyncStoredOperation(operation: operation, address: binding.address(for: id), isBaseline: false)
    }

    static func decode(_ entry: PracticeSyncStoredOperation) throws -> Self {
        let op = entry.operation
        let decoder = JSONDecoder()
        let raw = Data(op.payloadJSON.utf8)
        let revision: Self
        switch op.recordType {
        case availabilityType:
            guard let payload = try? decoder.decode(Availability.self, from: raw) else {
                throw PracticeSyncImportError.unsupportedPayload
            }
            let schedule = try WeeklyAvailability(weekday: payload.weekday,
                                                   window: payload.window.range, preference: payload.preference?.range)
            revision = Self(id: op.id, predecessorID: payload.predecessorID, value: .availability(clientID: payload.clientID, schedule))
        case hoursType:
            guard let payload = try? decoder.decode(Hours.self, from: raw) else { throw PracticeSyncImportError.unsupportedPayload }
            let windows = try payload.windows.map { try $0.range }
            let hours = try PracticeHours(overrides: [payload.weekday: windows])
            guard hours.windows(on: payload.weekday) == windows else { throw PracticeSyncImportError.unsupportedPayload }
            revision = Self(id: op.id, predecessorID: payload.predecessorID, value: .hours(weekday: payload.weekday, windows: windows))
        default: throw PracticeSyncImportError.unsupportedStream(op.recordType)
        }
        guard revision.predecessorID != op.id else { throw PracticeSyncImportError.unsupportedPayload }
        return revision
    }

    func insert(in db: Database) throws {
        switch value {
        case .availability(let clientID, let schedule):
            let change = ClientScheduleRecords.Change.setAvailability(weekday: schedule.weekday, window: schedule.window,
                                                                       preference: schedule.preference)
            try db.execute(sql: "INSERT INTO client_schedule_op (id, client_id, payload) VALUES (?, ?, ?)",
                           arguments: [id, clientID, try JSONEncoder().encode(change)])
        case .hours(let weekday, let windows):
            try db.execute(sql: "INSERT INTO practice_hours_op (id, weekday, windows, predecessor_id) VALUES (?, ?, ?, ?)",
                           arguments: [id, weekday, try JSONEncoder().encode(windows), predecessorID])
        }
    }
}

struct PracticeWeeklyScheduleSyncHistory {
    var revisions: [UUID: PracticeWeeklyScheduleSyncRevision] = [:]
    var heads: [PracticeWeeklyScheduleSyncSubject: UUID] = [:]
    private(set) var exceptions: Set<UUID> = []

    init() {}

    init(in db: Database) throws {
        let decoder = JSONDecoder()
        for row in try Row.fetchAll(db, sql: "SELECT id, client_id, payload FROM client_schedule_op ORDER BY sequence") {
            let id: UUID = try row.decode(forColumn: "id")
            let body: Data = try row.decode(forColumn: "payload")
            if case .setAvailability(let weekday, let window, let preference) = try decoder.decode(ClientScheduleRecords.Change.self, from: body) {
                let availability = try WeeklyAvailability(weekday: weekday, window: window, preference: preference)
                let client: UUID = try row.decode(forColumn: "client_id")
                let value = PracticeWeeklyScheduleSyncRevision.Value.availability(clientID: client, availability)
                add(.init(id: id, predecessorID: heads[value.subject], value: value))
            } else {
                exceptions.insert(id)
            }
        }
        for row in try Row.fetchAll(db, sql: "SELECT id, weekday, predecessor_id, windows FROM practice_hours_op ORDER BY sequence") {
            let id: UUID = try row.decode(forColumn: "id")
            guard revisions[id] == nil, !exceptions.contains(id) else { throw PracticeSyncError.operationIdentityCollision }
            let bytes: Data = try row.decode(forColumn: "windows")
            let weekday: Int = try row.decode(forColumn: "weekday")
            let value = PracticeWeeklyScheduleSyncRevision.Value.hours(weekday: weekday, windows: try decoder.decode([Range<Int>].self, from: bytes))
            let previous: UUID? = try row.decode(forColumn: "predecessor_id")
            guard previous == heads[value.subject] else { throw PracticeSyncImportError.unsupportedPayload }
            add(.init(id: id, predecessorID: previous, value: value))
        }
    }

    mutating func add(_ revision: PracticeWeeklyScheduleSyncRevision) {
        revisions[revision.id] = revision
        heads[revision.subject] = revision.id
    }

    static func latest(_ subject: PracticeWeeklyScheduleSyncSubject, in db: Database) throws -> UUID? {
        switch subject {
        case .clientAvailability(let clientID, let weekday):
            return try UUID.fetchOne(db, sql: """
                SELECT id FROM client_schedule_op
                WHERE client_id = ? AND json_extract(CAST(payload AS TEXT), '$.setAvailability.weekday') = ?
                ORDER BY sequence DESC LIMIT 1
                """, arguments: [clientID, weekday])
        case .practiceHours(let weekday):
            return try UUID.fetchOne(db, sql: "SELECT id FROM practice_hours_op WHERE weekday = ? ORDER BY sequence DESC LIMIT 1",
                                     arguments: [weekday])
        }
    }
}
