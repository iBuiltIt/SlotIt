import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
import Testing

@MainActor
struct DevelopmentGroupAttendanceCorrectionsSyncTests {
    @Test(arguments: [false, true])
    func groupPresenceAndGuestEditsKeepASeparatePaidAttendee(guestDeliveryFirst: Bool) async throws {
        try await compareEditsWithASeparatePaidAttendee(capacity: 3, chooseOnFirst: guestDeliveryFirst)
    }

    @Test(arguments: [false, true])
    func eitherPeerCanKeepAnExactRosterAndTheSeparatePaidAttendee(chooseOnFirst: Bool) async throws {
        try await compareEditsWithASeparatePaidAttendee(capacity: 2, chooseOnFirst: chooseOnFirst)
    }

    private func compareEditsWithASeparatePaidAttendee(capacity: Int, chooseOnFirst: Bool) async throws {
        let example = try await GroupVisit(capacity: capacity, includesSelfPayer: true)
        let fixture = example.fixture
        let selfPayer = try #require(example.selfPayer)
        let separatePurchase = try #require(example.selfPayerPurchaseID)
        let basePeople = Set([fixture.clientID, selfPayer])
        let firstPeople = basePeople.union([fixture.recipientID])
        let initialHeads = Set([example.firstAttendanceID])
        let first = try await example.save(on: fixture.first, people: firstPeople, guests: 0, fixture: fixture, parents: initialHeads)
        let second = try await example.save(on: fixture.second, people: basePeople, guests: 1, fixture: fixture, parents: initialHeads)
        for (peer, correction) in [(fixture.first, first), (fixture.second, second)] {
            #expect(correction.operation.decision?.attendeePayments == [selfPayer: .prepaid(separatePurchase)])
            let pending = try fixture.restoreLocal(from: peer.store, expectedRemainingSessions: 4)
            #expect(try pendingIDs(pending) == [correction.id])
            try example.check(on: pending, heads: [correction.id], decision: correction.operation.decision, conflict: false)
            #expect(try await fixture.upload(peer) == [correction.envelope])
        }
        let deliveries = [(fixture.first, second), (fixture.second, first)]
        for (peer, correction) in chooseOnFirst ? deliveries : Array(deliveries.reversed()) {
            try await fixture.fetch([correction.id, correction.id], on: peer)
            try fixture.checkRetained([first.envelope, second.envelope], on: peer)
        }
        let heads = Set([first.id, second.id])
        let disputed = capacity == 2
        let current = disputed ? example.decision(people: basePeople, guests: 0) : example.decision(people: firstPeople, guests: 1)
        for peer in [fixture.first, fixture.second] {
            try example.check(on: peer.store, heads: heads, decision: current, conflict: disputed)
        }
        try await fixture.checkCaughtUp()

        let recovered = try await fixture.restore(from: fixture.first.store, expectedRemainingSessions: 4)
        let chooser = chooseOnFirst ? recovered.first : recovered.second
        let receiver = chooseOnFirst ? recovered.second : recovered.first
        let session = try chooser.store.groupAttendanceSession(for: example.visit)
        let alternatives = try #require(session.review?.recordedChoices)
        #expect(Set(alternatives.map(\.id)) == (disputed ? heads : []))
        let sent: Correction
        if disputed {
            let selected = chooseOnFirst ? second : first
            let preview = try chooser.store.previewGroupAttendanceChoice(selected.id, in: session)
            #expect(preview.operation.decision == selected.operation.decision && preview.operation.predecessors == heads)
            sent = try await example.record(preview, in: session, on: chooser, fixture: recovered)
        } else {
            sent = try await example.save(on: chooser, people: firstPeople, guests: 0, fixture: recovered, parents: heads)
        }
        let pending = try recovered.restoreLocal(from: chooser.store, expectedRemainingSessions: 4)
        #expect(try pendingIDs(pending) == [sent.id])
        try example.check(on: pending, heads: [sent.id], decision: sent.operation.decision, conflict: false)
        #expect(try await recovered.upload(chooser, acknowledge: false) == [sent.envelope])
        try await recovered.fetch([sent.id], on: receiver)
        #expect(try await recovered.upload(chooser) == [sent.envelope])
        try example.check(on: receiver.store, heads: [sent.id], decision: sent.operation.decision, conflict: false)
        let settled = try await recovered.restore(from: receiver.store, expectedRemainingSessions: 4)
        let next = try await example.save(on: settled.second, people: basePeople, guests: 0, fixture: settled, parents: [sent.id])
        #expect(try await settled.upload(settled.second) == [next.envelope])
        try await settled.fetch([next.id], on: settled.first)
        try example.check(on: settled.first.store, heads: [next.id], decision: next.operation.decision, conflict: false)
        try await settled.checkCaughtUp()
    }

