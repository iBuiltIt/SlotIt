import Foundation
import GRDB

/// The persistent initialization journal for one local practice file. Callers
/// select and expose practice files only after verifying the device's account.
public struct PracticeSyncLocalStore: PracticeSyncInitializationStore {
    let db: DatabaseQueue
    static let migration = "practice-sync-initialization"

    // These streams are completely represented by captureInitialSyncSource.
    private static let baselineOutboxes = [
        "appointment_outbox", "client_schedule_outbox", "practice_data_outbox", "ledger_outbox",
        "personal_standing_slot_outbox", "standing_slot_end_outbox", "standing_slot_revision_outbox",
        "standing_series_deletion_outbox", "standing_edit_outbox", "trainer_block_outbox",
        PracticeStandingCommandSync.outbox, PracticeGroupOwnerEligibilitySync.outbox,
        "session_attention_outbox", "session_note_outbox", "client_group_outbox",
        "scheduled_drop_in_outbox", "scheduled_drop_in_stop_outbox", "scheduled_drop_in_skip_outbox",
        "scheduled_drop_in_revision_outbox", "scheduled_drop_in_history_outbox", "planned_attendees_outbox",
    ]

    static func migrate(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE practice_sync_state (
                id INTEGER PRIMARY KEY CHECK (id = 1),
                owner BLOB NOT NULL,
                state BLOB NOT NULL,
                edits_paused INTEGER NOT NULL CHECK (edits_paused IN (0, 1))
            );
            """)
        let outboxes = try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type = 'table' AND name GLOB '*_outbox'")
        for outbox in outboxes {
            for event in ["INSERT", "UPDATE"] {
                let trigger = quoted("sync_pause_\(outbox)_\(event.lowercased())")
                try db.execute(sql: """
                    CREATE TRIGGER \(trigger) BEFORE \(event) ON \(quoted(outbox))
                    WHEN (SELECT edits_paused FROM practice_sync_state WHERE id = 1) = 1
                    BEGIN
                        SELECT RAISE(ABORT, 'SlotIt is publishing this practice to iCloud.');
                    END
                    """)
            }
        }
    }

    public func initializationState(for account: PracticeSyncAccount) throws -> PracticeSyncInitializationState {
        try db.read { try Self.state(for: account, in: $0) }
    }

    public func saveInitializationState(_ next: PracticeSyncInitializationState, for account: PracticeSyncAccount,
                                        replacing previous: PracticeSyncInitializationState) throws {
        try db.write { db in
            let current = try Self.state(for: account, in: db)
            guard current == previous else { throw PracticeSyncError.headChanged }
            guard next != current else { return }
            guard next.acceptedBinding == current.acceptedBinding,
                  !current.hasObservedHead || next.hasObservedHead,
                  current.observedPracticeID == nil || current.observedPracticeID == next.observedPracticeID,
                  (current.highestObservedGeneration ?? 0) <= (next.highestObservedGeneration ?? 0)
            else { throw PracticeSyncError.invalidHead }

            if let existing = current.journal {
                guard let journal = next.journal, journal.stagingHead == existing.stagingHead,
                      journal.expectedPrevious == existing.expectedPrevious, journal.baseline == existing.baseline,
                      !existing.confirmedZoneCreation || journal.confirmedZoneCreation else { throw PracticeSyncError.sourceChanged }
            } else if let journal = next.journal {
                try journal.stagingHead.verify(for: account)
                guard current.acceptedBinding == nil, case .staging(let attempt) = journal.stagingHead.phase,
                      attempt.prior == nil, !journal.confirmedZoneCreation,
                      attempt.target.baselineCount == journal.baseline.operations.count,
                      attempt.target.baselineDigest == journal.baseline.digest else { throw PracticeSyncError.invalidHead }
                let source = try PracticeStore.captureInitialSyncSource(in: db)
                guard journal.stagingHead.practiceID == source.practiceID else { throw PracticeSyncError.wrongPractice }
                guard journal.baseline == source.baseline else { throw PracticeSyncError.sourceChanged }
            }
            try Self.store(next, for: account, in: db)
        }
    }

    public func areEditsPaused() throws -> Bool {
        try db.read(Self.areEditsPaused(in:))
    }

    /// An unfinished publication or accepted copy may only be opened by its verified owner.
    public func requiresVerifiedAccount() throws -> Bool {
        try db.read(Self.preventsLocalRestore(in:))
    }

    static func areEditsPaused(in db: Database) throws -> Bool {
        try Bool.fetchOne(db, sql: "SELECT edits_paused FROM practice_sync_state WHERE id = 1") ?? false
    }

    static func preventsLocalRestore(in db: Database) throws -> Bool {
        guard let data = try Data.fetchOne(db, sql: "SELECT state FROM practice_sync_state WHERE id = 1") else {
            return false
        }
        let state = try JSONDecoder().decode(PracticeSyncInitializationState.self, from: data)
        return state.journal != nil || state.acceptedBinding != nil
    }

    static func acceptedBinding(for account: PracticeSyncAccount, in db: Database) throws -> PracticeSyncBinding? {
        try state(for: account, in: db).acceptedBinding
    }

    /// Called inside the same transaction that installs the verified practice.
    static func acceptDownloadedBinding(_ binding: PracticeSyncBinding, in db: Database) throws {
        let current = try state(for: binding.account, in: db)
        guard binding.generation.isValid, current.journal == nil,
              current.acceptedBinding == nil || current.acceptedBinding == binding else { throw PracticeSyncError.headChanged }
        let practiceID = try UUID.fetchOne(db, sql: "SELECT practice_id FROM backup_state WHERE id = 1")
        guard practiceID == binding.practiceID,
              current.observedPracticeID == nil || current.observedPracticeID == binding.practiceID
        else { throw PracticeSyncError.wrongPractice }
        try store(PracticeSyncInitializationState(acceptedBinding: binding), for: binding.account, in: db)
    }

    static func acceptReplacementBinding(_ replacement: PracticeSyncBinding, from source: PracticeSyncBinding,
                                         in db: Database) throws {
        guard replacement.account == source.account else { throw PracticeSyncError.wrongAccount }
        guard replacement.practiceID == source.practiceID else { throw PracticeSyncError.wrongPractice }
        let current = try state(for: source.account, in: db)
        guard current.acceptedBinding == source, current.journal == nil,
              replacement.generation.number > source.generation.number, replacement.generation.zone != source.generation.zone,
              try PracticeBookingSyncEngineState.readFence(for: source, in: db)?.isRestorePending == true
        else { throw PracticeSyncError.headChanged }
        try store(.init(acceptedBinding: replacement), for: source.account, in: db)
    }

    /// Use the binding returned by the initializer and the matching Active head
    /// just fetched from the verified account. An interrupted finalization can retry.
    public func finalizeInitialization(_ binding: PracticeSyncBinding, activeHead: PracticeSyncHeadRevision) throws {
        try activeHead.verify(for: binding.account)
        guard activeHead.head.practiceID == binding.practiceID, activeHead.head.phase == .active(binding.generation)
        else { throw PracticeSyncError.headChanged }
        try db.write { db in
            let current = try Self.state(for: binding.account, in: db)
            if current.acceptedBinding == binding { return }
            guard let journal = current.journal, case .staging(let attempt) = journal.stagingHead.phase,
                  current.acceptedBinding == nil, attempt.target == binding.generation,
                  activeHead.head == journal.stagingHead.replacingPhase(.active(attempt.target), disposition: .published(attempt.id))
            else { throw PracticeSyncError.headChanged }
            let source = try PracticeStore.captureInitialSyncSource(in: db)
            guard source.practiceID == binding.practiceID else { throw PracticeSyncError.wrongPractice }
            guard source.baseline == journal.baseline else { throw PracticeSyncError.sourceChanged }
            try db.checkForeignKeys()
            // Outbox insert and update triggers held these intents unchanged since
            // staging. Their foreign keys point to records in the verified baseline.
            for outbox in Self.baselineOutboxes {
                try db.execute(sql: "DELETE FROM \(Self.quoted(outbox))")
            }
            try Self.store(.init(acceptedBinding: binding), for: binding.account, in: db)
            try PracticeSoloAttendanceClearDelivery.markVerifiedBaseline(in: db)
            try PracticeRecurringBaselineMembership.record(journal.baseline, for: binding, in: db)
            try PracticeDirectPrepaidBaselineMembership.record(journal.baseline, for: binding, in: db)
            try PracticeAttentionBaselineMembership.record(journal.baseline, for: binding, in: db)
            guard let identifier = try String.fetchOne(db, sql: "SELECT time_zone FROM practice"), let zone = TimeZone(identifier: identifier)
            else { throw PracticeSyncImportError.unsupportedPayload }
            try PracticePortableVisitReviews.reattach(for: binding, zone: zone, in: db)
        }
    }

    private static func state(for account: PracticeSyncAccount, in db: Database) throws -> PracticeSyncInitializationState {
        guard let row = try Row.fetchOne(db, sql: "SELECT owner, state, edits_paused FROM practice_sync_state WHERE id = 1")
        else { return PracticeSyncInitializationState() }
        let decoder = JSONDecoder()
        guard try decoder.decode(PracticeSyncAccount.self, from: row["owner"]) == account
        else { throw PracticeSyncError.wrongAccount }
        let state = try decoder.decode(PracticeSyncInitializationState.self, from: row["state"])
        guard (state.journal != nil) == (row["edits_paused"] as Bool),
              state.journal.map({ $0.stagingHead.account == account }) ?? true,
              state.acceptedBinding.map({ $0.account == account }) ?? true else { throw PracticeSyncError.invalidHead }
        return state
    }

    private static func store(_ state: PracticeSyncInitializationState, for account: PracticeSyncAccount, in db: Database) throws {
        let encoder = JSONEncoder()
        try db.execute(sql: """
            INSERT INTO practice_sync_state (id, owner, state, edits_paused) VALUES (1, ?, ?, ?)
            ON CONFLICT (id) DO UPDATE SET state = excluded.state, edits_paused = excluded.edits_paused
            """, arguments: [try encoder.encode(account), try encoder.encode(state), state.journal != nil])
    }

    private static func quoted(_ identifier: String) -> String {
        "\"" + identifier.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }
}

extension PracticeStore {
    public var syncInitializationStore: PracticeSyncLocalStore { PracticeSyncLocalStore(db: db) }
}
