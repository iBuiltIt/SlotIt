import Foundation
import GRDB
import SlotItDomain

enum PracticeGroupSync {
    static let recordType = "client-group-revision-v1"

    struct Revision: Equatable, Codable {
        struct Member: Hashable, Codable {
            let clientID: UUID
            let position: Int
        }

        struct Handover: Equatable, Codable {
            let standingID: UUID
            let effectiveDate: String
        }

        let groupID: UUID
        let predecessorID: UUID?
        let additionalParentIDs: [UUID]?
        let defaults: GroupDefaults
        let ownerID: UUID?
        let members: [Member]
        let handovers: [Handover]
        let metadataChoice: GroupMetadataChoice?
        let disband: GroupDisbandEffects?
        let rosterEvidence: GroupRosterEvidence?
        let ownerEligibilityWitness: GroupOwnerEligibilityWitness?

        var parents: Set<UUID> { Set((predecessorID.map { [$0] } ?? []) + (additionalParentIDs ?? [])) }

        init(groupID: UUID, predecessorID: UUID?, defaults: GroupDefaults, ownerID: UUID?, members: [Member],
             handovers: [Handover], additionalParents: [UUID] = [], metadataChoice: GroupMetadataChoice? = nil,
             disband: GroupDisbandEffects? = nil, rosterEvidence: GroupRosterEvidence? = nil,
             ownerEligibilityWitness: GroupOwnerEligibilityWitness? = nil) {
            self.groupID = groupID
            self.predecessorID = predecessorID
            additionalParentIDs = additionalParents.isEmpty ? nil : additionalParents
            self.defaults = defaults
            self.ownerID = ownerID
            self.members = members
            self.handovers = handovers
            self.metadataChoice = metadataChoice
            self.disband = disband
            self.rosterEvidence = rosterEvidence
            self.ownerEligibilityWitness = ownerEligibilityWitness
        }

        func entry(id: UUID, for binding: PracticeSyncBinding) throws -> PracticeSyncStoredOperation {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            let bytes = try encoder.encode(self)
            let operation = PracticeSyncOperation(id: id, recordType: PracticeGroupSync.recordType,
                                                  payloadJSON: String(decoding: bytes, as: UTF8.self))
            return .init(operation: operation, address: binding.address(for: id), isBaseline: false)
        }

        static func decode(_ entry: PracticeSyncStoredOperation, zone: TimeZone) throws -> Self {
            guard entry.operation.recordType == PracticeGroupSync.recordType, !entry.isBaseline,
                  let revision = try? JSONDecoder().decode(Self.self, from: Data(entry.operation.payloadJSON.utf8)),
                  !revision.parents.contains(entry.operation.id),
                  revision.parents.count == (revision.predecessorID == nil ? 0 : 1) + (revision.additionalParentIDs?.count ?? 0),
                  revision.predecessorID != nil || (revision.additionalParentIDs == nil && revision.metadataChoice == nil),
                  revision.additionalParentIDs?.sorted(by: GroupMetadataHistory.less) == revision.additionalParentIDs,
                  revision.defaults.duration > 0, revision.defaults.duration <= 1440,
                  Set(revision.members.map(\.clientID)).count == revision.members.count,
                  Set(revision.members.map(\.position)).count == revision.members.count,
                  revision.members.map(\.position) == revision.members.map(\.position).sorted(),
                  revision.members.allSatisfy({ $0.position >= 0 }),
                  revision.predecessorID != nil || revision.members.count >= 2,
                  revision.predecessorID == nil || revision.handovers.isEmpty,
                  Set(revision.handovers.map(\.standingID)).count == revision.handovers.count,
                  revision.members.isEmpty || revision.ownerID.map(revision.members.map(\.clientID).contains) == true,
                  revision.metadataChoice.map({ $0.reviewed.count > 1 && $0.reviewed.contains($0.source) }) ?? true,
                  revision.disband == nil || (revision.predecessorID != nil && revision.members.isEmpty && revision.metadataChoice == nil)
            else { throw PracticeSyncImportError.unsupportedPayload }
            try revision.disband?.validate(groupID: revision.groupID, revisionID: entry.operation.id, zone: zone)
            if let witness = revision.ownerEligibilityWitness {
                guard revision.ownerID == witness.ownerID, !witness.profileHeads.isEmpty,
                      witness.profileHeads == Array(Set(witness.profileHeads)).sorted(by: GroupMetadataHistory.less),
                      (try? AppointmentTime(civilDate: witness.civilDate, minuteOfDay: 720, zone: zone, duration: 1)) != nil
                else { throw PracticeSyncImportError.unsupportedPayload }
            }
            if let roster = revision.rosterEvidence {
                let parents = roster.kind == .merge ? 2 : 1
                guard revision.parents.count == parents, !revision.members.isEmpty, revision.members.count <= roster.maximumPeople,
                      revision.metadataChoice == nil, revision.disband == nil else { throw PracticeSyncImportError.unsupportedPayload }
            }
            for handover in revision.handovers {
                guard (try? AppointmentTime(civilDate: handover.effectiveDate, minuteOfDay: 720, zone: zone, duration: 1)) != nil
                else { throw PracticeSyncImportError.unsupportedPayload }
            }
            return revision
        }
    }

