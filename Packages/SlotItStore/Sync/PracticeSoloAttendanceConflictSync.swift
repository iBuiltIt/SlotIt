import Foundation
import GRDB
import SlotItDomain

extension PracticeStore {
    public func canReviewUnchangedSoloAttendance(appointmentID: UUID, for binding: PracticeSyncBinding) throws -> Bool {
        try db.read { db in
            try PracticeBookingSync.requireBinding(binding, in: db)
            guard binding.account.environment == .development, try !PracticeBookingSync.areWritesPaused(in: db),
                  try PracticeBookingSyncEngineState.replayBlockReason(for: binding, in: db) == nil,
                  let booking = try bookingStates(in: db).first(where: { $0.id == appointmentID })
            else { return false }
            return try isEligibleSoloAttendanceTrialBooking(booking, binding: binding, in: db) &&
                PracticeSoloAttendanceConflictSync.canReview(booking, for: binding, in: self, db: db)
        }
    }

    func requireSoloAttendanceTrialBinding(_ binding: PracticeSyncBinding, in db: Database) throws {
        try PracticeBookingSync.requireActiveBinding(binding, in: db)
        guard binding.account.environment == .development,
              try PracticeBookingSyncEngineState.replayBlockReason(for: binding, in: db) == nil
        else { throw PracticeSyncError.headChanged }
    }

    func isEligibleSoloAttendanceTrialBooking(_ booking: BookingState, binding: PracticeSyncBinding, in db: Database) throws -> Bool {
        guard let time = booking.time, time.end <= now(), booking.phase == .scheduled,
              booking.overlappingBookingIDs.isEmpty, let root = booking.headIDs.first,
              try PracticeSoloAttendanceTypedOutbox.unchangedBookingReceipt(appointmentID: booking.id,
                clientID: booking.clientID, time: time, rootID: root, binding: binding, in: db) != nil,
              try !PracticeSoloAttendanceTypedOutbox.pendingBookingChanges(for: binding, in: db).contains(booking.id)
        else { return false }
        let client = try Self.client(withID: booking.clientID, in: db)
        let planned = try plannedAttendance(for: booking, roster: .solo(client), in: db)
        return planned.dropIns.isEmpty && planned.away.isEmpty
    }

    /// Closed replay for standalone first outcomes from the exact same unchanged
    /// booking and an explicit choice between them.
    func applyReceivedUnchangedSoloAttendanceConflictOperations(_ operations: [PracticeSyncStoredOperation],
                                                               for binding: PracticeSyncBinding) throws {
        try db.write { db in
            try PracticeBookingSync.requireActiveBinding(binding, in: db)
            guard try PracticeBookingSyncEngineState.replayBlockReason(for: binding, in: db) == nil
            else { throw PracticeSyncError.headChanged }
            try PracticeSoloAttendanceConflictSync.remember(operations, for: binding, in: db)
            try PracticeSoloAttendanceConflictSync.applyReady(for: binding, in: self, db: db)
        }
    }
}

enum PracticeSoloAttendanceConflictSync {
    struct Witness {
        let receipt: PracticeSyncStoredOperation
        let record: PracticeSoloAttendanceSyncWire.Record
        let quarantined: Bool
        let installed: Bool

        var id: UUID { record.id }
    }

    private struct Settlement {
        let receipt: PracticeSyncStoredOperation
        let ledger: PracticeLedgerSyncWire.Record
        let operation: OutcomeOperation

        var id: UUID { ledger.id }

        init?(_ receipt: PracticeSyncStoredOperation) throws {
            let ledger = try PracticeLedgerSyncWire.decode(receipt)
            guard ledger.recordType == PracticeLedgerSyncWire.recordType, ledger.entry.clientID != nil,
                  case .outcome(let operation) = ledger.entry.fact, operation.predecessors.count == 2,
                  !operation.predecessors.contains(ledger.id), let choice = operation.chosenOperationID,
                  operation.predecessors.contains(choice), let observed = operation.observedBookingHeads,
                  observed.count == 1, !observed.contains(ledger.id), operation.note == nil,
                  operation.refundContext == nil, operation.personalTransferSettlementID == nil, operation.reviewedMoveClear == nil,
                  let decision = operation.decision, decision.scheduled.end <= ledger.entry.recordedAt,
                  PracticeSoloAttendanceSyncWire.isZeroEffect(decision)
            else { return nil }
            self.receipt = receipt
            self.ledger = ledger
            self.operation = operation
        }

