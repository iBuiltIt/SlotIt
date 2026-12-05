import Foundation
import SlotItDomain

struct DirectPrepaidChoiceProjection {
    struct Choice {
        let id: UUID
        let settlement: DirectPrepaidSettlement
    }

    struct Contest {
        let accountingChoice: Choice
        let choices: [Choice]

        var isDisputed: Bool {
            choices.contains { $0.settlement.kept != accountingChoice.settlement.kept }
        }

        var effectiveReleases: Set<UUID> {
            Set(choices.filter { $0.settlement.kept == accountingChoice.settlement.kept }.map(\.settlement.releaseID))
        }
    }

    let byPurchase: [UUID: Contest]
    let heldVisitPurchases: [UUID: UUID]
    let effectiveReleases: Set<UUID>
    let inactiveReleases: Set<UUID>

    init(entries: [LedgerEntry], byID: [UUID: LedgerEntry]) {
        let records: [Choice] = entries.compactMap { entry in
            guard case .settleDirectPrepaid(let settlement) = entry.fact,
                  settlement.matches(id: entry.id, clientID: entry.clientID, in: byID) else { return nil }
            return Choice(id: entry.id, settlement: settlement)
        }
        var contests: [UUID: Contest] = [:]
        var holds: [UUID: UUID] = [:]
        var effective: Set<UUID> = []
        var inactive: Set<UUID> = []
        for (purchaseID, group) in Dictionary(grouping: records, by: \.settlement.purchaseID) {
            guard let first = group.first, group.count == 1 || group.allSatisfy({
                $0.settlement.usesOrdinaryDelivery && $0.settlement.isSameContest(as: first.settlement)
            }) else { continue }
            let superseded = Set(group.flatMap(\.settlement.predecessors))
            let heads = group.filter { !superseded.contains($0.id) }.sorted { $0.id.uuidString < $1.id.uuidString }
            guard let selected = heads.first else { continue }
            let contest = Contest(accountingChoice: selected, choices: heads)
            contests[purchaseID] = contest
            effective.formUnion(contest.effectiveReleases)
            inactive.formUnion(Set(group.map(\.settlement.releaseID)).subtracting(contest.effectiveReleases))
            // Retain one debit for accounting while both exact choices remain open.
            if contest.isDisputed {
                holds[selected.settlement.kept.visitID] = purchaseID
                holds[selected.settlement.released.visitID] = purchaseID
            }
        }
        byPurchase = contests
        heldVisitPurchases = holds
        effectiveReleases = effective
        inactiveReleases = inactive
    }
}
