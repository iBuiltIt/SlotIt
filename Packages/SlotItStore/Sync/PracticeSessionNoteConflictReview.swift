import Foundation
import GRDB
import SlotItDomain

public struct SessionNoteConflictReviewState: Equatable, Sendable {
    public enum Unavailability: Equatable, Sendable {
        case missingBooking
        case missingPredecessors(Set<UUID>)
        case quarantined
        case unsupportedHistory
    }

    public enum Status: Equatable, Sendable {
        case noConflict
        /// A choice whose text is nil explicitly clears the note.
        case choices([SessionNote])
        case unavailable(Unavailability)
    }

    public let visitID: UUID
    public let visibleNote: SessionNote?
    public let status: Status
}

extension PracticeStore {
    public func reviewSessionNoteConflict(for visitID: UUID, binding: PracticeSyncBinding) throws -> SessionNoteConflictReviewState {
        try db.read { db in
            try PracticeBookingSync.requireBinding(binding, in: db)
            return try PracticeSessionNoteConflictReader(visitID: visitID, binding: binding).read(in: db)
        }
    }
}

struct PracticeSessionNoteConflictReader {
    struct Sources {
        var staged: [UUID: PracticeSessionNoteSyncWire] = [:]
        var payloads: [UUID: String] = [:]
    }

    private struct Revision {
        let note: SessionNote
        let predecessor: UUID?
        let parents: Set<UUID>
    }

    private struct ReceiptSubject: Decodable {
        let visitID: UUID
    }

    let visitID: UUID
    let binding: PracticeSyncBinding

    func read(in db: Database) throws -> SessionNoteConflictReviewState {
        var sources = Sources()
        return try read(in: db, sources: &sources)
    }

    func read(in db: Database, sources: inout Sources) throws -> SessionNoteConflictReviewState {
        let bookings = try UUID.fetchAll(db, sql: "SELECT id FROM appointment_op WHERE appointment_id = ? AND kind = 'create'",
                                         arguments: [visitID])
        guard !bookings.isEmpty else { return result(.unavailable(.missingBooking)) }
        guard try bookings.contains(where: { try !PracticeBookingSync.isQuarantined($0, in: db) })
        else { return result(.unavailable(.quarantined)) }

        let visible: SessionNote?
        do { visible = try SessionNoteRecords.current(for: visitID, in: db)[visitID] }
        catch SessionNoteError.changed { return result(.unavailable(.unsupportedHistory)) }
        return try result(compare(in: db, sources: &sources), visible: visible)
    }

    private func result(_ status: SessionNoteConflictReviewState.Status, visible: SessionNote? = nil) -> SessionNoteConflictReviewState {
        SessionNoteConflictReviewState(visitID: visitID, visibleNote: visible, status: status)
    }

