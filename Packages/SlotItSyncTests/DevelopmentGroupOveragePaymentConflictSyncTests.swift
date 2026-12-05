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
