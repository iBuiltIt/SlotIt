import Foundation
import GRDB
import SlotItDomain

enum PracticeSessionNoteSyncInbox {
    private struct Candidate {
        let id: UUID
        let revision: PracticeSessionNoteReplayRevision
        let payload: String
    }

    private struct StagedHistory {
        var revisions: [UUID: PracticeSessionNoteReplayRevision] = [:]
        var heads: [UUID: UUID] = [:]
        var waiting: [UUID: [Candidate]] = [:]
        var quarantined: Set<UUID> = []

        func ordinaryConflicts(in candidates: [Candidate], visit: UUID) -> Bool {
            let staged = Set(candidates.map(\.id))
            let ready = candidates.filter { candidate in
                candidate.revision.predecessorID.map { revisions[$0] != nil && !staged.contains($0) } ?? true
            }
            return ready.count > 1 || ready.contains { $0.revision.predecessorID != heads[visit] }
        }

        func conflicts() -> Set<UUID> {
            var visits = quarantined
            for (visit, candidates) in waiting {
                if candidates.contains(where: { $0.revision.isResolution }) || ordinaryConflicts(in: candidates, visit: visit) {
                    visits.insert(visit)
                }
            }
            return visits
        }
    }

    static func conflictedVisits(for binding: PracticeSyncBinding, in db: Database) throws -> Set<UUID> {
        try history(for: binding, in: db).conflicts()
    }

    static func remember(_ entries: [PracticeSyncStoredOperation], for binding: PracticeSyncBinding, in db: Database) throws {
        for entry in entries {
            try PracticeBookingSync.requireAddress(entry, for: binding)
            _ = try PracticeSessionNoteReplayRevision.decode(entry)
            let id = entry.operation.id
            guard id != binding.practiceID else { throw PracticeSyncError.operationIdentityCollision }
            let variants = try PracticeBookingSync.variants(for: id, in: db)
            if variants.contains(entry) { continue }
            if let rival = variants.first {
                try PracticeBookingSync.quarantine(rival, and: entry, for: binding, in: db)
            } else if let existing = try materializedEntry(for: id, binding: binding, in: db), existing != entry {
                // Installed history supplies the exact published payload when
                // preserved, independently of this generation's receipt.
                try PracticeBookingSync.quarantine(entry, and: existing, for: binding, in: db)
            } else {
                try PracticeBookingSync.remember(entry, asQuarantined: false, in: db)
            }
        }
    }

    static func materializedRecordType(for id: UUID, in db: Database) throws -> String? {
        try String.fetchOne(db, sql: """
            SELECT CASE WHEN EXISTS(SELECT 1 FROM session_note_resolution_parent WHERE revision_id = note.id)
                THEN ? ELSE ? END FROM session_note_op note WHERE note.id = ?
            """, arguments: [PracticeSessionNoteResolutionRecords.recordType, PracticeSessionNoteSyncWire.recordType, id])
    }

    static func reservePortableEvidence(for id: UUID, recordType: String, binding: PracticeSyncBinding, in db: Database) throws -> Bool {
        guard try PracticeSessionNoteResolutionRecords.evidence(for: id, in: db) != nil,
              let original = try materializedEntry(for: id, binding: binding, in: db), original.operation.recordType == recordType
        else { return false }
        try PracticeBookingSync.remember(original, asQuarantined: false, in: db)
        return true
    }

    private static func materializedEntry(for id: UUID, binding: PracticeSyncBinding,
                                          in db: Database) throws -> PracticeSyncStoredOperation? {
        let projected = try PracticeSessionNoteResolutionRecords.storedEntry(for: id, binding: binding, in: db) ??
            PracticeSessionNoteSyncWire.stored(id, in: db)?.entry(id: id, binding: binding)
        guard let projected else {
            guard try !PracticeStore.containsBaselineOperationID(id, in: db) else { throw PracticeSyncError.operationIdentityCollision }
            return nil
        }
        guard let payload = try PracticeSessionNoteResolutionRecords.evidence(for: id, in: db) else { return projected }
        let retained = PracticeSyncStoredOperation(operation: PracticeSyncOperation(id: id, recordType: projected.operation.recordType,
            payloadJSON: payload), address: projected.address, isBaseline: false)
        guard try PracticeSessionNoteReplayRevision.decode(projected).matches(PracticeSessionNoteReplayRevision.decode(retained))
        else { throw PracticeSyncImportError.unsupportedPayload }
        return retained
    }

