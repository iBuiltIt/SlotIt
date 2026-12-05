import CryptoKit
import Foundation
import GRDB
import SlotItDomain

/// Device-only proof of standalone purchases in the installed baseline.
struct PracticeDirectPrepaidBaselineMembership: Codable {
    static let migration = "verified-direct-prepaid-baseline-membership"

    private let binding: PracticeSyncBinding
    private let purchases: [UUID: Data]
    private let revisionDependencies: [UUID: Data]?
    private let ordinaryPaidClaims: [UUID: Data]?

    static func migrate(_ db: Database) throws {
        try db.execute(sql: "ALTER TABLE practice_sync_state ADD COLUMN direct_prepaid_baseline_membership BLOB")
    }

    static func purchase(in entry: LedgerEntry) -> GroupPackagePurchase? {
        guard PracticeLedgerSyncWire.isPersonalPurchase(entry), case .groupPurchase(let purchase) = entry.fact,
              purchase.package.people == 1 else { return nil }
        return purchase
    }

    static func record(_ baseline: PracticeSyncBaseline, for binding: PracticeSyncBinding, in db: Database) throws {
        try PracticeBookingSync.requireBinding(binding, in: db)
        guard baseline.digest == binding.generation.baselineDigest,
              baseline.operations.count == binding.generation.baselineCount
        else { throw PracticeSyncError.invalidBaseline }
        let purchases = try PracticeStore.standalonePackagePurchases(in: baseline)
        let unused = Dictionary(uniqueKeysWithValues: purchases.unusedSolo.map { ($0.id, digest($0.payload)) })
        let history = Dictionary(uniqueKeysWithValues: purchases.revisionDependencies.map { ($0.id, digest($0.payload)) })
        let claims = Dictionary(uniqueKeysWithValues: purchases.ordinaryPaidClaims.map { ($0.id, digest($0.payload)) })
        let data = unused.isEmpty && history.isEmpty ? nil : try JSONEncoder().encode(Self(binding: binding,
            purchases: unused, revisionDependencies: history.isEmpty ? nil : history, ordinaryPaidClaims: claims.isEmpty ? nil : claims))
        try db.execute(sql: "UPDATE practice_sync_state SET direct_prepaid_baseline_membership = ? WHERE id = 1",
                       arguments: [data])
    }

    static func confirms(_ purchase: PracticeLedgerSyncWire.Record, for binding: PracticeSyncBinding,
                         in db: Database) throws -> Bool {
        try PracticeBookingSync.requireBinding(binding, in: db)
        guard Self.purchase(in: purchase.entry) != nil,
              let data = try Data.fetchOne(db, sql: "SELECT direct_prepaid_baseline_membership FROM practice_sync_state WHERE id = 1")
        else { return false }
        let proof = try JSONDecoder().decode(Self.self, from: data)
        return proof.binding == binding && proof.purchases[purchase.id] == digest(purchase.payload)
    }

    static func confirmsRevisionDependency(_ record: PracticeLedgerSyncWire.Record, for binding: PracticeSyncBinding,
                                           in db: Database) throws -> Bool {
        try PracticeBookingSync.requireBinding(binding, in: db)
        guard let data = try Data.fetchOne(db, sql: "SELECT direct_prepaid_baseline_membership FROM practice_sync_state WHERE id = 1")
        else { return false }
        let proof = try JSONDecoder().decode(Self.self, from: data)
        return proof.binding == binding && proof.revisionDependencies?[record.id] == digest(record.payload)
    }

    static func confirmsOrdinaryPaidClaim(_ record: PracticeLedgerSyncWire.Record, for binding: PracticeSyncBinding,
                                          in db: Database) throws -> Bool {
        try PracticeBookingSync.requireBinding(binding, in: db)
        guard let data = try Data.fetchOne(db, sql: "SELECT direct_prepaid_baseline_membership FROM practice_sync_state WHERE id = 1")
        else { return false }
        let proof = try JSONDecoder().decode(Self.self, from: data)
        return proof.binding == binding && proof.ordinaryPaidClaims?[record.id] == digest(record.payload)
    }

    private static func digest(_ payload: Data) -> Data { Data(SHA256.hash(data: payload)) }
}

extension PracticeStore {
    /// Backfill an already accepted generation from an authenticated download of its baseline.
    func refreshDirectPrepaidBaselineMembership(from download: PracticeSyncDownload) throws {
        let binding = download.binding
        guard let active = download.activeHead, active.head.practiceID == binding.practiceID,
              active.head.phase == .active(binding.generation) else { throw PracticeSyncError.invalidBaseline }
        try active.verify(for: binding.account)
        try db.write { db in
            try PracticeBookingSync.requireActiveBinding(binding, in: db)
            try PracticeDirectPrepaidBaselineMembership.record(download.baseline, for: binding, in: db)
        }
    }
}
