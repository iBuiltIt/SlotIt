import Foundation
import GRDB
import SlotItDomain

enum PracticeRecurringAttendeeWire: Equatable {
    static let planType = "scheduled-drop-in-plan-root-v1"
    static let stopType = "scheduled-drop-in-initial-stop-v1"

    struct Plan: Codable, Equatable {
        let seriesID: UUID
        let groupID: UUID?
        let soloHostID: UUID?
        let clientID: UUID?
        let startDate: String
        let visitCount: Int?
        let endDate: String?
        let usesOwnSessions: Bool

        func validate(in zone: TimeZone) throws {
            guard (groupID == nil) != (soloHostID == nil), (visitCount == nil) != (endDate == nil),
                  visitCount.map({ $0 > 0 }) != false, clientID != nil || !usesOwnSessions,
                  clientID == nil || clientID != soloHostID else { throw PracticeSyncImportError.unsupportedPayload }
            try PracticeRecurringAttendeeWire.validateDate(startDate, in: zone)
            if let endDate {
                guard endDate >= startDate else { throw PracticeSyncImportError.unsupportedPayload }
                try PracticeRecurringAttendeeWire.validateDate(endDate, in: zone)
            }
        }

        static func installed(_ id: UUID, in db: Database) throws -> Self? {
            guard let row = try Row.fetchOne(db, sql: "SELECT * FROM scheduled_drop_in WHERE id = ?", arguments: [id])
            else { return nil }
            return Self(seriesID: row["series_id"], groupID: row["group_id"], soloHostID: row["solo_host_id"],
                        clientID: row["client_id"], startDate: row["start_date"], visitCount: row["visit_count"],
                        endDate: row["end_date"], usesOwnSessions: row["own_sessions"])
        }

        func insert(id: UUID, in db: Database) throws {
            try db.execute(sql: """
                INSERT INTO scheduled_drop_in
                    (id, series_id, group_id, solo_host_id, client_id, start_date, visit_count, end_date, own_sessions)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                """, arguments: [id, seriesID, groupID, soloHostID, clientID, startDate, visitCount, endDate, usesOwnSessions])
        }
    }

    struct Stop: Codable, Equatable {
        let planID: UUID
        let effectiveDate: String

        var id: UUID { ScheduledDropIns.initialStopID(scheduleID: planID, date: effectiveDate) }

        static func installed(for planID: UUID, in db: Database) throws -> Self? {
            guard let row = try Row.fetchOne(db, sql: "SELECT * FROM scheduled_drop_in_stop WHERE schedule_id = ?", arguments: [planID])
            else { return nil }
            return try Self(row)
        }

        static func installed(withID id: UUID, in db: Database) throws -> Self? {
            guard let row = try Row.fetchOne(db, sql: "SELECT * FROM scheduled_drop_in_stop WHERE id = ?", arguments: [id])
            else { return nil }
            return try Self(row)
        }

        init(planID: UUID, effectiveDate: String) {
            self.planID = planID
            self.effectiveDate = effectiveDate
        }

        private init(_ row: Row) throws {
            planID = try row.decode(forColumn: "schedule_id")
            effectiveDate = try row.decode(forColumn: "effective_date")
            guard id == (try row.decode(forColumn: "id") as UUID) else { throw PracticeSyncImportError.unsupportedPayload }
        }
    }

    case plan(Plan)
    case stop(Stop)
    case choice(PracticeRecurringStopChoices.Choice)

    static func decode(_ entry: PracticeSyncStoredOperation, in zone: TimeZone) throws -> Self {
        let operation = entry.operation
        let data = Data(operation.payloadJSON.utf8)
        switch operation.recordType {
        case planType:
            guard let plan = try? JSONDecoder().decode(Plan.self, from: data)
            else { throw PracticeSyncImportError.unsupportedPayload }
            try plan.validate(in: zone)
            return .plan(plan)
        case stopType:
            guard let stop = try? JSONDecoder().decode(Stop.self, from: data), stop.id == operation.id, stop.planID != operation.id
            else { throw PracticeSyncImportError.unsupportedPayload }
            try validateDate(stop.effectiveDate, in: zone)
            return .stop(stop)
        case PracticeRecurringStopChoices.recordType:
            guard let choice = try? JSONDecoder().decode(PracticeRecurringStopChoices.Choice.self, from: data),
                  choice.planID != operation.id, !choice.parentIDs.contains(operation.id),
                  choice.parentIDs.count > 1, Set(choice.parentIDs).count == choice.parentIDs.count,
                  choice.parentIDs.contains(choice.selectedHeadID)
            else { throw PracticeSyncImportError.unsupportedPayload }
            try validateDate(choice.effectiveDate, in: zone)
            return .choice(choice)
        default:
            throw PracticeSyncImportError.unsupportedStream(operation.recordType)
        }
    }

    func operation(id: UUID) throws -> PracticeSyncOperation {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        switch self {
        case .plan(let plan):
            return PracticeSyncOperation(id: id, recordType: Self.planType,
                                         payloadJSON: String(decoding: try encoder.encode(plan), as: UTF8.self))
        case .stop(let stop):
            return PracticeSyncOperation(id: id, recordType: Self.stopType,
                                         payloadJSON: String(decoding: try encoder.encode(stop), as: UTF8.self))
        case .choice(let choice):
            return PracticeSyncOperation(id: id, recordType: PracticeRecurringStopChoices.recordType,
                                         payloadJSON: String(decoding: try encoder.encode(choice), as: UTF8.self))
        }
    }

    static func installed(_ id: UUID, in db: Database) throws -> Self? {
        if let plan = try Plan.installed(id, in: db) { return .plan(plan) }
        if let stop = try Stop.installed(withID: id, in: db) { return .stop(stop) }
        if let choice = try PracticeRecurringStopChoices.choice(id, in: db) { return .choice(choice) }
        return nil
    }

    private static func validateDate(_ date: String, in zone: TimeZone) throws {
        guard (try? AppointmentTime(civilDate: date, minuteOfDay: 720, zone: zone, duration: 1)) != nil
        else { throw PracticeSyncImportError.unsupportedPayload }
    }
}
