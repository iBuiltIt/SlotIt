import Foundation
import SlotItDomain

struct LedgerSnapshot {
    let entries: [LedgerEntry]
    let byID: [UUID: LedgerEntry]
    let outcomes: [UUID: OutcomeState]
    private let soloHeadcounts: SoloPackageHeadcounts
    let purchases: [(entry: LedgerEntry, purchase: SessionPurchase)]
    let soloPurchases: [UUID: [GroupPurchaseRecord]]
    let soloPackageClaims: [UUID: Int]
    let soloPackageConflicts: Set<UUID>
    let mixedPrepaidHolds: MixedPrepaidBalanceHolds
    let releasedPersonalTransfers: Set<UUID>
    let directPrepaidChoices: DirectPrepaidChoiceProjection
    private let groupCreditAssignments: GroupCreditAssignmentProjection
    var groupCreditAssignmentConflicts: [GroupCreditAssignmentConflict] { groupCreditAssignments.conflicts }
    var groupAssignmentReuseContests: [GroupCreditAssignmentProjection.ReuseContest] { groupCreditAssignments.reuseContests }
    var groupCreditAssignmentHeldUnits: Int { groupCreditAssignments.heldFunding.values.reduce(0, +) }
    var releasedGroupCreditAssignments: Set<UUID> { groupCreditAssignments.released }
    var releasedGroupAssignmentPayments: [UUID: Set<UUID>] { groupCreditAssignments.releasedPayments }
    var partialGroupAssignmentTransferSessions: [UUID: Int] {
        Dictionary(uniqueKeysWithValues: groupCreditAssignments.partialTransferFunding.keys.compactMap { id in
            credits.records[id].map { (id, $0.purchase.sessions) }
        })
    }

    func groupAssignmentReuse(for decision: AttendanceDecision?, appointmentID: UUID, id: UUID, clientID: UUID)
        throws -> OutcomeOperation.GroupAssignmentReuse? {
        guard let funding = decision?.packagePayment?.purchaseID,
              groupCreditAssignments.reuseRequiresClear.contains(funding) else { return nil }
        let heads = groupCreditAssignments.reuseHeads[funding, default: []]
        let available = heads.filter { !hasPendingOutcome($0.appointmentID) }
        let head = available.first(where: { !$0.isCleared && $0.appointmentID == appointmentID }) ??
            available.filter(\.isCleared).min(by: { $0.proof.clearID.uuidString < $1.proof.clearID.uuidString })
        guard let head, GroupCreditAssignmentDecision.matchesReuse(head.proof, entryID: id, appointmentID: appointmentID,
                                                                    funding: funding, clientID: clientID, in: byID)
        else { throw AttendanceError.outcomeNeedsReview }
        return head.proof
    }
    func groupCreditAssignmentDecisionHeads(for purchaseID: UUID) -> Set<UUID> {
        groupCreditAssignments.decisionHeads[purchaseID, default: []]
    }
    var heldSoloPrepaidVisits: Set<UUID> = []
    var heldAttendanceReviewPurchasesByVisit: [UUID: UUID] = [:]
    let conflictedProfileIDs: Set<UUID>
    let noChargeClientIDs: Set<UUID>
    let groupPurchases: [GroupPurchaseRecord]
    let purchaseVersions: [UUID: GroupPurchaseVersion]
    private let purchaseConflicts: [UUID: PackagePurchaseConflictReview]
    let credits: PackageCreditProjection
    let groupAttendance: GroupAttendanceProjection
    let outcomeClients: [UUID: UUID]
    private let billingRevisions: [BillingScope: [LedgerEntry]]
    private let accountRefunds: [UUID: LedgerProjection.RefundState]
    private let outcomesWaitingForDependency: Set<UUID>