        func matches(_ roots: [Witness]) -> Bool {
            guard operation.predecessors == Set(roots.map(\.id)),
                  let selected = roots.first(where: { $0.id == operation.chosenOperationID })
            else { return false }
            return ledger.entry.clientID == selected.record.clientID &&
                operation.appointmentID == selected.record.appointmentID &&
                operation.decision == selected.record.decision &&
                operation.observedBookingHeads == [selected.record.proof.bookingCreateID]
        }
    }

    static func isSettlementReceipt(_ receipt: PracticeSyncStoredOperation) throws -> Bool {
        guard receipt.operation.recordType == PracticeLedgerSyncWire.recordType else { return false }
        return try Settlement(receipt) != nil
    }

    static func hasExactFirstReceipt(id: UUID, expectedBookingHeads: Set<UUID>?, expectedClientID: UUID?,
                                     binding: PracticeSyncBinding, in db: Database) throws -> Bool {
        let variants = try PracticeBookingSync.variants(for: id, in: db)
        guard variants.count == 1, let receipt = variants.first,
              receipt.operation.recordType == PracticeSoloAttendanceSyncWire.recordType,
              try !PracticeBookingSync.isQuarantined(id, in: db)
        else { return false }
        try PracticeBookingSync.requireAddress(receipt, for: binding)
        let root = try PracticeSoloAttendanceSyncWire.decode(receipt)
        guard expectedBookingHeads == nil || expectedBookingHeads == [root.proof.bookingCreateID],
              expectedClientID == nil || expectedClientID == root.clientID else { return false }
        return try PracticeLedgerSyncWire.stored(id, in: db)?.payload == root.ledger.payload
    }

    static func hasExactCurrentChoice(_ outcome: OutcomeState, booking: BookingState, binding: PracticeSyncBinding,
                                      snapshot: LedgerSnapshot, in db: Database) throws -> Bool {
        let roots = try witnesses(for: binding, in: db)[booking.id, default: []]
        guard let root = roots.first, !snapshot.hasPendingOutcome(booking.id) else { return false }
        return try permitsDelivery(of: root.receipt, with: roots,
            observed: PracticeSoloAttendanceSyncDelivery.receivedAttendanceIDs(for: binding, in: db)[booking.id, default: []],
            history: outcomeHistory(for: booking.id, in: snapshot.entries), outcome: outcome, booking: booking,
            binding: binding, in: db)
    }

    static func hasHeldReceipts(in db: Database, preservingNoShowPayloads: [UUID: String] = [:]) throws -> Bool {
        guard let binding = try acceptedBinding(in: db) else { return false }
        return try hasHeldReceipts(for: binding, preservingNoShowPayloads: preservingNoShowPayloads, in: db)
    }

