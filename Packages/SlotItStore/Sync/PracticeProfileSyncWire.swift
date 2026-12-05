import Foundation
import GRDB
import SlotItDomain

/// SQLite ordering and device-only file locations are absent from the wire.
/// The complete details object stays a string to preserve unfamiliar values.
struct PracticeProfileSyncWire: Codable {
    static let recordType = "client-profile-revision-v1"

    let clientID: UUID
    let name: String
    let predecessor: UUID?
    let otherParents: [UUID]
    let detailsJSON: String
    let choice: ClientProfileChoiceEvidence?
    let ownerArchiveWitness: GroupOwnerArchiveWitness?

    init(clientID: UUID, name: String, predecessor: UUID?, otherParents: [UUID], detailsJSON: String,
         choice: ClientProfileChoiceEvidence? = nil, ownerArchiveWitness: GroupOwnerArchiveWitness? = nil) {
        self.clientID = clientID
        self.name = name
        self.predecessor = predecessor
        self.otherParents = otherParents
        self.detailsJSON = detailsJSON
        self.choice = choice
        self.ownerArchiveWitness = ownerArchiveWitness
    }

    var parents: [UUID] { (predecessor.map { [$0] } ?? []) + otherParents }

    struct Revision {
        let id: UUID
        let wire: PracticeProfileSyncWire
        let details: ClientDetails
    }

    func entry(id: UUID, binding: PracticeSyncBinding) throws -> PracticeSyncStoredOperation {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let payload = String(decoding: try encoder.encode(self), as: UTF8.self)
        let operation = PracticeSyncOperation(id: id, recordType: Self.recordType, payloadJSON: payload)
        return PracticeSyncStoredOperation(operation: operation, address: binding.address(for: id), isBaseline: false)
    }

    static func projectedRevision(_ entry: PracticeSyncStoredOperation, zone: TimeZone) throws -> Revision {
        let operation = entry.operation
        guard operation.recordType == recordType else { throw PracticeSyncImportError.unsupportedStream(operation.recordType) }
        guard let wire = try? JSONDecoder().decode(Self.self, from: Data(operation.payloadJSON.utf8)),
              !wire.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              wire.predecessor != nil || wire.otherParents.isEmpty,
              Set(wire.parents).count == wire.parents.count, !wire.parents.contains(operation.id),
              wire.choice.map({ choice in
                  wire.predecessor != nil && choice.reviewed.count > 1 && choice.reviewed.contains(choice.chosen) &&
                      Set(choice.reviewed).count == choice.reviewed.count && !choice.reviewed.contains(operation.id)
              }) ?? true,
              let details = try? JSONDecoder().decode(ClientDetails.self, from: Data(wire.detailsJSON.utf8))
        else { throw PracticeSyncImportError.unsupportedPayload }
        try details.validate(in: zone)
        if let witness = wire.ownerArchiveWitness {
            guard wire.predecessor != nil, details.archivePeriods?.contains(.init(archivedFrom: witness.civilDate)) == true,
                  Set(witness.groups.map(\.id)).count == witness.groups.count else { throw PracticeSyncImportError.unsupportedPayload }
        }
        return Revision(id: operation.id, wire: wire, details: details)
    }

    static func storedRevision(_ id: UUID, in db: Database) throws -> Self? {
        guard let row = try Row.fetchOne(db, sql: "SELECT * FROM client_profile_op WHERE id = ?", arguments: [id])
        else { return nil }
        let raw: Data = row["details"]
        guard let detailsJSON = String(data: raw, encoding: .utf8) else { throw PracticeSyncImportError.unsupportedPayload }
        let otherParents = try UUID.fetchAll(db, sql: """
            SELECT parent_id FROM client_profile_parent WHERE revision_id = ? ORDER BY parent_id
            """, arguments: [id]).sorted { $0.uuidString < $1.uuidString }
        return Self(clientID: row["client_id"], name: row["name"], predecessor: row["predecessor_id"],
                    otherParents: otherParents, detailsJSON: detailsJSON,
                    choice: try ClientProfileConflictRecords.evidence(for: id, in: db),
                    ownerArchiveWitness: try (row["owner_archive_witness"] as Data?).map {
                        try JSONDecoder().decode(GroupOwnerArchiveWitness.self, from: $0)
                    })
    }
}
