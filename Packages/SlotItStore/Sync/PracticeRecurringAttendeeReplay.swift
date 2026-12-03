import Foundation
import GRDB

public struct RecurringAttendeeStopReview: Equatable, Sendable {
    public enum Status: Equatable, Sendable {
        case noStop
        case installed
        case waitingForDependencies
        case competingDates
        case stopHistoryNeedsReview
        case identityConflict
    }

    public struct Candidate: Equatable, Sendable {
        public let id: UUID
        public let date: String
        public let receipts: [PracticeSyncStoredOperation]
    }

    public let planID: UUID
    public let installedInitialStopID: UUID?
    public let visibleStopDate: String?
    public let candidates: [Candidate]
    public let status: Status
}

public enum RecurringAttendeeReplayError: LocalizedError, Equatable {
    case portableEvidenceRequired

    public var errorDescription: String? {
        "Some received recurring attendee changes are still held on this device. They need review before SlotIt can make a verified copy."
    }
}

extension PracticeStore {
    /// Closed Store replay for immutable plan creation and its initial stop.
    public func applyReceivedRecurringAttendeeOperations(_ operations: [PracticeSyncStoredOperation],
                                                        for binding: PracticeSyncBinding) throws {
        try db.write { db in
            try PracticeBookingSync.requireActiveBinding(binding, in: db)
            try PracticeRecurringAttendeeReplay.remember(operations, for: binding, zone: timeZone, in: db)
            try PracticeRecurringAttendeeReplay.applyReady(for: binding, zone: timeZone, in: db)
        }
    }

    public func reviewRecurringAttendeeStops(for planID: UUID, binding: PracticeSyncBinding) throws -> RecurringAttendeeStopReview {
        try db.read { db in
            try PracticeBookingSync.requireBinding(binding, in: db)
            let stops = try PracticeRecurringAttendeeReplay.receivedStops(for: binding, zone: timeZone, in: db)
            return try PracticeRecurringAttendeeReplay.review(planID: planID, stops: stops[planID, default: []], in: db)
        }
    }
}

enum PracticeRecurringAttendeeReplay {
    struct Arrival {
        let entry: PracticeSyncStoredOperation
        let wire: PracticeRecurringAttendeeWire
        let quarantined: Bool
    }

    static func remember(_ entries: [PracticeSyncStoredOperation], for binding: PracticeSyncBinding, zone: TimeZone,
                         in db: Database) throws {
        for entry in entries {
            try PracticeBookingSync.requireAddress(entry, for: binding)
            let wire = try PracticeRecurringAttendeeWire.decode(entry, in: zone)
            let id = entry.operation.id
            guard id != binding.practiceID else { throw PracticeSyncError.operationIdentityCollision }
            let variants = try PracticeBookingSync.variants(for: id, in: db)
            if variants.contains(entry) { continue }
            if let rival = variants.first {
                try PracticeBookingSync.quarantine(rival, and: entry, for: binding, in: db)
            } else {
                if let installed = try PracticeRecurringAttendeeWire.installed(id, in: db) {
                    // A baseline row can attest to the normalized fact. The
                    // first exact ordinary envelope still comes from delivery.
                    guard installed == wire else { throw PracticeSyncError.operationIdentityCollision }
                } else if try PracticeStore.containsBaselineOperationID(id, in: db) {
                    throw PracticeSyncError.operationIdentityCollision
                }
                try PracticeBookingSync.remember(entry, asQuarantined: false, in: db)
            }
        }
    }

    static func applyReady(for binding: PracticeSyncBinding, zone: TimeZone, in db: Database) throws {
        let arrivals = try receipts(zone: zone, in: db)
        for arrival in arrivals {
            try PracticeBookingSync.requireAddress(arrival.entry, for: binding, allowBaseline: arrival.quarantined)
            guard !arrival.quarantined, case .plan(let plan) = arrival.wire,
                  try !PracticeBookingSync.isQuarantined(arrival.entry.operation.id, in: db),
                  try PracticeRecurringAttendeeWire.Plan.installed(arrival.entry.operation.id, in: db) == nil,
                  try planIsReady(plan, in: db) else { continue }
            try plan.insert(id: arrival.entry.operation.id, in: db)
        }

        for (planID, stops) in groupStops(arrivals) {
            let state = try review(planID: planID, stops: stops, in: db)
            guard state.status == .noStop, let stop = state.candidates.first else { continue }
            try ScheduledDropIns.insertInitialStop(scheduleID: planID, date: stop.date, pending: false, in: db)
        }
    }

    static func receivedStops(for binding: PracticeSyncBinding, zone: TimeZone, in db: Database) throws -> [UUID: [Arrival]] {
        let arrivals = try receipts(zone: zone, in: db)
        for arrival in arrivals {
            try PracticeBookingSync.requireAddress(arrival.entry, for: binding, allowBaseline: arrival.quarantined)
        }
        return groupStops(arrivals)
    }

    private static func groupStops(_ arrivals: [Arrival]) -> [UUID: [Arrival]] {
        var result: [UUID: [Arrival]] = [:]
        for arrival in arrivals {
            if case .stop(let stop) = arrival.wire { result[stop.planID, default: []].append(arrival) }
        }
        return result
    }

