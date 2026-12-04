import Foundation
import GRDB
import SlotItDomain

enum PracticeRecurringPlanRootReceivePreview: Equatable, Sendable {
    case ready(PracticeSyncStoredOperation)
    case waitingForVerifiedScope
    case waitingForReplay
    case standingOrOwnerChanged
    case linkedBookingNeedsReview
}

struct PracticeRecurringScopedPlanRootWire: Codable {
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

            return try PracticeRecurringPlanRootReceiveChecks.readiness(of: wire, entry: entry, for: binding, in: self, db: db)
        }
    }
}

enum PracticeRecurringPlanRootReceiveChecks {
    static func readiness(of wire: PracticeRecurringScopedPlanRootWire, entry: PracticeSyncStoredOperation,
                          for binding: PracticeSyncBinding, in store: PracticeStore, db: Database)
        throws -> PracticeRecurringPlanRootReceivePreview {
        let series = wire.plan.seriesID
        guard let scope = try PracticeRecurringBaselineMembership.read(for: binding, in: db)?.soloStandingProof(for: series)
        else { return .waitingForVerifiedScope }
        guard wire.plan.soloHostID == scope.ownerClientID, wire.ownerRootID == scope.ownerRootID,
              wire.scopeDigest == scope.digest else { throw PracticeSyncImportError.unsupportedPayload }
        guard try scopeIsUnchanged(series: series, scope: scope, in: db)
        else { return .standingOrOwnerChanged }
        guard try permitsLinkedBooking(series: series, owner: scope.ownerClientID, for: binding, in: store, db: db)
        else { return .linkedBookingNeedsReview }
        let visits = try store.scopedRecurringGuestVisits(wire.plan, id: entry.operation.id, in: db)
        let overrides = try UUID.fetchAll(db, sql: "SELECT DISTINCT visit_id FROM planned_attendees_revision")
        guard !visits.isEmpty, Set(visits.map(\.id)).isDisjoint(with: overrides) else { return .linkedBookingNeedsReview }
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

    private static func permitsLinkedBooking(series: UUID, owner: UUID, for binding: PracticeSyncBinding,
                                             in store: PracticeStore, db: Database) throws -> Bool {
        let linked = try UUID.fetchAll(db, sql: "SELECT DISTINCT appointment_id FROM appointment_op WHERE standing_id = ?",
                                      arguments: [series])
        let staged = try PracticeBookingSync.heldOperations(in: db) + PracticeBookingSync.stagedOperations(for: binding, in: db)
        guard !staged.contains(where: { $0.standingSlotID == series || linked.contains($0.appointmentID) })
        else { return false }
        guard !linked.isEmpty else { return true }

        // Booking an unchanged occurrence keeps the original visit and host.
        // A plan may attach to that visit without touching its booking history.
        guard linked.count == 1, let visitID = linked.first,
              let booking = try store.bookingStates(in: db).first(where: { $0.id == visitID }),
              booking.phase == .scheduled, booking.overlappingBookingIDs.isEmpty,
              let create = booking.heads.first,
              try BookingRecords.operations(in: db, appointmentID: visitID) == [create],
              create.kind == .create, create.group == nil, create.clientID == owner,
              create.standingSlotID == series, create.predecessors.isEmpty,
              let slot = try store.standingSlots(in: db).first(where: { $0.id == series }),
              let original = slot.visit(on: create.time.start), original.id == visitID,
              original.civilDate == create.occurrenceDate, original.time == create.time,
              let receipt = try PracticeSoloAttendanceSyncInbox.exactBookingReceipt(create.id, for: binding, in: db),
              try PracticeBookingSyncWire.booking(receipt) == create,
              try PracticeSoloAttendanceSyncInbox.isReady(create, in: db),
              try Row.fetchOne(db, sql: "SELECT 1 FROM planned_attendees_revision WHERE visit_id = ? LIMIT 1",
                               arguments: [visitID]) == nil
        else { return false }
        return try !hasAttendanceEvidence(visitID, for: binding, in: db)
    }

    private static func hasAttendanceEvidence(_ visitID: UUID, for binding: PracticeSyncBinding, in db: Database) throws -> Bool {
        if try LedgerRecords.entries(in: db).contains(where: { affectsAttendance($0, visitID: visitID) }) { return true }
        let receipts = try Data.fetchAll(db, sql: """
            SELECT envelope FROM practice_sync_received
            WHERE json_extract(CAST(envelope AS TEXT), '$.operation.recordType') IN (?, ?, ?, ?, ?, ?)
            """, arguments: [PracticeSoloAttendanceSyncWire.recordType, PracticeSoloAttendanceClearSyncWire.recordType,
                              PracticeSoloPrepaidAttendanceSyncWire.recordType, PracticeSoloMixedAttendanceChoiceDelivery.recordType,
                              PracticeDirectPrepaidChoiceSync.recordType, PracticeLedgerSyncWire.recordType])
        for bytes in receipts {
            let receipt = try JSONDecoder().decode(PracticeSyncStoredOperation.self, from: bytes)
            try PracticeBookingSync.requireAddress(receipt, for: binding, allowBaseline: true)
            switch receipt.operation.recordType {
            case PracticeSoloAttendanceSyncWire.recordType:
                if try PracticeSoloAttendanceSyncWire.decode(receipt).appointmentID == visitID { return true }
            case PracticeSoloAttendanceClearSyncWire.recordType:
                if try PracticeSoloAttendanceClearSyncWire.decode(receipt).appointmentID == visitID { return true }
            case PracticeSoloPrepaidAttendanceSyncWire.recordType:
                if try PracticeSoloPrepaidAttendanceSyncWire.decode(receipt).appointmentID == visitID { return true }
            case PracticeSoloMixedAttendanceChoiceDelivery.recordType:
                if try PracticeSoloMixedAttendanceChoiceDelivery.decode(receipt).outcome.appointmentID == visitID { return true }
            case PracticeDirectPrepaidChoiceSync.recordType:
                if try PracticeDirectPrepaidChoiceSync.decode(receipt).visits.contains(visitID) { return true }
            default:
                let operation = receipt.operation
                let record = try PracticeLedgerSyncWire.record(id: operation.id, payload: Data(operation.payloadJSON.utf8))
                if affectsAttendance(record.entry, visitID: visitID) { return true }
            }
        }
        return false
    }

    private static func affectsAttendance(_ entry: LedgerEntry, visitID: UUID) -> Bool {
        switch entry.fact {
        case .outcome(let outcome): return outcome.appointmentID == visitID
        case .groupAttendance(let outcome): return outcome.appointmentID == visitID
        case .billing(let revision):
            if case .visit(let visit, _) = revision.change { return visit == visitID }
            return false
        default: return false
        }
    }
}
