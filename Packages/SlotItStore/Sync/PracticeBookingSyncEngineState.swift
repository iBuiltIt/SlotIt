import Foundation
import GRDB

public enum PracticeSyncReplayBlockReason: Equatable, Sendable {
    case unsupportedStream(String)
    case malformedPayload
}

enum PracticeBookingSyncEngineState {
    static let replayBlockMigration = "practice-engine-replay-block"

    static func migrateReplayBlock(_ db: Database) throws {
        try db.execute(sql: "ALTER TABLE practice_sync_engine ADD COLUMN replay_block BLOB")
    }

    static func read(for binding: PracticeSyncBinding, in db: Database) throws -> Row? {
        try PracticeBookingSync.requireBinding(binding, in: db)
        guard let row = try Row.fetchOne(db, sql: "SELECT * FROM practice_sync_engine WHERE id = 1") else { return nil }
        guard try JSONDecoder().decode(PracticeSyncBinding.self, from: row["binding"]) == binding
        else { throw PracticeSyncError.headChanged }
        return row
    }

    static func save(checkpoint: Data?, for binding: PracticeSyncBinding, in db: Database) throws {
        switch try replayBlockReason(for: binding, in: db) {
        case .malformedPayload: throw PracticeSyncImportError.unsupportedPayload
        case .unsupportedStream(let stream): throw PracticeSyncImportError.unsupportedStream(stream)
        case nil: break
        }
        try db.execute(sql: """
            INSERT INTO practice_sync_engine (id, binding, checkpoint) VALUES (1, ?, ?)
            ON CONFLICT(id) DO UPDATE SET checkpoint = excluded.checkpoint
            """, arguments: [try JSONEncoder().encode(binding), checkpoint])
    }

    static func readReplayBlock(for binding: PracticeSyncBinding, in db: Database) throws -> [PracticeSyncStoredOperation] {
        let block = try readBlock(for: binding, in: db)
        var entries = block.unsupported
        for rejected in block.malformed {
            entries += try rejected.triggering + rejected.staged.map(decodeReceipt)
        }
        return exactEntries(entries)
    }

    static func replayBlockReason(for binding: PracticeSyncBinding, in db: Database) throws -> PracticeSyncReplayBlockReason? {
        let block = try readBlock(for: binding, in: db)
        if !block.malformed.isEmpty { return .malformedPayload }
        return block.unsupported.first.map { .unsupportedStream($0.operation.recordType) }
    }

    static func recordRejectedReplay(_ entries: [PracticeSyncStoredOperation], stream: String,
                                     for binding: PracticeSyncBinding, in db: Database) throws {
        let streamBytes = Data(stream.utf8)
        let matching = entries.filter { Data($0.operation.recordType.utf8) == streamBytes }
        // A nested reader can reject a version that differs from the envelope's
        // outer stream name. In that case retain the actual batch as evidence.
        let rejected = matching.isEmpty ? entries : matching
        guard !rejected.isEmpty else { throw PracticeSyncImportError.unsupportedStream(stream) }
        var block = try readBlock(for: binding, in: db)
        var known = Set(block.unsupported.map(ReplayIdentity.init))
        let added = try rejected.filter { entry in
            try PracticeBookingSync.requireAddress(entry, for: binding)
            return known.insert(ReplayIdentity(entry)).inserted
        }
        if !added.isEmpty {
            block.unsupported += added
            try saveReplayBlock(block, for: binding, in: db)
        }
    }

    /// Record the failed fetch after its savepoint has rolled back. Staged
    /// receipts can have caused the failure even when absent from this batch.
    static func recordMalformedReplay(_ triggering: [PracticeSyncStoredOperation], for binding: PracticeSyncBinding,
                                      in db: Database) throws {
        let batch = exactEntries(triggering)
        for entry in batch { try PracticeBookingSync.requireAddress(entry, for: binding) }
        var block = try readBlock(for: binding, in: db)
        let staged = try stagedReceipts(for: binding, in: db)
        guard !batch.isEmpty || !staged.isEmpty else { return }

        let identity = Set(batch.map(ReplayIdentity.init))
        if let index = block.malformed.firstIndex(where: { Set($0.triggering.map(ReplayIdentity.init)) == identity }) {
            var known = Set(block.malformed[index].staged)
            let added = staged.filter { known.insert($0).inserted }
            guard !added.isEmpty else { return }
            block.malformed[index].staged += added
        } else {
            block.malformed.append(MalformedReplay(triggering: batch, staged: staged))
        }
        try saveReplayBlock(block, for: binding, in: db)
    }

