import Foundation
import GRDB

extension PracticeStore {
    /// Closed Store receiving for scoped roots and existing recurring facts.
    /// Engine replay and checkpoint ownership stay with the ordinary receiver.
    func applyReceivedScopedRecurringPlanRoots(_ operations: [PracticeSyncStoredOperation],
                                               for binding: PracticeSyncBinding) throws {
        try db.write { db in
            try PracticeBookingSync.requireActiveBinding(binding, in: db)
            let roots = operations.filter { $0.operation.recordType == PracticeRecurringScopedPlanRootWire.recordType }
            let otherRecurring = operations.filter { $0.operation.recordType != PracticeRecurringScopedPlanRootWire.recordType }
            for entry in operations { try PracticeBookingSync.requireAddress(entry, for: binding) }

            let blocked = try PracticeBookingSyncEngineState.readReplayBlock(for: binding, in: db)
            try PracticeScopedRecurringPlanRootReplay.remember(roots, conflictingWith: blocked, for: binding, zone: timeZone, in: db)
            for entry in otherRecurring {
                if let retained = try PracticeScopedRecurringPlanRootEvidence.stored(entry.operation.id, in: db) {
                    _ = try PracticeRecurringAttendeeWire.decode(entry, in: timeZone)
                    let scoped = PracticeSyncStoredOperation(operation: retained, address: entry.address, isBaseline: false)
                    try PracticeBookingSync.quarantine(entry, and: scoped, for: binding, in: db)
                }
            }
            try PracticeRecurringAttendeeReplay.remember(otherRecurring, for: binding, zone: timeZone, in: db)

            // A prior ordinary hold is owned by that receiver. An exact retry
            // can project its v2 facts here, but leaves the hold untouched.
            let reason = try PracticeBookingSyncEngineState.replayBlockReason(for: binding, in: db)
            if reason != .malformedPayload && blocked.allSatisfy({ roots.contains($0) }) {
                try PracticeScopedRecurringPlanRootReplay.applyReady(for: binding, in: self, db: db)
                try PracticeRecurringAttendeeReplay.applyReady(for: binding, zone: timeZone, in: db)
            }
        }
    }
}

enum PracticeScopedRecurringPlanRootReplay {
    static func remember(_ entries: [PracticeSyncStoredOperation], conflictingWith blocked: [PracticeSyncStoredOperation],
                         for binding: PracticeSyncBinding, zone: TimeZone, in db: Database) throws {
        for entry in entries {
            try PracticeBookingSync.requireAddress(entry, for: binding)
            let operation = entry.operation
            let id = operation.id
            guard id != binding.practiceID else { throw PracticeSyncError.operationIdentityCollision }
            _ = try PracticeRecurringScopedPlanRootWire.decode(operation, in: zone)

            var witnesses = try PracticeBookingSync.variants(for: id, in: db)
            witnesses += blocked.filter { $0.operation.id == id }
            if let enrolled = try PracticeRecurringAttendeeOutbox.enrolled(id, for: binding, in: db) {
                witnesses.append(enrolled)
            }
            let retained = try PracticeScopedRecurringPlanRootEvidence.stored(id, in: db)
            if let retained {
                witnesses.append(.init(operation: retained, address: entry.address, isBaseline: false))
            }
            let rivals = witnesses.filter { $0.operation != operation }
            if !rivals.isEmpty {
                for rival in rivals { try PracticeBookingSync.quarantine(entry, and: rival, for: binding, in: db) }
                continue
            }
            // A normalized v1 row reserves its ID but cannot supply ordinary
            // bytes. Keep the received variant without reconstructing a rival.
            let materializedWithoutExactEvidence = try retained == nil && PracticeStore.containsBaselineOperationID(id, in: db)
            try PracticeBookingSync.remember(entry, asQuarantined: materializedWithoutExactEvidence, in: db)
            if materializedWithoutExactEvidence {
                try db.execute(sql: "UPDATE practice_sync_received SET quarantined = 1 WHERE op_id = ?", arguments: [id])
            }
        }
    }

