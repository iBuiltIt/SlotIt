import Foundation

public enum PracticeSyncError: Error, Equatable, Sendable {
    case wrongAccount, wrongPractice, invalidHead, missingHead, headChanged
    case invalidBaseline, operationIdentityCollision, missingZone
    case cloudDataPurged, cloudEncryptionReset
    case initializationUnavailable, initializationInProgress, sourceChanged
}

public struct PracticeSyncAccount: Codable, Equatable, Hashable, Sendable {
    public enum Environment: String, Codable, Sendable {
        case development, production
    }

    public let containerIdentifier: String
    public let environment: Environment
    public let userRecordName: String
    public let developmentScope: UUID?

    public init(containerIdentifier: String, environment: Environment, userRecordName: String,
                developmentScope: UUID? = nil) {
        self.containerIdentifier = containerIdentifier
        self.environment = environment
        self.userRecordName = userRecordName
        self.developmentScope = developmentScope
    }
}

public struct PracticeSyncZoneID: Codable, Equatable, Hashable, Sendable {
    private static let prefix = "SlotIt-Data-"

    public let zoneName: String
    public let ownerName: String

    public init(ownerName: String, id: UUID = UUID()) {
        self.zoneName = Self.prefix + id.uuidString.lowercased()
        self.ownerName = ownerName
    }

    var isValid: Bool {
        zoneName.hasPrefix(Self.prefix) && !ownerName.isEmpty
            && UUID(uuidString: String(zoneName.dropFirst(Self.prefix.count))) != nil
    }
}

public struct PracticeSyncGeneration: Codable, Equatable, Sendable {
    public let number: Int
    public let zone: PracticeSyncZoneID
    public let baselineCount: Int
    public let baselineDigest: String
    public let discardUnsentThroughGeneration: Int?

    init(number: Int, zone: PracticeSyncZoneID, baseline: PracticeSyncBaseline,
         discardUnsentThroughGeneration: Int? = nil) {
        self.number = number
        self.zone = zone
        self.baselineCount = baseline.operations.count
        self.baselineDigest = baseline.digest
        self.discardUnsentThroughGeneration = discardUnsentThroughGeneration
    }

    var isValid: Bool {
        let digest = baselineDigest.utf8
        return number > 0 && zone.isValid && baselineCount >= 0 && digest.count == 64
            && (discardUnsentThroughGeneration.map { $0 > 0 && $0 < number } ?? true)
            && digest.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
}

public struct PracticeSyncHead: Codable, Equatable, Sendable {
    public struct Attempt: Codable, Equatable, Sendable {
        public let id: UUID
        public let target: PracticeSyncGeneration
        public let prior: PracticeSyncGeneration?
    }

    public enum Disposition: Codable, Equatable, Sendable {
        case aborted(UUID)
        case published(UUID)
    }

    public enum Phase: Codable, Equatable, Sendable {
        case uninitialized
        case staging(Attempt)
        case cutover(Attempt)
        case active(PracticeSyncGeneration)
    }

    public let version: Int
    public let account: PracticeSyncAccount
    public let practiceID: UUID
    public let phase: Phase
    public let highestAllocatedGeneration: Int
    public let latestDisposition: Disposition?

    init(account: PracticeSyncAccount, practiceID: UUID, phase: Phase,
         highestAllocatedGeneration: Int, latestDisposition: Disposition? = nil) {
        self.version = 1
        self.account = account
        self.practiceID = practiceID
        self.phase = phase
        self.highestAllocatedGeneration = highestAllocatedGeneration
        self.latestDisposition = latestDisposition
    }

    public func verify(for account: PracticeSyncAccount) throws {
        guard self.account == account else { throw PracticeSyncError.wrongAccount }
        guard version == 1, highestAllocatedGeneration >= 0 else { throw PracticeSyncError.invalidHead }
        switch phase {
        case .uninitialized:
            if highestAllocatedGeneration == 0, latestDisposition == nil { return }
            if highestAllocatedGeneration > 0, case .aborted = latestDisposition { return }
        case .staging(let attempt), .cutover(let attempt):
            guard attempt.target.isValid, attempt.target.number == highestAllocatedGeneration,
                  latestDisposition == nil else { throw PracticeSyncError.invalidHead }
            if let prior = attempt.prior {
                guard prior.isValid, prior.number < attempt.target.number, prior.zone != attempt.target.zone,
                      attempt.target.discardUnsentThroughGeneration == prior.number
                      || attempt.target.discardUnsentThroughGeneration == prior.discardUnsentThroughGeneration
                else { throw PracticeSyncError.invalidHead }
            } else if attempt.target.discardUnsentThroughGeneration != nil {
                throw PracticeSyncError.invalidHead
            }
            return
        case .active(let generation):
            guard generation.isValid else { throw PracticeSyncError.invalidHead }
            if generation.number == highestAllocatedGeneration, case .published = latestDisposition { return }
            if generation.number < highestAllocatedGeneration, case .aborted = latestDisposition { return }
        }
        throw PracticeSyncError.invalidHead
    }

    func replacingPhase(_ phase: Phase, disposition: Disposition? = nil) -> Self {
        Self(account: account, practiceID: practiceID, phase: phase,
             highestAllocatedGeneration: highestAllocatedGeneration, latestDisposition: disposition)
    }
}

public struct PracticeSyncHeadRevision: Codable, Equatable, Sendable {
    public let head: PracticeSyncHead
    public let changeTag: String

    public init(head: PracticeSyncHead, changeTag: String) {
        self.head = head
        self.changeTag = changeTag
    }

    public func verify(for account: PracticeSyncAccount) throws {
        guard !changeTag.isEmpty else { throw PracticeSyncError.invalidHead }
        try head.verify(for: account)
    }
}

public struct PracticeSyncBinding: Codable, Equatable, Sendable {
    public let account: PracticeSyncAccount
    public let practiceID: UUID
    public let generation: PracticeSyncGeneration

    public init(account: PracticeSyncAccount, practiceID: UUID, generation: PracticeSyncGeneration) {
        self.account = account
        self.practiceID = practiceID
        self.generation = generation
    }

    public func address(for operationID: UUID) -> PracticeSyncRecordAddress {
        PracticeSyncRecordAddress(account: account, practiceID: practiceID, generation: generation.number,
                                  zone: generation.zone, recordName: operationID.uuidString.lowercased())
    }
}

public struct PracticeSyncRecordAddress: Codable, Equatable, Hashable, Sendable {
    public let account: PracticeSyncAccount
    public let practiceID: UUID
    public let generation: Int
    public let zone: PracticeSyncZoneID
    public let recordName: String

    /// Acknowledgments must be compared using the original request address.
    public func matchesAcknowledgment(_ address: Self) -> Bool { self == address }
}
