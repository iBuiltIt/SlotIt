import CloudKit
import Foundation
import OSLog
import SlotItStore

public enum CloudKitPracticeSyncError: Error, Equatable, Sendable {
    case accountUnavailable(CKAccountStatus)
    case missingResult
}

/// The app supplies its separately provisioned development container. All
/// requests go to the private database and use a zone owned by the verified user.
public struct CloudKitPracticeSyncTransport: PracticeSyncRestoreTransport {
    private static let logger = Logger(subsystem: "dev.slotit.DevelopmentSync", category: "Download")
    private static let recordsPerRequest = 100
    private let containerIdentifier: String
    private let environment: PracticeSyncAccount.Environment
    private let developmentScope: UUID?
    private let container: CKContainer
    private let database: CKDatabase

    public init(containerIdentifier: String, environment: PracticeSyncAccount.Environment, developmentScope: UUID? = nil) {
        self.containerIdentifier = containerIdentifier
        self.environment = environment
        self.developmentScope = developmentScope
        let container = CKContainer(identifier: containerIdentifier)
        self.container = container
        self.database = container.privateCloudDatabase
    }

    public func verifiedAccount() async throws -> PracticeSyncAccount {
        try Task.checkCancellation()
        let status = try await container.accountStatus()
        guard status == .available else { throw CloudKitPracticeSyncError.accountUnavailable(status) }
        return try await currentUserAccount()
    }

    /// Identity alone can corroborate a local copy. Cloud operations still
    /// require the full account status check in verifiedAccount().
    func currentUserAccount() async throws -> PracticeSyncAccount {
        try Task.checkCancellation()
        let user = try await container.userRecordID().recordName
        guard !user.isEmpty, user != CKCurrentUserDefaultName else { throw PracticeSyncError.wrongAccount }
        return PracticeSyncAccount(containerIdentifier: containerIdentifier, environment: environment,
                                   userRecordName: user, developmentScope: developmentScope)
    }

    public func head(for account: PracticeSyncAccount) async throws -> PracticeSyncHeadRevision? {
        try await readHead(for: account).map {
            try CloudKitPracticeRecordCodec.readHead($0, for: account, allowsCurrentOwnerAlias: true)
        }
    }

    public func saveHead(_ head: PracticeSyncHead, replacing previous: PracticeSyncHeadRevision?) async throws {
        try head.verify(for: head.account)
        let current = try await readHead(for: head.account)
        let revision = try current.map { try CloudKitPracticeRecordCodec.readHead($0, for: head.account) }
        guard revision == previous else { throw PracticeSyncError.headChanged }
        if let revision {
            guard revision.head.practiceID == head.practiceID else { throw PracticeSyncError.wrongPractice }
        } else {
            let control = CloudKitPracticeRecordCodec.headID(for: head.account).zoneID
            try await ensureZone(control, for: head.account)
        }
        let record = try CloudKitPracticeRecordCodec.headRecord(head, updating: current)
        try await save([record], for: head.account)
    }

    public func createStagingZone(_ binding: PracticeSyncBinding, under staging: PracticeSyncHeadRevision) async throws {
        try await verifyStaging(staging, for: binding)
        try await ensureZone(CloudKitPracticeRecordCodec.zoneID(binding.generation.zone), for: binding.account)
    }

    public func saveBaseline(_ baseline: PracticeSyncBaseline, in binding: PracticeSyncBinding,
                             under staging: PracticeSyncHeadRevision) async throws {
        guard baseline.digest == binding.generation.baselineDigest,
              baseline.operations.count == binding.generation.baselineCount else { throw PracticeSyncError.invalidBaseline }
        for offset in stride(from: 0, to: baseline.operations.count, by: Self.recordsPerRequest) {
            let end = min(offset + Self.recordsPerRequest, baseline.operations.count)
            let records = try baseline.operations[offset..<end].map { operation in
                let entry = PracticeSyncStoredOperation(operation: operation, address: binding.address(for: operation.id),
                                                        isBaseline: true)
                return try CloudKitPracticeRecordCodec.operationRecord(entry)
            }
            try await saveImmutable(records, in: binding, under: staging)
        }
    }

