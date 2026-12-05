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
                                            defersMissingPricingPlans: Bool = false, in db: Database) throws {
        try PracticeBookingSync.requireActiveBinding(binding, in: db)
        try PracticeProfileSync.remember(operations, for: binding, zone: timeZone, in: db)
        let groupOwners = Set(try GroupRecords.groups(in: db).compactMap(\.ownerID))
        let applied = try PracticeProfileSync.applyReady(for: binding, zone: timeZone,
                                                         defersMissingPricingPlans: defersMissingPricingPlans, in: db)
        for id in applied.clients {
            try ClientProfileConflictRecords.refresh(id, validating: applied.requiresAncestryValidation[id, default: []], in: db)
        }
        try validateReplayedProfiles(applied, groupOwners: groupOwners, in: db)
    }

    public func pendingProfilePricingDependencyCount(for binding: PracticeSyncBinding) throws -> Int {
        try db.read { db in
            try PracticeBookingSync.requireBinding(binding, in: db)
            return try PracticeProfileSync.pendingPricingDependencyCount(for: binding, zone: timeZone, in: db)
        }
    }

    static func hasStagedProfileReceipts(in db: Database) throws -> Bool {
        try PracticeProfileSync.hasStagedReceipts(in: db)
    }

    /// Identity collisions are separate from the field and profile choices
    /// returned by clientProfileReview.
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
            let client = try PracticeDataRecords.profileForDisplay(for: clientID, in: db).client
            if client.isArchived(on: today) || client.activeFrom.map({ $0 > today }) == true {
                let review = try ClientProfileConflictRecords.review(for: clientID, in: db)
                let hasEligibilityReview = review.fieldReviews.contains { $0.field.changesEligibility }
                let witnessed = try PracticeGroupOwnerEligibilitySync.hasWitnessedArchive(clientID, on: today, in: db)
                if !hasEligibilityReview && !witnessed {
                    throw PracticeProfileSyncError.inactiveGroupOwner(clientID)
                }
            }
        }
    }
}

private enum PracticeProfileSync {
    struct Applied {
        var clients: Set<UUID> = []
        var pricingPlans: Set<UUID> = []
        var requiresAncestryValidation: [UUID: Set<UUID>] = [:]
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

    private static let stagedCondition = """
        quarantined = 0 AND NOT EXISTS(SELECT 1 FROM client_profile_op profile WHERE profile.id = received.op_id)
        """

    static func hasStagedReceipts(in db: Database) throws -> Bool {
        try Bool.fetchOne(db, sql: """
            SELECT EXISTS(
                SELECT 1 FROM practice_sync_received received
                WHERE json_extract(CAST(received.envelope AS TEXT), '$.operation.recordType') = ?
                  AND (\(stagedCondition))
            )
            """, arguments: [PracticeProfileSyncWire.recordType]) == true
    }

    private static func stagedRevisions(for binding: PracticeSyncBinding, zone: TimeZone,
                                        in db: Database) throws -> [UUID: PracticeProfileSyncWire.Revision] {
        let waiting = try envelopes(where: stagedCondition, in: db)
        var staged: [UUID: PracticeProfileSyncWire.Revision] = [:]
        for entry in waiting {
            try PracticeBookingSync.requireAddress(entry, for: binding)
            let revision = try PracticeProfileSyncWire.projectedRevision(entry, zone: zone)
            guard staged.updateValue(revision, forKey: revision.id) == nil else { throw PracticeSyncError.operationIdentityCollision }
        }
        return staged
    }

    private static func missingPricingPlans(for revisions: [UUID: PracticeProfileSyncWire.Revision],
                                            in db: Database) throws -> Set<UUID> {
        let referenced = Set(revisions.values.compactMap(\.details.soloPricingPlanID))
        guard !referenced.isEmpty else { return [] }
        let observedPlans = try LedgerRecords.entries(in: db).flatMap { entry -> [UUID] in
            guard case .billing(let revision) = entry.fact, case .sessionPricing(let pricing) = revision.change else { return [] }
            return pricing.plans.map(\.id)
        }
        // A retired plan remains a valid saved assignment. The current pricing
        // projection can show it as unavailable while preserving the profile edit.
        return referenced.subtracting(observedPlans)
    }