    static func hasHeldReceipts(for binding: PracticeSyncBinding, preservingNoShowPayloads: [UUID: String] = [:],
                                in db: Database) throws -> Bool {
        try PracticeBookingSync.requireBinding(binding, in: db)
        let blocked = try PracticeBookingSyncEngineState.readReplayBlock(for: binding, in: db)
        if blocked.contains(where: { $0.operation.recordType == PracticeSoloAttendanceSyncWire.recordType ||
            (try? isSettlementReceipt($0)) == true }) { return true }
        let rows = try Row.fetchAll(db, sql: """
            SELECT received.envelope, received.quarantined, ledger.payload AS installed
            FROM practice_sync_received received LEFT JOIN ledger_op ledger ON ledger.id = received.op_id
            WHERE json_extract(CAST(received.envelope AS TEXT), '$.operation.recordType') IN (?, ?)
            """, arguments: [PracticeSoloAttendanceSyncWire.recordType, PracticeLedgerSyncWire.recordType])
        for row in rows {
            let receipt = try JSONDecoder().decode(PracticeSyncStoredOperation.self, from: row.decode(forColumn: "envelope"))
            let quarantined: Bool = row["quarantined"]
            let payload: Data
            if receipt.operation.recordType == PracticeSoloAttendanceSyncWire.recordType {
                if quarantined {
                    try PracticeBookingSync.requireAddress(receipt, for: binding, allowBaseline: true)
                    return true
                }
                let record = try PracticeSoloAttendanceSyncWire.decode(receipt)
                let preserved = preservingNoShowPayloads[record.id]?.utf8.elementsEqual(receipt.operation.payloadJSON.utf8) == true
                if try !preserved && retainsNonportableMoveEvidence(receipt, record: record, in: db) { return true }
                payload = record.ledger.payload
            } else {
                let settlement = quarantined ? try? Settlement(receipt) : try Settlement(receipt)
                guard let settlement else { continue }
                payload = settlement.ledger.payload
            }
            try PracticeBookingSync.requireAddress(receipt, for: binding, allowBaseline: quarantined)
            if quarantined || payload != (row["installed"] as Data?) { return true }
        }
        return false
    }

    private static func retainsNonportableMoveEvidence(_ receipt: PracticeSyncStoredOperation,
                                                        record: PracticeSoloAttendanceSyncWire.Record,
                                                        in db: Database) throws -> Bool {
        guard record.decision.kind == .noShow,
              let fields = try JSONSerialization.jsonObject(with: Data(receipt.operation.payloadJSON.utf8)) as? [String: Any],
              !Set(fields.keys).isSubset(of: ["bookingCreateID", "bookingCreateDigest", "ledgerPayload"])
        else { return false }
        // The ordinary receipt retains optional fields. A portable copy has no
        // relation for this outer wrapper, so do not omit them when it carries a move comparison.
        return try BookingRecords.operations(in: db, appointmentID: record.appointmentID).contains {
            $0.kind == .move && $0.predecessors == [record.proof.bookingCreateID] && $0.observedOutcomeHeads == []
        }
    }

    private static func acceptedBinding(in db: Database) throws -> PracticeSyncBinding? {
        try Data.fetchOne(db, sql: "SELECT state FROM practice_sync_state WHERE id = 1").flatMap {
            try JSONDecoder().decode(PracticeSyncInitializationState.self, from: $0).acceptedBinding
        }
    }

    static func canReview(_ booking: BookingState, for binding: PracticeSyncBinding, in store: PracticeStore,
                          db: Database) throws -> Bool {
        let visit = booking.id
        let snapshot = try store.ledgerSnapshot(db)
        guard !snapshot.hasPendingOutcome(visit), snapshot.groupAttendance.reviews[visit] == nil,
              try !hasSequentialClear(for: visit, binding: binding, in: db)
        else { return false }
        let observed = try PracticeSoloAttendanceSyncDelivery.receivedAttendanceIDs(for: binding, in: db)[visit, default: []]
        let history = outcomeHistory(for: visit, in: snapshot.entries)
        if history.isEmpty { return observed.isEmpty }
        let roots = try witnesses(for: binding, in: db)[visit, default: []]
        guard isPair(roots), roots.allSatisfy(\.installed), observed == Set(roots.map(\.id)),
              observed == Set(history.map(\.id)), snapshot.outcomes[visit]?.needsResolution == true
        else { return false }
        return try hasExactEvidence(roots, for: binding, state: booking, in: db)
    }

    static func remember(_ operations: [PracticeSyncStoredOperation], for binding: PracticeSyncBinding,
                         in db: Database) throws {
        var roots: [PracticeSyncStoredOperation] = []
        var settlements: [PracticeSyncStoredOperation] = []
        for receipt in operations {
            try PracticeBookingSync.requireAddress(receipt, for: binding)
            switch receipt.operation.recordType {
            case PracticeSoloAttendanceSyncWire.recordType: roots.append(receipt)
            case PracticeLedgerSyncWire.recordType:
                guard try Settlement(receipt) != nil else { throw PracticeSyncImportError.unsupportedPayload }
                let id = receipt.operation.id
                guard id != binding.practiceID else { throw PracticeSyncError.operationIdentityCollision }
                if try PracticeBookingSync.variants(for: id, in: db).isEmpty,
                   try PracticeLedgerSyncWire.stored(id, in: db) == nil,
                   try PracticeStore.containsBaselineOperationID(id, in: db) {
                    throw PracticeSyncError.operationIdentityCollision
                }
                settlements.append(receipt)
            default: throw PracticeSyncImportError.unsupportedStream(receipt.operation.recordType)
            }
        }
        try PracticeSoloAttendanceSyncInbox.remember(roots, for: binding, in: db)
        try PracticeLedgerSyncReplay.remember(settlements, for: binding, in: db)
    }

