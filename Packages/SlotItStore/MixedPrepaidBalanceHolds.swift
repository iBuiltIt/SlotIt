import Foundation
import SlotItDomain

/// A disputed direct and transferred charge for one visit names two units.
/// Reserve one unit from each source until a choice settles the attendance.
struct MixedPrepaidBalanceHolds {
    let fundingByVisit: [UUID: Set<UUID>]
    private let countByFunding: [UUID: Int]

    init(outcomes: [UUID: OutcomeState], ledger: [UUID: LedgerEntry], credits: PackageCreditProjection) {
        var fundingByVisit: [UUID: Set<UUID>] = [:]
        var countByFunding: [UUID: Int] = [:]
        for (visit, outcome) in outcomes where outcome.needsResolution && outcome.decision == nil {
            guard outcome.headIDs.count == 2 else { continue }
            let choices = outcome.headIDs.compactMap { id -> (funding: UUID, moved: Bool, booking: UUID, client: UUID)? in
                guard let entry = ledger[id], let client = entry.clientID,
                      case .outcome(let operation) = entry.fact, operation.appointmentID == visit,
                      let bookingHeads = operation.observedBookingHeads, bookingHeads.count == 1, let booking = bookingHeads.first,
                      let decision = operation.decision, decision.kind == .attended, decision.requiredPeople == 1,
                      let funding = decision.packagePayment?.purchaseID, let record = credits.records[funding],
                      record.purchase.groupID == client, record.purchase.package.people == 1 else { return nil }
                if record.isMovedCredit {
                    guard case .packageCreditMove(let transfer)? = ledger[funding]?.fact, transfer.sourceGroupID == nil
                    else { return nil }
                } else {
                    guard record.purchase.sharedGroupID == nil, ledger[funding]?.paymentApplicationID == nil
                    else { return nil }
                }
                return (funding, record.isMovedCredit, booking, client)
            }
            guard choices.count == 2, choices[0].moved != choices[1].moved,
                  choices[0].booking == choices[1].booking, choices[0].client == choices[1].client
            else { continue }
            let funding = Set(choices.map(\.funding))
            fundingByVisit[visit] = funding
            for id in funding { countByFunding[id, default: 0] += 1 }
        }
        self.fundingByVisit = fundingByVisit
        self.countByFunding = countByFunding
    }

    func units(for funding: UUID, excluding visit: UUID?) -> Int {
        let ownHold = visit.flatMap { fundingByVisit[$0]?.contains(funding) } == true ? 1 : 0
        return countByFunding[funding, default: 0] - ownHold
    }
}
