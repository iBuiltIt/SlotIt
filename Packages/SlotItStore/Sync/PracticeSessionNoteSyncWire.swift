import Foundation
import GRDB
import SlotItDomain

struct PracticeSessionNoteSyncWire: Codable {
    static let recordType = "session-note-revision-v1"

    let visitID: UUID
    let predecessorID: UUID?
    let body: String?

    private enum CodingKeys: String, CodingKey {
        case visitID, predecessorID, body
    }

    init(visitID: UUID, predecessorID: UUID?, body: String?) {
        self.visitID = visitID
        self.predecessorID = predecessorID
        self.body = body
    }

    init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        guard fields.contains(.body) else { throw PracticeSyncImportError.unsupportedPayload }
        visitID = try fields.decode(UUID.self, forKey: .visitID)
        predecessorID = try fields.decodeIfPresent(UUID.self, forKey: .predecessorID)
        body = try fields.decodeIfPresent(String.self, forKey: .body)
    }

    func encode(to encoder: any Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(visitID, forKey: .visitID)
        try fields.encodeIfPresent(predecessorID, forKey: .predecessorID)
        try fields.encode(body, forKey: .body)
    }

    func entry(id: UUID, binding: PracticeSyncBinding) throws -> PracticeSyncStoredOperation {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let operation = PracticeSyncOperation(id: id, recordType: Self.recordType,
                                              payloadJSON: String(decoding: try encoder.encode(self), as: UTF8.self))
        return PracticeSyncStoredOperation(operation: operation, address: binding.address(for: id), isBaseline: false)
    }

    static func decode(_ entry: PracticeSyncStoredOperation) throws -> Self {
        let operation = entry.operation
        guard operation.recordType == recordType else { throw PracticeSyncImportError.unsupportedStream(operation.recordType) }
        return try decodePayload(operation.payloadJSON, id: operation.id)
    }

    static func decodePayload(_ payload: String, id: UUID) throws -> Self {
        guard let note = try? JSONDecoder().decode(Self.self, from: Data(payload.utf8)),
              note.predecessorID != id,
              note.body.map({ SessionNote.content($0) != nil }) ?? (note.predecessorID != nil)
        else { throw PracticeSyncImportError.unsupportedPayload }
        return note
    }

    static func stored(_ id: UUID, in db: Database) throws -> Self? {
        guard let row = try Row.fetchOne(db, sql: "SELECT * FROM session_note_op WHERE id = ?", arguments: [id])
        else { return nil }
        return try Self(visitID: row.decode(forColumn: "visit_id"), predecessorID: row.decode(forColumn: "predecessor_id"),
                        body: row.decode(forColumn: "body"))
    }
}