    static func recordProcessedReplay(_ entries: [PracticeSyncStoredOperation], for binding: PracticeSyncBinding,
                                      in db: Database) throws {
        guard !entries.isEmpty else { return }
        let previous = try readBlock(for: binding, in: db)
        guard !previous.isEmpty else { return }
        for entry in entries { try PracticeBookingSync.requireAddress(entry, for: binding) }
        var block = previous
        let processed = Set(entries.map(ReplayIdentity.init))
        block.unsupported.removeAll { processed.contains(ReplayIdentity($0)) }
        block.malformed = try block.malformed.filter { rejected in
            try !rejected.wasAccepted(in: processed, db: db)
        }
        if block != previous { try saveReplayBlock(block, for: binding, in: db) }
    }

    private struct ReplayBlock: Codable, Equatable {
        var unsupported: [PracticeSyncStoredOperation] = []
        var malformed: [MalformedReplay] = []

        var isEmpty: Bool { unsupported.isEmpty && malformed.isEmpty }
    }

    private struct MalformedReplay: Codable, Equatable {
        let triggering: [PracticeSyncStoredOperation]
        var staged: [Data]

        func wasAccepted(in processed: Set<ReplayIdentity>, db: Database) throws -> Bool {
            let required = triggering.isEmpty ? try staged.map(PracticeBookingSyncEngineState.decodeReceipt) : triggering
            // A partial replay cannot demonstrate that the rejected batch
            // works together. The original staged evidence must still exist.
            guard required.allSatisfy({ processed.contains(ReplayIdentity($0)) }) else { return false }
            return try staged.allSatisfy { bytes in
                let entry = try PracticeBookingSyncEngineState.decodeReceipt(bytes)
                return try Bool.fetchOne(db, sql: """
                    SELECT EXISTS(SELECT 1 FROM practice_sync_received WHERE op_id = ? AND envelope = ?)
                    """, arguments: [entry.operation.id, bytes]) == true
            }
        }
    }

    private struct ReplayIdentity: Hashable {
        let address: PracticeSyncRecordAddress
        let recordType: Data
        let payload: Data

        init(_ entry: PracticeSyncStoredOperation) {
            address = entry.address
            recordType = Data(entry.operation.recordType.utf8)
            payload = Data(entry.operation.payloadJSON.utf8)
        }
    }

    private static func exactEntries(_ entries: [PracticeSyncStoredOperation]) -> [PracticeSyncStoredOperation] {
        var known: Set<ReplayIdentity> = []
        return entries.filter { known.insert(ReplayIdentity($0)).inserted }
    }

    private static func decodeReceipt(_ bytes: Data) throws -> PracticeSyncStoredOperation {
        try JSONDecoder().decode(PracticeSyncStoredOperation.self, from: bytes)
    }

