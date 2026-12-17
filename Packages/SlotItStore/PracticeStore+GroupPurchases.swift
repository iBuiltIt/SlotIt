import Foundation
import GRDB
import SlotItDomain

public enum GroupPurchaseSaveResult: Equatable, Sendable {
    case recorded
    case review(GroupPurchaseOffer)
}

public enum GroupPurchaseEditError: Error, Equatable {
    case changed, sessionsInUse
}

public enum PackagePurchaseAccount: Hashable, Sendable {
    case personal(UUID)
    case group(UUID)
    case groupBuyer(groupID: UUID, clientID: UUID)

    public var id: UUID {
        switch self {
        case .personal(let id), .group(let id), .groupBuyer(_, let id): id
        }
    }
}

public struct GroupFinances: Sendable {
    public let purchases: [SessionLogEntry]
    public let balances: [GroupPackage: Int]
    public let conflicts: [PackagePurchaseConflictReview]
    public let openOverages: Int
    public let adjustments: [GroupOverageAdjustment]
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

    public func packagePurchaseVersion(id: UUID) throws -> GroupPurchaseVersion {
        try db.read { try ledgerSnapshot($0).packagePurchaseVersion(id: id) }
    }

    public func revisePackagePurchase(id: UUID, to purchase: GroupPackagePurchase?,
                                      ifCurrent expected: GroupPurchaseVersion, operationID: UUID = UUID()) throws -> GroupPurchaseVersion {
        try db.write { db in
            let revision = GroupPurchaseRevision(purchaseID: id, predecessors: expected.headIDs, purchase: purchase)
            return try writePackagePurchaseRevision(revision, expected: expected, id: operationID,
                                                    snapshot: ledgerSnapshot(db), in: db)
        }
    }

    public func restorePackagePurchaseEdit(id: UUID, to target: GroupPurchaseVersion, ifCurrent expected: GroupPurchaseVersion,
                                           originalEdit: (before: GroupPurchaseVersion, after: GroupPurchaseVersion))
        throws -> GroupPurchaseVersion {
        guard originalEdit.before.purchase != nil, originalEdit.after.purchase != nil else {
            return try revisePackagePurchase(id: id, to: target.purchase, ifCurrent: expected)
        }
        return try db.write { db in
            let snapshot = try ledgerSnapshot(db)
            let current = try snapshot.packagePurchaseVersion(id: id)
            guard let receipt = snapshot.byID[id], case .groupPurchase(let original) = receipt.fact else {
                throw GroupPurchaseEditError.changed
            }
            let corrections = snapshot.entries.compactMap { entry -> (UUID, GroupPurchaseRevision)? in
                guard case .reviseGroupPurchase(let revision) = entry.fact, revision.purchaseID == id else { return nil }
                return (entry.id, revision)
            }
            let revisions = Dictionary(uniqueKeysWithValues: corrections)
            guard let restored = LedgerProjection.restoringPurchaseCorrection(target, from: expected, current: current,
                original: .init(id: id, purchase: original, recordedAt: receipt.recordedAt), edit: originalEdit, revisions: revisions)
            else { throw GroupPurchaseEditError.changed }
            let revision = GroupPurchaseRevision(purchaseID: id, predecessors: current.headIDs, purchase: restored)
            return try writePackagePurchaseRevision(revision, expected: current, id: UUID(), snapshot: snapshot, in: db)
        }
    }

    public func reviewPackagePurchaseConflict(id: UUID) throws -> PackagePurchaseConflictReview? {
        try db.read { try ledgerSnapshot($0).packagePurchaseConflict(id: id) }
    }

