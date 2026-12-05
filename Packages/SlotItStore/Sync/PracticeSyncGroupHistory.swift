import Foundation
import GRDB
import SlotItDomain

enum PracticeSyncGroupHistory {
    private typealias Member = PracticeGroupSync.Revision.Member

    private struct Revision {
        let id: UUID
        let payload: PracticeGroupSync.Revision

        var groupID: UUID { payload.groupID }
        var parents: Set<UUID> { payload.parents }
        var ownerID: UUID? { payload.ownerID }
        var members: [Member] { payload.members }
    }

    private static func readMember(_ row: Row) throws -> Member {
        let position: Int = try row.decode(forColumn: "position")
        guard position >= 0 else { throw PracticeSyncImportError.unsupportedPayload }
        return try Member(clientID: row.decode(forColumn: "client_id"), position: position)
    }

    private struct Membership {
        let member: Member
        let added: UUID
    }

    private struct History {
        let root: UUID
        let founder: UUID
        let rosters: Set<[UUID]>
    }

    /// Verify the relations held by each immutable revision and return the
    /// actual root operation for each separately identified group.
    @discardableResult
    static func validate(in db: Database, zone: TimeZone) throws -> [UUID: UUID] {
        let groupIDs = try Set(UUID.fetchAll(db, sql: "SELECT id FROM client_group"))
        let clients = try Set(UUID.fetchAll(db, sql: "SELECT client_id FROM client_revision"))
        let revisions = try readRevisions(in: db, clients: clients, zone: zone)
        let grouped = Dictionary(grouping: revisions.values, by: \.groupID)
        guard Set(grouped.keys) == groupIDs else { throw PracticeSyncImportError.unsupportedPayload }

        var members: [UUID: [Membership]] = [:]
        for row in try Row.fetchAll(db, sql: "SELECT * FROM client_group_member ORDER BY position") {
            let groupID: UUID = try row.decode(forColumn: "group_id")
            let member = try readMember(row)
            guard groupIDs.contains(groupID), clients.contains(member.clientID),
                  let added = try row.decode(UUID?.self, forColumn: "added_revision_id")
            else { throw PracticeSyncImportError.unsupportedPayload }
            members[groupID, default: []].append(Membership(member: member, added: added))
        }

        let observations = try GroupDisbandCredit.observationsByGroup(LedgerRecords.entries(in: db))
        var histories: [UUID: History] = [:]
        for (groupID, groupRevisions) in grouped {
            histories[groupID] = try validate(groupRevisions, currentMembers: members[groupID, default: []],
                                               creditObservations: observations[groupID, default: []])
        }
        let standingGroups = try validateStanding(revisions: revisions, histories: histories, zone: zone, in: db)
        try validateBookings(histories: histories, standing: standingGroups, in: db)
        return histories.mapValues(\.root)
    }

    private static func readRevisions(in db: Database, clients: Set<UUID>, zone: TimeZone) throws -> [UUID: Revision] {
        let ids = try UUID.fetchAll(db, sql: "SELECT id FROM client_group_revision")
        var revisions: [UUID: Revision] = [:]
        var linkedDisbandIDs = Set(ids)
        for id in ids {
            guard let payload = try PracticeGroupSync.stored(id, in: db),
                  (1...1440).contains(payload.defaults.duration),
                  payload.parents.count == (payload.predecessorID == nil ? 0 : 1) + (payload.additionalParentIDs?.count ?? 0),
                  (payload.predecessorID != nil || payload.additionalParentIDs == nil),
                  payload.members.allSatisfy({ $0.position >= 0 && clients.contains($0.clientID) }),
                  payload.ownerID.map(clients.contains) != false
            else { throw PracticeSyncImportError.unsupportedPayload }
            if let evidence = payload.rosterEvidence {
                guard payload.predecessorID != nil, payload.metadataChoice == nil, payload.disband == nil,
                      try evidence.isReady(forSend: false, in: db) else { throw PracticeSyncImportError.unsupportedPayload }
            }
            if let disband = payload.disband {
                guard payload.predecessorID != nil, payload.members.isEmpty, payload.metadataChoice == nil,
                      disband.effectIDs.allSatisfy({ linkedDisbandIDs.insert($0).inserted }) else {
                    throw PracticeSyncImportError.unsupportedPayload
                }
                try disband.validateInstalled(groupID: payload.groupID, revisionID: id, zone: zone, in: db)
            }
            if let decision = payload.metadataChoice?.disbandCredit {
                guard try decision.credit.dependenciesReady(groupID: payload.groupID, forSend: false, in: db) else {
                    throw PracticeSyncImportError.unsupportedPayload
                }
            }
            revisions[id] = Revision(id: id, payload: payload)
        }
        return revisions
    }

