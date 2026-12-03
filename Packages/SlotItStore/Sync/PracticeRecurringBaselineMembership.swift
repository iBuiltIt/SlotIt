import Foundation
import GRDB

struct PracticeRecurringBaselineMembership: Codable, Sendable {
    enum Kind: String, Codable, Sendable {
        case plan = "scheduled-drop-in-v1"
        case stop = "scheduled-drop-in-stop-v1"
        case choice = "scheduled-drop-in-stop-choice-v1"

        var ordinaryType: String {
            switch self {
            case .plan: PracticeRecurringAttendeeWire.planType
            case .stop: PracticeRecurringAttendeeWire.stopType
            case .choice: PracticeRecurringStopChoices.recordType
            }
        }
    }

    static let migration = "verified-recurring-baseline-membership"

    private let binding: PracticeSyncBinding
    private let members: [UUID: Kind]

    static func migrate(_ db: Database) throws {
        try db.execute(sql: "ALTER TABLE practice_sync_state ADD COLUMN recurring_baseline_membership BLOB")
    }

    /// Called in the binding-acceptance transaction with the actual verified baseline.
    static func record(_ baseline: PracticeSyncBaseline, for binding: PracticeSyncBinding, in db: Database) throws {
        try PracticeBookingSync.requireBinding(binding, in: db)
        guard binding.generation.baselineDigest == baseline.digest,
              binding.generation.baselineCount == baseline.operations.count else { throw PracticeSyncError.invalidBaseline }
        let members = Dictionary(uniqueKeysWithValues: baseline.operations.compactMap { operation -> (UUID, Kind)? in
            guard let kind = Kind(rawValue: operation.recordType) else { return nil }
            return (operation.id, kind)
        })
        let proof = PracticeRecurringBaselineMembership(binding: binding, members: members)
        let data = members.isEmpty ? nil : try JSONEncoder().encode(proof)
        try db.execute(sql: "UPDATE practice_sync_state SET recurring_baseline_membership = ? WHERE id = 1", arguments: [data])
    }

    static func read(for binding: PracticeSyncBinding, in db: Database) throws -> Self? {
        guard let data = try Data.fetchOne(db, sql: "SELECT recurring_baseline_membership FROM practice_sync_state WHERE id = 1")
        else { return nil }
        let proof = try JSONDecoder().decode(Self.self, from: data)
        return proof.binding == binding ? proof : nil
    }

    func contains(_ id: UUID, as kind: Kind) -> Bool {
        members[id] == kind
    }
}
