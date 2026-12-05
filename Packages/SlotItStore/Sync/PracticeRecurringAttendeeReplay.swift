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
    public let visibleHeadID: UUID?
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
            let id = entry.operation.id
            guard id != binding.practiceID else { throw PracticeSyncError.operationIdentityCollision }
            let variants = try PracticeBookingSync.variants(for: id, in: db)
            if variants.contains(entry) { continue }
            let wire = try PracticeRecurringAttendeeWire.decode(entry, in: zone)
            if let enrolled = try PracticeRecurringAttendeeOutbox.enrolled(id, for: binding, in: db), enrolled != entry {
                try PracticeBookingSync.quarantine(enrolled, and: entry, for: binding, in: db)
                continue
            }
            if let rival = variants.first {
                try PracticeBookingSync.quarantine(rival, and: entry, for: binding, in: db)
            } else {
                if let installed = try PracticeRecurringAttendeeWire.installed(id, in: db) {
                    // A baseline row can attest to the normalized fact. The
                    // first exact ordinary envelope still comes from delivery.
                    if let exact = try retainedOperation(id: id, wire: installed, in: db) {
                        if exact != entry.operation {
                            let retained = PracticeSyncStoredOperation(operation: exact, address: entry.address, isBaseline: false)
                            try PracticeBookingSync.quarantine(entry, and: retained, for: binding, in: db)
                            continue
                        }
                    } else if installed != wire {
                        throw PracticeSyncError.operationIdentityCollision
                    }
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
            guard let plan = try PracticeRecurringAttendeeWire.Plan.installed(planID, in: db),
                  try planIsReady(plan, in: db) else { continue }
            let review = try review(planID: planID, stops: stops, in: db)
            guard review.status != .identityConflict, review.status != .stopHistoryNeedsReview else { continue }
            try applyStops(stops, for: planID, in: db)
        }
    }

    private static func applyStops(_ arrivals: [Arrival], for planID: UUID, in db: Database) throws {
        let before = try PracticeRecurringStopChoices.graph(for: planID, in: db)
        var dates = before.dates
        var parents = dates.mapValues { _ in Set<UUID>() }.merging(before.parents) { _, edges in edges }
        var waiting: [UUID: Arrival] = [:]
        for arrival in arrivals {
            let id = arrival.entry.operation.id
            switch arrival.wire {
            case .plan:
                continue
            case .stop(let stop):
                dates[id] = stop.effectiveDate
                if parents[id] == nil { parents[id] = [] }
            case .choice(let choice):
                dates[id] = choice.effectiveDate
                parents[id] = Set(choice.parentIDs)
            }
            guard waiting.updateValue(arrival, forKey: id) == nil else { throw PracticeSyncError.operationIdentityCollision }
        }

        for parent in Set(parents.values.flatMap({ $0 })).subtracting(dates.keys) {
            if try PracticeBookingSync.isQuarantined(parent, in: db) { return }
            guard try !PracticeStore.containsBaselineOperationID(parent, in: db),
                  try PracticeBookingSync.variants(for: parent, in: db).isEmpty
            else { throw PracticeSyncImportError.unsupportedPayload }
        }
        let order = try PracticeSessionNoteResolutionRecords.order(parents)
        for arrival in waiting.values {
            guard case .choice(let choice) = arrival.wire else { continue }
            if let selected = dates[choice.selectedHeadID], selected != choice.effectiveDate {
                throw PracticeSyncImportError.unsupportedPayload
            }
            try PracticeRecurringStopChoices.validateReviewedParents(Set(choice.parentIDs), in: parents)
        }

        var installed = Set(before.dates.keys)
        for id in order {
            guard let arrival = waiting[id] else { continue }
            let exactPayload = arrival.entry.operation.payloadJSON
            switch arrival.wire {
            case .plan:
                break
            case .stop(let stop):
                if !installed.contains(id) {
                    try ScheduledDropIns.insertInitialStop(scheduleID: planID, date: stop.effectiveDate, pending: false, in: db)
                }
                try PracticeRecurringStopChoices.storeRootEvidence(for: id, exactPayload: exactPayload, in: db)
                installed.insert(id)
            case .choice(let choice):
                guard installed.isSuperset(of: choice.parentIDs) else { continue }
                if !installed.contains(id) {
                    try PracticeRecurringStopChoices.insert(choice, id: id, exactPayload: exactPayload, in: db)
                    installed.insert(id)
                }
            }
        }
        guard !installed.isEmpty else { return }
        let current = try PracticeRecurringStopChoices.graph(for: planID, in: db)
        let complete = installed.isSuperset(of: waiting.keys)
        let visible = complete && current.heads.count == 1 ? current.heads.first : before.visibleID
        try PracticeRecurringStopChoices.keepVisible(visible, for: planID, in: db)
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
            switch arrival.wire {
            case .plan: break
            case .stop(let stop): result[stop.planID, default: []].append(arrival)
            case .choice(let choice): result[choice.planID, default: []].append(arrival)
            }
        }
        return result
    }

    static func review(planID: UUID, stops: [Arrival], in db: Database) throws -> RecurringAttendeeStopReview {
        let graph = try PracticeRecurringStopChoices.graph(for: planID, in: db)
        let override = try Row.fetchOne(db, sql: """
            SELECT effective_date FROM scheduled_drop_in_history
            WHERE schedule_id = ? AND subject = 'stop' ORDER BY rowid DESC LIMIT 1
            """, arguments: [planID])
        let hidden = try Bool.fetchOne(db, sql: """
            SELECT visible FROM scheduled_drop_in_history
            WHERE schedule_id = ? AND subject = 'plan' ORDER BY rowid DESC LIMIT 1
            """, arguments: [planID]) == false
        let visible = graph.visibleID.flatMap { graph.dates[$0] }
        let plan = try PracticeRecurringAttendeeWire.Plan.installed(planID, in: db)
        var dates = graph.dates.filter { graph.heads.contains($0.key) }
        for arrival in stops {
            let id = arrival.entry.operation.id
            guard graph.dates[id] == nil else { continue }
            switch arrival.wire {
            case .plan: break
            case .stop(let stop): dates[id] = stop.effectiveDate
            case .choice(let choice): dates[id] = choice.effectiveDate
            }
        }
        let receipts = Dictionary(grouping: stops.map(\.entry), by: \.operation.id)
        let candidates = dates.map {
            RecurringAttendeeStopReview.Candidate(id: $0.key, date: $0.value, receipts: receipts[$0.key, default: []])
        }.sorted { ($0.date, $0.id.uuidString) < ($1.date, $1.id.uuidString) }

        let status: RecurringAttendeeStopReview.Status
        if try PracticeBookingSync.isQuarantined(planID, in: db) || stops.contains(where: \.quarantined)
            || graph.dates.keys.contains(where: { try PracticeBookingSync.isQuarantined($0, in: db) }) {
            status = .identityConflict
        } else if override != nil || hidden,
                  candidates.count > 1 || candidates.contains(where: { graph.dates[$0.id] == nil }) {
            status = .stopHistoryNeedsReview
        } else if try plan.map({ try !planIsReady($0, in: db) }) ?? true {
            status = .waitingForDependencies
        } else if stops.contains(where: { arrival in
            if case .choice = arrival.wire { return graph.dates[arrival.entry.operation.id] == nil }
            return false
        }) {
            status = .waitingForDependencies
        } else if candidates.count > 1 {
            status = .competingDates
        } else if visible != nil {
            status = .installed
        } else {
            status = .noStop
        }
        let visibleDate: String? = override == nil ? visible : override?["effective_date"]
        return RecurringAttendeeStopReview(planID: planID,
            installedInitialStopID: visible.map { ScheduledDropIns.initialStopID(scheduleID: planID, date: $0) },
            visibleHeadID: graph.visibleID, visibleStopDate: visibleDate, candidates: candidates, status: status)
    }

    static func planIsReady(_ plan: PracticeRecurringAttendeeWire.Plan, in db: Database) throws -> Bool {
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
        try decodeReceipts(receiptRows(in: db), zone: zone)
    }

    private static func receiptRows(in db: Database) throws -> [Row] {
        try Row.fetchAll(db, sql: """
            SELECT op_id, envelope, quarantined FROM practice_sync_received
            WHERE json_extract(CAST(envelope AS TEXT), '$.operation.recordType') IN (?, ?, ?)
            ORDER BY op_id, envelope
            """, arguments: [PracticeRecurringAttendeeWire.planType, PracticeRecurringAttendeeWire.stopType,
                              PracticeRecurringStopChoices.recordType])
    }

    private static func decodeReceipts(_ rows: [Row], zone: TimeZone) throws -> [Arrival] {
        try rows.compactMap { row in
            let bytes: Data = try row.decode(forColumn: "envelope")
            let entry = try JSONDecoder().decode(PracticeSyncStoredOperation.self, from: bytes)
            guard entry.operation.id == (try row.decode(forColumn: "op_id") as UUID)
            else { throw PracticeSyncImportError.unsupportedPayload }
            let quarantined: Bool = try row.decode(forColumn: "quarantined")
            do {
                return Arrival(entry: entry, wire: try PracticeRecurringAttendeeWire.decode(entry, in: zone), quarantined: quarantined)
            } catch PracticeSyncImportError.unsupportedPayload where quarantined {
                // The collision keeps these exact bytes in the journal. Only a
                // typed candidate can participate in recurrence projection.
                return nil
            }
        }
    }

    static func requireUndisputedStop(planID: UUID, zone: TimeZone, in db: Database) throws {
        guard try !PracticeRecurringAttendeeChanges.hasUnsettledChanges(for: [planID], zone: zone, in: db)
        else { throw ScheduledDropInError.scheduleChanged }
        let stops = groupStops(try receipts(zone: zone, in: db))[planID, default: []]
        let review = try review(planID: planID, stops: stops, in: db)
        switch review.status {
        case .competingDates, .stopHistoryNeedsReview, .identityConflict:
            throw ScheduledDropInError.scheduleChanged
        case .waitingForDependencies where !stops.isEmpty:
            throw ScheduledDropInError.scheduleChanged
        default:
            break
        }
    }

    enum StopAlternatives {
        case dates(Set<String?>)
        case unresolved
    }

    static func unsettledStops(for planIDs: [UUID], zone: TimeZone, in db: Database) throws -> [UUID: StopAlternatives] {
        guard !planIDs.isEmpty else { return [:] }
        let received = groupStops(try receipts(zone: zone, in: db))
        var unsettled: [UUID: StopAlternatives] = [:]
        for id in planIDs {
            let stops = received[id, default: []]
            let review = try review(planID: id, stops: stops, in: db)
            switch review.status {
            case .competingDates:
                unsettled[id] = .dates(Set(review.candidates.map { Optional($0.date) } + [review.visibleStopDate]))
            case .stopHistoryNeedsReview, .identityConflict:
                unsettled[id] = .unresolved
            case .waitingForDependencies where !stops.isEmpty:
                unsettled[id] = .unresolved
            default:
                break
            }
        }
        return unsettled
    }

    static func reserveMaterializedEvidence(for id: UUID, recordType: String, binding: PracticeSyncBinding,
                                            in db: Database) throws -> Bool {
        let entry: PracticeSyncStoredOperation
        if let enrolled = try PracticeRecurringAttendeeOutbox.enrolled(id, for: binding, in: db),
           enrolled.operation.recordType == recordType {
            entry = enrolled
        } else {
            guard let wire = try PracticeRecurringAttendeeWire.installed(id, in: db), wire.recordType == recordType,
                  let operation = try retainedOperation(id: id, wire: wire, in: db) else { return false }
            entry = PracticeSyncStoredOperation(operation: operation, address: binding.address(for: id), isBaseline: false)
        }
        if let rival = try PracticeBookingSync.variants(for: id, in: db).first(where: { $0.operation != entry.operation }) {
            try PracticeBookingSync.quarantine(entry, and: rival, for: binding, in: db)
        } else {
            try PracticeBookingSync.remember(entry, asQuarantined: false, in: db)
        }
        return true
    }

    private static func retainedOperation(id: UUID, wire: PracticeRecurringAttendeeWire, in db: Database)
        throws -> PracticeSyncOperation? {
        let payload: String?
        switch wire {
        case .plan: payload = nil
        case .stop: payload = try PracticeRecurringStopChoices.rootEvidence(for: id, in: db)
        case .choice: payload = try PracticeRecurringStopChoices.choiceEvidence(for: id, in: db)
        }
        return payload.map { PracticeSyncOperation(id: id, recordType: wire.recordType, payloadJSON: $0) }
    }

    static func requirePortableProjection(zone: TimeZone, in db: Database) throws {
        try PracticeScopedRecurringPlanRootReplay.requirePortableProjection(zone: zone, in: db)
        // These rows are intentionally outside the portable / baseline format.
        // Only export when their exact contents can be reproduced from the
        // installed history, without dropping a competing or pending fact.
        let rows = try receiptRows(in: db)
        guard !rows.contains(where: { $0["quarantined"] as Bool }) else { throw RecurringAttendeeReplayError.portableEvidenceRequired }
        for arrival in try decodeReceipts(rows, zone: zone) {
            let operation = arrival.entry.operation
            guard let installed = try PracticeRecurringAttendeeWire.installed(operation.id, in: db)
            else { throw RecurringAttendeeReplayError.portableEvidenceRequired }
            let retained = try retainedOperation(id: operation.id, wire: installed, in: db)
                ?? installed.operation(id: operation.id)
            guard retained == operation
            else { throw RecurringAttendeeReplayError.portableEvidenceRequired }
        }
    }
}