    static func stagedReceipts(for binding: PracticeSyncBinding, in db: Database) throws -> [Data] {
        let streams: [(String, String)] = [
            (PracticeProfileSyncWire.recordType, "client_profile_op"),
            (PracticeBookingSyncWire.recordType, "appointment_op"),
            (PracticeBookingSyncWire.groupRecordType, "appointment_op"),
            (PracticeClientAbsenceSyncWire.recordType, "client_schedule_op"),
            (PracticeSessionNoteSyncWire.recordType, "session_note_op"),
            (PracticeSessionNoteResolutionRecords.recordType, "session_note_op"),
            (PracticeSessionAttentionSyncWire.recordType, "session_attention_op"),
            (PracticeBlackoutSyncWire.recordType, "trainer_block_op"),
            (PracticeBlackoutSyncWire.commandType, "trainer_block_op"),
            (PracticeRecurringAttendeeWire.planType, "scheduled_drop_in"),
            (PracticeRecurringScopedPlanRootWire.recordType, "scheduled_drop_in"),
            (PracticeRecurringAttendeeWire.stopType, "scheduled_drop_in_stop"),
            (PracticeRecurringStopChoices.recordType, "scheduled_drop_in_stop_choice"),
            (PracticeSoloAttendanceSyncWire.recordType, "ledger_op"),
            (PracticeSoloAttendanceClearSyncWire.recordType, "ledger_op"),
            (PracticeLedgerSyncWire.recordType, "ledger_op"),
            (PracticeSoloPrepaidAttendanceSyncWire.recordType, "ledger_op"),
            (PracticeSoloMixedAttendanceChoiceDelivery.recordType, "ledger_op"),
            (PracticeDirectPrepaidChoiceSync.recordType, "ledger_op"),
            (PracticeAttendanceMoveKeepSync.recordType, AttendanceMoveRecords.keepTable),
            (PracticeSessionPricingSync.recordType, "ledger_op"),
            (PracticeLedgerSyncWire.personalPurchaseRecordType, "ledger_op"),
            (PracticeLedgerSyncWire.personalPurchaseRevisionType, "ledger_op"),
            (PracticeLedgerSyncWire.ordinaryRecordType, "ledger_op"),
            (PracticeWeeklyScheduleSyncRevision.availabilityType, "client_schedule_op"),
            (PracticeWeeklyScheduleSyncRevision.hoursType, "practice_hours_op"),
            (PracticeGroupSync.recordType, "client_group_revision"),
            (PracticeGroupOwnerEligibilitySync.recordType, PracticeGroupOwnerEligibilitySync.table),
            (PracticeStandingRootSync.recordType, "standing_slot"),
            (PracticeStandingCommandSync.recordType, PracticeStandingCommandSync.table),
            (PracticePlannedAttendeeSync.recordType, "planned_attendees_revision"),
        ] + PracticeRecurringAttendeeChanges.Kind.allCases.map { ($0.rawValue, $0.table) }
            + PracticeSessionPricingChoiceSync.recordTypes.sorted().map { ($0, "ledger_op") }
        let conditions = streams.map { _, table in
            "WHEN ? THEN NOT EXISTS(SELECT 1 FROM \(table) WHERE id = received.op_id)"
        }.joined(separator: "\n")
        let rows = try Row.fetchAll(db, sql: """
            SELECT received.op_id, received.envelope FROM practice_sync_received received
            WHERE received.quarantined = 0 AND CASE json_extract(CAST(received.envelope AS TEXT), '$.operation.recordType')
                \(conditions)
                ELSE 0 END
            ORDER BY received.op_id, received.envelope
            """, arguments: StatementArguments(streams.map { $0.0 }))
        return try rows.compactMap { row in
            let bytes: Data = try row.decode(forColumn: "envelope")
            let id: UUID = try row.decode(forColumn: "op_id")
            let entry = try decodeReceipt(bytes)
            guard entry.operation.id == id else { throw PracticeSyncImportError.unsupportedPayload }
            try PracticeBookingSync.requireAddress(entry, for: binding)
            if entry.operation.recordType == PracticeLedgerSyncWire.recordType,
               try !PracticeSoloAttendanceConflictSync.isSettlementReceipt(entry),
               try !PracticeLedgerSyncWire.isOrdinaryReceipt(entry) { return nil }
            return bytes
        }
    }

    private static func readBlock(for binding: PracticeSyncBinding, in db: Database) throws -> ReplayBlock {
        guard let data: Data = try read(for: binding, in: db)?["replay_block"] else { return ReplayBlock() }
        let decoder = JSONDecoder()
        let block: ReplayBlock
        if let legacy = try? decoder.decode([PracticeSyncStoredOperation].self, from: data) {
            block = ReplayBlock(unsupported: legacy)
        } else {
            block = try decoder.decode(ReplayBlock.self, from: data)
        }
        guard !block.isEmpty else { throw PracticeSyncImportError.unsupportedPayload }
        for entry in block.unsupported { try PracticeBookingSync.requireAddress(entry, for: binding) }
        for rejected in block.malformed {
            guard !rejected.triggering.isEmpty || !rejected.staged.isEmpty else { throw PracticeSyncImportError.unsupportedPayload }
            for entry in try rejected.triggering + rejected.staged.map(decodeReceipt) {
                try PracticeBookingSync.requireAddress(entry, for: binding)
            }
        }
        return block
    }

    private static func saveReplayBlock(_ block: ReplayBlock, for binding: PracticeSyncBinding,
                                        in db: Database) throws {
        let encoder = JSONEncoder()
        let data: Data?
        if block.isEmpty { data = nil }
        else if block.malformed.isEmpty { data = try encoder.encode(block.unsupported) }
        else { data = try encoder.encode(block) }
        try db.execute(sql: """
            INSERT INTO practice_sync_engine (id, binding, replay_block) VALUES (1, ?, ?)
            ON CONFLICT(id) DO UPDATE SET replay_block = excluded.replay_block
            """, arguments: [try JSONEncoder().encode(binding), data])
    }

