import Foundation
import GRDB
import SlotItDomain

extension PracticeStore {
    public func practiceOverview(in period: DateInterval) throws -> PracticeOverview {
        let cutoff = now()
        let calendar = sessionCalendar
        // Include visits that started on an earlier civil day and can still overlap this period.
        var day = calendar.startOfDay(for: max(period.start, cutoff).addingTimeInterval(-24 * 60 * 60))
        var days: [Date] = []
        while day < period.end {
            days.append(day)
            guard let next = calendar.date(byAdding: .day, value: 1, to: day) else { break }
            day = next
        }

        return try db.read { db in
            let ledger = try ledgerSnapshot(db)
            let pricing = try? sessionPricing(from: ledger).settings
            let profiles = try Row.fetchAll(db, sql: "SELECT * FROM current_client").map(PracticeDataRecords.profile)
            let people = Dictionary(uniqueKeysWithValues: profiles.map { ($0.client.id, $0) })
            let perClient = try sessionVisits(projecting: days, asOf: cutoff, during: period, snapshot: ledger, in: db)
            var perVisit: [UUID: [(clientID: UUID, visit: SessionVisit)]] = [:]
            for (clientID, visits) in perClient {
                for visit in visits { perVisit[visit.id, default: []].append((clientID, visit)) }
            }
            var packageValues = OverviewPackageValues(ledger: ledger)
            let visits = perVisit.values.compactMap { rows -> PracticeOverview.Visit? in
                guard let visit = rows.first?.visit else { return nil }
                let shared = ledger.groupAttendance.reviews[visit.id]
                let solo = ledger.outcomes[visit.id]?.decision
                let group: GroupRoster?
                let host: UUID
                let calendarDate: Date
                var time = visit.time
                switch visit.source {
                case .booking(let booking):
                    group = shared?.settled.flatMap { $0.decision != nil && $0.soloHostID == nil ? $0.roster : nil }
                        ?? booking.group
                    host = booking.clientID
                    if booking.phase == .conflict && !(time.start < period.end && time.end > period.start),
                       let held = booking.heldTimes.first(where: { $0.start < period.end && $0.end > period.start }) {
                        time = held
                    }
                    calendarDate = booking.time?.start ?? time.start
                case .proposal(let proposal):
                    group = proposal.slot.group?.roster
                    host = proposal.slot.client.id
                    calendarDate = time.start
                }
                guard time.start < period.end && time.end > period.start else { return nil }
                let subject: PracticeOverview.Subject = group.map { .group($0.id) } ?? .client(host)
                let name = group?.name ?? people[host]?.client.name ?? "Client"
                var participants = Set(rows.map(\.clientID))
                participants.insert(host)
                if let group { participants.formUnion(group.members.map(\.id)) }
                let issues = Set(rows.flatMap { $0.visit.issues })
                var flags = Set<PracticeOverview.Issue>()
                if !issues.isDisjoint(with: [.needsPayment, .overage]) { flags.insert(.payment) }
                let needsReview = !issues.isDisjoint(with: [.bookingConflict, .attendanceReview, .needsNewTime])
                if needsReview { flags.insert(.review) }
                let status: PracticeOverview.Status
                var earned: [BillingCurrency: Int] = [:]
                var forecast: [BillingCurrency: Int] = [:]

                if let outcome = visit.outcome {
                    status = outcome == .attended ? .attended : (outcome == .noShow ? .missed : .cancelled)
                    if let decision = shared?.decision {
                        if shared?.hasPackageConflict != true {
                            let packages = [decision.purchaseID].compactMap { $0 } +
                                decision.attendeePayments.values.compactMap(\.purchaseID)
                            for id in packages {
                                earned.merge(packageValues.charge(id), uniquingKeysWith: +)
                            }
                            if let quote = decision.upgrade?.quote {
                                earned[quote.currency, default: 0] += quote.beforeTax
                            }
                        }
                    } else if let solo, !ledger.soloPackageConflicts.contains(visit.id) {
                        switch solo.packagePayment {
                        case .prepaid(let id): earned = packageValues.charge(id)
                        case .needsPayment:
                            if ledger.tracksPayments { flags.insert(.payment) }
                        case nil:
                            if solo.value != 0 { earned[.canadianDollar] = solo.value }
                        }
                    }
                } else if visit.wasRemoved {
                    return nil
                } else if needsReview {
                    if case .proposal = visit.source { return nil }
                    status = .needsReview
                } else if !visit.blackouts.isEmpty {
                    if case .proposal = visit.source { return nil }
                    status = .paused
                } else if time.end <= cutoff {
                    guard case .booking = visit.source else { return nil }
                    status = .awaitingAttendance
                    flags.insert(.attendance)
                } else {
                    status = time.start <= cutoff ? .inProgress : .scheduled
                    if time.start >= period.start {
                        for row in rows {
                            for charge in row.visit.expectedCharges {
                                guard let package = charge.package,
                                      let payer = people[row.clientID],
                                      let quote = overviewQuote(package, payer: payer, pricing: pricing,
                                                               visit: visit, ledger: ledger)
                                else {
                                    flags.insert(.price)
                                    continue
                                }
                                forecast[quote.currency, default: 0] += quote.amount
                            }
                        }
                    }
                }
                return PracticeOverview.Visit(id: visit.id, subject: subject, name: name,
                    participantIDs: participants, time: time, calendarDate: calendarDate, status: status,
                    issues: flags, earned: earned, forecast: forecast, in: period, asOf: cutoff)
            }
            return PracticeOverview(visits: visits, currency: pricing?.currency ?? .canadianDollar, asOf: cutoff)
        }
    }

