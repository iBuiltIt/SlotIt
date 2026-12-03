import Foundation
import GRDB
import SlotItDomain

enum PracticeSyncGroupHistory {
    private struct Member: Hashable {
        let clientID: UUID
        let position: Int

        init(_ row: Row) throws {
            clientID = try row.decode(forColumn: "client_id")
            position = try row.decode(forColumn: "position")
            guard position >= 0 else { throw PracticeSyncImportError.unsupportedPayload }
        }
    }

    private struct Revision {
        let id: UUID
        let groupID: UUID
        let predecessor: UUID?
        let ownerID: UUID?
        let members: [Member]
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
        let revisions = try readRevisions(in: db, clients: clients)
        let grouped = Dictionary(grouping: revisions.values, by: \.groupID)
        guard Set(grouped.keys) == groupIDs else { throw PracticeSyncImportError.unsupportedPayload }

        var members: [UUID: [Membership]] = [:]
        for row in try Row.fetchAll(db, sql: "SELECT * FROM client_group_member ORDER BY position") {
            let groupID: UUID = try row.decode(forColumn: "group_id")
            let member = try Member(row)
            guard groupIDs.contains(groupID), clients.contains(member.clientID),
                  let added = try row.decode(UUID?.self, forColumn: "added_revision_id")
            else { throw PracticeSyncImportError.unsupportedPayload }
            members[groupID, default: []].append(Membership(member: member, added: added))
        }

        var histories: [UUID: History] = [:]
        for (groupID, groupRevisions) in grouped {
            histories[groupID] = try validate(groupRevisions, currentMembers: members[groupID, default: []])
        }
        let standingGroups = try validateStanding(revisions: revisions, histories: histories, zone: zone, in: db)
        try validateBookings(histories: histories, standing: standingGroups, in: db)
        return histories.mapValues(\.root)
    }

    private static func readRevisions(in db: Database, clients: Set<UUID>) throws -> [UUID: Revision] {
        var rosters: [UUID: [Member]] = [:]
        for row in try Row.fetchAll(db, sql: "SELECT * FROM client_group_revision_member ORDER BY position") {
            let revisionID: UUID = try row.decode(forColumn: "revision_id")
            let member = try Member(row)
            guard clients.contains(member.clientID) else { throw PracticeSyncImportError.unsupportedPayload }
            rosters[revisionID, default: []].append(member)
        }
        var revisions: [UUID: Revision] = [:]
        for row in try Row.fetchAll(db, sql: "SELECT * FROM client_group_revision") {
            let id: UUID = try row.decode(forColumn: "id")
            let data: Data = try row.decode(forColumn: "defaults")
            _ = try JSONDecoder().decode(GroupDefaults.self, from: data)
            let members = rosters.removeValue(forKey: id) ?? []
            revisions[id] = try Revision(id: id, groupID: row.decode(forColumn: "group_id"),
                                         predecessor: row.decode(forColumn: "predecessor_id"),
                                         ownerID: row.decode(forColumn: "owner_id"), members: members)
        }
        guard rosters.isEmpty else { throw PracticeSyncImportError.unsupportedPayload }
        return revisions
    }

    private static func validate(_ revisions: [Revision], currentMembers: [Membership]) throws -> History {
        let roots = revisions.filter { $0.predecessor == nil }
        guard roots.count == 1, let root = roots.first, let founder = root.members.first?.clientID
        else { throw PracticeSyncImportError.unsupportedPayload }
        var successor: [UUID: Revision] = [:]
        for revision in revisions {
            if let predecessor = revision.predecessor,
               successor.updateValue(revision, forKey: predecessor) != nil {
                throw PracticeSyncImportError.unsupportedPayload
            }
        }

        var indices: [UUID: Int] = [:]
        var rosterProofs: Set<[UUID]> = []
        var continuity: [Member: Int] = [:]
        var previousMembers: [Member] = []
        var lastNonempty: [UUID] = []
        var current: Revision? = root
        while let revision = current {
            let ids = revision.members.map(\.clientID)
            if !ids.isEmpty {
                guard !previousMembers.isEmpty || revision.id == root.id
                else { throw PracticeSyncImportError.unsupportedPayload }
                rosterProofs.insert(ids)
                lastNonempty = ids
            }
            if let owner = revision.ownerID, !lastNonempty.contains(owner) {
                throw PracticeSyncImportError.unsupportedPayload
            }
            let index = indices.count
            indices[revision.id] = index
            continuity = Dictionary(uniqueKeysWithValues: revision.members.map { ($0, continuity[$0] ?? index) })
            previousMembers = revision.members
            current = successor[revision.id]
        }
        guard indices.count == revisions.count, currentMembers.map(\.member) == previousMembers,
              currentMembers.allSatisfy({ member in
                  guard let added = indices[member.added], let first = continuity[member.member] else { return false }
                  return added >= first
              }) else { throw PracticeSyncImportError.unsupportedPayload }
        return History(root: root.id, founder: founder, rosters: rosterProofs)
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
