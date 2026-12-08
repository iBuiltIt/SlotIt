import Foundation
import GRDB
import SlotItDomain

extension PracticeStore {
    /// Closed delivery check for a first outcome with no payment effect.
    public func pendingSoloAttendanceSyncOperations(for binding: PracticeSyncBinding) throws -> [PracticeSyncStoredOperation] {
        try db.read { try PracticeSoloAttendanceSyncDelivery.pending(for: binding, in: self, db: $0) }
    }

    public func acknowledgeExactSoloAttendanceSyncOperations(_ receipts: [PracticeSyncStoredOperation],
                                                              for binding: PracticeSyncBinding) throws {
        try db.write { try PracticeSoloAttendanceSyncDelivery.acknowledge(receipts, for: binding, in: self, db: $0) }
    }
}

enum PracticeSoloAttendanceSyncDelivery {
    private struct Candidate {
        let envelope: PracticeSyncStoredOperation
        let clientID: UUID
        let appointmentID: UUID
        let bookingCreateID: UUID
        let decision: AttendanceDecision

        var id: UUID { envelope.operation.id }

        init?(_ envelope: PracticeSyncStoredOperation) throws {
            guard envelope.operation.recordType == PracticeLedgerSyncWire.recordType else { return nil }
            let entry = try PracticeLedgerSyncWire.decode(envelope).entry
            guard let clientID = entry.clientID, case .outcome(let operation) = entry.fact,
                  operation.predecessors.isEmpty, operation.note == nil, operation.chosenOperationID == nil,
                  operation.refundContext == nil, operation.personalTransferSettlementID == nil,
                  let observed = operation.observedBookingHeads, observed.count == 1, let bookingCreateID = observed.first,
                  let decision = operation.decision, decision.kind.canRecord(for: decision.scheduled, at: entry.recordedAt),
                  decision.kind == .noShow || (decision.kind == .attended && decision.noCharge == true),
                  decision.actual == nil, decision.reportedCancellation == nil, !decision.chargedMissedVisit,
                  decision.policyRevision == nil, decision.packagePayment == nil, decision.requiredPeople == nil,
                  decision.regularValue == 0, decision.guestValue == 0, decision.guestUsage == .none,
                  decision.quarterUnits == 0, decision.value == 0 else { return nil }
            self.envelope = envelope
            self.clientID = clientID
            self.appointmentID = operation.appointmentID
            self.bookingCreateID = bookingCreateID
            self.decision = decision
        }
    }

    static func pending(for binding: PracticeSyncBinding, in store: PracticeStore,
                        db: Database) throws -> [PracticeSyncStoredOperation] {
        try PracticeBookingSync.requireBinding(binding, in: db)
        guard try !PracticeBookingSync.areWritesPaused(in: db),
              try (PracticeBookingSyncEngineState.read(for: binding, in: db)?["replay_block"] as Data?) == nil
        else { return [] }
        let enrolled = try PracticeLedgerSyncOutbox.enrolled(for: binding, in: db)
        return try eligible(enrolled, for: binding, in: store, db: db).map(\.envelope)
    }

    static func acknowledge(_ receipts: [PracticeSyncStoredOperation], for binding: PracticeSyncBinding,
                            in store: PracticeStore, db: Database) throws {
        try PracticeBookingSync.requireActiveBinding(binding, in: db)
        guard !receipts.isEmpty else { return }
        let enrolled = try PracticeLedgerSyncOutbox.enrolled(for: binding, in: db)
        let byID = Dictionary(uniqueKeysWithValues: enrolled.map { ($0.operation.id, $0) })
        var verified: Set<UUID> = []
        for receipt in receipts {
            try PracticeBookingSync.requireAddress(receipt, for: binding)
            guard receipt.operation.recordType == PracticeLedgerSyncWire.recordType
            else { throw PracticeSyncImportError.unsupportedStream(receipt.operation.recordType) }
            let id = receipt.operation.id
            guard let local = byID[id] else { continue }
            guard local == receipt else { throw PracticeSyncError.operationIdentityCollision }
            verified.insert(id)
        }
        guard !verified.isEmpty,
              try (PracticeBookingSyncEngineState.read(for: binding, in: db)?["replay_block"] as Data?) == nil else { return }
        let confirmed = try eligible(enrolled.filter { verified.contains($0.operation.id) }, for: binding, in: store, db: db)
        for candidate in confirmed {
            try db.execute(sql: "DELETE FROM ledger_outbox WHERE op_id = ?", arguments: [candidate.id])
        }
    }