    public func saveManifest(_ manifest: PracticeSyncManifest, under staging: PracticeSyncHeadRevision) async throws {
        let record = try CloudKitPracticeRecordCodec.manifestRecord(manifest)
        try await saveImmutable([record], in: manifest.binding, under: staging)
    }

    public func contents(of binding: PracticeSyncBinding) async throws -> PracticeSyncZoneContents? {
        let zone = try dataZone(for: binding)
        var token: CKServerChangeToken?
        var manifest: PracticeSyncManifest?
        var operations: [PracticeSyncStoredOperation] = []
        var seen: Set<String> = []

        repeat {
            try await requireAccount(binding.account)
            let page = try await changes(in: zone, since: token)
            try await requireAccount(binding.account)
            guard let page else { return nil }
            guard page.deletions.isEmpty else {
                Self.logger.error("The data zone reported \(page.deletions.count, privacy: .public) deleted records.")
                throw PracticeSyncError.invalidBaseline
            }
            for (id, result) in page.modificationResultsByID {
                let record = try result.get().record
                guard CloudKitPracticeRecordCodec.receivedZone(id.zoneID, matches: zone),
                      CloudKitPracticeRecordCodec.receivedZone(record.recordID.zoneID, matches: zone),
                      record.recordID.recordName == id.recordName, seen.insert(id.recordName).inserted else {
                    Self.logger.error("The data zone returned an inconsistent record identifier.")
                    throw PracticeSyncError.invalidBaseline
                }
                switch try CloudKitPracticeRecordCodec.readEntry(record, for: binding) {
                case .manifest(let value): manifest = value
                case .operation(let value): operations.append(value)
                }
            }
            if page.moreComing, page.changeToken == token { throw CloudKitPracticeSyncError.missingResult }
            token = page.moreComing ? page.changeToken : nil
        } while token != nil

        Self.logger.info("Read \(operations.count, privacy: .public) operations. Manifest present: \(manifest != nil, privacy: .public).")
        return PracticeSyncZoneContents(manifest: manifest, operations: operations)
    }

    public func retire(_ command: PracticeSyncRestoreRetirement) async throws {
        let binding = command.binding
        let zone = try dataZone(for: binding)
        let current = try await head(for: binding.account)
        try command.verify(against: current, verifiedAccount: binding.account)
        try Task.checkCancellation()
        do {
            let removed = try await database.deleteRecordZone(withID: zone)
            guard CloudKitPracticeRecordCodec.receivedZone(removed, matches: zone)
            else { throw PracticeSyncError.wrongAccount }
        } catch let error as CKError {
            // A retry can reach the same Cutover after the prior zone was retired.
            guard try isMissing(error) else { throw error }
        }
        try await requireAccount(binding.account)
    }

    private func readHead(for account: PracticeSyncAccount) async throws -> CKRecord? {
        try await requireAccount(account)
        let record: CKRecord?
        do { record = try await database.record(for: CloudKitPracticeRecordCodec.headID(for: account)) }
        catch let error as CKError {
            guard try isMissing(error, allowUnknownItem: true) else { throw error }
            record = nil
        }
        try await requireAccount(account)
        return record
    }

    private typealias ZoneChanges = (
        modificationResultsByID: [CKRecord.ID: Result<CKDatabase.RecordZoneChange.Modification, any Error>],
        deletions: [CKDatabase.RecordZoneChange.Deletion], changeToken: CKServerChangeToken, moreComing: Bool
    )

    private func changes(in zone: CKRecordZone.ID, since token: CKServerChangeToken?) async throws -> ZoneChanges? {
        do { return try await database.recordZoneChanges(inZoneWith: zone, since: token) }
        catch let error as CKError {
            guard try isMissing(error) else { throw error }
            return nil
        }
    }

