import Foundation
import GRDB

public struct PracticeReplacementPreparation: Sendable {
    public let binding: PracticeSyncBinding
    public let baseline: PracticeSyncBaseline
    public let summary: PracticeBackupSummary
    public let isStartOver: Bool
}

extension PracticeStore {
    /// Verify the selected portable backup and prepare the exact baseline to
    /// review for Replace. The caller manages any security-scoped file access.
    public func preparePracticeReplacement(from url: URL, replacing binding: PracticeSyncBinding)
        throws -> PracticeReplacementPreparation {
        try preparePracticeReplacement(replacing: binding) { try $0.previewRestore(from: url) }
    }

    /// Read a backup on a fresh device, before it opens the shared practice.
    public static func previewPracticeReplacement(from url: URL, replacing binding: PracticeSyncBinding)
        throws -> PracticeReplacementPreparation {
        try replacementFromBackup(replacing: binding, now: Date.init) { try $0.previewRestore(from: url) }
    }

    public func prepareEmptyPracticeReplacement(replacing binding: PracticeSyncBinding) throws -> PracticeReplacementPreparation {
        try requireReplacementBinding(binding)
        let empty = try PracticeStore(inMemoryWith: timeZone, now: now)
        let baseline = try empty.db.write { db in
            try db.execute(sql: "UPDATE backup_state SET practice_id = ? WHERE id = 1", arguments: [binding.practiceID])
            return try Self.captureInitialSyncSource(in: db).baseline
        }
        try requireReplacementBinding(binding)
        let summary = PracticeBackupSummary(date: now(), clients: 0, bookings: 0, pending: 0,
                                             payments: [:], remainingSessions: 0, linkedFiles: [])
        return PracticeReplacementPreparation(binding: binding, baseline: baseline, summary: summary, isStartOver: true)
    }

    func preparePracticeReplacement(replacing binding: PracticeSyncBinding,
                                    readPreview: (PracticeStore) throws -> PracticeRestorePreview)
        throws -> PracticeReplacementPreparation {
        try requireReplacementBinding(binding)

        let preparation = try Self.replacementFromBackup(replacing: binding, now: now, readPreview: readPreview)
        try requireReplacementBinding(binding)
        return preparation
    }

    private static func replacementFromBackup(replacing binding: PracticeSyncBinding, now: @escaping () -> Date,
                                              readPreview: (PracticeStore) throws -> PracticeRestorePreview)
        throws -> PracticeReplacementPreparation {
        let temporary = try PracticeStore(inMemoryWith: .gmt, now: now)
        let preview = try readPreview(temporary)
        try temporary.restoreBackup(preview)
        let baseline = try temporary.db.read { db in
            try Self.requireReplacementPractice(binding.practiceID, in: db)
            return try Self.captureInitialSyncSource(in: db).baseline
        }

        return PracticeReplacementPreparation(binding: binding, baseline: baseline, summary: preview.summary, isStartOver: false)
    }

    private func requireReplacementBinding(_ binding: PracticeSyncBinding) throws {
        try db.read { db in
            guard let accepted = try PracticeSyncLocalStore.acceptedBinding(for: binding.account, in: db)
            else { throw PracticeSyncError.headChanged }
            guard accepted.practiceID == binding.practiceID else { throw PracticeSyncError.wrongPractice }
            guard accepted == binding else { throw PracticeSyncError.headChanged }
            try Self.requireReplacementPractice(binding.practiceID, in: db)
        }
    }

    private static func requireReplacementPractice(_ expected: UUID, in db: Database) throws {
        guard try UUID.fetchOne(db, sql: "SELECT practice_id FROM backup_state WHERE id = 1") == expected
        else { throw PracticeSyncError.wrongPractice }
    }
}