    @Test func independentPresenceAndGuestCorrectionsKeepTheSameDebit() async throws {
        let example = try await GroupVisit(capacity: 3)
        let fixture = example.fixture
        let changes = try await example.makeConcurrentCorrections()
        let heads: Set<UUID> = [changes.0.id, changes.1.id]
        let expected = example.decision(people: [fixture.clientID, fixture.recipientID], guests: 1)
        for peer in [fixture.first, fixture.second] {
            try example.check(on: peer.store, heads: heads, decision: expected, conflict: false)
        }

        let restored = try await fixture.restore(from: fixture.second.store, expectedRemainingSessions: 3)
        for peer in [restored.first, restored.second] {
            try example.check(on: peer.store, heads: heads, decision: expected, conflict: false)
        }
        let following = try await example.save(on: restored.second, people: expected.attendeeIDs, guests: 0,
                                               fixture: restored, parents: heads)
        let pending = try restored.restoreLocal(from: restored.second.store, expectedRemainingSessions: 3)
        #expect(try pendingIDs(pending) == [following.id])
        try example.check(on: pending, heads: [following.id], decision: following.operation.decision, conflict: false)
        #expect(try await restored.upload(restored.second) == [following.envelope])
        try await restored.fetch([following.id], on: restored.first)
        try example.check(on: restored.first.store, heads: [following.id], decision: following.operation.decision,
                          conflict: false)
        try await restored.checkCaughtUp()
    }