    static func applyReady(for binding: PracticeSyncBinding, in db: Database) throws {
        let state = try history(for: binding, in: db)
        let missing = try PracticeSessionNoteReplayRevision.missingParents(in: state.revisions)
        for id in missing {
            if try PracticeBookingSync.isQuarantined(id, in: db) { continue }
            guard try !PracticeStore.containsBaselineOperationID(id, in: db),
                  try PracticeBookingSync.variants(for: id, in: db).isEmpty
            else { throw PracticeSyncImportError.unsupportedPayload }
        }

        for (visit, candidates) in state.waiting where !state.quarantined.contains(visit) {
            guard try PracticeBookingSync.hasReadyBooking(for: visit, in: db) else { continue }
            try apply(candidates, after: state.heads[visit], in: state.revisions, binding: binding, in: db)
            try mergeEqualHeads(for: visit, binding: binding, in: db)
        }
    }

    private static func mergeEqualHeads(for visit: UUID, binding: PracticeSyncBinding, in db: Database) throws {
        let review = try PracticeSessionNoteConflictReader(visitID: visit, binding: binding).read(in: db)
        guard case .choices(let choices) = review.status, let first = choices.first,
              choices.allSatisfy({ $0.text == first.text }) else { return }
        let heads = choices.map(\.revisionID)
        let identity = ScheduleIdentity.version5(namespace: visit, name: "equal-note-heads:" + heads.map(\.uuidString).joined(separator: ":"))
        _ = try PracticeStore.resolveSessionNoteConflict(for: visit, keeping: first.revisionID, expectedHeads: Set(heads),
                                                         binding: binding, id: identity, in: db)
    }

    private static func apply(_ candidates: [Candidate], after head: UUID?,
                              in history: [UUID: PracticeSessionNoteReplayRevision], binding: PracticeSyncBinding,
                              in db: Database) throws {
        var waiting = Dictionary(uniqueKeysWithValues: candidates.map { ($0.id, $0) })
        let order = try PracticeSessionNoteResolutionRecords.order(waiting.mapValues(\.revision.parents))
        let settledAncestors = Dictionary(uniqueKeysWithValues: candidates.filter(\.revision.isResolution).map {
            ($0.id, PracticeSessionNoteReplayRevision.ancestors(of: $0.id, in: history))
        })
        var visible = head
        while !waiting.isEmpty {
            if let settlement = order.first(where: { id in
                guard waiting[id] != nil, let parents = settledAncestors[id], parents.isSubset(of: history.keys),
                      visible.map(parents.contains) != false else { return false }
                for other in waiting.keys where other != id && !parents.contains(other) {
                    if !PracticeSessionNoteReplayRevision.ancestors(of: other, in: history).contains(id) { return false }
                }
                return true
            }), let parents = settledAncestors[settlement] {
                for id in parents where waiting[id] == nil {
                    guard let receipt = try PracticeBookingSync.variants(for: id, in: db).first else { continue }
                    try PracticeBookingSync.requireAddress(receipt, for: binding)
                    guard let projected = history[id], try projected.matches(PracticeSessionNoteReplayRevision.decode(receipt))
                    else { throw PracticeSyncImportError.unsupportedPayload }
                    try PracticeSessionNoteReplayRevision.retainPayload(receipt.operation.payloadJSON, for: id, in: db)
                }
                for id in order where id == settlement || parents.contains(id) {
                    guard let branch = waiting.removeValue(forKey: id) else { continue }
                    try branch.revision.insert(id: id, payload: branch.payload, in: db)
                }
                visible = settlement
                continue
            }

            // An ordinary revision can still extend the current projection
            // when it is the sole ready revision on that causal prefix.
            let ready = waiting.values.filter { branch in
                branch.revision.predecessorID.map { history[$0] != nil && waiting[$0] == nil } ?? true
            }
            guard ready.count == 1, let next = ready.first, !next.revision.isResolution,
                  next.revision.predecessorID == visible,
                  settledAncestors.allSatisfy({ waiting[$0.key] == nil || $0.value.contains(next.id) })
            else { break }
            try next.revision.insert(id: next.id, payload: nil, in: db)
            visible = next.id
            waiting.removeValue(forKey: next.id)
        }
    }

