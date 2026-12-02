import CloudKit
import Foundation
import SlotItPoCDomain
import SlotItPoCStore

/// Development-container transport for the prototype. Every data record is addressed
/// in the zone selected for its generation, including retries of ordinary edits.
struct CloudKitRotationTransport: PracticeRotationTransport {
    static let recordsPerRequest = 100
    let database: CKDatabase
    let verifyAccount: @Sendable () async throws -> Void

    enum Failure: Error { case invalidBinding, changedHead, damagedRecord, missingResult }

    private static let control = CKRecordZone.ID(zoneName: "SlotItPoC-Control", ownerName: CKCurrentUserDefaultName)
    private static let headID = CKRecord.ID(recordName: "PracticeHead", zoneID: control)

    private static func zoneID(_ binding: PracticeZoneBinding) throws -> CKRecordZone.ID {
        let prefix = "SlotItPoC-Data-"
        guard binding.generation > 0, binding.zone.hasPrefix(prefix),
              UUID(uuidString: String(binding.zone.dropFirst(prefix.count))) != nil
        else { throw Failure.invalidBinding }
        return CKRecordZone.ID(zoneName: binding.zone, ownerName: CKCurrentUserDefaultName)
    }

    // A user purge or encryption key reset requires an owner decision, even on first launch.
    static func zoneIsMissing(_ error: CKError) -> Bool {
        error.code == .zoneNotFound && !RecordCodec.cloudKitKeychainReset(error.userInfo)
    }

    static func protectedOperation(_ record: CKRecord) -> Bool {
        record["payloadFormatVersion"] as? NSNumber == 2
            && record.encryptedValues["encryptedOperation"] is String
            && Set(record.allKeys()).subtracting(record.encryptedValues.allKeys())
                .isSubset(of: ["payloadFormatVersion", "transportGeneration", "isBaseline"])
    }

    func head() async throws -> PracticeHeadRevision? {
        try await verifyAccount()
        let record: CKRecord
        do { record = try await database.record(for: Self.headID) }
        catch let error as CKError where error.code == .unknownItem || Self.zoneIsMissing(error) { return nil }
        try await verifyAccount()
        guard record.recordType == "PracticeHead", let tag = record.recordChangeTag,
              let data = record.encryptedValues["headJSON"] as? Data,
              let head = try? JSONDecoder().decode(PracticeHead.self, from: data) else { throw RotationFailure.invalidHead }
        return PracticeHeadRevision(head: head, tag: Data(tag.utf8))
    }

    func publish(_ head: PracticeHead, replacing previous: PracticeHeadRevision?) async throws {
        try await verifyAccount()
        let record: CKRecord
        if let previous {
            record = try await database.record(for: Self.headID)
            guard record.recordType == "PracticeHead", let tag = record.recordChangeTag,
                  Data(tag.utf8) == previous.tag,
                  head.account == previous.head.account, head.practice == previous.head.practice
            else { throw Failure.changedHead }
        } else {
            _ = try await database.save(CKRecordZone(zoneID: Self.control))
            record = CKRecord(recordType: "PracticeHead", recordID: Self.headID)
        }
        record.encryptedValues["headJSON"] = try JSONEncoder().encode(head) as NSData
        try await saveNewOrUnchanged([record])
    }

    private func require(_ phase: PracticeHead.Phase, binding: PracticeZoneBinding) async throws {
        try Self.require(phase, binding: binding, observed: await head())
    }

    static func require(_ phase: PracticeHead.Phase, binding: PracticeZoneBinding, observed: PracticeHeadRevision?) throws {
        guard let current = observed?.head, current.phase == phase,
              (phase == .cutover ? current.prior : current.target) == binding
        else { throw RotationPreflightChanged(revision: observed) }
    }

    func createZone(_ binding: PracticeZoneBinding) async throws {
        let zone = try Self.zoneID(binding)
        try await require(.staging, binding: binding)
        _ = try await database.save(CKRecordZone(zoneID: zone))
    }