    static func readFence(for binding: PracticeSyncBinding, in db: Database) throws -> PracticeSyncWriteFence? {
        guard let row = try read(for: binding, in: db) else { return nil }
        let paused: Bool = row["restore_pending"]
        guard let data = row["write_fence"] as Data? else {
            guard !paused else { throw PracticeSyncError.headChanged }
            return nil
        }
        let fence = try JSONDecoder().decode(PracticeSyncWriteFence.self, from: data)
        guard fence.binding == binding, fence.isRestorePending == paused else { throw PracticeSyncError.headChanged }
        return fence
    }

    static func observe(_ revision: PracticeSyncHeadRevision?, for binding: PracticeSyncBinding,
                        verifiedAccount: PracticeSyncAccount, in db: Database) throws -> PracticeSyncWriteFence.Observation {
        let previous = try readFence(for: binding, in: db)
        var fence = previous ?? PracticeSyncWriteFence(binding: binding)
        let observation = try fence.observe(revision, verifiedAccount: verifiedAccount)
        if previous != fence { try persist(fence: fence, for: binding, in: db) }
        return observation
    }

    static func save(fence: PracticeSyncWriteFence, for binding: PracticeSyncBinding, in db: Database) throws {
        guard fence.binding == binding else { throw PracticeSyncError.headChanged }
        let previous = try readFence(for: binding, in: db)
        guard previous != fence else { return }
        try (previous ?? PracticeSyncWriteFence(binding: binding)).requireSuccessor(fence)
        try persist(fence: fence, for: binding, in: db)
    }

    static func rebind(_ source: PracticeSyncWriteFence, to replacement: PracticeSyncBinding, in db: Database) throws {
        try PracticeBookingSync.requireBinding(replacement, in: db)
        let fence = try source.rebinding(to: replacement)
        try db.execute(sql: "DELETE FROM practice_sync_engine")
        try persist(fence: fence, for: replacement, in: db)
    }

    private static func persist(fence: PracticeSyncWriteFence, for binding: PracticeSyncBinding, in db: Database) throws {
        let encoder = JSONEncoder()
        try db.execute(sql: """
            INSERT INTO practice_sync_engine (id, binding, write_fence, restore_pending) VALUES (1, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET write_fence = excluded.write_fence, restore_pending = excluded.restore_pending
            """, arguments: [try encoder.encode(binding), try encoder.encode(fence), fence.isRestorePending])
    }
}

extension PracticeStore {
    public func isPracticeSyncReplayBlocked(for binding: PracticeSyncBinding) throws -> Bool {
        try practiceSyncReplayBlockReason(for: binding) != nil
    }

    public func practiceSyncReplayBlockReason(for binding: PracticeSyncBinding) throws -> PracticeSyncReplayBlockReason? {
        try db.read { try PracticeBookingSyncEngineState.replayBlockReason(for: binding, in: $0) }
    }

    public func bookingSyncCheckpoint(for binding: PracticeSyncBinding) throws -> Data? {
        try db.read { try PracticeBookingSyncEngineState.read(for: binding, in: $0)?["checkpoint"] }
    }

    public func saveBookingSyncCheckpoint(_ checkpoint: Data?, for binding: PracticeSyncBinding) throws {
        try db.write { try PracticeBookingSyncEngineState.save(checkpoint: checkpoint, for: binding, in: $0) }
    }

    public func bookingSyncWriteFence(for binding: PracticeSyncBinding) throws -> PracticeSyncWriteFence? {
        try db.read { try PracticeBookingSyncEngineState.readFence(for: binding, in: $0) }
    }

    public func saveBookingSyncWriteFence(_ fence: PracticeSyncWriteFence, for binding: PracticeSyncBinding) throws {
        try db.write { try PracticeBookingSyncEngineState.save(fence: fence, for: binding, in: $0) }
    }

    /// The transport must have authenticated this direct control read for the
    /// same account. Validation and persistence share the accepted binding's transaction.
    public func observeBookingSyncHead(_ revision: PracticeSyncHeadRevision?, for binding: PracticeSyncBinding,
                                       verifiedAccount: PracticeSyncAccount) throws -> PracticeSyncWriteFence.Observation {
        try db.write { try PracticeBookingSyncEngineState.observe(revision, for: binding, verifiedAccount: verifiedAccount, in: $0) }
    }
}
