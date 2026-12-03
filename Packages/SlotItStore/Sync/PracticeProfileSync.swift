import Foundation
import GRDB
import SlotItDomain

public enum PracticeProfileSyncError: Error, Equatable, Sendable {
    case invalidAncestry(UUID)
    case duplicateClientRoot(UUID)
    case missingPricingPlan(UUID)
    case inactiveGroupOwner(UUID)
}

extension PracticeStore {
    /// Inspect all locally pending profile revisions, including earlier intents
    /// without a bound envelope. Senders use pendingProfileSyncOperations.
    public func previewPendingProfileSyncOperations(for binding: PracticeSyncBinding) throws -> [PracticeSyncStoredOperation] {
        try db.read { db in
            try PracticeBookingSync.requireActiveBinding(binding, in: db)
            let ids = try UUID.fetchAll(db, sql: """
                SELECT profile.id FROM client_profile_op profile
                JOIN practice_data_outbox pending ON pending.client_op_id = profile.id
                ORDER BY profile.sequence
                """)
            return try ids.map { id in
                if let enrolled = try PracticeProfileSyncOutbox.entry(for: id, in: db) {
                    try PracticeBookingSync.requireAddress(enrolled, for: binding)
                    return enrolled
                }
                guard let wire = try PracticeProfileSyncWire.storedRevision(id, in: db) else {
                    throw PracticeSyncImportError.unsupportedPayload
                }
                return try wire.entry(id: id, binding: binding)
            }
        }
    }

    /// Local replay for this stream. This does not enroll the stream in the engine.
    public func applyReceivedProfileSyncOperations(_ operations: [PracticeSyncStoredOperation], for binding: PracticeSyncBinding) throws {
        try db.write { try applyReceivedProfileSyncOperations(operations, for: binding, in: $0) }
    }

    func applyReceivedProfileSyncOperations(_ operations: [PracticeSyncStoredOperation], for binding: PracticeSyncBinding,
                                            in db: Database) throws {
        try PracticeBookingSync.requireActiveBinding(binding, in: db)
        try PracticeProfileSync.remember(operations, for: binding, zone: timeZone, in: db)
        let groupOwners = Set(try GroupRecords.groups(in: db).compactMap(\.ownerID))
        let applied = try PracticeProfileSync.applyReady(for: binding, zone: timeZone, in: db)
        try validateReplayedProfiles(applied, groupOwners: groupOwners, in: db)
    }

    /// Identity collisions need their own review. Ordinary concurrent profile
    /// branches still use clientProfileHeads and resolveClientProfile.
    public func profileSyncCollisionClientIDs(for binding: PracticeSyncBinding) throws -> Set<UUID> {
        try db.read { db in
            try PracticeBookingSync.requireBinding(binding, in: db)
            let matching = try PracticeProfileSync.envelopes(where: "quarantined = 1", in: db)
            return try Set(matching.map { entry in
                try PracticeBookingSync.requireAddress(entry, for: binding)
                return try PracticeProfileSyncWire.projectedRevision(entry, zone: timeZone).wire.clientID
            })
        }
    }

    private func validateReplayedProfiles(_ applied: PracticeProfileSync.Applied, groupOwners: Set<UUID>, in db: Database) throws {
        if !applied.pricingPlans.isEmpty {
            let plans = try Set(sessionPricing(in: db).settings.plans.map(\.id))
            if let missing = applied.pricingPlans.subtracting(plans).min(by: { $0.uuidString < $1.uuidString }) {
                throw PracticeProfileSyncError.missingPricingPlan(missing)
            }
        }
        let today = AppointmentTime.dayKey(now(), in: sessionCalendar)
        for clientID in applied.clients.intersection(groupOwners) {
            let profile: ClientProfile
            do { profile = try PracticeDataRecords.profile(for: clientID, in: db) }
            catch PracticeRevisionConflict.client { continue }
            if !profile.client.isActive(on: today) {
                throw PracticeProfileSyncError.inactiveGroupOwner(clientID)
            }
        }
    }
}

private enum PracticeProfileSync {
    struct Applied {
        var clients: Set<UUID> = []
        var pricingPlans: Set<UUID> = []
    }

    static func remember(_ operations: [PracticeSyncStoredOperation], for binding: PracticeSyncBinding,
                         zone: TimeZone, in db: Database) throws {
        for entry in operations {
            try PracticeBookingSync.requireAddress(entry, for: binding)
            let revision = try PracticeProfileSyncWire.projectedRevision(entry, zone: zone)
            let variants = try PracticeBookingSync.variants(for: revision.id, in: db)
            if variants.contains(entry) { continue }
            if let first = variants.first {
                try PracticeBookingSync.quarantine(first, and: entry, for: binding, in: db)
            } else if let wire = try PracticeProfileSyncWire.storedRevision(revision.id, in: db) {
                let stored = try wire.entry(id: revision.id, binding: binding)
                if stored == entry { try PracticeBookingSync.remember(entry, asQuarantined: false, in: db) }
                else { try PracticeBookingSync.quarantine(stored, and: entry, for: binding, in: db) }
            } else {
                try PracticeBookingSync.remember(entry, asQuarantined: false, in: db)
            }
        }
    }

