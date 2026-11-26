import Foundation
import GRDB
import SlotItDomain

public enum GroupPurchaseSaveResult: Equatable, Sendable {
    case recorded
    case review(GroupPurchaseOffer)
}

extension PracticeStore {
    public func groupPurchaseOffer(for memberID: UUID) throws -> GroupPurchaseOffer {
        try db.read { try groupPurchaseOffer(for: memberID, in: $0) }
    }

    public func groupPurchaseHistory(groupID: UUID) throws -> [GroupPurchaseRecord] {
        try groupPackages(groupID: groupID).history
    }

    public func groupPackages(groupID: UUID) throws -> (history: [GroupPurchaseRecord], balances: [GroupPackage: Int]) {
        try db.read { db in
            let snapshot = try ledgerSnapshot(db)
            let purchases = snapshot.groupPurchases.filter { $0.purchase.groupID == groupID }
            let balances = purchases.reduce(into: [GroupPackage: Int]()) { balances, record in
                balances[record.purchase.package, default: 0] += snapshot.groupAttendance.remaining(in: record)
            }
            return (purchases.reversed().sorted { $0.purchase.date > $1.purchase.date }, balances)
        }
    }

    @discardableResult
    public func recordGroupPurchase(_ purchase: GroupPackagePurchase, for memberID: UUID,
                                    id: UUID = UUID()) throws -> GroupPurchaseSaveResult {
        try db.write { db in
            let snapshot = try ledgerSnapshot(db)
            let fact = LedgerEntry.Fact.groupPurchase(purchase)
            if let saved = snapshot.byID[id] {
                guard saved.clientID == nil, saved.fact == fact else { throw AttendanceError.invalidEntry }
                return .recorded
            }
            let offer = try groupPurchaseOffer(for: memberID, snapshot: snapshot, in: db)
            guard offer.group.id == purchase.groupID else { throw ClientGroupError.groupChanged }
            guard purchase == offer.quote(purchase.package, sessions: purchase.sessions, date: purchase.date)
            else { return .review(offer) }
            let entry = LedgerEntry(id: id, clientID: nil, recordedAt: now(), fact: fact)
            try validateLedgerEntry(entry, in: db)
            try LedgerRecords.append(entry, in: db)
            return .recorded
        }
    }

    private func groupPurchaseOffer(for memberID: UUID, snapshot: LedgerSnapshot? = nil,
                                    in db: Database) throws -> GroupPurchaseOffer {
        guard let groupID = try UUID.fetchOne(db, sql: "SELECT group_id FROM client_group_member WHERE client_id = ?",
                                              arguments: [memberID]) else { throw ClientGroupError.groupChanged }
        let group = try clientGroup(groupID, in: db)
        let pricing = try sessionPricing(from: snapshot ?? ledgerSnapshot(db)).settings
        return GroupPurchaseOffer(group: group, pricing: pricing)
    }
}
