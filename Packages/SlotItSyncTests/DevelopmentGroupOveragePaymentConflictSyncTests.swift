import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
import Testing

@MainActor
struct DevelopmentGroupOveragePaymentConflictSyncTests {
    @Test(arguments: [false, true], [false, true])
    func eitherPeerCanKeepTheOtherOveragePaymentChoiceAfterRestore(keepUpgrade: Bool, simultaneousChoices: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture(withThirdClient: true, maximumPeople: 3)
        let host = fixture.clientID
        let selfPayer = try #require(fixture.thirdClientID)
        let members = [host, fixture.recipientID]
        let group = try fixture.first.store.createClientGroup(memberIDs: members, defaults: .init(duration: 60, name: "Example pair"))
        let base = GroupPackage(duration: 60, people: 2)
        let personal = DevelopmentProfileCloudFixture.package
        let hostReceipt = UUID(), personalReceipt = UUID()
        let hostAccount = PackagePurchaseAccount.groupBuyer(groupID: group.id, clientID: host)
        let selfAccount = PackagePurchaseAccount.personal(selfPayer)
        for (account, package, id) in [(hostAccount, base, hostReceipt), (selfAccount, personal, personalReceipt)] {
            let quote = try #require(try fixture.first.store.packagePurchaseOffer(for: account)
                .quote(package, sessions: 2, date: "2026-12-01", planID: fixture.originalPlan.id))
            #expect(try fixture.first.store.recordPackagePurchase(quote, for: account, id: id) == .recorded)
        }
        let setup = try await fixture.upload(fixture.first).map(\.operation.id)
        #expect(Set(setup) == [group.revisionID, hostReceipt, personalReceipt])
        try await fixture.fetch(Array(setup.reversed()), on: fixture.second)
        let time = try AppointmentTime(civilDate: "2026-12-02", minuteOfDay: 540, zone: .gmt, duration: 60)
        let visit = try fixture.first.store.book(groupID: group.id, expectedRevisionID: group.revisionID, at: time)
        let booking = try await fixture.upload(fixture.first)
        #expect(booking.count == 1)
        try await fixture.fetch(booking.map(\.operation.id), on: fixture.second)
        let session = try fixture.first.store.groupAttendanceSession(for: visit)
        let attendance = Set(members).union([selfPayer])
        let preview = try fixture.first.store.previewGroupAttendance(attendance, guestCount: 1, useSmallerPackage: true,
            additionalOwnSessions: [selfPayer], in: session)
        let initial = try #require(preview.operation.decision)
        let attendeePayments: [UUID: GroupAttendeePayment] = [selfPayer: .prepaid(personalReceipt)]
        #expect(initial.purchaseID == hostReceipt && initial.overage == .open(coveredPeople: 2))
        #expect(initial.attendeePayments == attendeePayments)
        let overageID = UUID()
        _ = try fixture.first.store.saveGroupAttendance(preview, in: session, id: overageID)
        #expect(try await fixture.upload(fixture.first).map(\.operation.id) == [overageID])
        try await fixture.fetch([overageID], on: fixture.second)