    static func applyReady(for binding: PracticeSyncBinding, zone: TimeZone, in db: Database) throws -> Applied {
        let waiting = try envelopes(where: """
            quarantined = 0 AND NOT EXISTS(SELECT 1 FROM client_profile_op profile WHERE profile.id = received.op_id)
            """, in: db)
        guard !waiting.isEmpty else { return Applied() }
        let materialized = try Row.fetchAll(db, sql: "SELECT id, client_id FROM client_profile_op")
        var subjects: [UUID: UUID] = Dictionary(uniqueKeysWithValues: materialized.map { ($0["id"], $0["client_id"]) })
        let quarantined = try Set(UUID.fetchAll(db, sql: "SELECT DISTINCT op_id FROM practice_sync_received WHERE quarantined = 1"))
        var staged: [UUID: PracticeProfileSyncWire.Revision] = [:]
        for entry in waiting {
            try PracticeBookingSync.requireAddress(entry, for: binding)
            let revision = try PracticeProfileSyncWire.projectedRevision(entry, zone: zone)
            guard staged.updateValue(revision, forKey: revision.id) == nil else { throw PracticeSyncError.operationIdentityCollision }
        }
        try validatePendingAncestry(staged, subjects: subjects)

        var applied = Applied()
        while !staged.isEmpty {
            let ready = staged.values.filter { revision in
                revision.wire.parents.allSatisfy { subjects[$0] != nil && !quarantined.contains($0) }
            }.sorted { $0.id.uuidString < $1.id.uuidString }
            guard !ready.isEmpty else { break }
            for revision in ready {
                try insert(revision, in: db)
                subjects[revision.id] = revision.wire.clientID
                applied.clients.insert(revision.wire.clientID)
                if let plan = revision.details.soloPricingPlanID { applied.pricingPlans.insert(plan) }
                staged.removeValue(forKey: revision.id)
            }
        }
        return applied
    }

    private static func validatePendingAncestry(_ staged: [UUID: PracticeProfileSyncWire.Revision],
                                                subjects: [UUID: UUID]) throws {
        for revision in staged.values {
            var seen: Set<UUID> = []
            var ancestors = revision.wire.parents
            while let id = ancestors.popLast() {
                guard id != revision.id else { throw PracticeProfileSyncError.invalidAncestry(revision.id) }
                guard seen.insert(id).inserted else { continue }
                if let parentSubject = subjects[id] ?? staged[id]?.wire.clientID, parentSubject != revision.wire.clientID {
                    throw PracticeProfileSyncError.invalidAncestry(revision.id)
                }
                if let parent = staged[id] { ancestors.append(contentsOf: parent.wire.parents) }
            }
        }
    }

    private static func insert(_ revision: PracticeProfileSyncWire.Revision, in db: Database) throws {
        let wire = revision.wire
        if wire.predecessor == nil {
            let exists = try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM client_revision WHERE client_id = ?)",
                                           arguments: [wire.clientID]) == true
            guard !exists else { throw PracticeProfileSyncError.duplicateClientRoot(wire.clientID) }
            try db.execute(sql: "INSERT INTO client_revision (id, client_id, name) VALUES (?, ?, ?)",
                           arguments: [revision.id, wire.clientID, wire.name])
        }
        try db.execute(sql: """
            INSERT INTO client_profile_op (id, client_id, predecessor_id, name, active_from, inactive_from, details)
            VALUES (?, ?, ?, ?, ?, ?, ?)
            """, arguments: [revision.id, wire.clientID, wire.predecessor, wire.name, revision.details.activeFrom,
                              revision.details.inactiveFrom, Data(wire.detailsJSON.utf8)])
        try RevisionStream.profile.attach(Set(wire.otherParents), to: revision.id, in: db)
    }

    static func envelopes(where condition: String, in db: Database) throws -> [PracticeSyncStoredOperation] {
        let rows = try Data.fetchAll(db, sql: """
            SELECT envelope FROM practice_sync_received received
            WHERE json_extract(CAST(envelope AS TEXT), '$.operation.recordType') = ? AND (\(condition))
            """, arguments: [PracticeProfileSyncWire.recordType])
        let decoder = JSONDecoder()
        return try rows.map { try decoder.decode(PracticeSyncStoredOperation.self, from: $0) }
    }
}
