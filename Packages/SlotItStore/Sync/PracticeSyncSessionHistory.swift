import Foundation
import GRDB
import SlotItDomain

enum PracticeSyncSessionHistory {
    static func validate(in db: Database, zone: TimeZone) throws {
        let notes = try Row.fetchAll(db, sql: "SELECT id, visit_id, predecessor_id FROM session_note_op")
        let attention = try Row.fetchAll(db, sql: "SELECT * FROM session_attention_op")
        guard !notes.isEmpty || !attention.isEmpty else { return }

        let visits = try Set(UUID.fetchAll(db, sql: "SELECT DISTINCT appointment_id FROM appointment_op"))
        let noteHistory: [Revision<UUID>] = try notes.map { row in
            let visit: UUID = try row.decode(forColumn: "visit_id")
            guard visits.contains(visit) else { throw PracticeSyncImportError.unsupportedPayload }
            return try Revision(id: row.decode(forColumn: "id"), key: visit,
                                predecessor: row.decode(forColumn: "predecessor_id"))
        }
        try validateChains(noteHistory)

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