    private static func stagedSettlements(for binding: PracticeSyncBinding, in db: Database) throws -> [UUID: [Settlement]] {
        let rows = try Row.fetchAll(db, sql: """
            SELECT received.envelope, received.quarantined FROM practice_sync_received received
            WHERE json_extract(CAST(received.envelope AS TEXT), '$.operation.recordType') = ?
              AND NOT EXISTS(SELECT 1 FROM ledger_op WHERE id = received.op_id)
            ORDER BY received.op_id, received.envelope
            """, arguments: [PracticeLedgerSyncWire.recordType])
        let candidates = try rows.compactMap { row in
            let receipt = try JSONDecoder().decode(PracticeSyncStoredOperation.self, from: row.decode(forColumn: "envelope"))
            let quarantined: Bool = row["quarantined"]
            try PracticeBookingSync.requireAddress(receipt, for: binding, allowBaseline: quarantined)
            if quarantined { return try? Settlement(receipt) }
            return try Settlement(receipt)
        }
        return Dictionary(grouping: candidates, by: { $0.operation.appointmentID })
    }

    /// The closed legacy reader can stage these bytes. Projection of a choice
    /// over two typed parents also needs the unchanged-booking and exact-pair checks.
    static func hasTwoTypedParents(_ operation: OutcomeOperation, in db: Database) throws -> Bool {
        guard operation.chosenOperationID != nil, operation.predecessors.count == 2 else { return false }
        return try operation.predecessors.allSatisfy { id in
            try Bool.fetchOne(db, sql: """
                SELECT EXISTS(SELECT 1 FROM practice_sync_received WHERE op_id = ?
                    AND json_extract(CAST(envelope AS TEXT), '$.operation.recordType') = ?)
                """, arguments: [id, PracticeSoloAttendanceSyncWire.recordType]) == true
        }
    }

    static func witnesses(for binding: PracticeSyncBinding, in db: Database) throws -> [UUID: [Witness]] {
        let rows = try Row.fetchAll(db, sql: """
            SELECT received.envelope, received.quarantined, ledger.id IS NOT NULL AS installed
            FROM practice_sync_received received LEFT JOIN ledger_op ledger ON ledger.id = received.op_id
            WHERE json_extract(CAST(received.envelope AS TEXT), '$.operation.recordType') = ?
            ORDER BY received.op_id, received.envelope
            """, arguments: [PracticeSoloAttendanceSyncWire.recordType])
        let witnesses: [Witness] = try rows.compactMap { row in
            let receipt = try JSONDecoder().decode(PracticeSyncStoredOperation.self, from: row.decode(forColumn: "envelope"))
            let quarantined: Bool = row["quarantined"]
            try PracticeBookingSync.requireAddress(receipt, for: binding, allowBaseline: quarantined)
            do {
                return try Witness(receipt: receipt, record: PracticeSoloAttendanceSyncWire.decode(receipt),
                                   quarantined: quarantined, installed: row.decode(forColumn: "installed"))
            } catch where quarantined { return nil }
        }
        return Dictionary(grouping: witnesses, by: { $0.record.appointmentID })
    }

    static func outcomeHistory(for visit: UUID, in entries: [LedgerEntry]) -> [LedgerEntry] {
        entries.filter { entry in
            switch entry.fact {
            case .outcome(let outcome): outcome.appointmentID == visit
            case .groupAttendance(let outcome): outcome.appointmentID == visit
            default: false
            }
        }
    }

