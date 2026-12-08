import Foundation

public enum ClientGroupError: Error, Equatable {
    case selectMembers, keepGroupMember, memberUnavailable, memberAlreadyGrouped, memberHasStandingAppointments
    case capacityExceeded, selectPlan, selectDuration, groupChanged
    case scheduleHandoverChanged, groupDisbandNeedsReview
    case chooseGroupOwner, transferGroupOwnershipFirst
}

public struct GroupDefaults: Equatable, Codable, Sendable {
    // Retained for historical group records that have no recorded owner.
    public let planID: UUID?
    public let duration: Int
    public let name: String?

    public init(planID: UUID? = nil, duration: Int, name: String? = nil) {
        self.planID = planID
        self.duration = duration
        let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.name = trimmed?.isEmpty == false ? trimmed : nil
    }

    public func validate(pricing: SessionPricing?, memberCount: Int) throws {
        guard memberCount > 0 else { throw ClientGroupError.keepGroupMember }
        if let pricing {
            guard memberCount <= pricing.maximumPeople else { throw ClientGroupError.capacityExceeded }
            guard pricing.durations.contains(duration) else { throw ClientGroupError.selectDuration }
        } else if !(1...1440).contains(duration) {
            throw ClientGroupError.selectDuration
        }
    }
}

public struct ClientGroup: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let revisionID: UUID
    public let members: [Client]
    public let defaults: GroupDefaults
    public let ownerID: UUID?

    public init(id: UUID, revisionID: UUID, members: [Client], defaults: GroupDefaults, ownerID: UUID?) {
        self.id = id
        self.revisionID = revisionID
        self.members = members
        self.defaults = defaults
        self.ownerID = ownerID
    }

    public var owner: Client? { members.first { $0.id == ownerID } }

    public var roster: GroupRoster {
        GroupRoster(id: id, members: members.map { .init(id: $0.id, name: $0.nickname ?? $0.name) }, customName: defaults.name)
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
    public let customName: String?

    public init(id: UUID, members: [Member], customName: String? = nil) {
        self.id = id
        self.members = members
        self.customName = customName
    }

    public var name: String { customName ?? members.map(\.name).joined(separator: " & ") }
}
