import Foundation
import GRDB

/// The local approval for an exact restore claim, separate from cloud restore evidence.
public struct PracticeInitiatingReplacementHold: Codable, Equatable, Sendable {
    public let binding: PracticeSyncBinding
    public let claim: PracticeSyncRestoreChange
    public fileprivate(set) var claimMayHaveBeenSubmitted: Bool
}

enum PracticeInitiatingReplacementHoldRecords {
    static let migration = "practice-initiating-replacement-hold"
    static let table = "practice_initiating_replacement_hold"

    static func migrate(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE \(table) (
                id INTEGER PRIMARY KEY CHECK (id = 1),
                hold BLOB NOT NULL
            );
            """)
        let outboxes = try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type = 'table' AND name GLOB '*_outbox'")
        for outboxTable in outboxes {
            for event in ["INSERT", "UPDATE", "DELETE"] {
                let trigger = PracticeObsoleteRawPendingRows.quoted("initiating_replacement_\(outboxTable)_\(event)")
                let outbox = PracticeObsoleteRawPendingRows.quoted(outboxTable)
                try db.execute(sql: """
                    CREATE TRIGGER \(trigger) BEFORE \(event) ON \(outbox)
                    WHEN EXISTS (SELECT 1 FROM \(table) WHERE id = 1)
                    BEGIN
                        SELECT RAISE(ABORT, 'SlotIt is preparing to replace this practice.');
                    END;
                    """)
            }
        }
    }

    static func isHeld(in db: Database) throws -> Bool {
        try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM \(table) WHERE id = 1)") == true
    }

    static func read(for binding: PracticeSyncBinding, in db: Database) throws -> PracticeInitiatingReplacementHold? {
        try PracticeBookingSync.requireBinding(binding, in: db)
        guard let data = try Data.fetchOne(db, sql: "SELECT hold FROM \(table) WHERE id = 1") else { return nil }
        let hold = try JSONDecoder().decode(PracticeInitiatingReplacementHold.self, from: data)
        guard hold.binding == binding else { throw PracticeSyncError.headChanged }
        try verifyClaim(hold.claim, for: binding)
        return hold
    }

    static func begin(for binding: PracticeSyncBinding, claim: PracticeSyncRestoreChange, in db: Database) throws {
        try verifyClaim(claim, for: binding)
        if let current = try read(for: binding, in: db) {
            guard current.claim == claim else { throw PracticeSyncError.headChanged }
            return
        }
        try requireActive(claim.expected, for: binding, in: db)
        try save(.init(binding: binding, claim: claim, claimMayHaveBeenSubmitted: false), in: db)
    }

    static func authorizeClaim(for binding: PracticeSyncBinding, claim: PracticeSyncRestoreChange, in db: Database) throws {
        guard var hold = try read(for: binding, in: db), hold.claim == claim else { throw PracticeSyncError.headChanged }
        if hold.claimMayHaveBeenSubmitted { return }
        try requireActive(claim.expected, for: binding, in: db)
        hold.claimMayHaveBeenSubmitted = true
        try save(hold, in: db)
    }

    static func release(for binding: PracticeSyncBinding, claim: PracticeSyncRestoreChange,
                        authenticatedHead head: PracticeSyncHeadRevision, in db: Database) throws {
        try head.verify(for: binding.account)
        guard head.head.practiceID == binding.practiceID else { throw PracticeSyncError.wrongPractice }
        guard let hold = try read(for: binding, in: db), hold.claim == claim else { throw PracticeSyncError.headChanged }
        guard !hold.claimMayHaveBeenSubmitted || isExactAbort(head, of: hold)
        else { throw PracticeSyncError.headChanged }
        try requireActive(head, for: binding, in: db)
        try remove(in: db)
    }

    static func clearForAdoption(from binding: PracticeSyncBinding, replacingWith replacement: PracticeSyncBinding,
                                 in db: Database) throws {
        guard try isHeld(in: db) else { return }
        guard db.isInsideTransaction, try read(for: binding, in: db) != nil,
              try PracticeBookingSyncEngineState.readFence(for: binding, in: db)?.replacementBinding == replacement
        else { throw PracticeSyncError.headChanged }
        try remove(in: db)
    }

    private static func verifyClaim(_ claim: PracticeSyncRestoreChange, for binding: PracticeSyncBinding) throws {
        try claim.expected.verify(for: binding.account)
        try claim.replacement.verify(for: binding.account)
        guard claim.expected.head.practiceID == binding.practiceID, claim.replacement.practiceID == binding.practiceID
        else { throw PracticeSyncError.wrongPractice }
        guard claim.expected.head.phase == .active(binding.generation), case .staging(let attempt) = claim.replacement.phase,
              attempt.prior == binding.generation, claim.expected.head.highestAllocatedGeneration < Int.max,
              attempt.target.number == claim.expected.head.highestAllocatedGeneration + 1
        else { throw PracticeSyncError.headChanged }
    }

    private static func requireActive(_ head: PracticeSyncHeadRevision, for binding: PracticeSyncBinding, in db: Database) throws {
        guard head.head.phase == .active(binding.generation),
              try PracticeBookingSyncEngineState.observe(head, for: binding, verifiedAccount: binding.account, in: db) == .active
        else { throw PracticeSyncError.headChanged }
    }

    private static func isExactAbort(_ head: PracticeSyncHeadRevision, of hold: PracticeInitiatingReplacementHold) -> Bool {
        guard case .staging(let attempt) = hold.claim.replacement.phase, head.changeTag != hold.claim.expected.changeTag else { return false }
        let aborted = hold.claim.replacement.replacingPhase(.active(hold.binding.generation), disposition: .aborted(attempt.id))
        return head.head == aborted
    }

    private static func save(_ hold: PracticeInitiatingReplacementHold, in db: Database) throws {
        try db.execute(sql: """
            INSERT INTO \(table) (id, hold) VALUES (1, ?)
            ON CONFLICT (id) DO UPDATE SET hold = excluded.hold
            """, arguments: [try JSONEncoder().encode(hold)])
    }

    private static func remove(in db: Database) throws {
        try db.execute(sql: "DELETE FROM \(table) WHERE id = 1")
    }
}

extension PracticeStore {
    public func initiatingReplacementHold(for binding: PracticeSyncBinding) throws -> PracticeInitiatingReplacementHold? {
        try db.read { try PracticeInitiatingReplacementHoldRecords.read(for: binding, in: $0) }
    }

    /// The owner approved this exact claim against the freshly authenticated Active head.
    public func beginInitiatingReplacementHold(for binding: PracticeSyncBinding, claim: PracticeSyncRestoreChange) throws {
        try db.write { try PracticeInitiatingReplacementHoldRecords.begin(for: binding, claim: claim, in: $0) }
    }

    /// Call and commit before submitting the conditional claim to the transport.
    /// A lost send result may represent a committed claim, so only an abort or adoption can release it afterward.
    public func authorizeInitiatingReplacementClaim(for binding: PracticeSyncBinding, claim: PracticeSyncRestoreChange) throws {
        try db.write { try PracticeInitiatingReplacementHoldRecords.authorizeClaim(for: binding, claim: claim, in: $0) }
    }

    public func releaseInitiatingReplacementHold(for binding: PracticeSyncBinding, claim: PracticeSyncRestoreChange,
                                                 authenticatedHead: PracticeSyncHeadRevision) throws {
        try db.write {
            try PracticeInitiatingReplacementHoldRecords.release(for: binding, claim: claim, authenticatedHead: authenticatedHead, in: $0)
        }
    }
}
