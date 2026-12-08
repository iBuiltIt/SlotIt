import Foundation
import GRDB

/// A device-local journal for the restore executor. The file is kept with the
/// practice's private data, outside the portable export. Integration can keep
/// this journal until the new binding and replacement projection are adopted.
public struct PracticeSyncRestoreLocalJournal: PracticeSyncRestoreJournalStore {
    private let db: DatabaseQueue

    public init(url: URL) throws {
        db = try DatabaseQueue(path: url.path)
        try db.write { db in
            try db.execute(sql: """
                CREATE TABLE IF NOT EXISTS practice_sync_restore (
                    id INTEGER PRIMARY KEY CHECK (id = 1),
                    state BLOB NOT NULL
                )
                """)
        }
    }

    public func restoreState(for account: PracticeSyncAccount, practiceID: UUID) throws -> PracticeSyncRestoreJournalState {
        try db.read { try Self.read(for: account, practiceID: practiceID, in: $0) }
    }

    public func saveRestoreState(_ state: PracticeSyncRestoreJournalState, replacing previous: PracticeSyncRestoreJournalState) throws {
        let account = previous.evidence.account
        let practiceID = previous.evidence.practiceID
        try db.write { db in
            let current = try Self.read(for: account, practiceID: practiceID, in: db)
            guard current == previous else { throw PracticeSyncError.headChanged }
            try state.validate(for: account, practiceID: practiceID)
            try Self.validateChange(from: current, to: state)
            if state != current {
                try db.execute(sql: """
                    INSERT INTO practice_sync_restore VALUES (1, ?)
                    ON CONFLICT(id) DO UPDATE SET state = excluded.state
                    """, arguments: [try JSONEncoder().encode(state)])
            }
        }
    }

    private static func validateChange(from current: PracticeSyncRestoreJournalState,
                                       to next: PracticeSyncRestoreJournalState) throws {
        var evidence = current.evidence
        if let latest = next.evidence.latest {
            try evidence.observe(latest, verifiedAccount: evidence.account)
        }
        guard evidence == next.evidence else { throw PracticeSyncRestoreError.evidenceRegressed }
        let expectedObserved: PracticeSyncHead.Attempt?
        switch evidence.latest?.head.phase {
        case .staging(let attempt), .cutover(let attempt): expectedObserved = attempt
        case .none, .uninitialized, .active: expectedObserved = current.observedAttempt
        }
        guard next.observedAttempt == expectedObserved else { throw PracticeSyncError.invalidHead }

        switch (current.attempt, next.attempt) {
        case (let original?, let candidate?):
            guard candidate.claim == original.claim, candidate.source == original.source,
                  candidate.isStartOver == original.isStartOver,
                  !original.confirmedTarget || candidate.confirmedTarget else { throw PracticeSyncError.sourceChanged }
            if candidate.submission != original.submission {
                guard original.submission == .unsubmitted, candidate.submission == .started || candidate.submission == .cancelled,
                      current.abortIntent == nil, next.abortIntent == nil,
                      current.evidence.latest == original.claim.expected, next.evidence.latest == original.claim.expected
                else { throw PracticeSyncError.headChanged }
            }
            if candidate.confirmedTarget && !original.confirmedTarget {
                guard next.evidence.latest?.head == original.claim.replacement else { throw PracticeSyncError.headChanged }
            }
        case (let original?, nil):
            guard let observed = current.evidence.latest, next.evidence.latest == observed,
                  next.abortIntent == nil,
                  original.claim.replacement.abortReplacement == observed.head ||
                    (original.submission == .cancelled && original.claim.expected == observed)
            else { throw PracticeSyncError.headChanged }
        case (nil, let candidate?):
            guard candidate.claim.expected == current.evidence.latest, !candidate.confirmedTarget, candidate.submission == .unsubmitted
            else { throw PracticeSyncError.headChanged }
        case (nil, nil): break
        }

        switch (current.abortIntent, next.abortIntent) {
        case (let original?, let candidate?):
            guard original == candidate else { throw PracticeSyncError.headChanged }
        case (let original?, nil):
            guard let observed = evidence.latest,
                  original.lostAbort(to: observed) ||
                    (observed.head == original.replacement && observed.changeTag != original.expected.changeTag && next.attempt == nil)
            else { throw PracticeSyncError.headChanged }
        case (nil, let candidate?):
            guard candidate.expected == current.evidence.latest, candidate.expected == evidence.latest
            else { throw PracticeSyncError.headChanged }
        case (nil, nil): break
        }
    }

    private static func read(for account: PracticeSyncAccount, practiceID: UUID, in db: Database) throws -> PracticeSyncRestoreJournalState {
        guard let data = try Data.fetchOne(db, sql: "SELECT state FROM practice_sync_restore WHERE id = 1")
        else { return PracticeSyncRestoreJournalState(account: account, practiceID: practiceID) }
        let state = try JSONDecoder().decode(PracticeSyncRestoreJournalState.self, from: data)
        try state.validate(for: account, practiceID: practiceID)
        return state
    }
}