    @discardableResult
    public func resolvePackagePurchaseConflict(_ review: PackagePurchaseConflictReview, keeping optionID: UUID,
                                               scope: PackagePurchaseConflictReview.Scope = .receipt,
                                               id operationID: UUID = UUID()) throws -> GroupPurchaseVersion {
        try db.write { db in
            let snapshot = try ledgerSnapshot(db)
            guard let option = review.options.first(where: { $0.id == optionID && $0.scope == scope }) else {
                throw GroupPurchaseEditError.changed
            }
            let revision = GroupPurchaseRevision(purchaseID: review.purchaseID, predecessors: review.current.headIDs,
                                                 purchase: option.purchase, keptRevisionID: option.id,
                                                 keptScope: scope == .receipt ? nil : scope)
            if let saved = snapshot.byID[operationID] {
                guard saved.fact == .reviseGroupPurchase(revision) else { throw AttendanceError.invalidEntry }
            } else {
                guard let current = snapshot.packagePurchaseConflict(id: review.purchaseID), current.current == review.current,
                      let selected = current.options.first(where: { $0.id == optionID && $0.scope == scope }),
                      selected.purchase == option.purchase
                else { throw GroupPurchaseEditError.changed }
                guard selected.canKeep else { throw GroupPurchaseEditError.sessionsInUse }
            }
            let leavesOpenReview = scope != .receipt && review.options.contains { $0.scope != scope }
            return try writePackagePurchaseRevision(revision, expected: review.current, id: operationID, snapshot: snapshot,
                                                    leavesOpenReview: leavesOpenReview, in: db)
        }
    }

    private func writePackagePurchaseRevision(_ revision: GroupPurchaseRevision, expected: GroupPurchaseVersion,
                                              id operationID: UUID, snapshot: LedgerSnapshot, leavesOpenReview: Bool = false,
                                              in db: Database) throws -> GroupPurchaseVersion {
        let id = revision.purchaseID
        guard let original = snapshot.byID[id], case .groupPurchase = original.fact else {
            throw GroupPurchaseEditError.changed
        }
        let fact = LedgerEntry.Fact.reviseGroupPurchase(revision)
        let written = GroupPurchaseVersion(purchase: revision.purchase, headIDs: [operationID], needsReview: leavesOpenReview)
        if let saved = snapshot.byID[operationID] {
            guard saved.fact == fact, saved.clientID == original.clientID else { throw AttendanceError.invalidEntry }
            return written
        }
        let current = try snapshot.packagePurchaseVersion(id: id)
        guard current == expected else { throw GroupPurchaseEditError.changed }
        if current.purchase == revision.purchase && !current.needsReview { return current }
        guard !snapshot.heldAttendanceReviewPurchasesByVisit.values.contains(id) else { throw GroupPurchaseEditError.sessionsInUse }
        if snapshot.groupCreditAssignmentConflicts.contains(where: { $0.purchaseID == id }) {
            guard let before = current.purchase, let replacement = revision.purchase, replacement.package == before.package,
                  replacement.sessions >= before.sessions else { throw GroupPurchaseEditError.sessionsInUse }
        }
        let entry = LedgerEntry(id: operationID, clientID: original.clientID, recordedAt: now(), fact: fact)
        try validateLedgerEntry(entry, in: db)
        try validateDependencies(entry, with: snapshot.byID)
        try LedgerRecords.append(entry, in: db)
        let updated = try ledgerSnapshot(db)
        guard try updated.packagePurchaseVersion(id: id) == written, updated.preservesPackageUses(from: snapshot)
        else { throw GroupPurchaseEditError.sessionsInUse }
        if original.clientID == nil { try GroupDisbandProjection.reconcileRosters(in: db) }
        return written
    }

    public func groupPurchaseHistory(groupID: UUID) throws -> [GroupPurchaseRecord] {
        try groupPackages(groupID: groupID).history
    }

    /// Group-owned receipts and visit adjustments from one ledger revision, even after disbanding.
    public func groupFinances(groupID: UUID) throws -> GroupFinances {
        try db.read { db in
            let snapshot = try ledgerSnapshot(db)
            let packages = groupPackages(groupID: groupID, snapshot: snapshot)
            let receipts = packages.history.map { record in
                SessionLogEntry(id: .transaction(record.id), date: record.purchase.date,
                                activity: record.needsReview ? .packagePurchaseNeedsReview(record.purchase)
                                    : .packagePurchase(record.purchase))
            }
            let upgrades = groupSessionUpgrades(groupID: groupID, snapshot: snapshot)
            let overages = snapshot.groupOverageSummary(groupID: groupID)
            return GroupFinances(purchases: (receipts + upgrades).sorted { $0.date > $1.date },
                                 balances: packages.balances,
                                 conflicts: packages.history.compactMap { snapshot.packagePurchaseConflict(id: $0.id) },
                                 openOverages: overages.openCount, adjustments: overages.history)
        }
    }

