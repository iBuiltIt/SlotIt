import Foundation
import GRDB

enum PracticeRecurringPlanRootReceivePreview: Equatable, Sendable {
    case ready(PracticeSyncStoredOperation)
    case waitingForVerifiedScope
    case waitingForReplay
    case standingOrOwnerChanged
    case linkedBookingNeedsReview
}

struct PracticeRecurringScopedPlanRootWire: Decodable {
    static let recordType = "scheduled-drop-in-plan-root-v2"

    let plan: PracticeRecurringAttendeeWire.Plan
    let ownerRootID: UUID
    let scopeDigest: String

    static func decode(_ operation: PracticeSyncOperation, in zone: TimeZone) throws -> Self {
        guard operation.recordType == recordType else {
            throw PracticeSyncImportError.unsupportedStream(operation.recordType)
        }
        guard let wire = try? JSONDecoder().decode(Self.self, from: Data(operation.payloadJSON.utf8)),
              let host = wire.plan.soloHostID,
              wire.plan.groupID == nil, wire.plan.clientID == nil, !wire.plan.usesOwnSessions,
              ![wire.plan.seriesID, host, wire.ownerRootID].contains(operation.id),
              wire.scopeDigest.utf8.count == 64,
              wire.scopeDigest.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
        else { throw PracticeSyncImportError.unsupportedPayload }
        try wire.plan.validate(in: zone)
        return wire
    }
}

extension PracticeStore {
    /// An exact, single-transaction check of receiving scope. The ordinary
    /// receiver still holds v2 until the installed payload has portable evidence.
    func previewReceivedRecurringPlanRoot(_ entry: PracticeSyncStoredOperation, for binding: PracticeSyncBinding)
        throws -> PracticeRecurringPlanRootReceivePreview {
        try db.read { db in
            try PracticeBookingSync.requireActiveBinding(binding, in: db)
            try PracticeBookingSync.requireAddress(entry, for: binding)
            guard let identifier = try String.fetchOne(db, sql: "SELECT time_zone FROM practice WHERE id = 1"),
                  let zone = TimeZone(identifier: identifier) else { throw PracticeSyncImportError.unsupportedPayload }
            let wire = try PracticeRecurringScopedPlanRootWire.decode(entry.operation, in: zone)
            let id = entry.operation.id
            let blocked = try PracticeBookingSyncEngineState.readReplayBlock(for: binding, in: db)
            guard id != binding.practiceID, try !Self.containsBaselineOperationID(id, in: db),
                  try !PracticeBookingSync.isQuarantined(id, in: db),
                  try PracticeBookingSync.variants(for: id, in: db).allSatisfy({ $0 == entry }),
                  blocked.filter({ $0.operation.id == id }).allSatisfy({ $0 == entry })
            else { throw PracticeSyncError.operationIdentityCollision }
            guard blocked.allSatisfy({ $0 == entry }) else { return .waitingForReplay }

            return try PracticeRecurringPlanRootReceiveChecks.readiness(of: wire, entry: entry, for: binding, in: db)
        }
    }
}

enum PracticeRecurringPlanRootReceiveChecks {
    static func readiness(of wire: PracticeRecurringScopedPlanRootWire, entry: PracticeSyncStoredOperation,
                          for binding: PracticeSyncBinding, in db: Database) throws -> PracticeRecurringPlanRootReceivePreview {
        let series = wire.plan.seriesID
        guard let scope = try PracticeRecurringBaselineMembership.read(for: binding, in: db)?.soloStandingProof(for: series)
        else { return .waitingForVerifiedScope }
        guard wire.plan.soloHostID == scope.ownerClientID, wire.ownerRootID == scope.ownerRootID,
              wire.scopeDigest == scope.digest else { throw PracticeSyncImportError.unsupportedPayload }
        guard try scopeIsUnchanged(series: series, scope: scope, in: db)
        else { return .standingOrOwnerChanged }
        guard try !hasLinkedBooking(series: series, binding: binding, in: db)
        else { return .linkedBookingNeedsReview }
        return .ready(entry)
    }

    private static func scopeIsUnchanged(series: UUID, scope: PracticeRecurringBaselineMembership.SoloStandingProof,
                                 in db: Database) throws -> Bool {
        guard try !PracticeBookingSync.isQuarantined(series, in: db),
              try !PracticeBookingSync.isQuarantined(scope.ownerRootID, in: db),
              try Bool.fetchOne(db, sql: """
                SELECT EXISTS (
                    SELECT 1 FROM standing_slot slot
                    WHERE slot.id = ? AND slot.client_id = ? AND slot.group_id IS NULL
                    AND NOT EXISTS (SELECT 1 FROM standing_slot_revision
                        WHERE series_id = slot.id OR replacement_id = slot.id)
                    AND NOT EXISTS (SELECT 1 FROM standing_slot_end WHERE standing_id = slot.id)
                    AND NOT EXISTS (SELECT 1 FROM standing_series_deletion WHERE series_id = slot.id)
                    AND NOT EXISTS (SELECT 1 FROM standing_edit_operation WHERE effect_id = slot.id)
                    AND NOT EXISTS (SELECT 1 FROM client_group_schedule_handover WHERE standing_id = slot.id)
                    AND NOT EXISTS (SELECT 1 FROM client_profile_op WHERE client_id = slot.client_id AND id != ?)
                    AND NOT EXISTS (SELECT 1 FROM client_profile_parent WHERE revision_id = ?)
                )
                """, arguments: [series, scope.ownerClientID, scope.ownerRootID, scope.ownerRootID]) == true,
              try PracticeStore.currentRecurringSoloStandingDigest(for: series, ownerRootID: scope.ownerRootID, in: db) == scope.digest
        else { return false }
        return try Bool.fetchOne(db, sql: """
            SELECT NOT EXISTS (
                SELECT 1 FROM practice_sync_received receipt
                WHERE json_extract(CAST(receipt.envelope AS TEXT), '$.operation.recordType') = ?
                AND lower(json_extract(json_extract(CAST(receipt.envelope AS TEXT), '$.operation.payloadJSON'), '$.clientID')) = ?
                AND (receipt.quarantined OR NOT EXISTS (SELECT 1 FROM client_profile_op WHERE id = receipt.op_id))
            )
            """, arguments: [PracticeProfileSyncWire.recordType, scope.ownerClientID.uuidString.lowercased()]) == true
    }

    private static func hasLinkedBooking(series: UUID, binding: PracticeSyncBinding, in db: Database) throws -> Bool {
        if try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM appointment_op WHERE standing_id = ?)",
                            arguments: [series]) == true { return true }
        let held = try PracticeBookingSync.heldOperations(in: db)
        let staged = try PracticeBookingSync.stagedOperations(for: binding, in: db)
        return (held + staged).contains { $0.standingSlotID == series }
    }
}