    private func compare(in db: Database, sources: inout Sources) throws -> SessionNoteConflictReviewState.Status {
        let materialized = try Row.fetchAll(db, sql: "SELECT id, predecessor_id, body FROM session_note_op WHERE visit_id = ?",
                                           arguments: [visitID])
        let resolutions = try PracticeSessionNoteResolutionRecords.parents(for: visitID, in: db)
        var revisions: [UUID: Revision] = [:]
        for row in materialized {
            let id: UUID = try row.decode(forColumn: "id")
            let predecessor: UUID? = try row.decode(forColumn: "predecessor_id")
            let text: String? = try row.decode(forColumn: "body")
            guard text.map({ SessionNote.content($0) != nil }) ?? (predecessor != nil)
            else { return .unavailable(.unsupportedHistory) }
            let parents = resolutions[id] ?? Set([predecessor].compactMap { $0 })
            revisions[id] = Revision(note: SessionNote(revisionID: id, text: text), predecessor: predecessor, parents: parents)
        }

        let receipts = try noteReceipts(in: db)
        // A conflicting record ID is ambiguous even when one version happens
        // to match the materialized note body.
        let hasQuarantinedReceipt = receipts.contains(where: { $0["quarantined"] as Bool })
        var receivedIDs: Set<UUID> = []
        for row in receipts {
            let id: UUID = try row.decode(forColumn: "op_id")
            let data: Data = try row.decode(forColumn: "envelope")
            guard let entry = try? JSONDecoder().decode(PracticeSyncStoredOperation.self, from: data), entry.operation.id == id
            else { return .unavailable(.unsupportedHistory) }
            let quarantined: Bool = try row.decode(forColumn: "quarantined")
            try PracticeBookingSync.requireAddress(entry, for: binding, allowBaseline: quarantined)
            if hasQuarantinedReceipt { continue }
            guard receivedIDs.insert(id).inserted else { return .unavailable(.quarantined) }
            if resolutions[id] != nil {
                guard try PracticeSessionNoteResolutionRecords.storedEntry(for: id, binding: binding, in: db) == entry
                else { return .unavailable(.unsupportedHistory) }
                continue
            }
            guard let wire = try? PracticeSessionNoteSyncWire.decode(entry), wire.visitID == visitID
            else { return .unavailable(.unsupportedHistory) }
            if let proof = try PracticeSessionNoteResolutionRecords.evidence(for: id, in: db),
               !proof.utf8.elementsEqual(entry.operation.payloadJSON.utf8) { return .unavailable(.unsupportedHistory) }
            sources.payloads[id] = entry.operation.payloadJSON
            if let native = revisions[id] {
                guard native.predecessor == wire.predecessorID, native.note.text.map({ Data($0.utf8) }) == wire.body.map({ Data($0.utf8) })
                else { return .unavailable(.unsupportedHistory) }
            } else {
                sources.staged[id] = wire
                revisions[id] = Revision(note: SessionNote(revisionID: id, text: wire.body), predecessor: wire.predecessorID,
                                         parents: Set([wire.predecessorID].compactMap { $0 }))
            }
        }
        if hasQuarantinedReceipt { return .unavailable(.quarantined) }

        let parents = Set(revisions.values.flatMap(\.parents))
        let known = Set(revisions.keys).union(parents)
        if try PracticeBookingSyncEngineState.readReplayBlock(for: binding, in: db).contains(where: { entry in
            known.contains(entry.operation.id) || concernsVisit(entry.operation)
        }) { return .unavailable(.unsupportedHistory) }

        let missing = parents.subtracting(revisions.keys)
        for predecessor in missing {
            if try PracticeBookingSync.isQuarantined(predecessor, in: db) { return .unavailable(.quarantined) }
            // A known operation omitted by the scoped query belongs to a
            // different visit or stream, or its payload cannot be read here.
            if try PracticeSessionNoteSyncWire.stored(predecessor, in: db) != nil ||
                !PracticeBookingSync.variants(for: predecessor, in: db).isEmpty { return .unavailable(.unsupportedHistory) }
        }
        guard (try? PracticeSessionNoteResolutionRecords.order(revisions.mapValues(\.parents))) != nil
        else { return .unavailable(.unsupportedHistory) }
        guard missing.isEmpty else { return .unavailable(.missingPredecessors(missing)) }
        let heads = revisions.values.map(\.note).filter { !parents.contains($0.revisionID) }
            .sorted { $0.revisionID.uuidString < $1.revisionID.uuidString }
        return heads.count > 1 ? .choices(heads) : .noConflict
    }

    private func noteReceipts(in db: Database) throws -> [Row] {
        try Row.fetchAll(db, sql: """
            WITH receipts AS (
                SELECT op_id, envelope, quarantined,
                    CASE WHEN json_valid(CAST(envelope AS TEXT))
                        THEN json_extract(CAST(envelope AS TEXT), '$.operation.recordType') END AS type,
                    CASE WHEN json_valid(CAST(envelope AS TEXT))
                        THEN json_extract(CAST(envelope AS TEXT), '$.operation.payloadJSON') END AS payload
                FROM practice_sync_received
            )
            SELECT op_id, envelope, quarantined FROM receipts
            WHERE op_id IN (SELECT id FROM session_note_op WHERE visit_id = ?)
               OR ((type LIKE 'session-note-revision-%' OR type LIKE 'session-note-resolution-%') AND CASE WHEN json_valid(payload)
                   THEN lower(json_extract(payload, '$.visitID')) = ? ELSE 0 END)
            """, arguments: [visitID, visitID.uuidString.lowercased()])
    }

    private func concernsVisit(_ operation: PracticeSyncOperation) -> Bool {
        guard operation.recordType.hasPrefix("session-note-revision-") || operation.recordType.hasPrefix("session-note-resolution-"),
              let payload = try? JSONDecoder().decode(ReceiptSubject.self, from: Data(operation.payloadJSON.utf8))
        else { return false }
        return payload.visitID == visitID
    }
}
