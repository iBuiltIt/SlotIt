import Foundation
import GRDB
import SlotItDomain

public enum GroupPurchaseSaveResult: Equatable, Sendable {
    case recorded
    case review(GroupPurchaseOffer)
}

public enum PackagePurchaseAccount: Hashable, Sendable {
    case personal(UUID)
    case group(UUID)

    public var id: UUID {
        switch self {
        case .personal(let id), .group(let id): id
        }
    }
}

extension PracticeStore {
    private enum PurchaseTarget {
        case member(UUID, personal: Bool)
        case account(PackagePurchaseAccount)
    }

    public func groupPurchaseOffer(for memberID: UUID, personal: Bool = false) throws -> GroupPurchaseOffer {
        try db.read { try groupPurchaseOffer(for: .member(memberID, personal: personal), in: $0) }
    }

    public func packagePurchaseOffer(for account: PackagePurchaseAccount) throws -> GroupPurchaseOffer {
        try db.read { try groupPurchaseOffer(for: .account(account), in: $0) }
    }

    public func groupPurchaseHistory(groupID: UUID) throws -> [GroupPurchaseRecord] {
        try groupPackages(groupID: groupID).history
    }

    public func groupPackages(groupID: UUID) throws -> (history: [GroupPurchaseRecord], balances: [GroupPackage: Int]) {
        try db.read { db in
            let snapshot = try ledgerSnapshot(db)
            return packageHistory(snapshot.groupPurchases.filter { $0.purchase.groupID == groupID }) {
                snapshot.groupAttendance.remaining(in: $0)
            }
        }
    }

    public func soloPackages(clientID: UUID) throws -> (history: [GroupPurchaseRecord], balances: [GroupPackage: Int]) {
        try db.read { db in
            let snapshot = try ledgerSnapshot(db)
            return packageHistory(snapshot.soloPurchases[clientID, default: []]) {
                snapshot.remainingSoloSessions(in: $0)
            }
        }
    }

    public func soloPackageBalances() throws -> [UUID: [GroupPackage: Int]] {
        try db.read { db in
            let snapshot = try ledgerSnapshot(db)
            return snapshot.soloPurchases.mapValues { purchases in
                packageBalances(purchases) { snapshot.remainingSoloSessions(in: $0) }
            }
        }
    }

    private func packageHistory(_ purchases: [GroupPurchaseRecord], remaining: (GroupPurchaseRecord) -> Int)
        -> (history: [GroupPurchaseRecord], balances: [GroupPackage: Int]) {
        (purchases.reversed().sorted { $0.purchase.date > $1.purchase.date },
         packageBalances(purchases, remaining: remaining))
    }

    private func packageBalances(_ purchases: [GroupPurchaseRecord], remaining: (GroupPurchaseRecord) -> Int)
        -> [GroupPackage: Int] {
        purchases.reduce(into: [GroupPackage: Int]()) { balances, record in
            balances[record.purchase.package, default: 0] += remaining(record)
        }
    }

    @discardableResult
    public func recordGroupPurchase(_ purchase: GroupPackagePurchase, for memberID: UUID,
                                    id: UUID = UUID(), personal: Bool = false) throws -> GroupPurchaseSaveResult {
        try recordGroupPurchase(purchase, target: .member(memberID, personal: personal), id: id)
    }

    @discardableResult
    public func recordPackagePurchase(_ purchase: GroupPackagePurchase, for account: PackagePurchaseAccount,
                                      id: UUID = UUID()) throws -> GroupPurchaseSaveResult {
        guard purchase.groupID == account.id else { throw ClientGroupError.groupChanged }
        return try recordGroupPurchase(purchase, target: .account(account), id: id)
    }

    private func recordGroupPurchase(_ purchase: GroupPackagePurchase, target: PurchaseTarget,
                                     id: UUID) throws -> GroupPurchaseSaveResult {
        try db.write { db in
            let snapshot = try ledgerSnapshot(db)
            let fact = LedgerEntry.Fact.groupPurchase(purchase)
            if let saved = snapshot.byID[id] {
                let matchesAccount = switch target {
                case .member(let memberID, let personal):
                    saved.clientID == memberID || (!personal && saved.clientID == nil)
                case .account(.personal(let clientID)): saved.clientID == clientID
                case .account(.group): saved.clientID == nil
                }
                guard saved.fact == fact, matchesAccount else { throw AttendanceError.invalidEntry }
                return .recorded
            }
            let offer = try groupPurchaseOffer(for: target, snapshot: snapshot, in: db)
            guard (offer.group?.id ?? offer.soloClient?.id) == purchase.groupID else { throw ClientGroupError.groupChanged }
            guard purchase == offer.quote(purchase.package, sessions: purchase.sessions, date: purchase.date,
                                          planID: offer.soloClient == nil ? nil : purchase.planID,
                                          overrides: purchase.overrides)
            else { return .review(offer) }
            let entry = LedgerEntry(id: id, clientID: offer.soloClient?.id, recordedAt: now(), fact: fact)
            try validateLedgerEntry(entry, in: db)
            try LedgerRecords.append(entry, in: db)
            return .recorded
        }
    }

    private func groupPurchaseOffer(for target: PurchaseTarget, snapshot: LedgerSnapshot? = nil,
                                    in db: Database) throws -> GroupPurchaseOffer {
        let pricing = try sessionPricing(from: snapshot ?? ledgerSnapshot(db)).settings
        let account: PackagePurchaseAccount
        switch target {
        case .account(let explicit):
            account = explicit
        case .member(let memberID, let personal):
            let groupID = personal ? nil : try UUID.fetchOne(
                db, sql: "SELECT group_id FROM client_group_member WHERE client_id = ?", arguments: [memberID]
            )
            account = groupID.map(PackagePurchaseAccount.group) ?? .personal(memberID)
        }
        switch account {
        case .group(let groupID):
            return GroupPurchaseOffer(group: try clientGroup(groupID, in: db), pricing: pricing)
        case .personal(let clientID):
            let profile = try PracticeDataRecords.profile(for: clientID, in: db)
            return GroupPurchaseOffer(soloClient: profile.client, pricing: pricing,
                                      soloPricingPlanID: profile.details.soloPricingPlanID,
                                      soloSessionLength: profile.details.soloSessionLength)
        }
    }
}