    init(_ entries: [LedgerEntry], bookingClients: [UUID: UUID], groupBookingRevisions: [UUID: BookingOperation],
         noChargeClientIDs: Set<UUID> = [], conflictedProfileIDs: Set<UUID> = []) {
        self.conflictedProfileIDs = conflictedProfileIDs
        self.entries = entries
        self.noChargeClientIDs = noChargeClientIDs
        byID = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0) })
        let soloHeadcounts = SoloPackageHeadcounts(entries)
        self.soloHeadcounts = soloHeadcounts
        let settlements = PrepaidSettlements(entries: entries, byID: byID)
        releasedPersonalTransfers = settlements.excludedTransfers
        directPrepaidChoices = settlements.direct
        heldAttendanceReviewPurchasesByVisit = settlements.direct.heldVisitPurchases
        let purchaseProjection = Self.projectPurchases(entries, headcounts: soloHeadcounts, bookingClients: bookingClients,
                                                       groupBookingRevisions: groupBookingRevisions, settlements: settlements)
        purchaseVersions = purchaseProjection.versions
        purchaseConflicts = purchaseProjection.conflicts
        let attendance = Self.resolveCredits(entries, headcounts: soloHeadcounts, purchases: purchaseProjection.records,
                                             history: purchaseProjection.history, bookingClients: bookingClients,
                                             groupBookingRevisions: groupBookingRevisions, settlements: settlements)
        groupCreditAssignments = attendance.groupCreditAssignments
        credits = attendance.credits
        outcomes = attendance.outcomes
        mixedPrepaidHolds = MixedPrepaidBalanceHolds(outcomes: attendance.outcomes, ledger: byID, credits: attendance.credits)
        outcomesWaitingForDependency = attendance.waiting
        soloPurchases = attendance.personal
        groupPurchases = attendance.group
        groupAttendance = attendance.shared
        soloPackageClaims = attendance.personalClaims
        soloPackageConflicts = Set(outcomes.compactMap { id, outcome in
            if outcome.decision?.packagePayment != nil, soloHeadcounts.people(for: outcome) == nil { return id }
            guard let purchaseID = outcome.decision?.packagePayment?.purchaseID,
                  attendance.overclaimed.contains(purchaseID) || attendance.incompatible.contains(purchaseID) else { return nil }
            return id
        }).union(settlements.direct.heldVisitPurchases.keys)
        purchases = entries.compactMap { entry in
            guard case .purchase(let purchase) = entry.fact else { return nil }
            return (entry, purchase)
        }
        var clients: [UUID: UUID] = [:]
        for entry in attendance.knownOutcomes {
            if case .outcome(let operation) = entry.fact { clients[operation.appointmentID] = entry.clientID }
        }
        outcomeClients = clients
        var billing: [BillingScope: [LedgerEntry]] = [:]
        var refunds: [UUID: [LedgerEntry]] = [:]
        for entry in entries {
            switch entry.fact {
            case .billing(let revision):
                if let scope = BillingScope(revision.change, clientID: entry.clientID) {
                    billing[scope, default: []].append(entry)
                }
            case .refund, .resolveRefunds:
                if let clientID = entry.clientID { refunds[clientID, default: []].append(entry) }
            default: break
            }
        }
        billingRevisions = billing
        let receipts = Dictionary(grouping: purchases, by: { $0.entry.clientID })
        var settledCharges: [UUID: [OutcomeState]] = [:]
        for (visit, outcome) in attendance.outcomes {
            if let owner = clients[visit], !outcome.debitOrigins.isEmpty {
                settledCharges[owner, default: []].append(outcome)
            }
        }
        var states: [UUID: LedgerProjection.RefundState] = [:]
        let outcomeHistory = refunds.isEmpty ? [:] : Dictionary(grouping: attendance.knownOutcomes, by: \.clientID)
        for (owner, entries) in refunds {
            let originals = Dictionary(uniqueKeysWithValues: receipts[owner, default: []].map { ($0.entry.id, $0.purchase) })
            let purchased = originals.values.reduce(0) { $0 + $1.sessions }
            let charges = settledCharges[owner, default: []]
            let used = charges.reduce(0) { $0 + $1.debitOrigins.count }
            let eligible = max(0, purchased * 4 - used) / 4
            states[owner] = LedgerProjection.accountRefunds(purchases: originals, eligibleSessions: eligible,
                                                          entries: entries + outcomeHistory[owner, default: []], settledOutcomes: charges)
        }
        accountRefunds = states
    }

    private struct CreditState {
        let credits: PackageCreditProjection
        let groupCreditAssignments: GroupCreditAssignmentProjection
        let outcomes: [UUID: OutcomeState]
        let knownOutcomes: [LedgerEntry]
        let waiting: Set<UUID>
        let personal: [UUID: [GroupPurchaseRecord]]
        let group: [GroupPurchaseRecord]
        var shared: GroupAttendanceProjection
        let personalClaims: [UUID: Int]
        let overclaimed: Set<UUID>
        let incompatible: Set<UUID>
    }

    private struct PrepaidSettlements {
        var excludedTransfers: Set<UUID> = []
        var historicalOutcomes: Set<UUID> = []
        var releaseOutcomes: Set<UUID> = []
        var inactiveTransferReleases: Set<UUID> = []
        let direct: DirectPrepaidChoiceProjection

        init(entries: [LedgerEntry], byID: [UUID: LedgerEntry]) {
            let settlements = entries.filter { entry in
                guard case .settlePersonalTransfer(let choice) = entry.fact else { return false }
                return choice.matches(id: entry.id, clientID: entry.clientID, in: byID)
            }
            let heads = PersonalTransferSettlement.currentChoices(settlements)
            let headIDs = Set(heads.map(\.entry.id))
            for entry in settlements where !headIDs.contains(entry.id) {
                if case .settlePersonalTransfer(let choice) = entry.fact { inactiveTransferReleases.insert(choice.releaseID) }
            }
            for group in Dictionary(grouping: heads, by: \.choice.purchaseID).values {
                guard let selected = group.min(by: { $0.entry.id.uuidString < $1.entry.id.uuidString }),
                      group.allSatisfy({ $0.choice.kept == selected.choice.kept && $0.choice.released == selected.choice.released })
                else { continue }
                let choice = selected.choice
                let keptTransfers = choice.kept.transferPath(from: choice.purchaseID)
                let releasedTransfers = choice.released.transferPath(from: choice.purchaseID)
                excludedTransfers.formUnion(Set(releasedTransfers).subtracting(keptTransfers))
                historicalOutcomes.insert(selected.choice.released.attendanceID)
                releaseOutcomes.formUnion(group.map(\.choice.releaseID))
            }
            direct = DirectPrepaidChoiceProjection(entries: entries, byID: byID)
        }
    }

    private static func projectPurchases(_ entries: [LedgerEntry], headcounts: SoloPackageHeadcounts, bookingClients: [UUID: UUID],
                                         groupBookingRevisions: [UUID: BookingOperation], settlements: PrepaidSettlements)
        -> (records: [UUID: GroupPurchaseRecord], versions: [UUID: GroupPurchaseVersion],
            history: [UUID: [GroupPurchaseRecord]], conflicts: [UUID: PackagePurchaseConflictReview]) {
        var records: [UUID: GroupPurchaseRecord] = [:]
        var revisions: [UUID: [UUID: GroupPurchaseRevision]] = [:]
        for entry in entries {
            switch entry.fact {
            case .groupPurchase: records[entry.id] = entry.packageRecord
            case .reviseGroupPurchase(let revision): revisions[revision.purchaseID, default: [:]][entry.id] = revision
            default: break
            }
        }
        var history: [UUID: [GroupPurchaseRecord]] = [:]
        for (id, corrections) in revisions {
            guard let root = records[id] else { continue }
            history[id] = [root] + corrections.values.compactMap { revision in
                revision.purchase.map { GroupPurchaseRecord(id: id, purchase: $0, recordedAt: root.recordedAt) }
            }
        }
        var versions: [UUID: GroupPurchaseVersion] = [:]
        var conflicts: [UUID: PackagePurchaseConflictReview] = [:]
        for id in revisions.keys.sorted(by: { $0.uuidString < $1.uuidString }) {
            guard let original = records[id] else { continue }
            func record(for purchase: GroupPackagePurchase?, needsReview: Bool = false) -> GroupPurchaseRecord? {
                purchase.map { GroupPurchaseRecord(id: id, purchase: $0, recordedAt: original.recordedAt, needsReview: needsReview) }
            }
            let projection = LedgerProjection.packagePurchase(original, revisions: revisions[id, default: [:]]) { prior, replacement in
                guard let prior, prior != replacement else { return true }
                if let replacement, replacement.package == prior.package, replacement.sessions == prior.sessions { return true }

                // Compare the same ledger with each set of terms. Preserve applied transfers and the
                // attendance decisions that the earlier terms support, even if they arrived later.
                var proposed = records
                proposed[id] = record(for: prior)
                let before = resolveCredits(entries, headcounts: headcounts, purchases: proposed, history: history,
                                            bookingClients: bookingClients, groupBookingRevisions: groupBookingRevisions,
                                            settlements: settlements)
                if let replacement, replacement.package.people < prior.package.people,
                   before.outcomes.values.contains(where: {
                       $0.decision?.packagePayment?.purchaseID == id && headcounts.people(for: $0) == nil
                   }) { return false }
                proposed[id] = record(for: replacement)
                let after = resolveCredits(entries, headcounts: headcounts, purchases: proposed, history: history,
                                           bookingClients: bookingClients, groupBookingRevisions: groupBookingRevisions,
                                           settlements: settlements)
                guard !after.overclaimed.contains(id), !after.incompatible.contains(id),
                      before.credits.applied.isSubset(of: after.credits.applied),
                      after.shared.paymentHolds == before.shared.paymentHolds
                else { return false }
                return before.outcomes.allSatisfy { key, outcome in
                    outcome.decision == nil || after.outcomes[key]?.decision == outcome.decision
                } && before.shared.reviews.allSatisfy { key, review in
                    review.decision == nil || after.shared.reviews[key]?.decision == review.decision
                }
            }
            let version = projection.version
            versions[id] = version
            records[id] = record(for: version.purchase, needsReview: version.needsReview)
            if version.needsReview, !projection.options.isEmpty {
                conflicts[id] = .init(purchaseID: id, options: projection.options, current: version)
            }
        }
        return (records, versions, history, conflicts)
    }

    private static func resolveCredits(_ entries: [LedgerEntry], headcounts: SoloPackageHeadcounts, purchases: [UUID: GroupPurchaseRecord],
                                       history: [UUID: [GroupPurchaseRecord]], bookingClients: [UUID: UUID],
                                       groupBookingRevisions: [UUID: BookingOperation],
                                       settlements: PrepaidSettlements) -> CreditState {
        let assignments = GroupCreditAssignmentProjection(entries: entries, purchases: purchases)
        var excluded = settlements.excludedTransfers.union(assignments.excluded)
        while true {
            var state = projectCreditState(entries, headcounts: headcounts, purchases: purchases, history: history,
                                           bookingClients: bookingClients, groupBookingRevisions: groupBookingRevisions,
                                           excluding: excluded, settlements: settlements, groupCreditAssignments: assignments)
            // A competing move cannot spend a session already claimed by a settled visit.
            let disputed = entries.compactMap { entry -> UUID? in
                guard state.credits.applied.contains(entry.id), case .packageCreditMove(let move) = entry.fact,
                      move.allocations.keys.contains(where: state.overclaimed.contains) else { return nil }
                return entry.id
            }
            if disputed.isEmpty {
                state.shared.markPersonalPackageConflicts(state.overclaimed)
                return state
            }
            excluded.formUnion(disputed)
        }
    }

    private static func projectCreditState(_ entries: [LedgerEntry], headcounts: SoloPackageHeadcounts, purchases: [UUID: GroupPurchaseRecord],
                                           history: [UUID: [GroupPurchaseRecord]], bookingClients: [UUID: UUID],
                                           groupBookingRevisions: [UUID: BookingOperation],
                                           excluding: Set<UUID>, settlements: PrepaidSettlements,
                                           groupCreditAssignments: GroupCreditAssignmentProjection) -> CreditState {
        let creditEntries = groupCreditAssignments.partialTransferFunding.isEmpty ? entries : entries.map { entry in
            guard let funding = groupCreditAssignments.partialTransferFunding[entry.id] else { return entry }
            return GroupCreditAssignmentDecision.retainingMixedFunding(funding, in: entry) ?? entry
        }
        let credits = PackageCreditProjection(entries: creditEntries, purchases: purchases, excluding: excluding,
                                              held: groupCreditAssignments.heldFunding)
        let entryIDs = Set(entries.map(\.id))
        let historicalOutcomeIDs = history.isEmpty ? [] : Set(entries.flatMap { entry -> Set<UUID> in
            if case .outcome(let operation) = entry.fact { return operation.predecessors }
            return []
        })
        var waiting: Set<UUID> = []
        let knownOutcomes = entries.compactMap { raw -> LedgerEntry? in
            let entry = if groupCreditAssignments.paymentDueOutcomes.contains(raw.id) {
                GroupCreditAssignmentDecision.paymentDueOutcome(raw) ?? raw
            } else if groupCreditAssignments.paymentDueReusedOutcomes.contains(raw.id) {
                GroupCreditAssignmentDecision.paymentDueReuseOutcome(raw) ?? raw
            } else {
                raw
            }
            guard case .outcome(let operation) = entry.fact, entry.clientID != nil,
                  entry.clientID == bookingClients[operation.appointmentID] else { return nil }
            if groupCreditAssignments.heldSoloPayments.contains(entry.id) {
                waiting.insert(operation.appointmentID)
                return nil
            }
            if settlements.inactiveTransferReleases.contains(entry.id) || settlements.direct.inactiveReleases.contains(entry.id) {
                return nil
            }
            if (operation.personalTransferSettlementID != nil && !settlements.releaseOutcomes.contains(entry.id)) ||
                (operation.directPrepaidSettlementID != nil && !settlements.direct.effectiveReleases.contains(entry.id)) {
                waiting.insert(operation.appointmentID)
                return nil
            }
            if let decision = operation.decision {
                if let purchaseID = decision.packagePayment?.purchaseID,
                   !settlements.historicalOutcomes.contains(entry.id),
                   credits.records[purchaseID]?.purchase.package.duration != decision.scheduled.duration,
                   !historicalOutcomeIDs.contains(entry.id) || history[purchaseID]?.contains(where: {
                       $0.purchase.package.duration == decision.scheduled.duration
                   }) != true {
                    waiting.insert(operation.appointmentID)
                    return nil
                }
                if decision.chargedMissedVisit, decision.policyRevision.map(entryIDs.contains) != true {
                    waiting.insert(operation.appointmentID)
                    return nil
                }
            }
            return entry
        }
        let outcomes = LedgerProjection.outcomes(knownOutcomes, headcounts: headcounts)
        var personal: [UUID: [GroupPurchaseRecord]] = [:]
        var group: [GroupPurchaseRecord] = []
        var personalIDs: Set<UUID> = []
        for entry in entries {
            guard let record = credits.records[entry.id] else { continue }
            if let clientID = entry.clientID {
                personal[clientID, default: []].append(record)
                personalIDs.insert(record.id)
            } else {
                group.append(record)
            }
        }
        var heldAssignmentAttendance: Set<UUID> = []
        let groupEntries = entries.map { entry in
            guard case .groupAttendance = entry.fact else { return entry }
            let released = groupCreditAssignments.releasedPayments[entry.id, default: []]
            let held = groupCreditAssignments.pendingSharedPayments[entry.id, default: []].filter { credits.records[$0] == nil }
            let affected = released.union(held)
            guard !affected.isEmpty,
                  let update = GroupCreditAssignmentDecision.paymentDueSharedAttendance(entry, releasing: affected) else { return entry }
            if !held.isEmpty { heldAssignmentAttendance.insert(entry.id) }
            return update
        }
        let shared = GroupAttendanceProjection(entries: groupEntries, purchases: group, bookingRevisions: groupBookingRevisions,
                                               personalPurchases: personal,
                                               existingSoloOutcomes: Set(outcomes.filter { $0.value.decision != nil }.keys),
                                               reservedCredit: credits.reserved, historicalPurchases: history,
                                               heldAssignmentAttendance: heldAssignmentAttendance)
        let incompatible = shared.incompatiblePurchases.union(outcomes.values.compactMap { outcome in
            guard let decision = outcome.decision, let id = decision.packagePayment?.purchaseID,
                  let package = credits.records[id]?.purchase.package else { return nil }
            // A legacy solo visit could include one guest. Keep its debit even when the receipt needs review.
            let people = headcounts.people(for: outcome) ?? 2
            return package.duration != decision.scheduled.duration || package.people < people ? id : nil
        })
        let personalClaims = shared.reviews.values.flatMap { review in
            let individual = review.decision?.attendeePayments.values.compactMap(\.purchaseID) ?? []
            if let host = review.decision?.purchaseID, personalIDs.contains(host) { return individual + [host] }
            return individual
        } + outcomes.values.compactMap { $0.decision?.packagePayment?.purchaseID }
        let totalClaims = (shared.reviews.values.compactMap { $0.decision?.purchaseID }.filter { !personalIDs.contains($0) }
            + personalClaims + shared.paymentHolds.values.flatMap { $0 }).reduce(into: [UUID: Int]()) { $0[$1, default: 0] += 1 }
        let overclaimed = Set(totalClaims.compactMap { id, count -> UUID? in
            let bought = credits.records[id]?.purchase.sessions ?? 0
            return count + credits.reserved[id, default: 0] > bought ? id : nil
        })
        let counts = personalClaims.reduce(into: [UUID: Int]()) { $0[$1, default: 0] += 1 }
        return CreditState(credits: credits, groupCreditAssignments: groupCreditAssignments,
                           outcomes: outcomes, knownOutcomes: knownOutcomes, waiting: waiting,
                           personal: personal, group: group, shared: shared, personalClaims: counts, overclaimed: overclaimed,
                           incompatible: incompatible)
    }

    func requiredSoloPeople(for outcome: OutcomeState) -> Int? {
        soloHeadcounts.people(for: outcome)
    }

    func hasPendingOutcome(_ appointmentID: UUID, ignoringSoloPrepaidHold: Bool = false) -> Bool {
        (!ignoringSoloPrepaidHold && heldSoloPrepaidVisits.contains(appointmentID)) || outcomesWaitingForDependency.contains(appointmentID) ||
            outcomes[appointmentID]?.hasPendingOperations == true
    }

    func refundFunding(for clientID: UUID) -> SessionRefund.Funding {
        let receipts = purchases.compactMap { $0.entry.clientID == clientID ? $0.entry.id : nil }
        let charges = outcomes.compactMap { appointment, state -> UUID? in
            guard outcomeClients[appointment] == clientID, (state.decision?.legacyQuarterUnits ?? 0) > 0 else { return nil }
            return state.settledID
        }
        return .init(purchases: Set(receipts), charges: Set(charges))
    }

    func refundCreditReleases(for clientID: UUID) -> Set<UUID>? {
        var releases: Set<UUID> = []
        for entry in entries where entry.clientID == clientID {
            guard case .outcome(let operation) = entry.fact, let priorUnits = operation.decision?.legacyQuarterUnits,
                  let current = outcomes[operation.appointmentID], priorUnits > (current.decision?.legacyQuarterUnits ?? 0)
            else { continue }
            releases.formUnion(current.headIDs)
        }
        return releases.isEmpty ? nil : releases
    }

    func debitContext(for decision: AttendanceDecision?, clientID: UUID?) -> OutcomeOperation.RefundContext? {
        guard let clientID, (decision?.legacyQuarterUnits ?? 0) > 0 else { return nil }
        return .init(purchases: Set(purchases.compactMap { $0.entry.clientID == clientID ? $0.entry.id : nil }),
                     appliedRefunds: Set(refunds(for: clientID).applied.keys))
    }

    func resolutionFunding(for clientID: UUID) -> RefundResolution.Funding {
        let heads = outcomes.filter { outcomeClients[$0.key] == clientID }.values.flatMap(\.headIDs)
        return .init(credit: refundFunding(for: clientID), outcomes: Set(heads))
    }

    func refunds(for clientID: UUID) -> LedgerProjection.RefundState {
        accountRefunds[clientID] ?? .empty
    }

    func refundState(purchaseID: UUID) -> LedgerProjection.RefundState {
        guard let owner = byID[purchaseID]?.clientID else { return .empty }
        return refunds(for: owner).forReceipt(purchaseID)
    }

    func packagePurchaseVersion(id: UUID) throws -> GroupPurchaseVersion {
        if let version = purchaseVersions[id] { return version }
        guard let entry = byID[id], case .groupPurchase(let purchase) = entry.fact else {
            throw GroupPurchaseEditError.changed
        }
        return GroupPurchaseVersion(purchase: purchase, headIDs: [id])
    }

    func packagePurchaseConflict(id: UUID) -> PackagePurchaseConflictReview? {
        guard let review = purchaseConflicts[id] else { return nil }
        guard heldAttendanceReviewPurchasesByVisit.values.contains(id) else { return review }
        let held = review.options.map {
            PackagePurchaseConflictReview.Option(id: $0.id, purchase: $0.purchase, canKeep: false, scope: $0.scope)
        }
        return .init(purchaseID: id, options: held, current: review.current)
    }

    func preservesPackageUses(from previous: Self) -> Bool {
        previous.credits.applied.isSubset(of: credits.applied) &&
            previous.groupAttendance.paymentHolds == groupAttendance.paymentHolds &&
            previous.mixedPrepaidHolds.fundingByVisit.allSatisfy { visit, funding in
                mixedPrepaidHolds.fundingByVisit[visit] == funding
            } &&
            previous.outcomes.allSatisfy { id, outcome in
                outcome.decision == nil || outcomes[id]?.decision == outcome.decision
            } && previous.groupAttendance.reviews.allSatisfy { id, review in
                review.decision == nil || groupAttendance.reviews[id]?.decision == review.decision
            } && soloPackageConflicts.isSubset(of: previous.soloPackageConflicts) &&
            groupAttendance.reviews.allSatisfy { id, review in
                !review.hasPackageConflict || previous.groupAttendance.reviews[id]?.hasPackageConflict == true
            }
    }

    func balance(for clientID: UUID) -> SessionBalance {
        let purchases = purchases.filter { $0.entry.clientID == clientID }
        let purchased = purchases.reduce(0) { $0 + $1.purchase.sessions }
        let refunded = refunds(for: clientID).sessions
        let used = outcomes.reduce(0) { total, pair in
            total + (outcomeClients[pair.key] == clientID ? pair.value.decision?.legacyQuarterUnits ?? 0 : 0)
        }
        return SessionBalance(purchased: purchased, refunded: refunded, usedQuarterUnits: used)
    }

    func remainingSoloSessions(in record: GroupPurchaseRecord, excluding appointmentID: UUID? = nil) -> Int {
        if heldAttendanceReviewPurchasesByVisit.values.contains(record.id) { return 0 }
        let groupDecision = appointmentID.flatMap { groupAttendance.reviews[$0]?.decision }
        let previousClaims = [
            appointmentID.flatMap { outcomes[$0]?.decision?.packagePayment?.purchaseID },
            groupDecision?.purchaseID,
            groupDecision?.attendeePayments[record.purchase.groupID]?.purchaseID
        ].count { $0 == record.id }
        let claims = soloPackageClaims[record.id, default: 0] - previousClaims
        let holds = mixedPrepaidHolds.units(for: record.id, excluding: appointmentID) +
            groupAttendance.paymentHeldSessions(in: record.id, excluding: appointmentID)
        return max(0, record.purchase.sessions - claims - holds - credits.reserved[record.id, default: 0])
    }

    func groupCredit(for roster: GroupRoster, currentMembers: Set<UUID>) -> [GroupPurchaseRecord] {
        let owned = roster.members.filter { currentMembers.contains($0.id) }.flatMap { member in
            soloPurchases[member.id, default: []].filter { permitsSharedCredit($0, group: roster) }
        }
        return groupPurchases.filter { $0.purchase.groupID == roster.id } + owned
    }

    func remainingCredit(in record: GroupPurchaseRecord, excluding appointmentID: UUID? = nil) -> Int {
        if byID[record.id]?.clientID != nil {
            return remainingSoloSessions(in: record, excluding: appointmentID)
        }
        return groupAttendance.remaining(in: record, excluding: appointmentID)
    }

    func eligiblePersonalPurchase(clientID: UUID, duration: Int, excluding appointmentID: UUID? = nil) -> GroupPurchaseRecord? {
        GroupPurchaseRecord.eligiblePurchase(in: soloPurchases[clientID, default: []], ownerID: clientID,
                                            duration: duration, headcount: 1) {
            remainingSoloSessions(in: $0, excluding: appointmentID)
        }
    }

    func matchingPersonalSessions(for clientID: UUID, duration: Int, headcount: Int,
                                  excluding appointmentID: UUID, reserving reservedPurchases: [UUID] = []) -> Int {
        let purchases = soloPurchases[clientID, default: []].filter {
            $0.purchase.package.duration == duration && $0.purchase.package.people >= headcount
        }
        return purchases.reduce(0) { count, record in
            let remaining = remainingSoloSessions(in: record, excluding: appointmentID)
            return count + max(0, remaining - reservedPurchases.count { $0 == record.id })
        }
    }

    func payments(on date: String? = nil) -> [BillingCurrency: Int] {
        var amounts: [BillingCurrency: Int] = [:]
        for record in groupPurchases + soloPurchases.values.flatMap({ $0 }) where (date == nil || record.purchase.date == date) && !record.isMovedCredit {
            amounts[record.purchase.currency, default: 0] += record.purchase.charge
        }
        for (_, upgrade) in visitUpgrades where date == nil || upgrade.quote.date == date {
            amounts[upgrade.quote.currency, default: 0] += upgrade.quote.charge
        }
        amounts[.canadianDollar, default: 0] += purchases.reduce(0) { total, item in
            let paid = date == nil || item.purchase.date == date ? item.purchase.amount : 0
            let refunded = refundState(purchaseID: item.entry.id).applied.values
                .filter { date == nil || $0.date == date }.reduce(0) { $0 + $1.amount }
            return total + paid - refunded
        }
        return amounts.filter { $0.value != 0 }
    }

    var visitUpgrades: [(entry: LedgerEntry, upgrade: VisitSessionUpgrade)] {
        groupAttendance.settledUpgrades.compactMap { id in
            guard let entry = byID[id], case .groupAttendance(let operation) = entry.fact,
                  let upgrade = operation.decision?.upgrade else { return nil }
            return (entry, upgrade)
        }
    }

    func billingHeads(for scope: BillingScope) -> [LedgerEntry] {
        LedgerProjection.billingHeads(billingRevisions[scope, default: []])
    }

    func billingPolicy(_ scope: BillingScope) -> BillingPolicyProjection {
        BillingPolicyProjection(billingRevisions[scope, default: []], scope: scope.policyScope ?? .client)
    }

    var visitsWithBillingPolicyReviews: Set<UUID> {
        Set(billingRevisions.keys.compactMap { scope in
            guard case .visit(let id) = scope, !billingPolicy(scope).reviews.isEmpty else { return nil }
            return id
        })
    }

    var tracksPayments: Bool { billingPolicy(.practice).tracksPayments }

    func practiceBilling(charging kind: AttendanceKind? = nil) throws -> (settings: PracticeBilling, revision: UUID?) {
        let policy = billingPolicy(.practice)
        guard case .practice(let settings)? = policy.settled else { throw AttendanceError.billingTermsNeedReview }
        return (settings, policy.chargingWitness(for: kind))
    }

    func clientBilling(_ id: UUID) throws -> ClientBilling {
        guard case .client(let settings)? = billingPolicy(.client(id)).settled else { throw AttendanceError.billingTermsNeedReview }
        return settings
    }

    func visitGuest(_ id: UUID) throws -> VisitGuest {
        guard case .visit(_, let settings)? = billingPolicy(.visit(id)).settled else { throw AttendanceError.billingTermsNeedReview }
        return settings
    }

    func terms(for booking: BookingState, charging kind: AttendanceKind? = nil) throws
        -> (practice: PracticeBilling, revision: UUID?, rate: Int, guest: GuestTerms) {
        let (practice, revision) = try practiceBilling(charging: kind)
        let client = try clientBilling(booking.clientID)
        let visit = try visitGuest(booking.id)
        let guest = visit.attending ? visit.terms.over(client.guest.over(practice.guest)) : GuestTerms()
        return (practice, revision, client.visitRate ?? practice.visitRate, guest)
    }

    func settledBilling(for scope: BillingScope) throws -> LedgerEntry? {
        let heads = billingHeads(for: scope)
        guard let first = heads.first, case .billing(let revision) = first.fact else { return nil }
        guard heads.allSatisfy({
            if case .billing(let other) = $0.fact { return other.change == revision.change }
            return false
        }) else { throw AttendanceError.billingTermsNeedReview }
        return first
    }
}

enum BillingScope: Hashable {
    case practice, sessionPricing, client(UUID), visit(UUID)

    var policyScope: BillingPolicyProjection.Scope? {
        switch self {
        case .practice: .practice
        case .client: .client
        case .visit(let id): .visit(id)
        case .sessionPricing: nil
        }
    }

    init?(_ change: BillingChange, clientID: UUID?) {
        switch change {
        case .practice where clientID == nil: self = .practice
        case .sessionPricing where clientID == nil: self = .sessionPricing
        case .client:
            guard let clientID else { return nil }
            self = .client(clientID)
        case .visit(let id, _) where clientID != nil: self = .visit(id)
        default: return nil
        }
    }
}