    public func groupSessionUpgrades(groupID: UUID) throws -> [SessionLogEntry] {
        try db.read { try groupSessionUpgrades(groupID: groupID, snapshot: ledgerSnapshot($0)) }
    }

    private func groupSessionUpgrades(groupID: UUID, snapshot: LedgerSnapshot) -> [SessionLogEntry] {
        snapshot.visitUpgrades.filter { $0.upgrade.quote.groupID == groupID }
            .sorted { ($0.upgrade.quote.date, $0.entry.recordedAt, $0.entry.id.uuidString) >
                ($1.upgrade.quote.date, $1.entry.recordedAt, $1.entry.id.uuidString) }
            .map { entry, upgrade in
                SessionLogEntry(id: .transaction(entry.id), date: upgrade.quote.date, activity: .sessionUpgrade(upgrade))
            }
    }

    public func groupPackages(groupID: UUID) throws -> (history: [GroupPurchaseRecord], balances: [GroupPackage: Int]) {
        try db.read { try groupPackages(groupID: groupID, snapshot: ledgerSnapshot($0)) }
    }

    private func groupPackages(groupID: UUID, snapshot: LedgerSnapshot) -> (history: [GroupPurchaseRecord], balances: [GroupPackage: Int]) {
        packageHistory(snapshot.groupPurchases.filter { $0.purchase.groupID == groupID }) {
            snapshot.groupAttendance.remaining(in: $0)
        }
    }

    public func soloPackages(clientID: UUID) throws -> (history: [GroupPurchaseRecord], balances: [GroupPackage: Int]) {
        try db.read { db in
            let snapshot = try ledgerSnapshot(db)
            let account = packageHistory(snapshot.soloPurchases[clientID, default: []]) {
                snapshot.remainingSoloSessions(in: $0)
            }
            return (account.history.filter { !$0.isMovedCredit }, account.balances)
        }
    }

    public func soloPackageBalances() throws -> [UUID: [GroupPackage: Int]] {
        try db.read { try soloPackageBalances(from: ledgerSnapshot($0)) }
    }

    func soloPackageBalances(from snapshot: LedgerSnapshot) -> [UUID: [GroupPackage: Int]] {
        snapshot.soloPurchases.mapValues { purchases in
            packageBalances(purchases) { snapshot.remainingSoloSessions(in: $0) }
        }
    }

    func balanceSnapshot(in db: Database, ledger: LedgerSnapshot) throws -> (sessions: [UUID: SessionBalance], packages: [UUID: [GroupPackage: Int]]) {
        let clients = try UUID.fetchAll(db, sql: "SELECT client_id FROM current_client")
        let sessions = Dictionary(uniqueKeysWithValues: clients.map { ($0, ledger.balance(for: $0)) })
        return (sessions, soloPackageBalances(from: ledger))
    }

    func currentGroupMembers(_ id: UUID, in db: Database) throws -> Set<UUID> {
        Set(try UUID.fetchAll(db, sql: "SELECT client_id FROM client_group_member WHERE group_id = ?", arguments: [id]))
    }

    /// Current credit available to the group's default payer.
    public func groupPackageBalances(groupID: UUID) throws -> [GroupPackage: Int] {
        try db.read { db in
            let group = try clientGroup(groupID, in: db)
            let snapshot = try ledgerSnapshot(db)
            guard let owner = group.ownerID else { return [:] }
            let records = snapshot.soloPurchases[owner, default: []]
            return packageBalances(records) { snapshot.remainingCredit(in: $0) }
        }
    }

