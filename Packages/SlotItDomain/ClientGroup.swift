import Foundation

public enum ClientGroupError: Error, Equatable {
    case selectMembers, keepGroupMember, memberUnavailable, memberAlreadyGrouped, memberHasStandingAppointments
    case capacityExceeded, selectPlan, selectDuration, groupChanged
    case scheduleHandoverChanged, groupDisbandNeedsReview
}

public struct GroupDefaults: Equatable, Codable, Sendable {
    public let planID: UUID
    public let duration: Int

    public init(planID: UUID, duration: Int) {
        self.planID = planID
        self.duration = duration
    }

    public func validate(pricing: SessionPricing, memberCount: Int) throws {
        guard memberCount > 0 else { throw ClientGroupError.keepGroupMember }
        guard memberCount <= pricing.maximumPeople else { throw ClientGroupError.capacityExceeded }
        guard pricing.plans.contains(where: { $0.id == planID }) else { throw ClientGroupError.selectPlan }
        guard pricing.durations.contains(duration) else { throw ClientGroupError.selectDuration }
    }
}

public struct ClientGroup: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let revisionID: UUID
    public let members: [Client]
    public let defaults: GroupDefaults

    public init(id: UUID, revisionID: UUID, members: [Client], defaults: GroupDefaults) {
        self.id = id
        self.revisionID = revisionID
        self.members = members
        self.defaults = defaults
    }

    public var roster: GroupRoster {
        GroupRoster(id: id, members: members.map { .init(id: $0.id, name: $0.nickname ?? $0.name) })
    }
}

public struct GroupRoster: Identifiable, Equatable, Codable, Sendable {
    public static func solo(_ client: Client) -> Self {
        Self(id: client.id, members: [.init(id: client.id, name: client.nickname ?? client.name)])
    }
    public struct Member: Identifiable, Equatable, Codable, Sendable {
        public let id: UUID
        public let name: String

        public init(id: UUID, name: String) {
            self.id = id
            self.name = name
        }
    }

    public let id: UUID
    public let members: [Member]

    public init(id: UUID, members: [Member]) {
        self.id = id
        self.members = members
    }

    public var name: String { members.map(\.name).joined(separator: " & ") }
}