    private static func history(for binding: PracticeSyncBinding, in db: Database) throws -> StagedHistory {
        let rows = try Row.fetchAll(db, sql: """
            SELECT envelope, quarantined FROM practice_sync_received received
            WHERE json_extract(CAST(envelope AS TEXT), '$.operation.recordType') IN (?, ?)
              AND (quarantined OR NOT EXISTS(SELECT 1 FROM session_note_op note WHERE note.id = received.op_id))
            """, arguments: StatementArguments(PracticeSessionNoteReplayRevision.recordTypes))
        var history = StagedHistory()
        history.quarantined = try Set(UUID.fetchAll(db, sql: """
            SELECT DISTINCT note.visit_id FROM session_note_op note
            JOIN practice_sync_received received ON received.op_id = note.id WHERE received.quarantined
            """))
        for row in rows {
            let bytes: Data = try row.decode(forColumn: "envelope")
            let entry = try JSONDecoder().decode(PracticeSyncStoredOperation.self, from: bytes)
            let quarantined: Bool = try row.decode(forColumn: "quarantined")
            try PracticeBookingSync.requireAddress(entry, for: binding, allowBaseline: quarantined)
            if quarantined {
                if let revision = try? PracticeSessionNoteReplayRevision.decode(entry) { history.quarantined.insert(revision.visitID) }
            } else {
                let revision = try PracticeSessionNoteReplayRevision.decode(entry)
                history.waiting[revision.visitID, default: []].append(Candidate(id: entry.operation.id, revision: revision,
                                                                             payload: entry.operation.payloadJSON))
            }
        }
        for visit in history.waiting.keys {
            let materialized = try PracticeSessionNoteReplayRevision.materialized(for: visit, in: db)
            let consumed = Set(materialized.values.flatMap(\.parents))
            for (id, revision) in materialized {
                history.revisions[id] = revision
                if !consumed.contains(id), history.heads.updateValue(id, forKey: visit) != nil {
                    throw SessionNoteError.changed
                }
            }
        }
        for candidate in history.waiting.values.joined() {
            guard history.revisions.updateValue(candidate.revision, forKey: candidate.id) == nil
            else { throw PracticeSyncError.operationIdentityCollision }
        }
        return history
    }
}

extension PracticeStore {
    public func applyReceivedSessionNoteSyncOperations(_ operations: [PracticeSyncStoredOperation],
                                                        for binding: PracticeSyncBinding) throws {
        try db.write { db in
            try PracticeBookingSync.requireActiveBinding(binding, in: db)
            try PracticeSessionNoteSyncInbox.remember(operations, for: binding, in: db)
            try PracticeSessionNoteSyncInbox.applyReady(for: binding, in: db)
        }
    }

    public func sessionNoteSyncConflictVisitIDs(for binding: PracticeSyncBinding) throws -> Set<UUID> {
        try db.read { db in
            try PracticeBookingSync.requireBinding(binding, in: db)
            return try PracticeSessionNoteSyncInbox.conflictedVisits(for: binding, in: db)
        }
    }

    public func quarantineSessionNoteSyncCollision(local: PracticeSyncStoredOperation, remote: PracticeSyncStoredOperation,
                                                   for binding: PracticeSyncBinding) throws {
        try db.write { db in
            try PracticeBookingSync.requireActiveBinding(binding, in: db)
            guard PracticeSessionNoteReplayRevision.recordTypes.contains(local.operation.recordType), local.address == remote.address,
                  try PracticeBookingSync.variants(for: local.operation.id, in: db).contains(local)
            else { throw PracticeSyncError.headChanged }
            try PracticeBookingSync.quarantine(local, and: remote, for: binding, in: db)
        }
    }
}