    public func movePackageCredit(from source: PackagePurchaseAccount, to recipientID: UUID,
                                  package: GroupPackage, sessions: Int, expectedBalance: Int,
                                  id: UUID = UUID()) throws {
        guard GroupPackagePurchase.sessionCounts.contains(sessions), source.id != recipientID else {
            throw AttendanceError.invalidEntry
        }
        try db.write { db in
            let snapshot = try ledgerSnapshot(db)
            let groupID: UUID?
            let sourceName: String
            let records: [GroupPurchaseRecord]
            switch source {
            case .group(let id):
                let groups = try GroupRecords.groups(in: db) + GroupRecords.disbandedGroups(in: db)
                guard let group = groups.first(where: { $0.id == id }) else { throw ClientGroupError.groupChanged }
                groupID = id
                sourceName = group.roster.name
                records = snapshot.groupPurchases.filter { $0.purchase.groupID == id }
            case .personal(let id):
                groupID = nil
                sourceName = try Self.client(withID: id, in: db).name
                records = snapshot.soloPurchases[id, default: []]
            case .groupBuyer:
                throw AttendanceError.invalidEntry
            }
            if let saved = snapshot.byID[id] {
                guard case .packageCreditMove(let move) = saved.fact, move.sourceID == source.id,
                      move.sourceGroupID == groupID, move.recipientID == recipientID, move.package == package,
                      move.sessions == sessions else { throw AttendanceError.invalidEntry }
                guard snapshot.credits.applied.contains(id) else { throw AttendanceError.outcomeChanged }
                return
            }
            let recipient = try Self.client(withID: recipientID, in: db)
            let time = now()
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = timeZone
            let day = AppointmentTime.dayKey(time, in: calendar)
            guard recipient.isActive(on: day) else { throw AttendanceError.invalidEntry }
            let matching = records.filter { $0.purchase.package == package }.sorted {
                ($0.purchase.date, $0.recordedAt, $0.id.uuidString) < ($1.purchase.date, $1.recordedAt, $1.id.uuidString)
            }
            let available = matching.map { ($0.id, snapshot.remainingCredit(in: $0)) }
            guard available.reduce(0, { $0 + $1.1 }) == expectedBalance, sessions <= expectedBalance else {
                throw AttendanceError.outcomeChanged
            }
            var left = sessions
            var allocations: [UUID: Int] = [:]
            var revisions: [UUID: Set<UUID>] = [:]
            var assignmentDecisions: [UUID: Set<UUID>] = [:]
            for (id, count) in available where left > 0 && count > 0 {
                let used = min(left, count)
                allocations[id] = used
                if let heads = snapshot.purchaseVersions[id]?.headIDs.subtracting([id]), !heads.isEmpty {
                    revisions[id] = heads
                }
                let reviewed = snapshot.groupCreditAssignmentDecisionHeads(for: id)
                if !reviewed.isEmpty { assignmentDecisions[id] = reviewed }
                left -= used
            }
            let move = PackageCreditMove(sourceID: source.id, sourceGroupID: groupID, recipientID: recipientID,
                                       date: day, package: package, allocations: allocations,
                                       sourceName: sourceName, recipientName: recipient.name, purchaseRevisions: revisions,
                                       assignmentDecisions: assignmentDecisions)
            let entry = LedgerEntry(id: id, clientID: recipientID, recordedAt: time, fact: .packageCreditMove(move))
            try validateLedgerEntry(entry, in: db)
            try validateDependencies(entry, with: snapshot.byID)
            try LedgerRecords.append(entry, in: db)
            let applied = try ledgerSnapshot(db).credits.applied
            guard applied.contains(id), snapshot.credits.applied.isSubset(of: applied) else {
                throw AttendanceError.outcomeChanged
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
                                      id: UUID = UUID(), forVisit line: VisitPaymentLine? = nil) throws -> GroupPurchaseSaveResult {
        guard purchase.groupID == account.id else { throw ClientGroupError.groupChanged }
        if let line, line.account != account {
            guard case .group(let group) = line.account, case .groupBuyer(let selected, _) = account,
                  selected == group else { throw VisitDropInPaymentError.reviewChanged }
        }
        return try recordGroupPurchase(purchase, target: .account(account), id: id, forVisit: line)
    }

    @discardableResult
    public func recordConnectedPersonalPackagePurchase(_ purchase: GroupPackagePurchase, for clientID: UUID,
                                                       binding: PracticeSyncBinding,
                                                       id: UUID = UUID()) throws -> GroupPurchaseSaveResult {
        guard purchase.groupID == clientID, purchase.sharedGroupID == nil, purchase.package.people == 1
        else { throw AttendanceError.invalidEntry }
        return try recordGroupPurchase(purchase, target: .account(.personal(clientID)), id: id, binding: binding)
    }

    private func recordGroupPurchase(_ purchase: GroupPackagePurchase, target: PurchaseTarget,
                                     id: UUID, binding: PracticeSyncBinding? = nil,
                                     forVisit line: VisitPaymentLine? = nil) throws -> GroupPurchaseSaveResult {
        try db.write { db in
            if let binding {
                try PracticeBookingSync.requireActiveBinding(binding, in: db)
                guard try PracticeBookingSyncEngineState.replayBlockReason(for: binding, in: db) == nil
                else { throw PracticeSyncError.headChanged }
            }
            let snapshot = try ledgerSnapshot(db)
            let fact = LedgerEntry.Fact.groupPurchase(purchase)
            if let saved = snapshot.byID[id] {
                let matchesAccount = switch target {
                case .member(let memberID, let personal):
                    saved.clientID == memberID || (!personal && saved.clientID == nil)
                case .account(.personal(let clientID)): saved.clientID == clientID
                case .account(.group): saved.clientID == nil
                case .account(.groupBuyer(_, let clientID)): saved.clientID == clientID
                }
                guard saved.fact == fact, matchesAccount else { throw AttendanceError.invalidEntry }
                if let binding {
                    let encoder = JSONEncoder()
                    encoder.outputFormatting = .sortedKeys
                    guard try encoder.encode(saved.fact) == encoder.encode(fact)
                    else { throw PracticeSyncError.operationIdentityCollision }
                    try Self.requireConnectedPersonalPurchaseReceipt(id, for: binding, in: db)
                }
                return .recorded
            }
            // Check after exact retries, in the same transaction that writes a new receipt.
            if let line {
                guard line.canRecordPurchase, let appointment = line.revision?.appointment,
                      try reviewVisitPayment(for: appointment, snapshot: snapshot, in: db)
                        .contains(where: { $0.matchesReview(line) && $0.canRecordPurchase })
                else { throw VisitDropInPaymentError.reviewChanged }
            }
            if let binding {
                guard id != binding.practiceID, try !Self.containsBaselineOperationID(id, in: db),
                      try PracticeBookingSync.variants(for: id, in: db).isEmpty
                else { throw PracticeSyncError.operationIdentityCollision }
                guard try !PracticeSessionPricingSync.hasHeldReceipts(for: binding, in: db),
                      try !PracticeSessionPricingChoiceSync.hasHeldReceipts(for: binding, in: db)
                else { throw AttendanceError.billingTermsNeedReview }
                try requireConnectedPersonalPurchaseBuyer(purchase.groupID, in: db)
            }
            let offer = try groupPurchaseOffer(for: target, snapshot: snapshot, in: db)
            let pricedGroup = offer.buyer == nil ? nil : offer.group?.id
            guard offer.ownerID == purchase.groupID, purchase.sharedGroupID == pricedGroup else {
                throw ClientGroupError.groupChanged
            }
            guard purchase == offer.quote(purchase.package, sessions: purchase.sessions, date: purchase.date,
                                          planID: purchase.planID, overrides: purchase.overrides)
            else { return .review(offer) }
            let entry = LedgerEntry(id: id, clientID: offer.buyer?.id, recordedAt: now(), fact: fact)
            try validateLedgerEntry(entry, in: db)
            try LedgerRecords.append(entry, standalonePurchase: true, in: db)
            if let binding { try Self.requireConnectedPersonalPurchaseReceipt(id, for: binding, requiresPendingIntent: true, in: db) }
            return .recorded
        }
    }

    private func requireConnectedPersonalPurchaseBuyer(_ id: UUID, in db: Database) throws {
        let profile = try PracticeDataRecords.profile(for: id, in: db)
        let today = AppointmentTime.dayKey(now(), in: sessionCalendar)
        guard profile.client.isActive(on: today) else { throw ScheduleError.clientUnavailable }
        let hasUnsharedProfile = try Bool.fetchOne(db, sql: """
            SELECT EXISTS(
                SELECT 1 FROM practice_data_outbox pending
                JOIN client_profile_op profile ON profile.id = pending.client_op_id
                WHERE profile.client_id = ?
                UNION ALL
                SELECT 1 FROM practice_sync_received received
                LEFT JOIN client_profile_op profile ON profile.id = received.op_id
                WHERE (received.quarantined AND profile.client_id = ?)
                   OR ((received.quarantined OR profile.id IS NULL)
                       AND json_extract(CAST(received.envelope AS TEXT), '$.operation.recordType') = ?
                       AND upper(json_extract(json_extract(CAST(received.envelope AS TEXT), '$.operation.payloadJSON'),
                                              '$.clientID')) = ?)
            )
            """, arguments: [id, id, PracticeProfileSyncWire.recordType, id.uuidString]) == true
        guard !hasUnsharedProfile else { throw ScheduleError.clientProfileChanged }
    }

    private static func requireConnectedPersonalPurchaseReceipt(_ id: UUID, for binding: PracticeSyncBinding,
                                                               requiresPendingIntent: Bool = false, in db: Database) throws {
        guard var record = try PracticeLedgerSyncWire.stored(id, in: db),
              PracticeLedgerSyncWire.isPersonalPurchase(record.entry),
              try !PracticeBookingSync.isQuarantined(id, in: db)
        else { throw PracticeSyncError.operationIdentityCollision }
        record.recordType = PracticeLedgerSyncWire.personalPurchaseRecordType
        let expected = PracticeLedgerSyncWire.envelope(record, for: binding)
        guard try PracticeBookingSync.variants(for: id, in: db) == [expected]
        else { throw PracticeSyncError.operationIdentityCollision }
        let intent = try Row.fetchOne(db, sql: """
            SELECT enrolled.envelope FROM ledger_outbox intent
            LEFT JOIN practice_sync_ledger_outbox enrolled ON enrolled.op_id = intent.op_id
            WHERE intent.op_id = ?
            """, arguments: [id])
        if intent == nil && !requiresPendingIntent { return }
        guard let pending: Data = intent?["envelope"],
              try JSONDecoder().decode(PracticeSyncStoredOperation.self, from: pending) == expected
        else {
            throw PracticeSyncError.operationIdentityCollision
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
            let groupIDs = personal ? [] : try UUID.fetchAll(
                db, sql: "SELECT group_id FROM client_group_member WHERE client_id = ?", arguments: [memberID]
            )
            account = groupIDs.count == 1 ? .group(groupIDs[0]) : .personal(memberID)
        }
        switch account {
        case .group(let groupID):
            let group = try clientGroup(groupID, in: db)
            return GroupPurchaseOffer(group: group, pricing: pricing,
                                      pricingPlanID: try groupPricingPlanID(for: group, pricing: pricing, in: db))
        case .groupBuyer(let groupID, let clientID):
            let group = try clientGroup(groupID, in: db)
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = timeZone
            guard let buyer = group.members.first(where: { $0.id == clientID }),
                  buyer.isActive(on: AppointmentTime.dayKey(now(), in: calendar))
            else { throw ClientGroupError.groupChanged }
            return GroupPurchaseOffer(group: group, pricing: pricing,
                                      pricingPlanID: try groupPricingPlanID(for: group, pricing: pricing, in: db), owner: buyer)
        case .personal(let clientID):
            let profile = try PracticeDataRecords.profile(for: clientID, in: db)
            return GroupPurchaseOffer(soloClient: profile.client, pricing: pricing,
                                      soloPricingPlanID: profile.details.soloPricingPlanID,
                                      soloSessionLength: profile.details.soloSessionLength)
        }
    }

    func groupPricingPlanID(for group: ClientGroup, pricing: SessionPricing, in db: Database) throws -> UUID? {
        guard let ownerID = group.ownerID else { return group.defaults.planID ?? pricing.defaultPlanID }
        let owner = try PracticeDataRecords.profile(for: ownerID, in: db)
        return owner.details.soloPricingPlanID
    }
}
