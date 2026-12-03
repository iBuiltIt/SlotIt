import Foundation
import GRDB

public struct PracticeReplacementPreparation {
    public let binding: PracticeSyncBinding
    public let baseline: PracticeSyncBaseline
    public let summary: PracticeBackupSummary
}

extension PracticeStore {
    /// Verify the selected portable backup and prepare the exact baseline to
    /// review for Replace. The caller manages any security-scoped file access.
    public func preparePracticeReplacement(from url: URL, replacing binding: PracticeSyncBinding)
        throws -> PracticeReplacementPreparation {
        try preparePracticeReplacement(replacing: binding) { try $0.previewRestore(from: url) }
    }

    func preparePracticeReplacement(replacing binding: PracticeSyncBinding,
                                    readPreview: (PracticeStore) throws -> PracticeRestorePreview)
        throws -> PracticeReplacementPreparation {
        try requireReplacementBinding(binding)

        let temporary = try PracticeStore(inMemoryWith: .gmt, now: now)
        let preview = try readPreview(temporary)
        try temporary.restoreBackup(preview)
        let baseline = try temporary.db.read { db in
            try Self.requireReplacementPractice(binding.practiceID, in: db)
            return try Self.captureInitialSyncSource(in: db).baseline
        }

        try requireReplacementBinding(binding)
        return PracticeReplacementPreparation(binding: binding, baseline: baseline, summary: preview.summary)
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
