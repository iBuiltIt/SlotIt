import Foundation
import GRDB
import SlotItDomain

struct GroupRosterEvidence: Codable, Equatable {
    enum Kind: String, Codable { case addition, removal, merge }

    let kind: Kind
    let pricingRevisionID: UUID
    let maximumPeople: Int

    static func ordinaryEdit(_ kind: Kind, pricing: SessionPricing, revisionID: UUID?, in db: Database) throws -> Self? {
        guard kind != .merge, let revisionID, let capacity = try capacity(of: revisionID, in: db),
              capacity == pricing.maximumPeople else {
            return nil
        }
        return Self(kind: kind, pricingRevisionID: revisionID, maximumPeople: capacity)
    }

    func isReady(forSend: Bool, in db: Database) throws -> Bool {
        guard let capacity = try Self.capacity(of: pricingRevisionID, in: db) else { return false }
        guard capacity == maximumPeople else { throw PracticeSyncImportError.unsupportedPayload }
        guard try !PracticeBookingSync.isQuarantined(pricingRevisionID, in: db) else { return false }
        if forSend {
            return try Bool.fetchOne(db, sql: "SELECT NOT EXISTS(SELECT 1 FROM ledger_outbox WHERE op_id = ?)",
                                     arguments: [pricingRevisionID]) == true
        }
        return true
    }

    private static func capacity(of id: UUID, in db: Database) throws -> Int? {
        guard let payload = try Data.fetchOne(db, sql: "SELECT payload FROM ledger_op WHERE id = ?", arguments: [id])
        else { return nil }
        let entry = try JSONDecoder().decode(LedgerEntry.self, from: payload)
        guard entry.id == id, entry.clientID == nil, case .billing(let revision) = entry.fact,
              case .sessionPricing(let pricing) = revision.change else { throw PracticeSyncImportError.unsupportedPayload }
        return pricing.maximumPeople
    }

    private typealias Revision = PracticeGroupSync.Revision

    private static func hasSameRosterContext(_ revision: Revision, as base: Revision) -> Bool {
        revision.groupID == base.groupID && revision.defaults == base.defaults && revision.ownerID == base.ownerID &&
            revision.metadataChoice == nil && revision.disband == nil && revision.handovers.isEmpty
    }

    private static func additions(in revision: Revision, after base: Revision) -> [Revision.Member]? {
        guard revision.members.count > base.members.count,
              revision.members.starts(with: base.members), let last = base.members.last else { return nil }
        let added = Array(revision.members.dropFirst(base.members.count))
        guard last.position <= Int.max - added.count,
              added.enumerated().allSatisfy({ $0.element.position == last.position + 1 + $0.offset }) else { return nil }
        return added
    }

    private static func removedMember(in revision: Revision, after base: Revision) -> Revision.Member? {
        guard !revision.members.isEmpty, revision.members.count == base.members.count - 1,
              revision.ownerEligibilityWitness == nil else { return nil }
        let retained = Set(revision.members)
        guard let removed = base.members.first(where: { !retained.contains($0) }), removed.clientID != base.ownerID,
              revision.members == base.members.filter({ $0 != removed }) else { return nil }
        return removed
    }

    static func validatesOrdinaryEdit(_ revision: PracticeGroupSync.Revision,
                                      in revisions: [UUID: PracticeGroupSync.Revision]) -> Bool {
        guard let evidence = revision.rosterEvidence, revision.parents.count == 1,
              let parent = revision.predecessorID, let base = revisions[parent],
              revision.members.count <= evidence.maximumPeople, hasSameRosterContext(revision, as: base) else { return false }
        switch evidence.kind {
        case .addition: return additions(in: revision, after: base) != nil
        case .removal: return removedMember(in: revision, after: base) != nil
        case .merge: return false
        }
    }

    private struct SiblingEdits {
        let ids: [UUID]
        let capacity: GroupRosterEvidence
        let base: Revision
        let retained: [Revision.Member]
        let added: [Revision.Member]
    }

    private static func siblingEdits(_ parents: Set<UUID>, in revisions: [UUID: Revision]) -> SiblingEdits? {
        let ordered = parents.sorted(by: GroupMetadataHistory.less)
        guard ordered.count == 2, let first = revisions[ordered[0]], let second = revisions[ordered[1]],
              let leftEvidence = first.rosterEvidence, let rightEvidence = second.rosterEvidence,
              first.parents == second.parents, validatesOrdinaryEdit(first, in: revisions), validatesOrdinaryEdit(second, in: revisions),
              let baseID = first.predecessorID, let base = revisions[baseID] else { return nil }
        let added = [first, second].flatMap { additions(in: $0, after: base) ?? [] }
        let removed = Set([first, second].compactMap { removedMember(in: $0, after: base) })
        let addedIDs = Set(added.map(\.clientID))
        guard !added.isEmpty, addedIDs.count == added.count, addedIDs.isDisjoint(with: removed.map(\.clientID)) else { return nil }
        // The combined roster must fit both saved capacities. Keep both exact
        // witnesses on the parents and use the stricter one on the merge.
        let capacity = if leftEvidence.maximumPeople != rightEvidence.maximumPeople {
            leftEvidence.maximumPeople < rightEvidence.maximumPeople ? leftEvidence : rightEvidence
        } else {
            GroupMetadataHistory.less(leftEvidence.pricingRevisionID, rightEvidence.pricingRevisionID) ? leftEvidence : rightEvidence
        }
        return .init(ids: ordered, capacity: capacity, base: base, retained: base.members.filter { !removed.contains($0) }, added: added)
    }

