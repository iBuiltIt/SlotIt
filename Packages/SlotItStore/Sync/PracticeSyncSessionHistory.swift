import Foundation
import GRDB
import SlotItDomain

enum PracticeSyncSessionHistory {
    static func validate(in db: Database, zone: TimeZone) throws {
        try validateNotes(in: db)
        let attention = try Row.fetchAll(db, sql: "SELECT * FROM session_attention_op")
        guard !attention.isEmpty else { return }

        let visits = try Set(UUID.fetchAll(db, sql: "SELECT DISTINCT appointment_id FROM appointment_op"))

        let clients = try Set(UUID.fetchAll(db, sql: "SELECT client_id FROM client_revision"))
        let attentionHistory: [Revision<SessionAttention.Key>] = try attention.map { row in
            let visit: UUID = try row.decode(forColumn: "visit_id")
            let subject: String = try row.decode(forColumn: "subject")
            guard let issue = try SessionAttention.Kind(rawValue: row.decode(forColumn: "issue")) else {
                throw PracticeSyncImportError.unsupportedPayload
            }
            // Some issue keys address a deterministic standing proposal before
            // there is any appointment row. Keep their full context verbatim.
            switch issue {
            case .bookingConflict, .needsAttendance, .needsPayment, .overage:
                guard visits.contains(visit) else { throw PracticeSyncImportError.unsupportedPayload }
            case .needsNewTime, .blackout, .attendanceReview:
                break
            }
            if issue.isPersonSpecific {
                guard let id = UUID(uuidString: subject), clients.contains(id) else {
                    throw PracticeSyncImportError.unsupportedPayload
                }
            } else if !subject.isEmpty {
                throw PracticeSyncImportError.unsupportedPayload
            }
            if let day: String = try row.decode(forColumn: "wake_date") {
                _ = try AppointmentTime(civilDate: day, minuteOfDay: 720, zone: zone, duration: 1)
            }
            let key = try SessionAttention.Key(visitID: visit, kind: issue, subject: subject,
                                               context: row.decode(forColumn: "context"))
            return try Revision(id: row.decode(forColumn: "id"), key: key,
                                predecessor: row.decode(forColumn: "predecessor_id"))
        }
        try validateChains(attentionHistory)
    }

    static func validateNotes(in db: Database) throws {
        let rows = try Row.fetchAll(db, sql: "SELECT id, visit_id, predecessor_id, body FROM session_note_op")
        guard !rows.isEmpty else { return }

        let bookedIDs = try Set(UUID.fetchAll(db, sql: "SELECT DISTINCT appointment_id FROM appointment_op WHERE kind = 'create'"))
        let resolutions = try PracticeSessionNoteResolutionRecords.parents(in: db)
        var owners: [UUID: UUID] = [:]
        var bodies: [UUID: Data] = [:]
        var parentsByID: [UUID: Set<UUID>] = [:]
        var selectedByID: [UUID: UUID] = [:]
        for row in rows {
            let id: UUID = try row.decode(forColumn: "id")
            let visit: UUID = try row.decode(forColumn: "visit_id")
            let predecessor: UUID? = try row.decode(forColumn: "predecessor_id")
            let body: String? = try row.decode(forColumn: "body")
            guard bookedIDs.contains(visit), body.map({ SessionNote.content($0) != nil }) ?? (predecessor != nil)
            else { throw PracticeSyncImportError.unsupportedPayload }
            let parents = resolutions[id] ?? Set([predecessor].compactMap { $0 })
            if resolutions[id] != nil {
                guard let predecessor, parents.count > 1, parents.contains(predecessor)
                else { throw PracticeSyncImportError.unsupportedPayload }
                selectedByID[id] = predecessor
            }
            owners[id] = visit
            bodies[id] = body.map { Data($0.utf8) }
            parentsByID[id] = parents
        }
        var consumed: Set<UUID> = []
        for (id, parents) in parentsByID {
            guard parents.allSatisfy({ owners[$0] == owners[id] }) else { throw PracticeSyncImportError.unsupportedPayload }
            consumed.formUnion(parents)
        }
        _ = try PracticeSessionNoteResolutionRecords.order(parentsByID)
        for (id, selected) in selectedByID {
            guard bodies[id] == bodies[selected], let parents = parentsByID[id] else {
                throw PracticeSyncImportError.unsupportedPayload
            }
            var visited: Set<UUID> = []
            var pending = parents.flatMap { parentsByID[$0, default: []] }
            while let ancestor = pending.popLast() {
                guard !parents.contains(ancestor) else { throw PracticeSyncImportError.unsupportedPayload }
                if visited.insert(ancestor).inserted { pending.append(contentsOf: parentsByID[ancestor, default: []]) }
            }
        }
        let evidence = try Row.fetchAll(db, sql: "SELECT revision_id, payload_json FROM session_note_resolution_evidence")
        for row in evidence {
            let id: UUID = try row.decode(forColumn: "revision_id")
            let payload: String = try row.decode(forColumn: "payload_json")
            let note = try PracticeSessionNoteSyncWire.decodePayload(payload, id: id)
            guard resolutions[id] == nil, note.visitID == owners[id], note.body.map({ Data($0.utf8) }) == bodies[id],
                  parentsByID[id] == Set([note.predecessorID].compactMap({ $0 }))
            else { throw PracticeSyncImportError.unsupportedPayload }
        }
        let headVisits = owners.compactMap { id, visit in consumed.contains(id) ? nil : visit }
        guard Set(headVisits).count == headVisits.count else { throw PracticeSyncImportError.unsupportedPayload }
    }

    private struct Revision<Key: Hashable> {
        let id: UUID
        let key: Key
        let predecessor: UUID?
    }

    private static func validateChains<Key>(_ revisions: [Revision<Key>]) throws {
        let keys = Dictionary(uniqueKeysWithValues: revisions.map { ($0.id, $0.key) })
        var roots: [Key: UUID] = [:]
        var successor: [UUID: UUID] = [:]
        for revision in revisions {
            if let predecessor = revision.predecessor {
                guard keys[predecessor] == revision.key, successor.updateValue(revision.id, forKey: predecessor) == nil
                else { throw PracticeSyncImportError.unsupportedPayload }
            } else if roots.updateValue(revision.id, forKey: revision.key) != nil {
                throw PracticeSyncImportError.unsupportedPayload
            }
        }
        var reachable = 0
        for root in roots.values {
            var current: UUID? = root
            while let id = current {
                reachable += 1
                current = successor[id]
            }
        }
        guard reachable == revisions.count else { throw PracticeSyncImportError.unsupportedPayload }
    }
}