    private static func validate(_ revisions: [Revision], currentMembers: [Membership],
                                 creditObservations: Set<GroupDisbandCredit.Observation>) throws -> History {
        let byID = Dictionary(uniqueKeysWithValues: revisions.map { ($0.id, $0) })
        let projection = try GroupMetadataHistory(revisions: byID.mapValues(\.payload))
        let hold = projection.disbandReview(for: creditObservations)
        let visible = hold?.active ?? projection.visibleStructureSource(for: projection.heads)
        guard let founder = byID[projection.root]?.members.first?.clientID,
              let visible, let structure = byID[visible], currentMembers.map(\.member) == structure.members
        else { throw PracticeSyncImportError.unsupportedPayload }
        var rosters: Set<[UUID]> = []
        for revision in revisions {
            let members = revision.members.map(\.clientID)
            if !members.isEmpty {
                guard (revision.payload.metadataChoice?.field == .members ||
                       revision.parents.allSatisfy({ byID[$0]?.members.isEmpty == false })),
                      revision.ownerID.map(members.contains) != false else { throw PracticeSyncImportError.unsupportedPayload }
                rosters.insert(members)
            } else if let owner = revision.ownerID {
                let selectedRoster = revision.payload.metadataChoice.flatMap { $0.field == .members ? $0.source : nil }
                let preceding = nearestRosters(to: selectedRoster.map { [$0] } ?? revision.parents, in: byID)
                guard !preceding.isEmpty, preceding.allSatisfy({ $0.contains(owner) })
                else { throw PracticeSyncImportError.unsupportedPayload }
            }
        }
        let structureSources = projection.structureSources(for: projection.heads)
        let selectedHeads = projection.heads.filter {
            !ancestors(of: $0, in: byID).isDisjoint(with: structureSources)
        }
        let activeHeads = if let hold {
            Set([hold.active])
        } else if projection.hasDisbandRosterReview() {
            // The displayed roster comes from the shared revision. A member
            // at the same position may also retain a later exact addition.
            selectedHeads.union([visible])
        } else {
            selectedHeads
        }
        for member in currentMembers {
            guard containsContinuousMembership(member, since: member.added, from: activeHeads, in: byID)
            else { throw PracticeSyncImportError.unsupportedPayload }
        }
        return History(root: projection.root, founder: founder, rosters: rosters)
    }

    private static func ancestors(of id: UUID, in revisions: [UUID: Revision]) -> Set<UUID> {
        var seen: Set<UUID> = []
        var pending = [id]
        while let next = pending.popLast() {
            if seen.insert(next).inserted, let revision = revisions[next] {
                pending.append(contentsOf: revision.parents)
            }
        }
        return seen
    }

    private static func nearestRosters(to ids: Set<UUID>, in revisions: [UUID: Revision]) -> [[UUID]] {
        var results: [[UUID]] = []
        var seen: Set<UUID> = []
        var pending = Array(ids)
        while let id = pending.popLast() {
            guard seen.insert(id).inserted, let revision = revisions[id] else { continue }
            if revision.members.isEmpty { pending.append(contentsOf: revision.parents) }
            else { results.append(revision.members.map(\.clientID)) }
        }
        return results
    }

    private static func containsContinuousMembership(_ member: Membership, since added: UUID,
                                                    from heads: Set<UUID>, in revisions: [UUID: Revision]) -> Bool {
        var seen: Set<UUID> = []
        var pending = Array(heads)
        while let id = pending.popLast() {
            guard seen.insert(id).inserted, let revision = revisions[id], revision.members.contains(member.member) else { continue }
            if id == added { return true }
            pending.append(contentsOf: revision.parents)
        }
        return false
    }

    private struct StandingGroup {
        let groupID: UUID
        let host: UUID
        let startsOn: String?
    }

    private static func validateStanding(revisions: [UUID: Revision], histories: [UUID: History],
                                         zone: TimeZone, in db: Database) throws -> [UUID: StandingGroup] {
        var result: [UUID: StandingGroup] = [:]
        for row in try Row.fetchAll(db, sql: "SELECT id, client_id, group_id FROM standing_slot WHERE group_id IS NOT NULL") {
            let groupID: UUID = try row.decode(forColumn: "group_id")
            let host: UUID = try row.decode(forColumn: "client_id")
            guard histories[groupID]?.rosters.contains(where: { $0.first == host }) == true
            else { throw PracticeSyncImportError.unsupportedPayload }
            result[try row.decode(forColumn: "id")] = StandingGroup(groupID: groupID, host: host, startsOn: nil)
        }
        for row in try Row.fetchAll(db, sql: """
            SELECT handover.*, slot.client_id FROM client_group_schedule_handover handover
            LEFT JOIN standing_slot slot ON handover.standing_id = slot.id
            """) {
            let standingID: UUID = try row.decode(forColumn: "standing_id")
            let host: UUID = try row.decode(forColumn: "client_id")
            let revisionID: UUID = try row.decode(forColumn: "revision_id")
            let date: String = try row.decode(forColumn: "effective_date")
            guard result[standingID] == nil, let revision = revisions[revisionID],
                  let history = histories[revision.groupID], revisionID == history.root, host == history.founder
            else { throw PracticeSyncImportError.unsupportedPayload }
            _ = try AppointmentTime(civilDate: date, minuteOfDay: 720, zone: zone, duration: 1)
            result[standingID] = StandingGroup(groupID: revision.groupID, host: host, startsOn: date)
        }
        return result
    }

    private static func validateBookings(histories: [UUID: History], standing: [UUID: StandingGroup], in db: Database) throws {
        for row in try Row.fetchAll(db, sql: """
            SELECT client_id, standing_id, occurrence_date, group_roster FROM appointment_op WHERE group_roster IS NOT NULL
            """) {
            let data: Data = try row.decode(forColumn: "group_roster")
            let roster = try JSONDecoder().decode(GroupRoster.self, from: data)
            let members = roster.members.map(\.id)
            let host: UUID = try row.decode(forColumn: "client_id")
            guard histories[roster.id]?.rosters.contains(members) == true
            else { throw PracticeSyncImportError.unsupportedPayload }
            if let slot: UUID = try row.decode(forColumn: "standing_id") {
                let date: String? = try row.decode(forColumn: "occurrence_date")
                guard let group = standing[slot], group.groupID == roster.id, group.host == host, let date,
                      group.startsOn.map({ $0 <= date }) != false
                else { throw PracticeSyncImportError.unsupportedPayload }
            } else if members.first != host {
                throw PracticeSyncImportError.unsupportedPayload
            }
        }
    }
}