        let upgradeID = UUID(), freeID = UUID()
        let firstPayment = try hostPayment(for: visit, on: fixture.first.store)
        let secondPayment = try hostPayment(for: visit, on: fixture.second.store)
        #expect(firstPayment == secondPayment && firstPayment.billableGuests == 1 && firstPayment.complimentaryPlaces == 1)
        let upgrade = try #require(firstPayment.upgrade)
        #expect(upgrade.quote.charge == 3_000)
        try fixture.first.store.saveDropInPayment(.upgrade, from: firstPayment, id: upgradeID)
        try fixture.second.store.saveDropInPayment(.noCharge(clients: [], guests: 1), from: secondPayment, id: freeID)
        let upgrades = try await fixture.upload(fixture.first)
        let waivers = try await fixture.upload(fixture.second)
        #expect(upgrades.map(\.operation.id) == [upgradeID] && waivers.map(\.operation.id) == [freeID])
        let upgraded = try attendanceOperation(in: try #require(upgrades.first))
        let noCharge = try attendanceOperation(in: try #require(waivers.first))
        let upgradedDecision = GroupAttendanceDecision(attendeeIDs: attendance, purchaseID: hostReceipt, guestCount: 1,
            attendeePayments: attendeePayments, payerID: host, upgrade: upgrade)
        let freeDecision = GroupAttendanceDecision(attendeeIDs: attendance, purchaseID: hostReceipt, guestCount: 1,
            attendeePayments: attendeePayments, payerID: host, noChargeGuestCount: 1)
        #expect(upgraded.decision == upgradedDecision && noCharge.decision == freeDecision)
        #expect(upgraded.dropInPaymentResolution == .upgrade && noCharge.dropInPaymentResolution == .noCharge)
        for operation in [upgraded, noCharge] {
            #expect(operation.predecessors == [overageID] && operation.bookingHeads == session.bookingHeads)
        }

        try await fixture.fetch([freeID, freeID], on: fixture.first)
        try await fixture.fetch([upgradeID, upgradeID], on: fixture.second)
        var rivals: Set<UUID> = [upgradeID, freeID]
        for peer in [fixture.first, fixture.second] {
            try assertPayment(on: peer.store, visit: visit, heads: rivals, decision: initial, unresolved: true, upgrade: upgrade,
                              host: host, hostReceipt: hostReceipt, selfPayer: selfPayer, personalReceipt: personalReceipt)
        }
        try await fixture.checkCaughtUp()

        var restored = try await fixture.restore(from: fixture.first.store, expectedRemainingSessions: 4)
        for peer in [restored.first, restored.second] {
            try assertPayment(on: peer.store, visit: visit, heads: rivals, decision: initial, unresolved: true, upgrade: upgrade,
                              host: host, hostReceipt: hostReceipt, selfPayer: selfPayer, personalReceipt: personalReceipt)
            let review = try #require(try peer.store.groupAttendanceReviews()[visit.id])
            #expect(Set(review.recordedChoices.map(\.id)) == rivals)
            let up = try #require(review.recordedChoices.first { $0.id == upgradeID })
            let free = try #require(review.recordedChoices.first { $0.id == freeID })
            #expect(up.decision == upgradedDecision && up.dropInPaymentResolution == .upgrade)
            #expect(free.decision == freeDecision && free.dropInPaymentResolution == .noCharge)
        }
        var upgradeAlternative = upgradeID
        var freeAlternative = freeID
        if simultaneousChoices {
            upgradeAlternative = UUID()
            freeAlternative = UUID()
            for (peer, selected, id, expected) in [(restored.first, upgradeID, upgradeAlternative, upgradedDecision),
                                                  (restored.second, freeID, freeAlternative, freeDecision)] {
                let session = try peer.store.groupAttendanceSession(for: visit)
                let choice = try peer.store.previewGroupAttendanceChoice(selected, in: session)
                #expect(choice.operation.predecessors == rivals && choice.operation.keptDropInPaymentID == selected)
                #expect(choice.operation.decision == expected)
                _ = try peer.store.saveGroupAttendance(choice, in: session, id: id)
                let sent = try await restored.upload(peer)
                #expect(sent.map(\.operation.id) == [id])
                #expect(try attendanceOperation(in: try #require(sent.first)) == choice.operation)
            }
            try await restored.fetch([freeAlternative, freeAlternative], on: restored.first)
            try await restored.fetch([upgradeAlternative, upgradeAlternative], on: restored.second)
            rivals = [upgradeAlternative, freeAlternative]
            for peer in [restored.first, restored.second] {
                try assertPayment(on: peer.store, visit: visit, heads: rivals, decision: initial, unresolved: true, upgrade: upgrade,
                                  host: host, hostReceipt: hostReceipt, selfPayer: selfPayer, personalReceipt: personalReceipt)
                let review = try #require(try peer.store.groupAttendanceReviews()[visit.id])
                #expect(Set(review.recordedChoices.map(\.id)) == rivals)
            }
            try await restored.checkCaughtUp()
            restored = try await restored.restore(from: restored.second.store, expectedRemainingSessions: 4)
            for peer in [restored.first, restored.second] {
                let review = try #require(try peer.store.groupAttendanceReviews()[visit.id])
                let up = try #require(review.recordedChoices.first { $0.id == upgradeAlternative })
                let free = try #require(review.recordedChoices.first { $0.id == freeAlternative })
                #expect(up.decision == upgradedDecision && up.dropInPaymentResolution == .upgrade)
                #expect(free.decision == freeDecision && free.dropInPaymentResolution == .noCharge)
            }
        }
        let chooser = keepUpgrade ? restored.second : restored.first
        let receiver = keepUpgrade ? restored.first : restored.second
        let selected = keepUpgrade ? upgradeAlternative : freeAlternative
        let decision = keepUpgrade ? upgradedDecision : freeDecision
        let review = try chooser.store.groupAttendanceSession(for: visit)
        let choice = try chooser.store.previewGroupAttendanceChoice(selected, in: review)
        #expect(choice.operation.predecessors == rivals && choice.operation.decision == decision)
        #expect(choice.operation.keptDropInPaymentID == selected && choice.operation.dropInPaymentResolution == nil)
        let choiceID = UUID()
        _ = try chooser.store.saveGroupAttendance(choice, in: review, id: choiceID)
        let pending = try await restored.pending(chooser)
        #expect(pending.map(\.operation.id) == [choiceID])
        #expect(try attendanceOperation(in: try #require(pending.first)) == choice.operation)
        let local = try restored.restoreLocal(from: chooser.store, expectedRemainingSessions: 4)
        let pendingIDs = try await local.db.read { try UUID.fetchAll($0, sql: "SELECT op_id FROM ledger_outbox") }
        #expect(pendingIDs == [choiceID])
        try assertPayment(on: local, visit: visit, heads: [choiceID], decision: decision, unresolved: false, upgrade: upgrade,
                          host: host, hostReceipt: hostReceipt, selfPayer: selfPayer, personalReceipt: personalReceipt)
        #expect(try await restored.upload(chooser) == pending)
        try await restored.fetch([choiceID, choiceID], on: receiver)
        for peer in [chooser, receiver] {
            try assertPayment(on: peer.store, visit: visit, heads: [choiceID], decision: decision, unresolved: false, upgrade: upgrade,
                              host: host, hostReceipt: hostReceipt, selfPayer: selfPayer, personalReceipt: personalReceipt)
            try restored.checkRetained(pending, on: peer)
        }
        try await restored.checkCaughtUp()

        let settled = try await restored.restore(from: local, expectedRemainingSessions: 4)
        let laterSession = try settled.second.store.groupAttendanceSession(for: visit)
        let later = try settled.second.store.previewGroupAttendance([host, selfPayer], guestCount: 2, in: laterSession)
        let laterDecision = try #require(later.operation.decision)
        #expect(later.operation.predecessors == [choiceID])
        #expect(laterDecision.purchaseID == hostReceipt && laterDecision.attendeePayments == attendeePayments)
        #expect(laterDecision.upgrade == decision.upgrade && laterDecision.noChargeGuestCount == decision.noChargeGuestCount)
        let laterID = UUID()
        _ = try settled.second.store.saveGroupAttendance(later, in: laterSession, id: laterID)
        let sent = try await settled.upload(settled.second)
        #expect(sent.map(\.operation.id) == [laterID])
        #expect(try attendanceOperation(in: try #require(sent.first)) == later.operation)
        try await settled.fetch([laterID], on: settled.first)
        try assertPayment(on: settled.first.store, visit: visit, heads: [laterID], decision: laterDecision, unresolved: false,
                          upgrade: upgrade, host: host, hostReceipt: hostReceipt, selfPayer: selfPayer, personalReceipt: personalReceipt)
        let rows = try settled.first.store.sessionLog(for: host, includingCharges: true)
        let payments = rows.filter { if case .sessionUpgrade = $0.activity { true } else { false } }
        #expect(payments.map(\.id) == (keepUpgrade ? [.transaction(upgradeID)] : []))
        try await settled.checkCaughtUp()
    }

    enum UpgradeReview: CaseIterable, Sendable { case keepFirst, keepSecond, sameAmount }

    @Test(arguments: UpgradeReview.allCases, [false, true])
    func distinctUpgradePaymentsStayCollectedWhenEitherPeerChooses(keeping: UpgradeReview, separateRoots: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture(withThirdClient: true, maximumPeople: 3)
        let first = fixture.first, second = fixture.second
        let host = fixture.clientID, member = fixture.recipientID, selfPayer = try #require(fixture.thirdClientID)
        let group = try first.store.createClientGroup(memberIDs: [host, member], defaults: .init(duration: 60))
        let account = PackagePurchaseAccount.groupBuyer(groupID: group.id, clientID: host)
        let package = GroupPackage(duration: 60, people: 2), personal = DevelopmentProfileCloudFixture.package
        let smaller = UUID(), independent = UUID()
        for (account, package, receipt) in [(account, package, smaller), (.personal(selfPayer), personal, independent)] {
            let offer = try first.store.packagePurchaseOffer(for: account)
            let quote = try #require(offer.quote(package, sessions: 2, date: "2026-12-01", planID: fixture.originalPlan.id))
            #expect(try first.store.recordPackagePurchase(quote, for: account, id: receipt) == .recorded)
        }
        let refundable = UUID()
        try first.store.recordPurchase(.init(date: "2026-11-29", sessions: 1, amount: 5_000), clientID: member, id: refundable)
        let setup = try await fixture.upload(first)
        #expect(Set(setup.map(\.operation.id)) == [group.revisionID, smaller, independent, refundable])
        try await fixture.fetch(setup.map(\.operation.id), on: second)
        let time = try AppointmentTime(civilDate: "2026-12-02", minuteOfDay: 540, zone: .gmt, duration: 60)
        let visit = try first.store.book(groupID: group.id, expectedRevisionID: group.revisionID, at: time)
        let booking = try await fixture.upload(first)
        #expect(booking.count == 1)
        try await fixture.fetch(booking.map(\.operation.id), on: second)
        let session = try first.store.groupAttendanceSession(for: visit)
        let attendees: Set<UUID> = [host, member, selfPayer]
        let preview = try first.store.previewGroupAttendance(attendees, guestCount: 1, useSmallerPackage: true,
                                                            additionalOwnSessions: [selfPayer], in: session)
        let baseline = try #require(preview.operation.decision)
        #expect(baseline.purchaseID == smaller && baseline.overage == .open(coveredPeople: 2))
        let origin = UUID()
        _ = try first.store.saveGroupAttendance(preview, in: session, id: origin)
        let firstRoot = try await fixture.upload(first)
        #expect(firstRoot.map(\.operation.id) == [origin])
        #expect(try attendanceOperation(in: #require(firstRoot.first)) == preview.operation)
        let otherOrigin: UUID
        var roots = firstRoot
        if separateRoots {
            let otherSession = try second.store.groupAttendanceSession(for: visit)
            let other = try second.store.previewGroupAttendance(attendees, guestCount: 1, useSmallerPackage: true,
                                                                 additionalOwnSessions: [selfPayer], in: otherSession)
            #expect(other.operation == preview.operation)
            otherOrigin = UUID()
            _ = try second.store.saveGroupAttendance(other, in: otherSession, id: otherOrigin)
            let secondRoot = try await fixture.upload(second)
            #expect(secondRoot.map(\.operation.id) == [otherOrigin])
            #expect(try attendanceOperation(in: #require(secondRoot.first)) == preview.operation)
            roots.append(contentsOf: secondRoot)
        } else {
            otherOrigin = origin
            try await fixture.fetch([origin], on: second)
        }

        let original = fixture.originalPlan
        let rates = original.prices.map { rate in
            rate.people == 3 ? SessionPricing.Price(duration: rate.duration, people: 3, cents: 12_700) : rate
        }
        let changed = SessionPricing.Plan(id: original.id, name: original.name, prices: rates)
        var pricing: UUID?
        if keeping != .sameAmount {
            pricing = try second.store.saveSessionPricing(.init(durations: [60], maximumPeople: 3, plans: [changed]),
                                                          expectedRevisionID: second.store.sessionPricing().revisionID)
            #expect(try await fixture.upload(second).map(\.operation.id) == pricing.map { [$0] })
        }
        let oldChoice = try hostPayment(for: visit, on: first.store)
        let newChoice = try hostPayment(for: visit, on: second.store)
        let oldQuote = try #require(oldChoice.upgrade), newQuote = try #require(newChoice.upgrade)
        #expect(oldQuote.quote.charge == 3_000 && newQuote.quote.charge == (keeping == .sameAmount ? 3_000 : 4_700))
        #expect(oldQuote.quote.date == newQuote.quote.date)
        let paidDate = oldQuote.quote.date
        let left = UUID(), right = UUID()
        let balances: Decimal = 5
        var alternatives: [UUID: GroupAttendanceOperation] = [:]
        var raw: [PracticeSyncStoredOperation] = []
        for (peer, review, id, quote) in [(first, oldChoice, left, oldQuote), (second, newChoice, right, newQuote)] {
            try peer.store.saveDropInPayment(.upgrade, from: review, id: id)
            let saved = try await fixture.pending(peer)
            #expect(saved.map(\.operation.id) == [id])
            let operation = try attendanceOperation(in: try #require(saved.first))
            #expect(operation.predecessors == [id == left ? origin : otherOrigin] && operation.bookingHeads == session.bookingHeads)
            #expect(operation.dropInPaymentResolution == .upgrade && operation.decision?.purchaseID == smaller)
            #expect(operation.decision?.upgrade == quote && operation.decision?.attendeePayments == [selfPayer: .prepaid(independent)])
            #expect(try peer.store.dailyValue(on: paidDate).paymentsCollected == quote.quote.charge)
            #expect(try cashRows(on: peer.store, clientID: host) == [id: quote])
            let pending = try fixture.restoreLocal(from: peer.store, expectedRemainingSessions: balances)
            #expect(try pending.prepareBackupExport().summary.pending == 1)
            #expect(try cashRows(on: pending, clientID: host) == [id: quote])
            #expect(try pending.ledgerHistory().first { $0.id == id }?.fact == .groupAttendance(operation))
            #expect(try await fixture.upload(peer) == saved)
            raw.append(contentsOf: saved)
            alternatives[id] = operation
        }
        let refundID = UUID()
        let refund = SessionRefund(purchaseID: refundable, date: paidDate, sessions: 0, amount: 400, note: "Independent price correction")
        try first.store.refundPurchase(refundable, on: refund.date, sessions: refund.sessions, amount: refund.amount,
                                       note: refund.note, id: refundID)
        let refunds = try await fixture.upload(first)
        #expect(refunds.map(\.operation.id) == [refundID])
        #expect(try PracticeLedgerSyncWire.decode(#require(refunds.first)).entry.fact == .refund(refund))
        if separateRoots {
            try await fixture.fetch([otherOrigin], on: first)
            try await fixture.fetch([origin], on: second)
        }
        try await fixture.fetch((pricing.map { [$0] } ?? []) + [right, right], on: first)
        try await fixture.fetch([left, refundID], on: second)
        let heads: Set<UUID> = [left, right]
        let bothCash = [left: oldQuote, right: newQuote]
        let expectedCash = keeping == .sameAmount
            ? [(left.uuidString < right.uuidString ? left : right): oldQuote] : bothCash
        func check(on store: PracticeStore, heads: Set<UUID>, decision: GroupAttendanceDecision?, open: Bool) throws {
            let review = try #require(try store.groupAttendanceReviews()[visit.id])
            #expect(review.headIDs == heads && review.decision == decision && review.needsReview == open && !review.hasPendingOperations)
            #expect(review.requiresPaymentChoice == open)
            #expect(try cashRows(on: store, clientID: host) == expectedCash)
            #expect(try store.dailyValue(on: paidDate).paymentsCollected == expectedCash.values.reduce(0) { $0 + $1.quote.charge } - refund.amount)
            #expect(try store.refundState(purchaseID: refundable).applied == [refundID: refund])
            #expect(try store.ledgerHistory().filter { if case .refund = $0.fact { true } else { false } }.map(\.id) == [refundID])
            #expect(try store.soloPackages(clientID: host).balances[package] == 1)
            #expect(try store.soloPackages(clientID: selfPayer).balances[personal] == 1)
            for (owner, expected) in [(host, smaller), (selfPayer, independent)] {
                let rows = try store.sessionLog(for: owner, includingCharges: true)
                    .filter { $0.id == .payment(visit.id, isGroupPayer: owner == host) }
                let row = try #require(rows.first)
                #expect(rows.count == 1)
                guard case .sessionCharge(_, _, .prepaid(let receipt), _) = row.activity else { throw AttendanceError.invalidEntry }
                #expect(receipt == expected)
            }
        }
        let beforeChoice = keeping == .sameAmount ? alternatives[left]?.decision : baseline
        for peer in [first, second] {
            try check(on: peer.store, heads: heads, decision: beforeChoice, open: keeping != .sameAmount)
            try fixture.checkRetained(roots + raw + refunds, on: peer)
        }
        try await fixture.checkCaughtUp()

        let recoveredOpen = try await fixture.restore(from: first.store, expectedRemainingSessions: balances)
        for peer in [recoveredOpen.first, recoveredOpen.second] {
            try check(on: peer.store, heads: heads, decision: beforeChoice, open: keeping != .sameAmount)
        }
        var resumed = recoveredOpen
        var finalHeads = heads
        var kept = try #require(beforeChoice)
        if keeping != .sameAmount {
            let chooser = keeping == .keepFirst ? recoveredOpen.second : recoveredOpen.first
            let receiver = keeping == .keepFirst ? recoveredOpen.first : recoveredOpen.second
            let selected = keeping == .keepFirst ? left : right
            kept = try #require(alternatives[selected]?.decision)
            let reviewSession = try chooser.store.groupAttendanceSession(for: visit)
            let recordedChoices = try #require(reviewSession.review).recordedChoices
            #expect(Set(recordedChoices.map(\.id)) == heads)
            for choice in recordedChoices {
                #expect(choice.isPaymentChoice && choice.dropInPaymentResolution == .upgrade && choice.decision == alternatives[choice.id]?.decision)
            }
            let choice = try chooser.store.previewGroupAttendanceChoice(selected, in: reviewSession)
            #expect(choice.operation.predecessors == heads && choice.operation.keptDropInPaymentID == selected && choice.operation.decision == kept)
            let resolution = UUID()
            _ = try chooser.store.saveGroupAttendance(choice, in: reviewSession, id: resolution)
            let queued = try await recoveredOpen.pending(chooser)
            #expect(queued.map(\.operation.id) == [resolution])
            #expect(try attendanceOperation(in: #require(queued.first)) == choice.operation)
            let pendingChoice = try recoveredOpen.restoreLocal(from: chooser.store, expectedRemainingSessions: balances)
            #expect(try pendingChoice.prepareBackupExport().summary.pending == 1)
            finalHeads = [resolution]
            try check(on: pendingChoice, heads: finalHeads, decision: kept, open: false)
            #expect(try await recoveredOpen.upload(chooser) == queued)
            try await recoveredOpen.fetch([resolution, resolution], on: receiver)
            for peer in [chooser, receiver] {
                try check(on: peer.store, heads: finalHeads, decision: kept, open: false)
            }
            try await recoveredOpen.checkCaughtUp()
            resumed = try await recoveredOpen.restore(from: pendingChoice, expectedRemainingSessions: balances)
        }
        let laterSession = try resumed.second.store.groupAttendanceSession(for: visit)
        let later = try resumed.second.store.previewGroupAttendance(attendees.subtracting([member]), guestCount: 2, in: laterSession)
        let decision = try #require(later.operation.decision)
        #expect(later.operation.predecessors == finalHeads && decision.upgrade == kept.upgrade && decision.attendeePayments == kept.attendeePayments)
        let followup = UUID()
        _ = try resumed.second.store.saveGroupAttendance(later, in: laterSession, id: followup)
        let sent = try await resumed.upload(resumed.second)
        #expect(sent.map(\.operation.id) == [followup])
        #expect(try attendanceOperation(in: #require(sent.first)) == later.operation)
        try await resumed.fetch([followup], on: resumed.first)
        for peer in [resumed.first, resumed.second] {
            try check(on: peer.store, heads: [followup], decision: decision, open: false)
        }
        try await resumed.checkCaughtUp()
    }

    private func cashRows(on store: PracticeStore, clientID: UUID) throws -> [UUID: VisitSessionUpgrade] {
        let rows = try store.sessionLog(for: clientID, includingCharges: true)
        return Dictionary(uniqueKeysWithValues: rows.compactMap { row in
            guard case .sessionUpgrade(let upgrade) = row.activity, case .transaction(let id) = row.id else { return nil }
            return (id, upgrade)
        })
    }

    private func hostPayment(for visit: Appointment, on store: PracticeStore) throws -> VisitDropInPayment {
        let lines = try store.reviewVisitPayment(for: visit)
        let host = try #require(lines.first { $0.isHost })
        #expect(host.status == .overage)
        #expect(lines.first { !$0.isHost }?.status == .covered)
        return try #require(host.dropInPayment)
    }

    private func attendanceOperation(in entry: PracticeSyncStoredOperation) throws -> GroupAttendanceOperation {
        #expect(entry.operation.recordType == PracticeLedgerSyncWire.ordinaryRecordType)
        guard case .groupAttendance(let operation) = try PracticeLedgerSyncWire.decode(entry).entry.fact
        else { throw AttendanceError.invalidEntry }
        return operation
    }

    private func assertPayment(on store: PracticeStore, visit: Appointment, heads: Set<UUID>, decision: GroupAttendanceDecision,
                               unresolved: Bool, upgrade: VisitSessionUpgrade, host: UUID, hostReceipt: UUID,
                               selfPayer: UUID, personalReceipt: UUID) throws {
        let review = try #require(try store.groupAttendanceReviews()[visit.id])
        #expect(review.headIDs == heads && review.decision == decision && review.needsReview == unresolved)
        let hostRows = try store.sessionLog(for: host, includingCharges: true).filter { $0.id == .payment(visit.id, isGroupPayer: true) }
        let attendeeRows = try store.sessionLog(for: selfPayer, includingCharges: true).filter { $0.id == .payment(visit.id, isGroupPayer: false) }
        #expect(hostRows.count == 1 && attendeeRows.count == 1)
        guard case .sessionCharge(_, _, .prepaid(let actualHostReceipt), _)? = hostRows.first?.activity,
              case .sessionCharge(_, _, .prepaid(let actualPersonalReceipt), _)? = attendeeRows.first?.activity
        else { throw AttendanceError.invalidEntry }
        #expect(actualHostReceipt == hostReceipt && actualPersonalReceipt == personalReceipt)
        #expect(try store.soloPackages(clientID: host).balances[upgrade.base] == 1)
        #expect(try store.soloPackages(clientID: selfPayer).balances[DevelopmentProfileCloudFixture.package] == 1)
        #expect(try store.dailyValue(on: upgrade.quote.date).paymentsCollected == (decision.upgrade == nil ? 0 : upgrade.quote.charge))
    }
}
