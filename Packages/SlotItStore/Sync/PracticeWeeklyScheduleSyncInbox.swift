import Foundation
import GRDB
import SlotItDomain

enum PracticeWeeklyScheduleSyncInbox {
    private struct StagedRevision {
        let operation: PracticeSyncOperation
        let revision: PracticeWeeklyScheduleSyncRevision
    }

    static func apply(_ entries: [PracticeSyncStoredOperation], for binding: PracticeSyncBinding, in db: Database) throws {
        try remember(entries, for: binding, in: db)
        try applyReady(for: binding, in: db)
    }

    static func remember(_ entries: [PracticeSyncStoredOperation], for binding: PracticeSyncBinding, in db: Database) throws {
        guard !entries.isEmpty else { return }
        let history = try PracticeWeeklyScheduleSyncHistory(in: db)
        for entry in entries {
            try PracticeBookingSync.requireAddress(entry, for: binding)
            let revision = try PracticeWeeklyScheduleSyncRevision.decode(entry)
            let id = revision.id
            let variants = try PracticeBookingSync.variants(for: id, in: db)
            if variants.contains(entry) { continue }
            if let rival = variants.first {
                try PracticeBookingSync.quarantine(rival, and: entry, for: binding, in: db)
                continue
            }

            if let stored = history.revisions[id] {
                let exact = try history.exactWire[id] ?? stored.entry(binding: binding).operation
                if exact != entry.operation {
                    let installed = PracticeSyncStoredOperation(operation: exact, address: entry.address, isBaseline: false)
                    try PracticeBookingSync.quarantine(installed, and: entry, for: binding, in: db)
                    continue
                }
            } else if history.exceptions.contains(id) {
                throw PracticeSyncError.operationIdentityCollision
            }
            try PracticeBookingSync.remember(entry, asQuarantined: false, in: db)
        }
    }

    static func applyReady(for binding: PracticeSyncBinding, in db: Database) throws {
        let staged = try journaled(for: binding, quarantined: false, in: db)
        guard !staged.isEmpty else { return }
        var history = try PracticeWeeklyScheduleSyncHistory(in: db)
        try validateAncestry(staged, against: history)
        let quarantined = try Set(journaled(for: binding, quarantined: true, in: db).map(\.revision.id))
        var waiting = staged
        while !waiting.isEmpty {
            var blocked: [StagedRevision] = []
            for item in waiting {
                let revision = item.revision
                guard revision.predecessors.allSatisfy({ history.revisions[$0] != nil && !quarantined.contains($0) }),
                      try isSubjectReady(revision.subject, forSend: false, in: db) else {
                    blocked.append(item)
                    continue
                }
                try revision.insert(keeping: item.operation.payloadJSON, in: db)
                try history.add(revision, exact: item.operation)
            }
            guard blocked.count < waiting.count else { return }
            waiting = blocked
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

    private static func journaled(for binding: PracticeSyncBinding, quarantined: Bool, in db: Database) throws -> [StagedRevision] {
        let rows = try Row.fetchAll(db, sql: """
            SELECT op_id, envelope FROM practice_sync_received received
            WHERE json_extract(CAST(envelope AS TEXT), '$.operation.recordType') IN (?, ?)
              AND quarantined = ? AND (? OR (
                  NOT EXISTS(SELECT 1 FROM client_schedule_op WHERE id = received.op_id)
                  AND NOT EXISTS(SELECT 1 FROM practice_hours_op WHERE id = received.op_id)
              ))
            ORDER BY op_id
            """, arguments: [PracticeWeeklyScheduleSyncRevision.availabilityType, PracticeWeeklyScheduleSyncRevision.hoursType,
                             quarantined, quarantined])
        return try rows.map { row in
            let id: UUID = try row.decode(forColumn: "op_id")
            let bytes: Data = try row.decode(forColumn: "envelope")
            let entry = try JSONDecoder().decode(PracticeSyncStoredOperation.self, from: bytes)
            try PracticeBookingSync.requireAddress(entry, for: binding, allowBaseline: quarantined)
            guard entry.operation.id == id else { throw PracticeSyncImportError.unsupportedPayload }
            return try StagedRevision(operation: entry.operation, revision: PracticeWeeklyScheduleSyncRevision.decode(entry))
        }
    }

    private static func validateAncestry(_ staged: [StagedRevision], against history: PracticeWeeklyScheduleSyncHistory) throws {
        var revisions: [UUID: PracticeWeeklyScheduleSyncRevision] = [:]
        for item in staged {
            let revision = item.revision
            guard revisions.updateValue(revision, forKey: revision.id) == nil else { throw PracticeSyncError.operationIdentityCollision }
        }
        for revision in revisions.values {
            for parent in revision.predecessors {
                guard !history.exceptions.contains(parent),
                      (history.revisions[parent] ?? revisions[parent]).map({ $0.subject == revision.subject }) != false else {
                    throw PracticeSyncImportError.unsupportedPayload
                }
            }
        }
        // Remove leaves from the subgraph of staged operations. A nonempty
        // remainder with no removable nodes contains a cycle.
        var remaining = Set(revisions.keys)
        while !remaining.isEmpty {
            let ready = remaining.filter { revisions[$0]?.predecessors.isDisjoint(with: remaining) == true }
            guard !ready.isEmpty else { throw PracticeSyncImportError.unsupportedPayload }
            remaining.subtract(ready)
        }
    }
}

extension PracticeStore {
    public func weeklyScheduleConflicts() throws -> [PracticeWeeklyScheduleConflict] {
        try db.read { db in
            let history = try PracticeWeeklyScheduleSyncHistory(in: db)
            return history.subjects.flatMap { history.conflicts(for: $0) }.sorted {
                String(describing: $0.id) < String(describing: $1.id)
            }
        }
    }

    @discardableResult
    public func resolveWeeklyScheduleConflict(_ conflict: PracticeWeeklyScheduleConflict, keeping revisionID: UUID) throws -> UUID {
        try db.write { db in
            let binding = try PracticeWeeklyScheduleSyncOutbox.acceptedBinding(in: db)
            if let binding { try PracticeBookingSync.requireActiveBinding(binding, in: db) }
            let history = try PracticeWeeklyScheduleSyncHistory(in: db)
            let subject = conflict.id.subject
            guard history.conflicts(for: subject).contains(conflict),
                  let option = conflict.options.first(where: { $0.revisions.contains(revisionID) }) else {
                throw PracticeWeeklyScheduleSyncError.conflictChanged
            }
            let value: PracticeWeeklyScheduleValue
            switch subject {
            case .practiceHours(let weekday):
                value = .hours(weekday: weekday, windows: option.windows)
            case .clientAvailability(let client, let weekday):
                guard let selected = history.revisions[revisionID]?.value,
                    case .availability(_, let selectedAvailability) = selected else {
                    throw PracticeWeeklyScheduleSyncError.conflictChanged
                }
                let available = try history.availability(for: subject)
                let window = conflict.id.field == .availabilityWindow ? selectedAvailability.window
                    : (available?.window ?? selectedAvailability.window)
                let preference = conflict.id.field == .preferredWindow ? selectedAvailability.preference : available?.preference
                value = try .availability(clientID: client, .init(weekday: weekday, window: window, preference: preference))
            }
            let revision = PracticeWeeklyScheduleSyncRevision(id: UUID(), predecessors: conflict.observedRevisions,
                                                              value: value, writing: [conflict.id.field])
            try PracticeWeeklyScheduleSyncOutbox.save(revision, for: binding, in: db)
            return revision.id
        }
    }
}