    /// The raw revision, handovers and local intent already exist in this transaction.
    static func enroll(_ id: UUID, in db: Database) throws {
        guard let binding = try PracticeSoloPrepaidAttendanceSyncInbox.acceptedBinding(in: db) else { return }
        try PracticeBookingSync.requireActiveBinding(binding, in: db)
        guard let revision = try stored(id, in: db), try PracticeBookingSync.variants(for: id, in: db).isEmpty
        else { throw PracticeSyncError.operationIdentityCollision }
        let entry = try revision.entry(id: id, for: binding)
        try PracticeBookingSync.remember(entry, asQuarantined: false, in: db)
        for operation in revision.disband?.bookingReceipts ?? [] {
            guard try PracticeBookingSync.variants(for: operation.id, in: db).isEmpty else {
                throw PracticeSyncError.operationIdentityCollision
            }
            try PracticeBookingSync.remember(.init(operation: operation, address: binding.address(for: operation.id), isBaseline: false),
                                              asQuarantined: false, in: db)
        }
    }

    static func pending(for binding: PracticeSyncBinding, in db: Database) throws -> [PracticeSyncStoredOperation] {
        let ids = try UUID.fetchAll(db, sql: "SELECT revision_id FROM client_group_outbox WHERE revision_id IS NOT NULL")
        return try ids.compactMap { id in
            guard let revision = try stored(id, in: db) else { throw PracticeSyncImportError.unsupportedPayload }
            guard try !PracticeBookingSync.isQuarantined(id, in: db), try clientsAreReady(revision, forSend: true, in: db),
                  try revision.rosterEvidence?.isReady(forSend: true, in: db) != false,
                  try mergeParentPricingIsReady(for: revision, forSend: true, in: db),
                  try revision.ownerEligibilityWitness?.isReady(in: db) != false,
                  try revision.metadataChoice?.disbandCredit?.credit.dependenciesReady(groupID: revision.groupID, forSend: true, in: db) != false,
                  try revision.parents.allSatisfy({ id in try !PracticeBookingSync.isQuarantined(id, in: db) })
            else { return nil }
            if revision.disband != nil || revision.rosterEvidence?.kind == .merge {
                guard try revision.disband?.dependenciesReady(groupID: revision.groupID, forSend: true, in: db) != false,
                      try revision.parents.allSatisfy({ id in
                          try Bool.fetchOne(db, sql: "SELECT NOT EXISTS(SELECT 1 FROM client_group_outbox WHERE revision_id = ?)",
                                            arguments: [id]) == true
                      }) else { return nil }
            }
            let entry = try revision.entry(id: id, for: binding)
            let variants = try PracticeBookingSync.variants(for: id, in: db)
            guard !variants.isEmpty else { return nil }
            guard variants == [entry] else { throw PracticeSyncError.operationIdentityCollision }
            return entry
        }
    }