    static func review(planID: UUID, stops: [Arrival], in db: Database) throws -> RecurringAttendeeStopReview {
        let installed = try PracticeRecurringAttendeeWire.Stop.installed(for: planID, in: db)
        let override = try Row.fetchOne(db, sql: """
            SELECT effective_date FROM scheduled_drop_in_history
            WHERE schedule_id = ? AND subject = 'stop' ORDER BY rowid DESC LIMIT 1
            """, arguments: [planID])
        let hidden = try Bool.fetchOne(db, sql: """
            SELECT visible FROM scheduled_drop_in_history
            WHERE schedule_id = ? AND subject = 'plan' ORDER BY rowid DESC LIMIT 1
            """, arguments: [planID]) == false
        let plan = try PracticeRecurringAttendeeWire.Plan.installed(planID, in: db)
        let choices = candidates(installed: installed, arrivals: stops)
        let status: RecurringAttendeeStopReview.Status
        if try PracticeBookingSync.isQuarantined(planID, in: db) || choices.contains(where: { candidate in
            try PracticeBookingSync.isQuarantined(candidate.id, in: db)
        }) {
            status = .identityConflict
        } else if override != nil || hidden, choices.contains(where: { $0.id != installed?.id }) {
            status = .stopHistoryNeedsReview
        } else if choices.count > 1 {
            status = .competingDates
        } else if let installed, choices.first?.id == installed.id {
            status = .installed
        } else if let plan, try planIsReady(plan, in: db) {
            // A sole candidate is ready for the closed receiver to install.
            status = .noStop
        } else {
            status = .waitingForDependencies
        }
        let visibleDate: String? = override == nil ? installed?.effectiveDate : override?["effective_date"]
        return RecurringAttendeeStopReview(planID: planID, installedInitialStopID: installed?.id, visibleStopDate: visibleDate,
                                          candidates: choices, status: status)
    }

    private static func candidates(installed: PracticeRecurringAttendeeWire.Stop?, arrivals: [Arrival])
        -> [RecurringAttendeeStopReview.Candidate] {
        var dates: [UUID: String] = [:]
        if let installed { dates[installed.id] = installed.effectiveDate }
        let receipts = Dictionary(grouping: arrivals.map(\.entry), by: \.operation.id)
        for arrival in arrivals {
            if case .stop(let stop) = arrival.wire { dates[stop.id] = stop.effectiveDate }
        }
        return dates.map {
            RecurringAttendeeStopReview.Candidate(id: $0.key, date: $0.value, receipts: receipts[$0.key, default: []])
        }.sorted { ($0.date, $0.id.uuidString) < ($1.date, $1.id.uuidString) }
    }

    private static func planIsReady(_ plan: PracticeRecurringAttendeeWire.Plan, in db: Database) throws -> Bool {
        guard try PracticeSyncAttendeeHistory.hasReplayScope(for: plan, in: db) else { return false }
        for client in [plan.soloHostID, plan.clientID].compactMap({ $0 }) {
            guard try Bool.fetchOne(db, sql: """
                SELECT EXISTS(SELECT 1 FROM client_revision client WHERE client.client_id = ?
                    AND NOT EXISTS(SELECT 1 FROM practice_sync_received WHERE op_id = client.id AND quarantined))
                """, arguments: [client]) == true else { return false }
        }
        return true
    }

    private static func receipts(zone: TimeZone, in db: Database) throws -> [Arrival] {
        let rows = try Row.fetchAll(db, sql: """
            SELECT op_id, envelope, quarantined FROM practice_sync_received
            WHERE json_extract(CAST(envelope AS TEXT), '$.operation.recordType') IN (?, ?)
            ORDER BY op_id, envelope
            """, arguments: [PracticeRecurringAttendeeWire.planType, PracticeRecurringAttendeeWire.stopType])
        return try rows.map { row in
            let bytes: Data = try row.decode(forColumn: "envelope")
            let entry = try JSONDecoder().decode(PracticeSyncStoredOperation.self, from: bytes)
            guard entry.operation.id == (try row.decode(forColumn: "op_id") as UUID)
            else { throw PracticeSyncImportError.unsupportedPayload }
            return Arrival(entry: entry, wire: try PracticeRecurringAttendeeWire.decode(entry, in: zone),
                           quarantined: try row.decode(forColumn: "quarantined"))
        }
    }

    static func requirePortableProjection(zone: TimeZone, in db: Database) throws {
        // These rows are intentionally outside the portable / baseline format.
        // Only export when their exact contents can be reproduced from the
        // installed history, without dropping a competing or pending fact.
        for arrival in try receipts(zone: zone, in: db) {
            let operation = arrival.entry.operation
            guard !arrival.quarantined, let installed = try PracticeRecurringAttendeeWire.installed(operation.id, in: db),
                  try installed.operation(id: operation.id) == operation
            else { throw RecurringAttendeeReplayError.portableEvidenceRequired }
        }
    }
}
