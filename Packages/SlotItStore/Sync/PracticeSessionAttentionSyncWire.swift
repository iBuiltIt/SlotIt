import Foundation
import GRDB
import SlotItDomain

struct PracticeSessionAttentionSyncWire: Codable {
    static let recordType = "session-attention-revision-v1"

    let visitID: UUID
    let issue: String
    let subject: String
    let context: String
    let predecessorID: UUID?
    let wakeDate: String?

    private enum CodingKeys: String, CodingKey {
        case visitID, issue, subject, context, predecessorID, wakeDate
    }

    init(visitID: UUID, issue: String, subject: String, context: String, predecessorID: UUID?, wakeDate: String?) {
        self.visitID = visitID
        self.issue = issue
        self.subject = subject
        self.context = context
        self.predecessorID = predecessorID
        self.wakeDate = wakeDate
    }

    init(_ key: SessionAttention.Key, predecessorID: UUID?, wakeDate: String?) {
        self.init(visitID: key.visitID, issue: key.kind.rawValue, subject: key.subject, context: key.context,
                  predecessorID: predecessorID, wakeDate: wakeDate)
    }

    init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        guard fields.contains(.wakeDate) else { throw PracticeSyncImportError.unsupportedPayload }
        self.init(visitID: try fields.decode(UUID.self, forKey: .visitID),
                  issue: try fields.decode(String.self, forKey: .issue),
                  subject: try fields.decode(String.self, forKey: .subject),
                  context: try fields.decode(String.self, forKey: .context),
                  predecessorID: try fields.decodeIfPresent(UUID.self, forKey: .predecessorID),
                  wakeDate: try fields.decodeIfPresent(String.self, forKey: .wakeDate))
    }

    func encode(to encoder: any Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(visitID, forKey: .visitID)
        try fields.encode(issue, forKey: .issue)
        try fields.encode(subject, forKey: .subject)
        try fields.encode(context, forKey: .context)
        try fields.encodeIfPresent(predecessorID, forKey: .predecessorID)
        try fields.encode(wakeDate, forKey: .wakeDate)
    }

    var key: SessionAttention.Key {
        get throws {
            guard let kind = SessionAttention.Kind(rawValue: issue), kind.canSleep,
                  kind.isPersonSpecific ? UUID(uuidString: subject)?.uuidString == subject : subject.isEmpty
            else { throw PracticeSyncImportError.unsupportedPayload }
            return SessionAttention.Key(visitID: visitID, kind: kind, subject: subject, context: context)
        }
    }

    func entry(id: UUID, binding: PracticeSyncBinding) throws -> PracticeSyncStoredOperation {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let operation = PracticeSyncOperation(id: id, recordType: Self.recordType,
                                              payloadJSON: String(decoding: try encoder.encode(self), as: UTF8.self))
        return PracticeSyncStoredOperation(operation: operation, address: binding.address(for: id), isBaseline: false)
    }

    static func decode(_ entry: PracticeSyncStoredOperation, zone: TimeZone) throws -> Self {
        let operation = entry.operation
        guard operation.recordType == recordType else { throw PracticeSyncImportError.unsupportedStream(operation.recordType) }
        guard let marker = try? JSONDecoder().decode(Self.self, from: Data(operation.payloadJSON.utf8)),
              marker.predecessorID != operation.id, marker.wakeDate != nil || marker.predecessorID != nil
        else { throw PracticeSyncImportError.unsupportedPayload }
        _ = try marker.key
        if let date = marker.wakeDate,
           (try? AppointmentTime(civilDate: date, minuteOfDay: 720, zone: zone, duration: 1)) == nil {
            throw PracticeSyncImportError.unsupportedPayload
        }
        return marker
    }

    init(row: Row) throws {
        try self.init(visitID: row.decode(forColumn: "visit_id"), issue: row.decode(forColumn: "issue"),
                      subject: row.decode(forColumn: "subject"), context: row.decode(forColumn: "context"),
                      predecessorID: row.decode(forColumn: "predecessor_id"), wakeDate: row.decode(forColumn: "wake_date"))
    }

    static func stored(_ id: UUID, in db: Database) throws -> Self? {
        try Row.fetchOne(db, sql: "SELECT * FROM session_attention_op WHERE id = ?", arguments: [id]).map(Self.init(row:))
    }
}