    @Test(arguments: [false, true], [false, true])
    func eitherPeerCanKeepTheOtherPeersCorrectionOrClear(keepSecond: Bool, clearsAttendance: Bool) async throws {
        let example = try await GroupVisit(capacity: 2)
        let fixture = example.fixture
        let changes = try await example.makeConcurrentCorrections(clearsAttendance: clearsAttendance)
        let heads: Set<UUID> = [changes.0.id, changes.1.id]
        let base = example.decision(people: [fixture.clientID], guests: 0)
        let otherReceipt = !clearsAttendance && keepSecond ? try await example.addAnotherReceipt() : nil
        let independentBalance = otherReceipt == nil ? 0 : 1
        for peer in [fixture.first, fixture.second] {
            try example.check(on: peer.store, heads: heads, decision: base, conflict: true, otherReceipt: otherReceipt)
        }
        let open = try await fixture.restore(from: fixture.second.store, expectedRemainingSessions: Decimal(3 + independentBalance))
        for peer in [open.first, open.second] {
            try example.check(on: peer.store, heads: heads, decision: base, conflict: true, otherReceipt: otherReceipt)
        }

        let chooser = keepSecond ? open.first : open.second
        let receiver = keepSecond ? open.second : open.first
        let selected = keepSecond ? changes.1 : changes.0
        let session = try chooser.store.groupAttendanceSession(for: example.visit)
        let choices = try #require(session.review?.recordedChoices)
        #expect(Set(choices.map(\.id)) == heads)
        #expect(choices.first(where: { $0.id == selected.id })?.decision == selected.operation.decision)
        if let otherReceipt, let decision = selected.operation.decision {
            #expect(try chooser.store.previewGroupAttendance(decision.attendeeIDs, guestCount: decision.guestCount ?? 0,
                                                            in: session).operation.decision?.purchaseID == otherReceipt)
        }
        let preview = try chooser.store.previewGroupAttendanceChoice(selected.id, in: session)
        #expect(preview.operation.predecessors == heads)
        let saved = try await example.record(preview, in: session, on: chooser, fixture: open)
        #expect(throws: AttendanceError.outcomeChanged) {
            try chooser.store.previewGroupAttendanceChoice(selected.id, in: session)
        }
        #expect(saved.operation.decision == selected.operation.decision)
        #expect(saved.envelope.operation.recordType == PracticeLedgerSyncWire.ordinaryRecordType)
        let settledBalance = Decimal((saved.operation.decision == nil ? 4 : 3) + independentBalance)
        let pending = try open.restoreLocal(from: chooser.store, expectedRemainingSessions: settledBalance)
        #expect(try pendingIDs(pending) == [saved.id])
        try example.check(on: pending, heads: [saved.id], decision: selected.operation.decision,
                          conflict: false, otherReceipt: otherReceipt)
        #expect(try await open.upload(chooser, acknowledge: false) == [saved.envelope])
        try await open.fetch([saved.id, saved.id], on: receiver)
        #expect(try await open.upload(chooser) == [saved.envelope])
        for peer in [chooser, receiver] {
            try example.check(on: peer.store, heads: [saved.id], decision: selected.operation.decision,
                              conflict: false, otherReceipt: otherReceipt)
            try open.checkRetained([saved.envelope], on: peer)
        }
        try await open.checkCaughtUp()

        let restored = try await open.restore(from: receiver.store, expectedRemainingSessions: settledBalance)
        let further = if otherReceipt != nil {
            try await example.save(on: restored.second, people: [fixture.clientID, fixture.recipientID], guests: 0,
                                   fixture: restored, parents: [saved.id])
        } else {
            try await example.save(on: restored.second, people: [fixture.clientID], guests: 0,
                                   fixture: restored, parents: [saved.id])
        }
        #expect(try await restored.upload(restored.second) == [further.envelope])
        try await restored.fetch([further.id], on: restored.first)
        try example.check(on: restored.first.store, heads: [further.id], decision: further.operation.decision,
                          conflict: false, otherReceipt: otherReceipt)
        try await restored.checkCaughtUp()
    }

    @Test(arguments: [false, true], [false, true])
    func simultaneousAttendanceChoicesConvergeOrReopenAcrossRestore(opposing: Bool, keepPaid: Bool) async throws {
        let example = try await GroupVisit(capacity: 2)
        let fixture = example.fixture
        let (paid, clear) = try await example.makeConcurrentCorrections(clearsAttendance: true)
        let firstPick = opposing || keepPaid ? paid : clear
        let secondPick = opposing || !keepPaid ? clear : paid
        let initialHeads: Set<UUID> = [paid.id, clear.id]
        let firstSession = try fixture.first.store.groupAttendanceSession(for: example.visit)
        let secondSession = try fixture.second.store.groupAttendanceSession(for: example.visit)
        #expect(firstSession.review == secondSession.review)
        let firstPreview = try fixture.first.store.previewGroupAttendanceChoice(firstPick.id, in: firstSession)
        let secondPreview = try fixture.second.store.previewGroupAttendanceChoice(secondPick.id, in: secondSession)
        #expect(firstPreview.operation.predecessors == initialHeads && secondPreview.operation.predecessors == initialHeads)
        #expect(firstPreview.operation.decision == firstPick.operation.decision && secondPreview.operation.decision == secondPick.operation.decision)
        let first = try await example.record(firstPreview, in: firstSession, on: fixture.first, fixture: fixture)
        let second = try await example.record(secondPreview, in: secondSession, on: fixture.second, fixture: fixture)
        try example.check(on: fixture.first.store, heads: [first.id], decision: firstPick.operation.decision, conflict: false)
        try example.check(on: fixture.second.store, heads: [second.id], decision: secondPick.operation.decision, conflict: false)
        #expect(try await fixture.upload(fixture.first) == [first.envelope])
        #expect(try await fixture.upload(fixture.second) == [second.envelope])
        try await fixture.fetch([second.id, second.id], on: fixture.first)
        try await fixture.fetch([first.id, first.id], on: fixture.second)

        let heads: Set<UUID> = [first.id, second.id]
        let base = example.decision(people: [fixture.clientID], guests: 0)
        let commonDecision = opposing ? base : firstPick.operation.decision
        for peer in [fixture.first, fixture.second] {
            try example.check(on: peer.store, heads: heads, decision: commonDecision, conflict: opposing)
            try fixture.checkRetained([first.envelope, second.envelope], on: peer)
        }
        try await fixture.checkCaughtUp()
        let balance = Decimal(commonDecision == nil ? 4 : 3)
        let restored = try await fixture.restore(from: fixture.first.store, expectedRemainingSessions: balance)
        for peer in [restored.first, restored.second] {
            try example.check(on: peer.store, heads: heads, decision: commonDecision, conflict: opposing)
            let session = try peer.store.groupAttendanceSession(for: example.visit)
            let options = try #require(session.review).recordedChoices
            #expect(Set(options.map(\.id)) == (opposing ? heads : []))
            if opposing {
                let kept = try #require(options.first { $0.id == first.id })
                let cleared = try #require(options.first { $0.id == second.id })
                #expect(kept.decision == paid.operation.decision && cleared.decision == nil)
            }
        }

        let author = keepPaid ? restored.second : restored.first
        let recipient = keepPaid ? restored.first : restored.second
        let final: Correction
        if opposing {
            let selected = keepPaid ? first : second
            let session = try author.store.groupAttendanceSession(for: example.visit)
            let preview = try author.store.previewGroupAttendanceChoice(selected.id, in: session)
            #expect(preview.operation.predecessors == heads)
            #expect(preview.operation.decision == selected.operation.decision)
            final = try await example.record(preview, in: session, on: author, fixture: restored)
        } else {
            final = try await example.save(on: author, people: [fixture.clientID], guests: 0, fixture: restored, parents: heads)
        }
        let decision = final.operation.decision
        let pending = try restored.restoreLocal(from: author.store, expectedRemainingSessions: Decimal(decision == nil ? 4 : 3))
        #expect(try pendingIDs(pending) == [final.id])
        try example.check(on: pending, heads: [final.id], decision: decision, conflict: false)
        #expect(try await restored.upload(author) == [final.envelope])
        try await restored.fetch([final.id, final.id], on: recipient)
        for peer in [author, recipient] {
            try example.check(on: peer.store, heads: [final.id], decision: decision, conflict: false)
            try restored.checkRetained([final.envelope], on: peer)
        }
        try await restored.checkCaughtUp()
    }

    private struct Correction {
        let id: UUID
        let operation: GroupAttendanceOperation
        let envelope: PracticeSyncStoredOperation
    }

    @MainActor
    private struct GroupVisit {
        let fixture: DevelopmentProfileCloudFixture
        let package: GroupPackage
        let purchaseID: UUID
        let visit: Appointment
        let firstAttendanceID: UUID
        let selfPayer: UUID?
        let selfPayerPurchaseID: UUID?

        init(capacity: Int, includesSelfPayer: Bool = false) async throws {
            fixture = try await DevelopmentProfileCloudFixture(withThirdClient: includesSelfPayer, maximumPeople: capacity)
            selfPayer = fixture.thirdClientID
            let first = fixture.first
            let second = fixture.second
            let transfer = UUID()
            try first.store.movePackageCredit(from: .personal(fixture.clientID), to: fixture.recipientID,
                package: DevelopmentProfileCloudFixture.package, sessions: 2, expectedBalance: 2, id: transfer)
            #expect(try await fixture.upload(first).map(\.operation.id) == [transfer])
            try await fixture.fetch([transfer], on: second)
            let group = try first.store.createClientGroup(memberIDs: [fixture.clientID, fixture.recipientID],
                                                          defaults: .init(duration: 60, name: "Example pair"))
            let account = PackagePurchaseAccount.groupBuyer(groupID: group.id, clientID: fixture.clientID)
            package = GroupPackage(duration: 60, people: capacity)
            purchaseID = UUID()
            let quote = try #require(try first.store.packagePurchaseOffer(for: account)
                .quote(package, sessions: 2, date: "2026-12-01", planID: fixture.originalPlan.id))
            #expect(try first.store.recordPackagePurchase(quote, for: account, id: purchaseID) == .recorded)
            if let selfPayer {
                let separateAccount = PackagePurchaseAccount.personal(selfPayer)
                let separate = try #require(try first.store.packagePurchaseOffer(for: separateAccount)
                    .quote(DevelopmentProfileCloudFixture.package, sessions: 2, date: "2026-12-01", planID: fixture.originalPlan.id))
                let id = UUID()
                selfPayerPurchaseID = id
                #expect(try first.store.recordPackagePurchase(separate, for: separateAccount, id: id) == .recorded)
            } else {
                selfPayerPurchaseID = nil
            }
            let setup = try await fixture.upload(first)
            #expect(Set(setup.map(\.operation.id)) == Set([group.revisionID, purchaseID] + [selfPayerPurchaseID].compactMap { $0 }))
            try await fixture.fetch(Array(setup.map(\.operation.id).reversed()), on: second)
            let time = try AppointmentTime(civilDate: "2026-12-02", minuteOfDay: 540, zone: .gmt, duration: 60)
            visit = try first.store.book(groupID: group.id, expectedRevisionID: group.revisionID, at: time)
            let booked = try await fixture.upload(first)
            #expect(booked.count == 1)
            try await fixture.fetch(booked.map(\.operation.id), on: second)
            let session = try first.store.groupAttendanceSession(for: visit)
            let selfPayers = Set([selfPayer].compactMap { $0 })
            let preview = try first.store.previewGroupAttendance(selfPayers.union([fixture.clientID]),
                                                                 additionalOwnSessions: selfPayers, in: session)
            #expect(preview.operation.decision?.purchaseID == purchaseID)
            if let selfPayer, let selfPayerPurchaseID {
                #expect(preview.operation.decision?.attendeePayments == [selfPayer: .prepaid(selfPayerPurchaseID)])
            }
            firstAttendanceID = UUID()
            _ = try first.store.saveGroupAttendance(preview, in: session, id: firstAttendanceID)
            #expect(try await fixture.upload(first).map(\.operation.id) == [firstAttendanceID])
            try await fixture.fetch([firstAttendanceID], on: second)
        }

        func makeConcurrentCorrections(clearsAttendance: Bool = false) async throws -> (Correction, Correction) {
            let first = try await save(on: fixture.first, people: [fixture.clientID, fixture.recipientID], guests: 0,
                                       fixture: fixture, parents: [firstAttendanceID])
            let second = try await save(on: fixture.second, people: clearsAttendance ? nil : [fixture.clientID],
                                        guests: clearsAttendance ? 0 : 1,
                                        fixture: fixture, parents: [firstAttendanceID])
            #expect(try await fixture.upload(fixture.first) == [first.envelope])
            #expect(try await fixture.upload(fixture.second) == [second.envelope])
            try await fixture.fetch([first.id], on: fixture.second)
            try await fixture.fetch([second.id], on: fixture.first)
            try await fixture.checkCaughtUp()
            return (first, second)
        }

        func addAnotherReceipt() async throws -> UUID {
            let groupID = try #require(visit.group?.id)
            let account = PackagePurchaseAccount.groupBuyer(groupID: groupID, clientID: fixture.clientID)
            let quote = try #require(try fixture.first.store.packagePurchaseOffer(for: account)
                .quote(package, sessions: 1, date: "2026-11-30", planID: fixture.originalPlan.id))
            let id = UUID()
            #expect(try fixture.first.store.recordPackagePurchase(quote, for: account, id: id) == .recorded)
            #expect(try await fixture.upload(fixture.first).map(\.operation.id) == [id])
            try await fixture.fetch([id], on: fixture.second)
            try await fixture.checkCaughtUp()
            return id
        }

        func save(on peer: DevelopmentProfileCloudFixture.Peer, people: Set<UUID>?, guests: Int,
                  fixture: DevelopmentProfileCloudFixture, parents: Set<UUID>) async throws -> Correction {
            let session = try peer.store.groupAttendanceSession(for: visit)
            let selfPayers = Set([selfPayer].compactMap { $0 }).intersection(people ?? [])
            let preview = try peer.store.previewGroupAttendance(people, guestCount: guests,
                                                                 additionalOwnSessions: selfPayers, in: session)
            #expect(preview.operation.predecessors == parents)
            #expect(preview.operation.decision == people.map { decision(people: $0, guests: guests) })
            return try await record(preview, in: session, on: peer, fixture: fixture)
        }

        func record(_ preview: GroupAttendancePreview, in session: GroupAttendanceSession,
                    on peer: DevelopmentProfileCloudFixture.Peer, fixture: DevelopmentProfileCloudFixture) async throws
            -> Correction {
            let id = UUID()
            guard case .recorded = try peer.store.saveGroupAttendance(preview, in: session, id: id) else {
                throw AttendanceError.outcomeChanged
            }
            let queued = try await fixture.pending(peer)
            #expect(queued.map(\.operation.id) == [id])
            let envelope = try #require(queued.first)
            #expect(try PracticeLedgerSyncWire.decode(envelope).entry.fact == .groupAttendance(preview.operation))
            return Correction(id: id, operation: preview.operation, envelope: envelope)
        }

        func decision(people: Set<UUID>, guests: Int) -> GroupAttendanceDecision {
            var payments: [UUID: GroupAttendeePayment] = [:]
            if let selfPayer, let selfPayerPurchaseID, people.contains(selfPayer) { payments[selfPayer] = .prepaid(selfPayerPurchaseID) }
            return .init(attendeeIDs: people, purchaseID: purchaseID, guestCount: guests, attendeePayments: payments,
                         payerID: fixture.clientID)
        }

        func check(on store: PracticeStore, heads: Set<UUID>, decision: GroupAttendanceDecision?, conflict: Bool,
                   otherReceipt: UUID? = nil) throws {
            let review = try #require(try store.groupAttendanceReviews()[visit.id])
            #expect(review.headIDs == heads)
            #expect(review.decision == decision)
            #expect(review.hasAttendanceConflict == conflict && review.needsReview == conflict)
            let units = (decision == nil ? 2 : 1) + (otherReceipt == nil ? 0 : 1)
            #expect(try store.soloPackages(clientID: fixture.clientID).balances[package] == units)
            if let otherReceipt {
                try store.db.read { db in
                    let snapshot = try store.ledgerSnapshot(db)
                    let receipt = try #require(snapshot.soloPurchases[fixture.clientID]?.first { $0.id == otherReceipt })
                    #expect(snapshot.remainingCredit(in: receipt) == 1)
                }
            }
            #expect(try store.soloPackages(clientID: fixture.recipientID)
                .balances[DevelopmentProfileCloudFixture.package] == 2)
            let debits = try store.sessionLog(for: fixture.clientID, includingCharges: true).filter {
                $0.id == .payment(visit.id, isGroupPayer: true)
            }
            #expect(debits.count == (decision == nil ? 0 : 1))
            if case .sessionCharge(_, _, .prepaid(let charged), _)? = debits.first?.activity {
                #expect(charged == purchaseID)
            }
            if let selfPayer, let selfPayerPurchaseID {
                let personal = try store.sessionLog(for: selfPayer, includingCharges: true).filter {
                    $0.id == .payment(visit.id, isGroupPayer: false)
                }
                #expect(personal.count == 1)
                guard case .sessionCharge(_, _, .prepaid(let source), _)? = personal.first?.activity else {
                    Issue.record("The separate payer must retain the original paid charge")
                    return
                }
                #expect(source == selfPayerPurchaseID)
                #expect(try store.soloPackages(clientID: selfPayer).balances[DevelopmentProfileCloudFixture.package] == 1)
            }
        }
    }

    private func pendingIDs(_ store: PracticeStore) throws -> Set<UUID> {
        try store.db.read { db in try Set(UUID.fetchAll(db, sql: "SELECT op_id FROM ledger_outbox")) }
    }
}