    private func overviewQuote(_ package: GroupPackage, payer: ClientProfile, pricing: SessionPricing?,
                               visit: SessionVisit, ledger: LedgerSnapshot) -> (currency: BillingCurrency, amount: Int)? {
        guard let pricing else { return nil }
        if pricing.plans.isEmpty, visit.groupName == nil {
            // Older practices can still have a flat per-visit rate.
            if case .booking(let booking) = visit.source, payer.client.id == booking.clientID,
               let terms = try? ledger.terms(for: booking),
               terms.rate > 0 || terms.guest.price != nil {
                return (.canadianDollar, terms.rate + (terms.guest.price ?? 0))
            }
            if case .proposal = visit.source, let client = try? ledger.clientBilling(payer.client.id),
               let practice = try? ledger.practiceBilling().settings,
               let rate = client.visitRate ?? (practice.visitRate > 0 ? practice.visitRate : nil) {
                return (.canadianDollar, rate)
            }
        }
        let offer = GroupPurchaseOffer(soloClient: payer.client, pricing: pricing,
                                      soloPricingPlanID: payer.details.soloPricingPlanID ?? pricing.defaultPlanID)
        guard let quote = offer.quote(package, sessions: 1, date: visit.time.civilDate,
                                      overrides: .init(discount: .amount(minorUnits: 0)))
        else { return nil }
        return (quote.currency, quote.beforeTax)
    }
}

private struct OverviewPackageValues {
    let ledger: LedgerSnapshot
    private var totals: [UUID: [BillingCurrency: PackageCreditValue]] = [:]

    init(ledger: LedgerSnapshot) { self.ledger = ledger }

    mutating func charge(_ id: UUID) -> [BillingCurrency: Int] {
        guard let record = ledger.credits.records[id] else { return [:] }
        return total(record).mapValues {
            $0.share(1, of: record.purchase.sessions).roundedMinorUnits
        }
    }

    private mutating func total(_ record: GroupPurchaseRecord) -> [BillingCurrency: PackageCreditValue] {
        if let cached = totals[record.id] { return cached }
        let purchase = record.purchase
        var result: [BillingCurrency: PackageCreditValue] = [:]
        if record.isMovedCredit, case .packageCreditMove(let move) = ledger.byID[record.id]?.fact {
            // Carry the allocated pre-tax totals through transfers. A use takes one share of the result.
            for (sourceID, count) in move.allocations {
                guard let source = ledger.credits.records[sourceID] else { continue }
                for (currency, amount) in total(source) {
                    result[currency, default: .init()] += amount.share(count, of: source.purchase.sessions)
                }
            }
        } else {
            result[purchase.currency] = PackageCreditValue(minorUnits: purchase.beforeTax)
        }
        totals[record.id] = result
        return result
    }
}