    static func exceedsCapacity(_ parents: Set<UUID>, in revisions: [UUID: PracticeGroupSync.Revision]) -> Bool {
        guard let siblings = siblingEdits(parents, in: revisions) else { return false }
        return siblings.added.count > siblings.capacity.maximumPeople - siblings.retained.count
    }

    static func descendantAdditionsExceedCapacity(_ tips: Set<UUID>, in revisions: [UUID: PracticeGroupSync.Revision]) -> Bool {
        guard tips.count == 2 else { return false }
        let paths = tips.map { additionPath(from: $0, in: revisions) }
        let left = Set(paths[0])
        guard let common = paths[1].first(where: left.contains), let base = revisions[common] else { return false }
        let branches = paths.map { Array($0.prefix(while: { $0 != common })) }
        guard branches.allSatisfy({ !$0.isEmpty }), branches.contains(where: { $0.count > 1 }) else { return false }
        let additions = branches.compactMap { branch -> [UUID]? in
            guard let tip = branch.first.flatMap({ revisions[$0] }) else { return nil }
            return tip.members.dropFirst(base.members.count).map(\.clientID)
        }
        guard additions.count == 2, Set(additions[0]).isDisjoint(with: additions[1]),
              let capacity = branches.joined().compactMap({ revisions[$0]?.rosterEvidence?.maximumPeople }).min()
        else { return false }
        return additions.joined().count > capacity - base.members.count
    }

    static func mergedRosterAndLateAdditionExceedCapacity(_ tips: Set<UUID>, in revisions: [UUID: PracticeGroupSync.Revision]) -> Bool {
        guard tips.count == 2,
              let merged = tips.first(where: { revisions[$0]?.rosterEvidence?.kind == .merge }),
              let mergeRevision = revisions[merged], mergeRevision.parents.count == 2,
              mergeRevision.parents.allSatisfy({ revisions[$0]?.rosterEvidence?.kind == .addition }),
              let late = tips.first(where: { $0 != merged }),
              let advancedParent = additionPath(from: late, in: revisions).dropFirst().first(where: mergeRevision.parents.contains),
              let otherParent = mergeRevision.parents.first(where: { $0 != advancedParent }) else { return false }
        // Compare the authored branches for capacity. The accepted merge remains
        // the exact roster to offer and may already be referenced by a booking.
        return descendantAdditionsExceedCapacity([late, otherParent], in: revisions)
    }

    private static func additionPath(from tip: UUID, in revisions: [UUID: Revision]) -> [UUID] {
        var path = [tip]
        while let id = path.last, let revision = revisions[id], revision.rosterEvidence?.kind == .addition,
              validatesOrdinaryEdit(revision, in: revisions), let parent = revision.predecessorID, !path.contains(parent) {
            path.append(parent)
        }
        return path
    }

    static func removesProposedOwner(_ parents: Set<UUID>, in revisions: [UUID: PracticeGroupSync.Revision]) -> Bool {
        let siblings = parents.compactMap { revisions[$0] }
        guard siblings.count == 2,
              let removal = siblings.first(where: { $0.rosterEvidence?.kind == .removal }),
              let transfer = siblings.first(where: { $0.ownerEligibilityWitness != nil && $0.rosterEvidence == nil }),
              validatesOrdinaryEdit(removal, in: revisions), removal.parents == transfer.parents,
              let baseID = removal.predecessorID, let base = revisions[baseID],
              let removed = removedMember(in: removal, after: base) else { return false }
        return transfer.groupID == base.groupID && transfer.defaults == base.defaults && transfer.members == base.members &&
            transfer.metadataChoice == nil && transfer.disband == nil && transfer.handovers.isEmpty &&
            transfer.ownerID == removed.clientID && transfer.ownerEligibilityWitness?.ownerID == removed.clientID
    }

    static func merge(_ parents: Set<UUID>, in revisions: [UUID: PracticeGroupSync.Revision])
        -> (id: UUID, revision: PracticeGroupSync.Revision)? {
        guard let siblings = siblingEdits(parents, in: revisions), let last = siblings.base.members.last,
              siblings.added.count <= siblings.capacity.maximumPeople - siblings.retained.count,
              last.position <= Int.max - siblings.added.count else { return nil }
        let base = siblings.base
        let ordered = siblings.ids
        let members = siblings.retained + siblings.added.enumerated().map {
            Revision.Member(clientID: $0.element.clientID, position: last.position + 1 + $0.offset)
        }
        let identity = "group-roster-merge:" + ordered.map(\.uuidString).joined(separator: ":")
        let id = ScheduleIdentity.version5(namespace: base.groupID, name: identity)
        let proof = Self(kind: .merge, pricingRevisionID: siblings.capacity.pricingRevisionID,
                         maximumPeople: siblings.capacity.maximumPeople)
        let merged = Revision(groupID: base.groupID, predecessorID: ordered[0], defaults: base.defaults,
            ownerID: base.ownerID, members: members, handovers: [], additionalParents: [ordered[1]], rosterEvidence: proof)
        return (id, merged)
    }
}