    private func ensureZone(_ zone: CKRecordZone.ID, for account: PracticeSyncAccount) async throws {
        try await requireAccount(account)
        do {
            let found = try await database.recordZone(for: zone)
            guard found.zoneID == zone else { throw PracticeSyncError.wrongAccount }
        } catch let error as CKError {
            guard try isMissing(error, allowUnknownItem: true) else { throw error }
            try await requireAccount(account)
            let created = try await database.save(CKRecordZone(zoneID: zone))
            guard created.zoneID == zone else { throw PracticeSyncError.wrongAccount }
        }
        try await requireAccount(account)
    }

    private func dataZone(for binding: PracticeSyncBinding) throws -> CKRecordZone.ID {
        guard binding.generation.zone.ownerName == binding.account.userRecordName else { throw PracticeSyncError.wrongAccount }
        return CloudKitPracticeRecordCodec.zoneID(binding.generation.zone)
    }

    private func verifyStaging(_ staging: PracticeSyncHeadRevision, for binding: PracticeSyncBinding) async throws {
        _ = try dataZone(for: binding)
        guard case .staging(let attempt) = staging.head.phase, attempt.target == binding.generation,
              staging.head.practiceID == binding.practiceID, try await head(for: binding.account) == staging
        else { throw PracticeSyncError.headChanged }
    }

    private func saveImmutable(_ records: [CKRecord], in binding: PracticeSyncBinding,
                               under staging: PracticeSyncHeadRevision) async throws {
        try await verifyStaging(staging, for: binding)
        let existing = try await database.records(for: records.map(\.recordID))
        var missing: [CKRecord] = []
        for record in records {
            guard let result = existing[record.recordID] else { throw CloudKitPracticeSyncError.missingResult }
            do {
                let stored = try result.get()
                guard CloudKitPracticeRecordCodec.receivedRecord(stored.recordID, matches: record.recordID),
                      try CloudKitPracticeRecordCodec.readEntry(stored, for: binding)
                        == CloudKitPracticeRecordCodec.readEntry(record, for: binding)
                else { throw PracticeSyncError.operationIdentityCollision }
            } catch let error as CKError {
                guard try isMissing(error, allowUnknownItem: true), error.code == .unknownItem else { throw error }
                missing.append(record)
            }
        }
        try await verifyStaging(staging, for: binding)
        if !missing.isEmpty { try await save(missing, for: binding.account) }
    }

    private func save(_ records: [CKRecord], for account: PracticeSyncAccount) async throws {
        try await requireAccount(account)
        let results: [CKRecord.ID: Result<CKRecord, any Error>]
        do {
            results = try await database.modifyRecords(saving: records, deleting: [], savePolicy: .ifServerRecordUnchanged,
                                                       atomically: true).saveResults
        } catch let error as CKError {
            try checkForDataLoss(error)
            throw error
        }
        try await requireAccount(account)
        for record in records {
            guard let outcome = results[record.recordID] else { throw CloudKitPracticeSyncError.missingResult }
            do {
                guard try outcome.get().recordID == record.recordID else { throw CloudKitPracticeSyncError.missingResult }
            } catch let error as CKError {
                try checkForDataLoss(error)
                throw error
            }
        }
    }

    private func requireAccount(_ account: PracticeSyncAccount) async throws {
        guard account == (try await verifiedAccount()) else { throw PracticeSyncError.wrongAccount }
    }

    private func isMissing(_ error: CKError, allowUnknownItem: Bool = false) throws -> Bool {
        try checkForDataLoss(error)
        return error.code == .zoneNotFound || (allowUnknownItem && error.code == .unknownItem)
    }

    private func checkForDataLoss(_ error: CKError) throws {
        if error.userInfo[CKErrorUserDidResetEncryptedDataKey] != nil { throw PracticeSyncError.cloudEncryptionReset }
        if error.code == .userDeletedZone { throw PracticeSyncError.cloudDataPurged }
        for partial in error.partialErrorsByItemID?.values ?? [:].values {
            if let cloudError = partial as? CKError { try checkForDataLoss(cloudError) }
        }
    }
}
