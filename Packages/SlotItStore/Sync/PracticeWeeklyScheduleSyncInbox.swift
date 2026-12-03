import Foundation
import GRDB

enum PracticeWeeklyScheduleSyncInbox {
    private struct StagedHistory {
        var waiting: [PracticeWeeklyScheduleSyncSubject: [PracticeWeeklyScheduleSyncRevision]] = [:]
        var quarantined: Set<PracticeWeeklyScheduleSyncSubject> = []

        func conflicts(against history: PracticeWeeklyScheduleSyncHistory) -> Set<PracticeWeeklyScheduleSyncSubject> {
            var result = quarantined
            for (subject, revisions) in waiting {
                let ready = Self.ready(revisions, against: history)
                if ready.count > 1 || ready.contains(where: { $0.predecessorID != history.heads[subject] }) {
                    result.insert(subject)
                }
            }
            return result
        }

        static func ready(_ revisions: [PracticeWeeklyScheduleSyncRevision], against history: PracticeWeeklyScheduleSyncHistory)
            -> [PracticeWeeklyScheduleSyncRevision] {
            revisions.filter { $0.predecessorID.map { history.revisions[$0] != nil } != false }
        }
    }

    static func conflictedSubjects(for binding: PracticeSyncBinding, in db: Database) throws -> Set<PracticeWeeklyScheduleSyncSubject> {
        let staged = try load(for: binding, in: db)
        guard !staged.waiting.isEmpty else { return staged.quarantined }
        return try staged.conflicts(against: PracticeWeeklyScheduleSyncHistory(in: db))
    }

    static func apply(_ entries: [PracticeSyncStoredOperation], for binding: PracticeSyncBinding, in db: Database) throws {
        var history = try PracticeWeeklyScheduleSyncHistory(in: db)
        for entry in entries {
            try PracticeBookingSync.requireAddress(entry, for: binding)
            let revision = try PracticeWeeklyScheduleSyncRevision.decode(entry)
            let id = revision.id
            let variants = try PracticeBookingSync.variants(for: id, in: db)
            if variants.contains(entry) { continue }
            if let rival = variants.first {
                try PracticeBookingSync.quarantine(rival, and: entry, for: binding, in: db)
            } else if let stored = try history.revisions[id]?.entry(binding: binding), stored != entry {
                try PracticeBookingSync.quarantine(stored, and: entry, for: binding, in: db)
            } else {
                guard !history.exceptions.contains(id) else { throw PracticeSyncError.operationIdentityCollision }
                try PracticeBookingSync.remember(entry, asQuarantined: false, in: db)
            }
        }

        let staged = try load(for: binding, in: db)
        try validateAncestry(staged, against: history)
        for (subject, revisions) in staged.waiting where !staged.quarantined.contains(subject) {
            guard try isSubjectReady(subject, forSend: false, in: db) else { continue }
            var waiting = revisions
            while !waiting.isEmpty {
                let ready = StagedHistory.ready(waiting, against: history)
                // Both storage projections use local arrival order. Insert
                // only an unambiguous continuation of the preceding revision.
                guard ready.count == 1, let next = ready.first, next.predecessorID == history.heads[subject] else { break }
                try next.insert(in: db)
                history.add(next)
                waiting.removeAll { $0.id == next.id }
            }
        }
    }

    static func isSubjectReady(_ subject: PracticeWeeklyScheduleSyncSubject, forSend: Bool, in db: Database) throws -> Bool {
        guard case .clientAvailability(let client, _) = subject else { return true }
        return try Bool.fetchOne(db, sql: """
            SELECT EXISTS(
                SELECT 1 FROM client_revision root WHERE root.client_id = ?
                  AND NOT EXISTS(SELECT 1 FROM practice_sync_received WHERE op_id = root.id AND quarantined = 1)
                  AND (NOT ? OR NOT EXISTS(SELECT 1 FROM practice_data_outbox WHERE client_op_id = root.id))
            )
            """, arguments: [client, forSend]) == true
    }

    private static func load(for binding: PracticeSyncBinding, in db: Database) throws -> StagedHistory {
        let rows = try Row.fetchAll(db, sql: """
            SELECT envelope, quarantined FROM practice_sync_received received
            WHERE json_extract(CAST(envelope AS TEXT), '$.operation.recordType') IN (?, ?)
              AND (quarantined = 1 OR (
                  NOT EXISTS(SELECT 1 FROM client_schedule_op WHERE id = received.op_id)
                  AND NOT EXISTS(SELECT 1 FROM practice_hours_op WHERE id = received.op_id)
              ))
            """, arguments: [PracticeWeeklyScheduleSyncRevision.availabilityType, PracticeWeeklyScheduleSyncRevision.hoursType])
        var staged = StagedHistory()
        for row in rows {
            let bytes: Data = try row.decode(forColumn: "envelope")
            let quarantined: Bool = try row.decode(forColumn: "quarantined")
            let entry = try JSONDecoder().decode(PracticeSyncStoredOperation.self, from: bytes)
            try PracticeBookingSync.requireAddress(entry, for: binding, allowBaseline: quarantined)
            if quarantined {
                if let revision = try? PracticeWeeklyScheduleSyncRevision.decode(entry) { staged.quarantined.insert(revision.subject) }
            } else {
                let revision = try PracticeWeeklyScheduleSyncRevision.decode(entry)
                staged.waiting[revision.subject, default: []].append(revision)
            }
        }
        return staged
    }

    private static func validateAncestry(_ staged: StagedHistory, against history: PracticeWeeklyScheduleSyncHistory) throws {
        var pending: [UUID: PracticeWeeklyScheduleSyncRevision] = [:]
        for revision in staged.waiting.values.joined() {
            guard pending.updateValue(revision, forKey: revision.id) == nil else { throw PracticeSyncError.operationIdentityCollision }
        }
        var checked: Set<UUID> = []
        for revision in pending.values {
            var seen: Set<UUID> = []
            var current: PracticeWeeklyScheduleSyncRevision? = revision
            while let node = current, !checked.contains(node.id) {
                guard seen.insert(node.id).inserted else { throw PracticeSyncImportError.unsupportedPayload }
                guard let parent = node.predecessorID else { break }
                guard !history.exceptions.contains(parent) else { throw PracticeSyncImportError.unsupportedPayload }
                let previous = history.revisions[parent] ?? pending[parent]
                guard previous.map({ $0.subject == revision.subject }) != false else { throw PracticeSyncImportError.unsupportedPayload }
                current = pending[parent]
            }
            checked.formUnion(seen)
        }
    }
}

extension PracticeStore {
    public func applyReceivedWeeklyScheduleSyncOperations(_ operations: [PracticeSyncStoredOperation],
                                                           for binding: PracticeSyncBinding) throws {
        try db.write { db in
            try PracticeBookingSync.requireActiveBinding(binding, in: db)
            try PracticeWeeklyScheduleSyncInbox.apply(operations, for: binding, in: db)
        }
    }

    public func weeklyScheduleSyncConflictSubjects(for binding: PracticeSyncBinding) throws -> Set<PracticeWeeklyScheduleSyncSubject> {
        try db.read { db in
            try PracticeBookingSync.requireBinding(binding, in: db)
            return try PracticeWeeklyScheduleSyncInbox.conflictedSubjects(for: binding, in: db)
        }
    }
}
