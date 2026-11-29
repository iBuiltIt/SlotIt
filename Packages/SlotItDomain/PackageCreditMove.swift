import Foundation

public struct PackageCreditMove: Equatable, Codable, Sendable {
    public let sourceID: UUID
    public let sourceGroupID: UUID?
    public let recipientID: UUID
    public let date: String
    public let package: GroupPackage
    public let allocations: [UUID: Int]
    public let sourceName: String
    public let recipientName: String

    package init(sourceID: UUID, sourceGroupID: UUID?, recipientID: UUID, date: String,
                 package: GroupPackage, allocations: [UUID: Int], sourceName: String, recipientName: String) {
        self.sourceID = sourceID
        self.sourceGroupID = sourceGroupID
        self.recipientID = recipientID
        self.date = date
        self.package = package
        self.allocations = allocations
        self.sourceName = sourceName
        self.recipientName = recipientName
    }

    public var sessions: Int { allocations.values.reduce(0, +) }

    package var isValid: Bool {
        guard sourceID != recipientID, sourceGroupID == nil || sourceGroupID == sourceID,
              (1...1440).contains(package.duration), package.people > 0, !allocations.isEmpty,
              !sourceName.isEmpty, !recipientName.isEmpty else { return false }
        let limit = GroupPackagePurchase.sessionCounts.upperBound
        var remaining = limit
        for count in allocations.values {
            guard count > 0, count <= remaining else { return false }
            remaining -= count
        }
        return true
    }
}

extension LedgerEntry {
    package var packageRecord: GroupPurchaseRecord? {
        switch fact {
        case .groupPurchase(let purchase):
            return .init(id: id, purchase: purchase, recordedAt: recordedAt)
        case .packageCreditMove(let move) where move.isValid:
            guard let credit = GroupPackagePurchase.movedCredit(move) else { return nil }
            return .init(id: id, purchase: credit, recordedAt: recordedAt, isMovedCredit: true)
        default:
            return nil
        }
    }
}

package struct PackageCreditProjection {
    package private(set) var records: [UUID: GroupPurchaseRecord]
    package private(set) var reserved: [UUID: Int] = [:]
    package private(set) var applied: Set<UUID> = []

    package init(entries: [LedgerEntry], excluding: Set<UUID>) {
        records = Dictionary(uniqueKeysWithValues: entries.compactMap { entry in
            guard case .groupPurchase = entry.fact, let record = entry.packageRecord else { return nil }
            return (entry.id, record)
        })
        var pending = entries.filter {
            if case .packageCreditMove = $0.fact { return !excluding.contains($0.id) }
            return false
        }.sorted { ($0.recordedAt, $0.id.uuidString) < ($1.recordedAt, $1.id.uuidString) }
        while !pending.isEmpty {
            var waiting: [LedgerEntry] = []
            for entry in pending {
                guard case .packageCreditMove(let move) = entry.fact, let incoming = entry.packageRecord else { continue }
                if move.allocations.keys.contains(where: { records[$0] == nil }) {
                    waiting.append(entry)
                    continue
                }
                guard move.allocations.allSatisfy({ id, count in
                    guard let record = records[id] else { return false }
                    return record.purchase.groupID == move.sourceID && record.purchase.package == move.package &&
                        count <= record.purchase.sessions - reserved[id, default: 0]
                }) else { continue }
                for (id, count) in move.allocations { reserved[id, default: 0] += count }
                records[entry.id] = incoming
                applied.insert(entry.id)
            }
            guard waiting.count < pending.count else { break }
            pending = waiting
        }
    }
}

package func permitsSharedCredit(_ record: GroupPurchaseRecord, group: GroupRoster) -> Bool {
    let purchase = record.purchase
    return group.members.contains { $0.id == purchase.groupID } &&
        (purchase.sharedGroupID != nil || record.isMovedCredit)
}