    /// A root's journal entry is only proof for a matching immutable ledger row.
    /// An unapplied receipt can join the pair, but a ledger-only row cannot.
    static func hasExactEvidence(_ roots: [Witness], for binding: PracticeSyncBinding,
                                 state: BookingState?, concurrentMoveEntries: [LedgerEntry]? = nil,
                                 in db: Database) throws -> Bool {
        guard let first = roots.first, roots.count == 1 || isPair(roots) else { return false }
        for root in roots {
            guard !root.quarantined, try PracticeBookingSync.variants(for: root.id, in: db) == [root.receipt]
            else { return false }
            if root.installed {
                guard try PracticeLedgerSyncWire.stored(root.id, in: db)?.payload == root.record.ledger.payload
                else { return false }
            }
        }
        if roots.count == 1, let concurrentMoveEntries,
           try permitsConcurrentStandaloneMove(first.record, booking: state,
                                               entries: concurrentMoveEntries, for: binding, in: db) { return true }
        return try PracticeSoloAttendanceSyncInbox.hasReadyBooking(for: first.record, state: state, binding: binding,
                                                                   in: db, allowsMovedBooking: false)
    }

    /// The comparison trial admits one exact original No-show after a direct
    /// move that explicitly saw no outcome. It does not admit a correction or choice.
    static func permitsConcurrentStandaloneMove(_ record: PracticeSoloAttendanceSyncWire.Record, booking: BookingState?,
                                                entries: [LedgerEntry], for binding: PracticeSyncBinding,
                                                in db: Database) throws -> Bool {
        let visit = record.appointmentID
        guard binding.account.environment == .development, record.decision.kind == .noShow,
              let booking, booking.heads.count == 1, let move = booking.heads.first,
              move.kind == .move, move.observedOutcomeHeads == [],
              try PracticeSoloAttendanceSyncInbox.hasReadyBooking(for: record, state: booking, binding: binding,
                                                                   in: db, allowsMovedBooking: true),
              try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM planned_attendees_revision WHERE visit_id = ?)",
                                arguments: [visit]) != true,
              !entries.contains(where: { entry in
                  guard case .billing(let revision) = entry.fact, case .visit(let id, _) = revision.change else { return false }
                  return id == visit
              }),
              try !hasSequentialClear(for: visit, binding: binding, in: db),
              try !hasPrepaidEvidence(for: visit, binding: binding, in: db)
        else { return false }
        return true
    }

    static func hasPrepaidEvidence(for visit: UUID, binding: PracticeSyncBinding, in db: Database) throws -> Bool {
        let types = [PracticeSoloPrepaidAttendanceSyncWire.recordType, PracticeSoloMixedAttendanceChoiceDelivery.recordType,
                     PracticeDirectPrepaidChoiceSync.recordType]
        let envelopes = try Row.fetchAll(db, sql: """
            SELECT envelope, quarantined FROM practice_sync_received
            WHERE json_extract(CAST(envelope AS TEXT), '$.operation.recordType') IN (?, ?, ?)
            """, arguments: StatementArguments(types))
        return try envelopes.contains { row in
            let receipt = try JSONDecoder().decode(PracticeSyncStoredOperation.self, from: row.decode(forColumn: "envelope"))
            try PracticeBookingSync.requireAddress(receipt, for: binding, allowBaseline: row["quarantined"])
            switch receipt.operation.recordType {
            case PracticeSoloPrepaidAttendanceSyncWire.recordType:
                return try PracticeSoloPrepaidAttendanceSyncWire.decode(receipt).appointmentID == visit
            case PracticeSoloMixedAttendanceChoiceDelivery.recordType:
                return try PracticeSoloMixedAttendanceChoiceDelivery.decode(receipt).visit == visit
            default:
                return try PracticeDirectPrepaidChoiceSync.decode(receipt).visits.contains(visit)
            }
        }
    }

    static func isPair(_ roots: [Witness]) -> Bool {
        guard roots.count == 2 else { return false }
        let first = roots[0].record, second = roots[1].record
        return first.id != second.id && Set([first.decision.kind, second.decision.kind]) == [.attended, .noShow] &&
            first.clientID == second.clientID && first.appointmentID == second.appointmentID &&
            first.decision.scheduled == second.decision.scheduled &&
            first.proof.bookingCreateID == second.proof.bookingCreateID &&
            first.proof.bookingCreateDigest == second.proof.bookingCreateDigest
    }

    /// The originating peer can still send and acknowledge its exact immutable
    /// root after the matching rival or their explicit decision reaches this copy.
    static func permitsDelivery(of receipt: PracticeSyncStoredOperation, with roots: [Witness],
                                observed: Set<UUID>, history: [LedgerEntry], outcome: OutcomeState,
                                booking: BookingState, binding: PracticeSyncBinding, in db: Database) throws -> Bool {
        let rootIDs = Set(roots.map(\.id))
        guard isPair(roots), roots.allSatisfy(\.installed), roots.contains(where: { $0.receipt == receipt }),
              try hasExactEvidence(roots, for: binding, state: booking, in: db),
              try !hasSequentialClear(for: booking.id, binding: binding, in: db)
        else { return false }
        let successors = history.filter { !rootIDs.contains($0.id) }
        if successors.isEmpty {
            return observed == rootIDs && outcome.headIDs == rootIDs && outcome.needsResolution
        }
        guard successors.count == 1, let successor = successors.first,
              observed == rootIDs.union([successor.id]), outcome.headIDs == [successor.id], !outcome.needsResolution,
              let exact = try PracticeLedgerSyncWire.stored(successor.id, in: db),
              let settlement = try Settlement(PracticeLedgerSyncWire.envelope(exact, for: binding)),
              settlement.matches(roots), try hasCanonicalReceipt(settlement, in: db)
        else { return false }
        return true
    }

    private static func hasSequentialClear(for visit: UUID, binding: PracticeSyncBinding, in db: Database) throws -> Bool {
        let rows = try Data.fetchAll(db, sql: """
            SELECT envelope FROM practice_sync_received
            WHERE json_extract(CAST(envelope AS TEXT), '$.operation.recordType') = ?
            """, arguments: [PracticeSoloAttendanceClearSyncWire.recordType])
        return try rows.contains { bytes in
            let receipt = try JSONDecoder().decode(PracticeSyncStoredOperation.self, from: bytes)
            try PracticeBookingSync.requireAddress(receipt, for: binding)
            return try PracticeSoloAttendanceClearSyncWire.decode(receipt).appointmentID == visit
        }
    }

    static func hasUnreviewedEvidence(for visit: UUID, heads: Set<UUID>, in db: Database) throws -> Bool {
        guard let binding = try acceptedBinding(in: db),
              let roots = try witnesses(for: binding, in: db)[visit],
              roots.contains(where: { heads.contains($0.id) })
        else { return false }
        if roots.contains(where: { !$0.installed || $0.quarantined }) { return true }
        return try isPair(roots) && stagedSettlements(for: binding, in: db)[visit]?.isEmpty == false
    }

    /// Ordinary correction cannot publish a successor of this exact history.
    /// Portable and legacy rows have no same-generation typed receipt.
    static func holdsOrdinaryCorrection(for visit: UUID, heads: Set<UUID>, in db: Database) throws -> Bool {
        if try PracticeSoloPrepaidAttendanceSyncInbox.holdsOrdinaryCorrection(for: visit, heads: heads, in: db) { return true }
        guard heads.count == 1, let head = heads.first,
              let binding = try acceptedBinding(in: db), binding.account.environment == .development
        else { return false }
        if let first = try materializedFirstWitness(head, for: binding, in: db) {
            return first.record.appointmentID == visit
        }
        guard let stored = try PracticeLedgerSyncWire.stored(head, in: db),
              let choice = try? Settlement(PracticeLedgerSyncWire.envelope(stored, for: binding)),
              choice.operation.appointmentID == visit,
              try PracticeBookingSync.variants(for: head, in: db).contains(choice.receipt)
        else { return false }
        let roots = try choice.operation.predecessors.compactMap { try materializedFirstWitness($0, for: binding, in: db) }
        return isPair(roots) && choice.matches(roots)
    }

    private static func materializedFirstWitness(_ id: UUID, for binding: PracticeSyncBinding, in db: Database) throws -> Witness? {
        let variants = try PracticeBookingSync.variants(for: id, in: db)
        for receipt in variants where receipt.operation.recordType == PracticeSoloAttendanceSyncWire.recordType && !receipt.isBaseline {
            try PracticeBookingSync.requireAddress(receipt, for: binding)
            guard let root = try? PracticeSoloAttendanceSyncWire.decode(receipt),
                  try PracticeLedgerSyncWire.stored(id, in: db)?.payload == root.ledger.payload
            else { continue }
            return try Witness(receipt: receipt, record: root, quarantined: PracticeBookingSync.isQuarantined(id, in: db), installed: true)
        }
        return nil
    }

    private static func hasCanonicalReceipt(_ settlement: Settlement, in db: Database) throws -> Bool {
        try !PracticeBookingSync.isQuarantined(settlement.id, in: db) &&
            PracticeBookingSync.variants(for: settlement.id, in: db) == [settlement.receipt]
    }

    static func pendingSettlements(for binding: PracticeSyncBinding, in store: PracticeStore, db: Database)
        throws -> [PracticeSyncStoredOperation] {
        let enrolled = try enrolledSettlements(for: binding, in: db)
        return try eligibleSettlements(enrolled, for: binding, in: store, db: db).map(\.receipt)
    }

    static func acknowledgeSettlements(_ confirmed: [PracticeSyncStoredOperation], for binding: PracticeSyncBinding,
                                       in store: PracticeStore, db: Database) throws {
        guard !confirmed.isEmpty else { return }
        let enrolled = try enrolledSettlements(for: binding, in: db)
        let byID = Dictionary(uniqueKeysWithValues: enrolled.map { ($0.id, $0) })
        var matches: [UUID: Settlement] = [:]
        for receipt in confirmed {
            try PracticeBookingSync.requireAddress(receipt, for: binding)
            guard try isSettlementReceipt(receipt) else { throw PracticeSyncImportError.unsupportedPayload }
            let id = receipt.operation.id
            if let local = byID[id] {
                guard local.receipt == receipt else { throw PracticeSyncError.operationIdentityCollision }
                matches[id] = local
            } else {
                let known = try PracticeBookingSync.variants(for: id, in: db)
                guard known.isEmpty || known.contains(receipt) else { throw PracticeSyncError.operationIdentityCollision }
            }
        }
        guard try PracticeBookingSyncEngineState.replayBlockReason(for: binding, in: db) == nil else { return }
        let eligible = try eligibleSettlements(Array(matches.values), for: binding, in: store, db: db)
        for settlement in eligible {
            try db.execute(sql: "DELETE FROM ledger_outbox WHERE op_id = ?", arguments: [settlement.id])
        }
    }

    private static func enrolledSettlements(for binding: PracticeSyncBinding, in db: Database) throws -> [Settlement] {
        try PracticeLedgerSyncOutbox.enrolled(for: binding, in: db).compactMap { receipt in
            guard receipt.operation.recordType == PracticeLedgerSyncWire.recordType else { return nil }
            return try Settlement(receipt)
        }
    }

    private static func eligibleSettlements(_ settlements: [Settlement], for binding: PracticeSyncBinding,
                                            in store: PracticeStore, db: Database) throws -> [Settlement] {
        guard !settlements.isEmpty else { return [] }
        let witnesses = try witnesses(for: binding, in: db)
        let held = try PracticeSoloAttendanceTypedOutbox.pendingBookingChanges(for: binding, in: db)
        let observed = try PracticeSoloAttendanceSyncDelivery.receivedAttendanceIDs(for: binding, in: db)
        let states = Dictionary(uniqueKeysWithValues: try store.bookingStates(in: db).map { ($0.id, $0) })
        let snapshot = try store.ledgerSnapshot(db)
        return try settlements.filter { settlement in
            let visit = settlement.operation.appointmentID
            let roots = witnesses[visit, default: []]
            guard !held.contains(visit), !snapshot.hasPendingOutcome(visit), let first = roots.first,
                  let booking = states[visit], let outcome = snapshot.outcomes[visit], outcome.headIDs == [settlement.id],
                  settlement.matches(roots),
                  try permitsDelivery(of: first.receipt, with: roots, observed: observed[visit, default: []],
                    history: outcomeHistory(for: visit, in: snapshot.entries), outcome: outcome, booking: booking,
                    binding: binding, in: db)
            else { return false }
            // Installed roots with no local intent are exact peer receipts or
            // local receipts already acknowledged in this accepted generation.
            return try roots.allSatisfy { root in
                try Bool.fetchOne(db, sql: "SELECT NOT EXISTS(SELECT 1 FROM ledger_outbox WHERE op_id = ?)",
                                  arguments: [root.id]) == true
            }
        }
    }

    @discardableResult
    static func applyReady(for binding: PracticeSyncBinding, in store: PracticeStore, db: Database,
                           allowsNoShowOnConcurrentStandaloneMove: Bool = false,
                           allowsSequentialNoShowClear: Bool = false) throws -> Int {
        let settlements = try stagedSettlements(for: binding, in: db)
        let candidates = try witnesses(for: binding, in: db).filter { visit, roots in
            settlements[visit] != nil || roots.contains { !$0.installed }
        }
        guard !candidates.isEmpty else { return 0 }
        let entries = try LedgerRecords.entries(in: db)
        let held = try PracticeSoloAttendanceTypedOutbox.pendingBookingChanges(for: binding, in: db)
            .union(PracticeSoloMixedAttendanceChoiceDelivery.heldVisits(for: binding, in: db))
        let observed = try PracticeSoloAttendanceSyncDelivery.receivedAttendanceIDs(for: binding, in: db)
        let states = Dictionary(uniqueKeysWithValues: try store.bookingStates(in: db).map { ($0.id, $0) })
        var inserted = 0
        for (visit, roots) in candidates {
            let history = outcomeHistory(for: visit, in: entries)
            let choices = settlements[visit, default: []]
            let choice = choices.first
            guard !held.contains(visit), observed[visit] == Set(roots.map(\.id) + choices.map(\.id)),
                  Set(history.map(\.id)) == Set(roots.filter(\.installed).map(\.id))
            else { continue }
            if try hasSequentialClear(for: visit, binding: binding, in: db) {
                guard allowsSequentialNoShowClear, binding.account.environment == .development,
                      choices.isEmpty, roots.count == 1, let noShow = roots.first,
                      let booking = states[visit], try store.isEligibleSoloAttendanceTrialBooking(booking, binding: binding, in: db),
                      try PracticeSoloAttendanceClearSyncInbox.matchesOrdinaryParent(noShow, for: binding, in: db),
                      try hasExactEvidence(roots, for: binding, state: booking, in: db)
                else { continue }
            } else {
                guard try hasExactEvidence(roots, for: binding, state: states[visit],
                                       concurrentMoveEntries: allowsNoShowOnConcurrentStandaloneMove && choices.isEmpty ? entries : nil,
                                       in: db)
                else { continue }
            }
            if let choice {
                guard choices.count == 1, isPair(roots), choice.matches(roots), try hasCanonicalReceipt(choice, in: db)
                else { continue }
            }
            for root in roots where !root.installed {
                guard try !PracticeStore.containsBaselineOperationID(root.id, in: db)
                else { throw PracticeSyncError.operationIdentityCollision }
                try store.validateLedgerEntry(root.record.ledger.entry, in: db)
                try PracticeLedgerSyncWire.insert(root.record.ledger, in: db)
                inserted += 1
            }
            if let choice {
                guard try !PracticeStore.containsBaselineOperationID(choice.id, in: db)
                else { throw PracticeSyncError.operationIdentityCollision }
                try store.validateLedgerEntry(choice.ledger.entry, in: db)
                let parents = Dictionary(uniqueKeysWithValues: roots.map { ($0.id, $0.record.ledger.entry) })
                try store.validateDependencies(choice.ledger.entry, with: parents)
                try PracticeLedgerSyncWire.insert(choice.ledger, in: db)
                inserted += 1
            }
        }
        return inserted
    }
}