    static func pendingPricingDependencyCount(for binding: PracticeSyncBinding, zone: TimeZone,
                                              in db: Database) throws -> Int {
        let staged = try stagedRevisions(for: binding, zone: zone, in: db)
        let missing = try missingPricingPlans(for: staged, in: db)
        return staged.values.count { $0.details.soloPricingPlanID.map(missing.contains) == true }
    }

    static func applyReady(for binding: PracticeSyncBinding, zone: TimeZone, defersMissingPricingPlans: Bool,
                           in db: Database) throws -> Applied {
        var staged = try stagedRevisions(for: binding, zone: zone, in: db)
        guard !staged.isEmpty else { return Applied() }
        let materialized = try Row.fetchAll(db, sql: "SELECT id, client_id FROM client_profile_op")
        var subjects: [UUID: UUID] = Dictionary(uniqueKeysWithValues: materialized.map { ($0["id"], $0["client_id"]) })
        let quarantined = try Set(UUID.fetchAll(db, sql: "SELECT DISTINCT op_id FROM practice_sync_received WHERE quarantined = 1"))
        try validatePendingAncestry(staged, subjects: subjects)
        if defersMissingPricingPlans { try validatePendingRoots(staged, in: db) }
        let missing = defersMissingPricingPlans ? try missingPricingPlans(for: staged, in: db) : []

        var applied = Applied()
        while !staged.isEmpty {
            let ready = try staged.values.filter { revision in
                guard revision.details.soloPricingPlanID.map(missing.contains) != true,
                      revision.wire.parents.allSatisfy({ subjects[$0] != nil && !quarantined.contains($0) }) else { return false }
                return try revision.wire.ownerArchiveWitness?.isReady(clientID: revision.wire.clientID, in: db) != false
            }.sorted { $0.id.uuidString < $1.id.uuidString }
            guard !ready.isEmpty else { break }
            for revision in ready {
                try insert(revision, in: db)
                subjects[revision.id] = revision.wire.clientID
                applied.clients.insert(revision.wire.clientID)
                if try revision.wire.choice != nil || !revision.wire.otherParents.isEmpty ||
                    revision.wire.predecessor.map({ try ClientProfileConflictRecords.evidence(for: $0, in: db) != nil }) == true {
                    applied.requiresAncestryValidation[revision.wire.clientID, default: []].insert(revision.id)
                }
                if !defersMissingPricingPlans, let plan = revision.details.soloPricingPlanID {
                    applied.pricingPlans.insert(plan)
                }
                staged.removeValue(forKey: revision.id)
            }
        }
        return applied
    }

    private static func validatePendingRoots(_ staged: [UUID: PracticeProfileSyncWire.Revision], in db: Database) throws {
        let roots = staged.values.filter { $0.wire.predecessor == nil }
        guard !roots.isEmpty else { return }
        var clients = try Set(UUID.fetchAll(db, sql: "SELECT DISTINCT client_id FROM client_revision"))
        for root in roots.sorted(by: { $0.id.uuidString < $1.id.uuidString }) {
            guard clients.insert(root.wire.clientID).inserted else {
                throw PracticeProfileSyncError.duplicateClientRoot(root.wire.clientID)
            }
        }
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
            INSERT INTO client_profile_op (id, client_id, predecessor_id, name, active_from, inactive_from, details, owner_archive_witness)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?)
            """, arguments: [revision.id, wire.clientID, wire.predecessor, wire.name, revision.details.activeFrom,
                              revision.details.inactiveFrom, Data(wire.detailsJSON.utf8),
                              try wire.ownerArchiveWitness.map(JSONEncoder().encode)])
        try RevisionStream.profile.attach(Set(wire.otherParents), to: revision.id, in: db)
        if let choice = wire.choice { try ClientProfileConflictRecords.record(choice, for: revision.id, in: db) }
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