    func retireZone(_ binding: PracticeZoneBinding) async throws {
        let zone = try Self.zoneID(binding)
        try await require(.cutover, binding: binding)
        do { _ = try await database.deleteRecordZone(withID: zone) }
        catch let error as CKError where Self.zoneIsMissing(error) { return }
    }

    func contents(_ binding: PracticeZoneBinding) async throws -> PracticeZoneContents? {
        let zone = try Self.zoneID(binding)
        var result = PracticeZoneContents()
        var seen = Set<CKRecord.ID>()
        var token: CKServerChangeToken?
        repeat {
            try await verifyAccount()
            let page: (modificationResultsByID: [CKRecord.ID: Result<CKDatabase.RecordZoneChange.Modification, Error>],
                       deletions: [CKDatabase.RecordZoneChange.Deletion], changeToken: CKServerChangeToken, moreComing: Bool)
            do { page = try await database.recordZoneChanges(inZoneWith: zone, since: token) }
            catch let error as CKError where Self.zoneIsMissing(error) { return nil }
            guard page.deletions.isEmpty else { throw RotationFailure.damagedTarget }
            for (id, change) in page.modificationResultsByID {
                let record = try change.get().record
                guard id.zoneID == zone, record.recordID == id, seen.insert(id).inserted,
                      let decoded = RecordCodec.decode(record) else { throw RotationFailure.damagedTarget }
                if case .generation = decoded.record {
                    guard id.recordName == PoCConstants.generationRecordName,
                          decoded.record == Self.manifest(binding) else { throw RotationFailure.damagedTarget }
                    result.manifest = decoded.record
                } else {
                    guard Self.protectedOperation(record), let opID = decoded.record.opId, let raw = decoded.rawPayload,
                          let baseline = Self.baselineFlag(record, binding: binding) else { throw RotationFailure.damagedTarget }
                    result.raw[opID] = raw
                    if baseline { result.baseline.append(decoded.record) }
                    else { result.later.append(decoded.record) }
                }
            }
            token = page.moreComing ? page.changeToken : nil
        } while token != nil
        try await verifyAccount()
        return result
    }

    private static func manifest(_ binding: PracticeZoneBinding) -> SyncRecord {
        .generation(generation: binding.generation, contentHash: binding.digest, opCount: binding.count)
    }

    func writeManifest(_ binding: PracticeZoneBinding) async throws {
        let zone = try Self.zoneID(binding)
        try await require(.staging, binding: binding)
        let record = RecordCodec.generationRecord(generation: binding.generation, contentHash: binding.digest,
                                                 opCount: binding.count, zoneID: zone, systemFields: nil)
        try await saveImmutable([record])
    }

    private static func baselineFlag(_ record: CKRecord, binding: PracticeZoneBinding) -> Bool? {
        guard record["transportGeneration"] as? NSNumber == NSNumber(value: binding.generation),
              let flag = record["isBaseline"] as? NSNumber, flag == 1 || flag == 0 else { return nil }
        return flag.boolValue
    }

    func stage(_ snapshot: SnapshotEnvelope, in binding: PracticeZoneBinding) async throws {
        try snapshot.verified()
        guard snapshot.opCount == binding.count, snapshot.contentHash == binding.digest else { throw Failure.invalidBinding }
        let ops = snapshot.appointmentOps.map(SyncRecord.appointment) + snapshot.ledgerOps.map(SyncRecord.ledger)
        _ = try await send(ops, raw: snapshot.rawPayloads, in: binding, baseline: true)
    }

    func sendOrdinary(_ records: [SyncRecord], raw: [UUID: String], in binding: PracticeZoneBinding,
                      reserve: @escaping ReserveOrdinaryUpload) async throws -> [UUID] {
        guard records.allSatisfy({ $0.authoredGeneration == binding.generation }) else { throw Failure.invalidBinding }
        return try await send(records, raw: raw, in: binding, baseline: false, reserve: reserve)
    }