    @discardableResult
    static func applyReady(for binding: PracticeSyncBinding, in store: PracticeStore, db: Database,
                           limitsToOneRootPerSeries: Bool = false) throws -> Int {
        let zone = store.timeZone
        let roots = try receipts(in: db).map { receipt in
            (receipt, try PracticeRecurringScopedPlanRootWire.decode(receipt.entry.operation, in: zone))
        }
        let bySeries = limitsToOneRootPerSeries ? Dictionary(grouping: roots) { $0.1.plan.seriesID } : [:]
        var applied = 0
        for (receipt, wire) in roots {
            let entry = receipt.entry
            try PracticeBookingSync.requireAddress(entry, for: binding)
            guard !receipt.quarantined, try !PracticeBookingSync.isQuarantined(entry.operation.id, in: db),
                  try !PracticeScopedRecurringPlanRootEvidence.represents(entry.operation, zone: zone, in: db)
            else { continue }
            guard try !PracticeStore.containsBaselineOperationID(entry.operation.id, in: db)
            else { throw PracticeSyncError.operationIdentityCollision }
            guard case .ready = try PracticeRecurringPlanRootReceiveChecks.readiness(of: wire, entry: entry, for: binding, in: store, db: db)
            else { continue }
            // The connected trial holds a second root without choosing by receipt order.
            if limitsToOneRootPerSeries {
                guard bySeries[wire.plan.seriesID]?.count == 1,
                      try Row.fetchOne(db, sql: "SELECT 1 FROM scheduled_drop_in WHERE series_id = ? LIMIT 1",
                                       arguments: [wire.plan.seriesID]) == nil else { continue }
            }
            try wire.plan.insert(id: entry.operation.id, in: db)
            try PracticeScopedRecurringPlanRootEvidence.retain(entry.operation, zone: zone, in: db)
            applied += 1
        }
        return applied
    }

    static func hasUnsettledRoot(seriesID: UUID, on civilDate: String, in db: Database) throws -> Bool {
        try Bool.fetchOne(db, sql: """
            SELECT EXISTS(SELECT 1 FROM practice_sync_received receipt
                LEFT JOIN \(PracticeScopedRecurringPlanRootEvidence.table) evidence ON evidence.schedule_id = receipt.op_id
                WHERE json_extract(CAST(receipt.envelope AS TEXT), '$.operation.recordType') = ?
                  AND lower(json_extract(json_extract(CAST(receipt.envelope AS TEXT), '$.operation.payloadJSON'), '$.plan.seriesID')) = ?
                  AND json_extract(json_extract(CAST(receipt.envelope AS TEXT), '$.operation.payloadJSON'), '$.plan.startDate') <= ?
                  AND (receipt.quarantined OR evidence.payload_json IS NULL OR
                    evidence.payload_json != json_extract(CAST(receipt.envelope AS TEXT), '$.operation.payloadJSON')))
            """, arguments: [PracticeRecurringScopedPlanRootWire.recordType, seriesID.uuidString.lowercased(), civilDate]) == true
    }

    static func requirePortableProjection(zone: TimeZone, in db: Database) throws {
        let staged = try receipts(in: db)
        let hasEngineHold = try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM practice_sync_engine WHERE replay_block IS NOT NULL)") == true
        guard !staged.isEmpty || hasEngineHold else { return }
        guard let state = try Data.fetchOne(db, sql: "SELECT state FROM practice_sync_state WHERE id = 1"),
              let binding = try JSONDecoder().decode(PracticeSyncInitializationState.self, from: state).acceptedBinding
        else { throw PracticeSyncImportError.unsupportedPayload }
        try requireProjectedEvidence(staged, for: binding, zone: zone, in: db)
    }

    static func requireProjectedEvidence(for binding: PracticeSyncBinding, zone: TimeZone, in db: Database) throws {
        try requireProjectedEvidence(receipts(in: db), for: binding, zone: zone, in: db)
    }

    private static func requireProjectedEvidence(_ staged: [Receipt], for binding: PracticeSyncBinding,
                                                   zone: TimeZone, in db: Database) throws {
        let blocked = try PracticeBookingSyncEngineState.readReplayBlock(for: binding, in: db)
            .filter { $0.operation.recordType == PracticeRecurringScopedPlanRootWire.recordType }
        guard !staged.contains(where: \.quarantined) else { throw RecurringAttendeeReplayError.portableEvidenceRequired }
        for entry in staged.map(\.entry) + blocked {
            try PracticeBookingSync.requireAddress(entry, for: binding)
            guard try PracticeScopedRecurringPlanRootEvidence.represents(entry.operation, zone: zone, in: db)
            else { throw RecurringAttendeeReplayError.portableEvidenceRequired }
        }
    }

    private struct Receipt {
        let entry: PracticeSyncStoredOperation
        let quarantined: Bool
    }

    private static func receipts(in db: Database) throws -> [Receipt] {
        try Row.fetchAll(db, sql: """
            SELECT op_id, envelope, quarantined FROM practice_sync_received
            WHERE json_extract(CAST(envelope AS TEXT), '$.operation.recordType') = ?
            ORDER BY op_id, envelope
            """, arguments: [PracticeRecurringScopedPlanRootWire.recordType]).map { row in
            let bytes: Data = try row.decode(forColumn: "envelope")
            let entry = try JSONDecoder().decode(PracticeSyncStoredOperation.self, from: bytes)
            guard entry.operation.id == (try row.decode(forColumn: "op_id") as UUID)
            else { throw PracticeSyncImportError.unsupportedPayload }
            return Receipt(entry: entry, quarantined: try row.decode(forColumn: "quarantined"))
        }
    }
}