    static func acknowledge(_ receipts: [PracticeSyncStoredOperation], for binding: PracticeSyncBinding, in db: Database) throws {
        for receipt in receipts {
            try PracticeBookingSync.requireAddress(receipt, for: binding)
            let id = receipt.operation.id
            guard try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM client_group_outbox WHERE revision_id = ?)",
                                    arguments: [id]) == true else { continue }
            guard let revision = try stored(id, in: db), try revision.entry(id: id, for: binding) == receipt,
                  try PracticeBookingSync.variants(for: id, in: db).contains(receipt) else {
                throw PracticeSyncError.operationIdentityCollision
            }
            if try !PracticeBookingSync.isQuarantined(id, in: db) {
                try PracticeBookingSync.remember(receipt, asQuarantined: false, in: db)
                try db.execute(sql: "DELETE FROM client_group_outbox WHERE revision_id = ?", arguments: [id])
            }
        }
    }

    static func remember(_ receipts: [PracticeSyncStoredOperation], for binding: PracticeSyncBinding,
                         zone: TimeZone, in db: Database) throws {
        for receipt in receipts {
            try PracticeBookingSync.requireAddress(receipt, for: binding)
            let id = receipt.operation.id
            let revision = try Revision.decode(receipt, zone: zone)
            let variants = try PracticeBookingSync.variants(for: id, in: db)
            if variants.contains(receipt) { continue }
            if let prior = variants.first {
                try PracticeBookingSync.quarantine(prior, and: receipt, for: binding, in: db)
            } else if let installed = try stored(id, in: db) {
                let local = try installed.entry(id: id, for: binding)
                if revision == installed, receipt == local {
                    try PracticeBookingSync.remember(receipt, asQuarantined: false, in: db)
                } else {
                    try PracticeBookingSync.quarantine(local, and: receipt, for: binding, in: db)
                }
            } else {
                guard id != binding.practiceID, try !PracticeStore.containsBaselineOperationID(id, in: db)
                else { throw PracticeSyncError.operationIdentityCollision }
                try PracticeBookingSync.remember(receipt, asQuarantined: false, in: db)
            }
        }
    }

    @discardableResult
    static func applyReady(for binding: PracticeSyncBinding, in store: PracticeStore, db: Database) throws -> Int {
        let zone = store.timeZone
        let decoder = JSONDecoder()
        var waiting: [StagedRevision] = try Data.fetchAll(db, sql: """
            SELECT envelope FROM practice_sync_received received
            WHERE NOT quarantined AND json_extract(CAST(envelope AS TEXT), '$.operation.recordType') = ?
              AND NOT EXISTS(SELECT 1 FROM client_group_revision WHERE id = received.op_id)
            """, arguments: [recordType]).map {
                let entry = try decoder.decode(PracticeSyncStoredOperation.self, from: $0)
                try PracticeBookingSync.requireAddress(entry, for: binding)
                return (id: entry.operation.id, revision: try Revision.decode(entry, zone: zone))
            }
        var applied = 0
        while !waiting.isEmpty {
            var held: [StagedRevision] = []
            let pendingAdditions = waiting.filter { $0.revision.rosterEvidence?.kind == .addition }
            let parentsWithPendingEdits = Set(waiting.filter { $0.revision.rosterEvidence?.kind != .merge }.flatMap { $0.revision.parents })
            for item in waiting {
                // A prior sibling in this batch may already have derived the
                // same immutable merge as another peer sent with the batch.
                if try stored(item.id, in: db) != nil { continue }
                let revision = item.revision
                guard try clientsAreReady(revision, forSend: false, in: db),
                      try standingsAreReady(revision, in: db),
                      try revision.disband?.dependenciesReady(groupID: revision.groupID, forSend: false, in: db) != false,
                      try disbandChoiceDependenciesReady(revision, in: store, db: db),
                      try revision.rosterEvidence?.isReady(forSend: false, in: db) != false,
                      try mergeParentPricingIsReady(for: revision, forSend: false, in: db),
                      try revision.ownerEligibilityWitness?.isReady(in: db) != false,
                      let materialization = try materialization(of: revision, id: item.id,
                                                               parentsWithPendingEdits: parentsWithPendingEdits,
                                                               pendingAdditions: pendingAdditions, in: db)
                else {
                    held.append(item)
                    continue
                }
                switch materialization {
                case .revision(let replacesRoster):
                    try insert(revision, id: item.id, replacingRoster: replacesRoster, in: db)
                case .siblingRosterEdit(let id, let merge):
                    try insert(revision, id: item.id, replacingRoster: false, in: db)
                    try applyMerge(merge, id: id, for: binding, in: db)
                case .reviewRoster(let projectedID, let projected):
                    try insert(revision, id: item.id, replacingRoster: false, in: db)
                    try replaceRoster(projected, authoredBy: projectedID, in: db)
                case .descendantRosterReview(let descendants, let projectedID, let projected):
                    try insert(revision, id: item.id, replacingRoster: false, in: db)
                    for child in descendants { try insert(child.revision, id: child.id, replacingRoster: false, in: db) }
                    try replaceRoster(projected, authoredBy: projectedID, in: db)
                    applied += descendants.count
                }
                if let disband = revision.disband {
                    try apply(disband, for: binding, in: store, db: db)
                }
                if revision.disband != nil || revision.metadataChoice?.disbandCredit != nil {
                    try GroupDisbandProjection.reconcileRosters(in: db)
                }
                applied += 1
            }
            if held.count == waiting.count { break }
            waiting = held
        }
        return applied
    }

    private static func disbandChoiceDependenciesReady(_ revision: Revision, in store: PracticeStore, db: Database) throws -> Bool {
        guard let evidence = revision.metadataChoice?.disbandCredit else { return true }
        guard try evidence.credit.dependenciesReady(groupID: revision.groupID, forSend: false, in: db) else { return false }
        if !revision.members.isEmpty { return true }
        let ledger = try store.ledgerSnapshot(db)
        let current = GroupDisbandCredit.observationsByGroup(ledger.entries)[revision.groupID, default: []]
        if !current.isSubset(of: evidence.credit.observations) { return true }
        return !ledger.groupCreditAssignmentConflicts.contains { $0.groupID == revision.groupID } &&
            Set(evidence.credit.assignments).isSubset(of: ledger.credits.applied) &&
            ledger.groupPurchases.filter { evidence.credit.sources.contains($0.id) }
                .allSatisfy { ledger.remainingCredit(in: $0) == 0 }
    }

    private static func mergeParentPricingIsReady(for revision: Revision, forSend: Bool,
                                                  adding incoming: (id: UUID, revision: Revision)? = nil,
                                                  in db: Database) throws -> Bool {
        guard revision.rosterEvidence?.kind == .merge else { return true }
        return try revision.parents.allSatisfy { id in
            guard try !PracticeBookingSync.isQuarantined(id, in: db),
                  let parent = try (incoming?.id == id ? incoming?.revision : stored(id, in: db)) else { return false }
            guard let evidence = parent.rosterEvidence, evidence.kind != .merge
            else { throw PracticeSyncImportError.unsupportedPayload }
            return try evidence.isReady(forSend: forSend, in: db)
        }
    }

    private static func applyMerge(_ revision: Revision, id: UUID, for binding: PracticeSyncBinding, in db: Database) throws {
        let variants = try PracticeBookingSync.variants(for: id, in: db)
        let entry = try revision.entry(id: id, for: binding)
        guard variants.isEmpty || variants == [entry], try !PracticeBookingSync.isQuarantined(id, in: db),
              try !PracticeStore.containsBaselineOperationID(id, in: db) else { throw PracticeSyncError.operationIdentityCollision }
        try insert(revision, id: id, replacingRoster: true, in: db)
        if variants.isEmpty {
            try db.execute(sql: "INSERT INTO client_group_outbox (revision_id) VALUES (?)", arguments: [id])
            try enroll(id, in: db)
        }
    }

    private static func apply(_ disband: GroupDisbandEffects, for binding: PracticeSyncBinding,
                              in store: PracticeStore, db: Database) throws {
        for end in disband.ends {
            guard try !PracticeStore.containsBaselineOperationID(end.id, in: db),
                  try PracticeBookingSync.variants(for: end.id, in: db).isEmpty else {
                throw PracticeSyncError.operationIdentityCollision
            }
            try store.appendStandingEnd(end.standingID, before: end.effectiveDate, id: end.id,
                                        publishIndependently: false, in: db)
        }
        let receipts = disband.bookingReceipts.map {
            PracticeSyncStoredOperation(operation: $0, address: binding.address(for: $0.id), isBaseline: false)
        }
        guard !receipts.isEmpty else { return }
        for entry in receipts {
            guard try !PracticeStore.containsBaselineOperationID(entry.operation.id, in: db),
                  try PracticeBookingSync.variants(for: entry.operation.id, in: db).isEmpty else {
                throw PracticeSyncError.operationIdentityCollision
            }
        }
        _ = try store.rememberReceivedBookingSyncOperations(receipts, for: binding, in: db)
        try store.replayBookingOperations(try disband.bookingReceipts.map(PracticeBookingSyncWire.booking),
                                          deferringUnreadySyncDependencies: true, in: db)
        guard try receipts.allSatisfy({ entry in
            try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM appointment_op WHERE id = ?)",
                              arguments: [entry.operation.id]) == true
        }) else { throw PracticeSyncImportError.unsupportedPayload }
    }

    static func requirePortableProjection(in db: Database) throws {
        let held = try Bool.fetchOne(db, sql: """
            SELECT EXISTS(SELECT 1 FROM practice_sync_received received
                WHERE json_extract(CAST(envelope AS TEXT), '$.operation.recordType') = ?
                  AND (quarantined OR NOT EXISTS(SELECT 1 FROM client_group_revision WHERE id = received.op_id)))
            """, arguments: [recordType])
        guard held != true else { throw PracticeBackupError.groupChangesHeld }
    }

    private static func clientsAreReady(_ revision: Revision, forSend: Bool, in db: Database) throws -> Bool {
        let identities = Set(revision.members.map(\.clientID)).union(revision.ownerID.map { [$0] } ?? [])
        return try identities.allSatisfy { id in
            try Bool.fetchOne(db, sql: """
                SELECT EXISTS(SELECT 1 FROM client_revision root WHERE root.client_id = ?
                   AND NOT EXISTS(SELECT 1 FROM practice_sync_received WHERE op_id = root.id AND quarantined)
                   AND (NOT ? OR NOT EXISTS(SELECT 1 FROM practice_data_outbox WHERE client_op_id = root.id)))
                """, arguments: [id, forSend]) == true
        }
    }

    private static func standingsAreReady(_ revision: Revision, in db: Database) throws -> Bool {
        try revision.handovers.allSatisfy { handover in
            try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM standing_slot WHERE id = ? AND client_id = ? AND group_id IS NULL)",
                              arguments: [handover.standingID, revision.members.first?.clientID]) == true
        }
    }

    private typealias StagedRevision = (id: UUID, revision: Revision)

    private enum Materialization {
        case revision(replacesRoster: Bool)
        case siblingRosterEdit(id: UUID, merge: Revision)
        case reviewRoster(id: UUID, revision: Revision)
        case descendantRosterReview([StagedRevision], UUID, Revision)
    }

    /// A metadata sibling carries its observed roster for history. Only a
    /// compatible structural operation may replace the current roster.
    private static func materialization(of revision: Revision, id: UUID, parentsWithPendingEdits: Set<UUID>,
                                        pendingAdditions: [StagedRevision],
                                        in db: Database) throws -> Materialization? {
        let currentHeads = try GroupRecords.headIDs(for: revision.groupID, in: db)
        if revision.parents.isEmpty {
            return currentHeads.isEmpty ? .revision(replacesRoster: true) : nil
        }
        guard !currentHeads.isEmpty,
              try revision.parents.allSatisfy({ try !PracticeBookingSync.isQuarantined($0, in: db) })
        else { return nil }
        let history = try GroupMetadataHistory(groupID: revision.groupID, in: db)
        guard revision.parents.isSubset(of: history.revisions.keys) else { return nil }
        var next = history.revisions
        next[id] = revision
        if let evidence = revision.rosterEvidence, evidence.kind != .merge,
           !GroupRosterEvidence.validatesOrdinaryEdit(revision, in: next) { throw PracticeSyncImportError.unsupportedPayload }
        let observed = history.visibleStructure(for: revision.parents)
        guard let current = history.visibleStructure(for: currentHeads),
              observed != nil || revision.rosterEvidence?.kind == .merge else { return nil }
        let projected = try GroupMetadataHistory(revisions: next)
        if projected.hasMergedRosterDescendantReview {
            // The merge's two authored parents have no single roster until the
            // exact deterministic merge is admitted. Validate the full projection first.
            guard let selected = projected.visibleStructureSource(for: projected.heads), let roster = next[selected]
            else { return nil }
            return roster.members == current.members ? .revision(replacesRoster: false) : .reviewRoster(id: selected, revision: roster)
        }
        guard let observed else { return nil }
        let changed = GroupMetadataHistory.Structure(revision)
        let competingSources = history.structureSources(for: currentHeads).union([id])
        if revision.metadataChoice?.field == .members ||
            projected.hasDisbandRosterReview() ||
            GroupRosterEvidence.removesProposedOwner(competingSources, in: next) ||
            projected.hasDescendantRosterReview ||
            (revision.rosterEvidence != nil && GroupRosterEvidence.exceedsCapacity(competingSources, in: next)) {
            guard let selected = projected.visibleStructureSource(for: projected.heads), let roster = next[selected]
            else { return nil }
            return roster.members == current.members ? .revision(replacesRoster: false) : .reviewRoster(id: selected, revision: roster)
        }
        if changed == observed || (revision.metadataChoice == nil && (current == observed || current == changed)) {
            guard projected.visibleStructure(for: projected.heads) != nil else { return nil }
            return .revision(replacesRoster: changed.members != observed.members && changed.members != current.members)
        }
        if revision.rosterEvidence?.kind == .addition,
           let review = try pendingDescendantReview(after: id, from: next, pending: pendingAdditions, in: db) {
            return review
        }
        guard currentHeads.count == 1, currentHeads.union([id]).isDisjoint(with: parentsWithPendingEdits),
              let merge = GroupRosterEvidence.merge(currentHeads.union([id]), in: next),
              try mergeParentPricingIsReady(for: merge.revision, forSend: false, adding: (id, revision), in: db)
        else { return nil }
        next[merge.id] = merge.revision
        let merged = try GroupMetadataHistory(revisions: next)
        guard merged.projectedStructure(for: merged.heads) != nil else { return nil }
        return .siblingRosterEdit(id: merge.id, merge: merge.revision)
    }

    private static func pendingDescendantReview(after startingID: UUID, from revisions: [UUID: Revision],
                                                pending: [StagedRevision], in db: Database) throws -> Materialization? {
        // Expose the final authored alternatives together. Applying the sibling alone could
        // generate a merge the already received descendant does not observe.
        var next = revisions
        var suffix: [StagedRevision] = []
        var parent = startingID
        while true {
            let children = pending.filter { $0.revision.predecessorID == parent && next[$0.id] == nil }
            if children.isEmpty { break }
            guard children.count == 1, let child = children.first,
                  try clientsAreReady(child.revision, forSend: false, in: db),
                  try child.revision.rosterEvidence?.isReady(forSend: false, in: db) == true,
                  try child.revision.ownerEligibilityWitness?.isReady(in: db) != false
            else { return nil }
            next[child.id] = child.revision
            guard GroupRosterEvidence.validatesOrdinaryEdit(child.revision, in: next)
            else { throw PracticeSyncImportError.unsupportedPayload }
            suffix.append(child)
            parent = child.id
        }
        guard !suffix.isEmpty else { return nil }
        let projected = try GroupMetadataHistory(revisions: next)
        guard projected.hasDescendantRosterReview,
              let selected = projected.visibleStructureSource(for: projected.heads), let roster = next[selected]
        else { return nil }
        return .descendantRosterReview(suffix, selected, roster)
    }

    static func authorChoice(_ choice: GroupMetadataChoice, for groupID: UUID, from history: GroupMetadataHistory,
                             id: UUID, in db: Database) throws {
        let heads = history.heads.sorted(by: GroupMetadataHistory.less)
        let roster = choice.field == .members ? choice.source : history.visibleStructureSource(for: history.heads)
        guard let roster, let picked = history.revisions[roster], let predecessor = heads.first
        else { throw ClientGroupError.groupChanged }
        let defaults = try history.projectedDefaults(for: history.heads, choosing: choice)
        let revision = Revision(groupID: groupID, predecessorID: predecessor, defaults: defaults,
            ownerID: picked.ownerID, members: picked.members, handovers: [], additionalParents: Array(heads.dropFirst()),
            metadataChoice: choice)
        var revisions = history.revisions
        revisions[id] = revision
        _ = try GroupMetadataHistory(revisions: revisions)
        try insert(revision, id: id, replacingRoster: choice.field == .members, in: db)
        try db.execute(sql: "INSERT INTO client_group_outbox (revision_id) VALUES (?)", arguments: [id])
        try enroll(id, in: db)
    }

    private static func insert(_ revision: Revision, id: UUID, replacingRoster: Bool, in db: Database) throws {
        if revision.predecessorID == nil {
            try db.execute(sql: "INSERT INTO client_group VALUES (?)", arguments: [revision.groupID])
        } else if revision.members.isEmpty, revision.metadataChoice == nil {
            let existingOwner = try UUID.fetchOne(db, sql: "SELECT owner_id FROM client_group_revision WHERE id = ?",
                                                  arguments: [revision.predecessorID])
            guard existingOwner == revision.ownerID else { throw PracticeSyncImportError.unsupportedPayload }
        } else if replacingRoster {
            guard try !GroupRecords.isDisbanded(revision.groupID, in: db) else { throw PracticeSyncImportError.unsupportedPayload }
        }
        try GroupRecords.insertRevisionRow(revision.defaults, groupID: revision.groupID, predecessor: revision.predecessorID,
                                          additional: revision.additionalParentIDs ?? [], ownerID: revision.ownerID,
                                          choice: revision.metadataChoice, disband: revision.disband,
                                          rosterEvidence: revision.rosterEvidence, ownerEligibilityWitness: revision.ownerEligibilityWitness,
                                          id: id, in: db)
        for member in revision.members {
            try db.execute(sql: "INSERT INTO client_group_revision_member VALUES (?, ?, ?)",
                           arguments: [id, member.clientID, member.position])
        }
        if replacingRoster { try replaceRoster(revision, authoredBy: id, in: db) }
        for handover in revision.handovers {
            try db.execute(sql: "INSERT INTO client_group_schedule_handover VALUES (?, ?, ?)",
                           arguments: [handover.standingID, id, handover.effectiveDate])
        }
    }

    static func replaceRoster(_ revision: Revision, authoredBy id: UUID, in db: Database) throws {
        var previous: [UUID: (id: UUID, position: Int)] = [:]
        for row in try Row.fetchAll(db, sql: "SELECT client_id, position, added_revision_id FROM client_group_member WHERE group_id = ?",
                                    arguments: [revision.groupID]) {
            previous[try row.decode(forColumn: "client_id")] = (try row.decode(forColumn: "added_revision_id"),
                                                               try row.decode(forColumn: "position"))
        }
        try db.execute(sql: "DELETE FROM client_group_member WHERE group_id = ?", arguments: [revision.groupID])
        for member in revision.members {
            let prior = previous[member.clientID]
            let added = prior?.position == member.position ? prior?.id ?? id : id
            try db.execute(sql: "INSERT INTO client_group_member (client_id, group_id, position, added_revision_id) VALUES (?, ?, ?, ?)",
                           arguments: [member.clientID, revision.groupID, member.position, added])
        }
    }

    static func stored(_ id: UUID, in db: Database) throws -> Revision? {
        guard let row = try Row.fetchOne(db, sql: "SELECT * FROM client_group_revision WHERE id = ?", arguments: [id])
        else { return nil }
        let members = try Row.fetchAll(db, sql: "SELECT * FROM client_group_revision_member WHERE revision_id = ? ORDER BY position",
                                       arguments: [id]).map { row in
            try Revision.Member(clientID: row.decode(forColumn: "client_id"), position: row.decode(forColumn: "position"))
        }
        let handovers = try Row.fetchAll(db, sql: "SELECT * FROM client_group_schedule_handover WHERE revision_id = ? ORDER BY standing_id",
                                         arguments: [id]).map { row in
            try Revision.Handover(standingID: row.decode(forColumn: "standing_id"), effectiveDate: row.decode(forColumn: "effective_date"))
        }
        let additional = try UUID.fetchAll(db, sql: "SELECT parent_id FROM client_group_parent WHERE revision_id = ?", arguments: [id])
            .sorted(by: GroupMetadataHistory.less)
        let evidence: Data? = row["metadata_choice"]
        let choice = try evidence.map { try JSONDecoder().decode(GroupMetadataChoice.self, from: $0) }
        let disband = try (row["disband_effects"] as Data?).map { try JSONDecoder().decode(GroupDisbandEffects.self, from: $0) }
        let roster = try (row["roster_evidence"] as Data?).map { try JSONDecoder().decode(GroupRosterEvidence.self, from: $0) }
        let witness = try (row["owner_eligibility_witness"] as Data?).map { try JSONDecoder().decode(GroupOwnerEligibilityWitness.self, from: $0) }
        return try Revision(groupID: row.decode(forColumn: "group_id"), predecessorID: row.decode(forColumn: "predecessor_id"),
                            defaults: JSONDecoder().decode(GroupDefaults.self, from: row.decode(forColumn: "defaults")),
                            ownerID: row.decode(forColumn: "owner_id"), members: members, handovers: handovers,
                            additionalParents: additional, metadataChoice: choice, disband: disband, rosterEvidence: roster,
                            ownerEligibilityWitness: witness)
    }
}