    private func send(_ records: [SyncRecord], raw: [UUID: String], in binding: PracticeZoneBinding, baseline: Bool,
                      reserve: ReserveOrdinaryUpload? = nil) async throws -> [UUID] {
        var saved: [UUID] = []
        let zone = try Self.zoneID(binding)
        for start in stride(from: 0, to: records.count, by: Self.recordsPerRequest) {
            let batch = try records[start..<min(start + Self.recordsPerRequest, records.count)].map { fact in
                let record: CKRecord
                let bytes: String
                switch fact {
                case .appointment(let op):
                    bytes = try raw[op.opId] ?? SnapshotEnvelope.payload(op)
                    record = RecordCodec.appointmentRecord(op, zoneID: zone, systemFields: nil, rawPayload: bytes)
                case .ledger(let op):
                    bytes = try raw[op.opId] ?? SnapshotEnvelope.payload(op)
                    record = RecordCodec.ledgerRecord(op, zoneID: zone, systemFields: nil, rawPayload: bytes)
                case .generation: throw Failure.damagedRecord
                }
                guard let decoded = RecordCodec.decode(record), decoded.record == fact, decoded.rawPayload?.utf8.elementsEqual(bytes.utf8) == true
                else { throw Failure.damagedRecord }
                record["transportGeneration"] = NSNumber(value: binding.generation)
                record["isBaseline"] = NSNumber(value: baseline)
                return record
            }
            try await require(baseline ? .staging : .active, binding: binding)
            let accepted = try await saveImmutable(batch, reserve: reserve)
            saved.append(contentsOf: accepted.compactMap { UUID(uuidString: $0.recordName) })
        }
        return saved
    }

    /// A lost acknowledgement is safe to retry. A different existing payload
    /// is a collision, even if its known Swift fields happen to decode alike.
    @discardableResult private func saveImmutable(_ records: [CKRecord], reserve: ReserveOrdinaryUpload? = nil)
        async throws -> [CKRecord.ID] {
        try await verifyAccount()
        let fetched = try await database.records(for: records.map(\.recordID))
        var missing: [CKRecord] = []
        var accepted: [CKRecord.ID] = []
        for record in records {
            guard let result = fetched[record.recordID] else { throw Failure.missingResult }
            do {
                let stored = try result.get()
                guard stored.recordType == "PracticeGeneration" || Self.protectedOperation(stored) else {
                    throw Failure.damagedRecord
                }
                guard let decoded = RecordCodec.decode(stored), let proposed = RecordCodec.decode(record),
                      decoded.record == proposed.record,
                      decoded.rawPayload.map({ Data($0.utf8) }) == proposed.rawPayload.map({ Data($0.utf8) }),
                      stored.recordType == record.recordType, stored.recordID == record.recordID,
                      stored["isBaseline"] as? NSNumber == record["isBaseline"] as? NSNumber,
                      stored["transportGeneration"] as? NSNumber == record["transportGeneration"] as? NSNumber
                else { throw Failure.damagedRecord }
                accepted.append(record.recordID)
            } catch let error as CKError where error.code == .unknownItem {
                missing.append(record)
            }
        }
        if !missing.isEmpty { accepted += try await saveNewOrUnchanged(missing, reserve: reserve) }
        return accepted
    }

    @discardableResult private func saveNewOrUnchanged(_ records: [CKRecord], reserve: ReserveOrdinaryUpload? = nil)
        async throws -> [CKRecord.ID] {
        try await verifyAccount()
        let sending: [CKRecord]
        if let reserve {
            let ids = records.compactMap { UUID(uuidString: $0.recordID.recordName) }
            guard ids.count == records.count else { throw Failure.damagedRecord }
            let pending = try reserve(ids)
            sending = zip(records, ids).compactMap { pending.contains($1) ? $0 : nil }
        } else {
            sending = records
        }
        guard !sending.isEmpty else { return [] }
        let changes = try await database.modifyRecords(saving: sending, deleting: [],
                                                       savePolicy: .ifServerRecordUnchanged, atomically: true)
        for record in sending {
            guard let result = changes.saveResults[record.recordID] else { throw Failure.missingResult }
            _ = try result.get()
        }
        try await verifyAccount()
        return sending.map(\.recordID)
    }
}