    private static func eligible(_ envelopes: [PracticeSyncStoredOperation], for binding: PracticeSyncBinding,
                                 in store: PracticeStore, db: Database) throws -> [Candidate] {
        let candidates = try envelopes.compactMap { try Candidate($0) }
        guard !candidates.isEmpty else { return [] }
        let snapshot = try store.ledgerSnapshot(db)
        let bookings = Dictionary(uniqueKeysWithValues: try store.bookingStates(in: db).map { ($0.id, $0) })
        let receipts = try receivedAttendanceIDs(for: binding, in: db)
        return try candidates.filter { candidate in
            let visit = candidate.appointmentID
            guard let booking = bookings[visit], booking.phase == .scheduled, booking.overlappingBookingIDs.isEmpty,
                  let outcome = snapshot.outcomes[visit], !outcome.needsResolution,
                  outcome.headIDs == [candidate.id], outcome.decision == candidate.decision,
                  !snapshot.conflictedProfileIDs.contains(candidate.clientID), !snapshot.hasPendingOutcome(visit),
                  snapshot.groupAttendance.reviews[visit] == nil, receipts[visit] == [candidate.id],
                  try !PracticeBookingSync.isQuarantined(candidate.id, in: db),
                  try PracticeBookingSync.variants(for: candidate.id, in: db) == [candidate.envelope]
            else { return false }
            return try hasConfirmedCreation(for: candidate, binding: binding, in: db)
        }
    }

    private static func hasConfirmedCreation(for candidate: Candidate, binding: PracticeSyncBinding,
                                             in db: Database) throws -> Bool {
        // The outcome must witness the exact create that was acknowledged.
        // A matching scheduled time alone cannot establish what it observed.
        let history = try BookingRecords.operations(in: db, appointmentID: candidate.appointmentID)
        guard history.count == 1, let root = history.first, root.id == candidate.bookingCreateID,
              root.kind == .create, root.predecessors.isEmpty,
              root.group == nil, root.standingSlotID == nil, root.occurrenceDate == nil, root.clientID == candidate.clientID,
              root.time == candidate.decision.scheduled, try !PracticeBookingSync.isQuarantined(root.id, in: db)
        else { return false }
        let ready = try Bool.fetchOne(db, sql: """
            SELECT NOT EXISTS(SELECT 1 FROM appointment_outbox WHERE op_id = ?) AND EXISTS(
                SELECT 1 FROM client_profile_op profile WHERE profile.client_id = ? AND profile.predecessor_id IS NULL
                  AND NOT EXISTS(SELECT 1 FROM practice_data_outbox WHERE client_op_id = profile.id)
                  AND NOT EXISTS(SELECT 1 FROM practice_sync_received WHERE op_id = profile.id AND quarantined)
            )
            """, arguments: [root.id, root.clientID])
        guard ready == true else { return false }
        let receipts = try PracticeBookingSync.variants(for: root.id, in: db)
        guard receipts.count == 1, let receipt = receipts.first,
              receipt.operation.recordType == PracticeBookingSyncWire.recordType else { return false }
        try PracticeBookingSync.requireAddress(receipt, for: binding)
        return try PracticeBookingSyncWire.booking(receipt) == root
    }

    static func receivedAttendanceIDs(for binding: PracticeSyncBinding, in db: Database) throws -> [UUID: Set<UUID>] {
        let rows = try Row.fetchAll(db, sql: """
            SELECT envelope, quarantined FROM practice_sync_received
            WHERE json_extract(CAST(envelope AS TEXT), '$.operation.recordType') IN (?, ?, ?)
            """, arguments: [PracticeLedgerSyncWire.recordType, PracticeLedgerSyncWire.ordinaryRecordType,
                              PracticeSoloAttendanceSyncWire.recordType])
        var result: [UUID: Set<UUID>] = [:]
        for row in rows {
            let entry = try JSONDecoder().decode(PracticeSyncStoredOperation.self, from: row.decode(forColumn: "envelope"))
            let quarantined: Bool = row["quarantined"]
            try PracticeBookingSync.requireAddress(entry, for: binding, allowBaseline: quarantined)
            do {
                if entry.operation.recordType == PracticeSoloAttendanceSyncWire.recordType {
                    let attendance = try PracticeSoloAttendanceSyncWire.decode(entry)
                    result[attendance.appointmentID, default: []].insert(attendance.id)
                    continue
                }
                let visit: UUID
                switch try PracticeLedgerSyncWire.decode(entry).entry.fact {
                case .outcome(let outcome): visit = outcome.appointmentID
                case .groupAttendance(let outcome): visit = outcome.appointmentID
                default: continue
                }
                result[visit, default: []].insert(entry.operation.id)
            } catch where quarantined {
                // The canonical typed receipt still protects its visit.
                // A malformed quarantined variant cannot name another visit.
            }
        }
        return result
    }
}
