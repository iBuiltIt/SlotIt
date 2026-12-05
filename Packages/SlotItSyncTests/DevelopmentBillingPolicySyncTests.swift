import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
import Testing

@MainActor
struct DevelopmentBillingPolicySyncTests {
    @Test(arguments: [false, true])
    func eitherPeerCanKeepTheOtherVisitGuestPriceAndRetainCompatibleGuestSettings(chooseOnFirst: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let first = fixture.first
        let second = fixture.second
        let time = try AppointmentTime(civilDate: "2026-12-04", minuteOfDay: 540, zone: .gmt, duration: 60)
        let visit = try first.store.book(clientID: fixture.clientID, at: time)
        let booking = try await fixture.upload(first)
        try await fixture.fetch(ids(booking), on: second)
        let root = VisitGuest(attending: true, terms: .init(price: 1_200, usage: .quarter))
        try first.store.setVisitGuest(root, appointmentID: visit.id)
        let base = try await fixture.upload(first)
        let baseID = try #require(base.first?.operation.id)
        try await fixture.fetch([baseID], on: second)

        let left = VisitGuest(attending: false, terms: .init(price: 1_400, usage: .quarter))
        let right = VisitGuest(attending: true, terms: .init(price: 1_800, usage: .half))
        try first.store.setVisitGuest(left, appointmentID: visit.id)
        try second.store.setVisitGuest(right, appointmentID: visit.id)
        let leftBatch = try await fixture.upload(first)
        let rightBatch = try await fixture.upload(second)
        let leftEntry = try #require(leftBatch.first)
        let rightEntry = try #require(rightBatch.first)
        #expect(leftBatch.count == 1 && rightBatch.count == 1)
        for (entry, expected) in [(leftEntry, left), (rightEntry, right)] {
            let exact = try billing(entry)
            #expect(exact.predecessors == [baseID])
            #expect(exact.change == .visit(appointmentID: visit.id, expected))
        }
        try await fixture.fetch(ids(leftBatch), on: second)
        try await fixture.fetch(ids(rightBatch), on: first)
        let chooser = chooseOnFirst ? first : second
        let receives = chooseOnFirst ? second : first
        let other = chooseOnFirst ? rightEntry : leftEntry
        let expectedHeads = Set(ids(leftBatch + rightBatch))
        let review = try #require(chooser.store.billingPolicyFieldReviews(appointmentID: visit.id).first)
        #expect(review.field == .guestPrice && review.headIDs == expectedHeads)
        #expect(try chooser.store.billingPolicyFieldReviews(appointmentID: visit.id) == [review])
        #expect(try receives.store.billingPolicyFieldReviews(appointmentID: visit.id) == [review])
        #expect(try chooser.store.billingPolicyReviewSubjects().visits.map(\.id) == [visit.id])

        let open = try await fixture.restore(from: chooser.store)
        #expect(try open.second.store.billingPolicyFieldReviews(appointmentID: visit.id) == [review])
        let choiceID = try chooser.store.resolveBillingPolicyField(review, keeping: other.operation.id, appointmentID: visit.id)
        let pending = try await fixture.pending(chooser)
        #expect(ids(pending) == [choiceID])
        let decision = try billing(#require(pending.first))
        let expected = VisitGuest(attending: false, terms: .init(price: chooseOnFirst ? 1_800 : 1_400, usage: .half))
        #expect(decision.predecessors == expectedHeads && decision.change == .visit(appointmentID: visit.id, expected))
        #expect(decision.policySelection?.selectedRevisionID == other.operation.id)
        let localCopy = try fixture.restoreLocal(from: chooser.store)
        #expect(try localCopy.visitGuest(appointmentID: visit.id) == expected)
        #expect(try pendingBillingIDs(in: localCopy) == [choiceID])
        #expect(try await fixture.upload(chooser) == pending)
        try await fixture.fetch([choiceID], on: receives)
        #expect(try receives.store.visitGuest(appointmentID: visit.id) == expected)
        #expect(try receives.store.billingPolicyReviewSubjects().visits.isEmpty)
        try await fixture.checkCaughtUp()

        let restored = try await fixture.restore(from: receives.store)
        let subsequent = VisitGuest(attending: true, terms: expected.terms)
        try restored.first.store.setVisitGuest(subsequent, appointmentID: visit.id)
        let further = try await restored.upload(restored.first)
        let furtherEntry = try billing(#require(further.first))
        #expect(further.count == 1 && furtherEntry.predecessors == [choiceID])
        try await restored.fetch(ids(further), on: restored.second)
        #expect(try restored.second.store.visitGuest(appointmentID: visit.id) == subsequent)
        try await restored.checkCaughtUp()
    }

    private let practiceBase = PracticeBilling(visitRate: 5_000, guest: .init(price: 1_000, usage: .quarter))
    private let clientBase = ClientBilling(visitRate: 6_000, guest: .init(price: 1_500, usage: .quarter))

    @Test func concurrentFirstEditsShareUnsavedDefaults() async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let left = fixture.first, right = fixture.second
        let rate = PracticeBilling(visitRate: 5_500)
        let noShow = PracticeBilling(allowsNoShowCharge: true)
        let clientRate = ClientBilling(visitRate: 6_500)
        let clientGuest = ClientBilling(guest: .init(usage: .half))
        try left.store.setPracticeBilling(rate)
        try right.store.setPracticeBilling(noShow)
        try left.store.setClientBilling(clientRate, clientID: fixture.clientID)
        try right.store.setClientBilling(clientGuest, clientID: fixture.clientID)
        let leftEdits = try await fixture.upload(left)
        let rightEdits = try await fixture.upload(right)
        _ = try exactBilling(leftEdits, practice: rate, client: clientRate, parentIDs: nil)
        _ = try exactBilling(rightEdits, practice: noShow, client: clientGuest, parentIDs: nil)
        try await fixture.fetch(ids(leftEdits), on: right)
        try await fixture.fetch(ids(rightEdits), on: left)
        try checkBilling(on: [left, right], fixture: fixture,
            practice: .init(visitRate: 5_500, allowsNoShowCharge: true),
            client: .init(visitRate: 6_500, guest: .init(usage: .half)))
        try await fixture.checkCaughtUp()
    }

    @Test func independentFieldsMergeAndUseTheCorrectChargingPolicyWitness() async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let left = fixture.first, right = fixture.second
        let base = try await seedBilling(in: fixture)
        let leftPractice = PracticeBilling(visitRate: 5_500, guest: .init(price: 1_200, usage: .quarter),
                                           allowsLateCancellationCharge: true)
        let rightPractice = PracticeBilling(visitRate: 5_000, guest: .init(price: 1_000, usage: .half),
                                            allowsNoShowCharge: true)
        let combinedPractice = PracticeBilling(visitRate: 5_500, guest: .init(price: 1_200, usage: .half),
                                               allowsLateCancellationCharge: true, allowsNoShowCharge: true)
        let leftClient = ClientBilling(visitRate: 6_500, guest: .init(price: 1_500, usage: .quarter))
        let rightClient = ClientBilling(visitRate: 6_000, guest: .init(price: 1_800, usage: .half))
        let combinedClient = ClientBilling(visitRate: 6_500, guest: .init(price: 1_800, usage: .half))
        try left.store.setPracticeBilling(leftPractice)
        try left.store.setClientBilling(leftClient, clientID: fixture.clientID)
        try right.store.setPracticeBilling(rightPractice)
        try right.store.setClientBilling(rightClient, clientID: fixture.clientID)
        let rightEdits = try await fixture.pending(right)
        let pending = try fixture.restoreLocal(from: right.store)
        #expect(try pending.practiceBilling() == rightPractice)
        #expect(try pending.clientBilling(clientID: fixture.clientID) == rightClient)
        #expect(try pendingBillingIDs(in: pending) == Set(ids(rightEdits)))

        let leftEdits = try await fixture.upload(left)
        #expect(try await fixture.upload(right) == rightEdits)
        let leftIDs = try exactBilling(leftEdits, practice: leftPractice, client: leftClient, parentIDs: base)
        let rightIDs = try exactBilling(rightEdits, practice: rightPractice, client: rightClient, parentIDs: base)
        try await fixture.fetch(ids(leftEdits).reversed(), on: right)
        try await fixture.fetch(ids(rightEdits), on: left)
        try checkBilling(on: [left, right], fixture: fixture, practice: combinedPractice, client: combinedClient)
        try await fixture.checkCaughtUp()

        let restored = try await fixture.restore(from: left.store)
        try checkBilling(on: [restored.first, restored.second], fixture: restored, practice: combinedPractice, client: combinedClient)
        let visit = try restored.second.store.book(clientID: fixture.clientID,
            at: .init(civilDate: "2026-12-02", minuteOfDay: 540, zone: .gmt, duration: 60))
        let input = AttendanceInput(.noShow, chargeMissedVisit: true)
        let proposal = try #require(try restored.second.store.previewAttendance(input, appointmentID: visit.id).proposed)
        #expect(proposal.policyRevision == rightIDs.practice)
        #expect(proposal.regularValue == 6_500 && proposal.chargedMissedVisit)
        let booking = try #require(try await restored.upload(restored.second).first)
        let outcome = UUID()
        try restored.second.store.recordAttendance(input, appointmentID: visit.id, expectedDecision: proposal, id: outcome)
        let operations = try await restored.upload(restored.second)
        #expect(ids(operations) == [outcome])
        try await restored.fetch([outcome, booking.operation.id], on: restored.first)
        #expect(try restored.first.store.attendanceReview(appointmentID: visit.id).decision == proposal)

        let lateVisit = try restored.second.store.book(clientID: fixture.clientID,
            at: .init(civilDate: "2026-12-02", minuteOfDay: 660, zone: .gmt, duration: 60))
        let lateBooking = try #require(try await restored.upload(restored.second).first)
        let lateOutcome = UUID()
        try restored.second.store.cancelBookingRecordingOutcome(appointmentID: lateVisit.id, reason: "Late call",
            outcome: .init(.lateCancellation, chargeMissedVisit: true), id: lateOutcome)
        let cancellation = try await restored.upload(restored.second)
        #expect(cancellation.count == 2 && ids(cancellation).contains(lateOutcome))
        try await restored.fetch([lateBooking.operation.id] + ids(cancellation).reversed(), on: restored.first)
        let recordedCancellation = try #require(try restored.first.store.attendanceReview(appointmentID: lateVisit.id).decision)
        #expect(recordedCancellation.policyRevision == leftIDs.practice && recordedCancellation.chargedMissedVisit)

        let followUpPractice = PracticeBilling(visitRate: 5_500, allowsLateCancellationCharge: true)
        let followUpClient = ClientBilling(visitRate: nil)
        try restored.first.store.setPracticeBilling(followUpPractice)
        try restored.first.store.setClientBilling(followUpClient, clientID: fixture.clientID)
        let subsequent = try await restored.upload(restored.first)
        #expect(subsequent.count == 2)
        let revisions = try subsequent.map(billing)
        #expect(revisions.contains(.init(change: .practice(followUpPractice), predecessors: [leftIDs.practice, rightIDs.practice])))
        #expect(revisions.contains(.init(change: .client(followUpClient), predecessors: [leftIDs.client, rightIDs.client])))
        try await restored.fetch(ids(subsequent), on: restored.second)
        try checkBilling(on: [restored.first, restored.second], fixture: restored, practice: followUpPractice, client: followUpClient)
        try await restored.checkCaughtUp()
    }

    @Test(arguments: [false, true])
    func eitherPeerCanKeepTheOthersPriceAndLeaveOtherFieldsDisputed(fromSecond: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let left = fixture.first, right = fixture.second
        let base = try await seedBilling(in: fixture)
        let leftPractice = PracticeBilling(visitRate: 6_300, guest: .init(price: 1_400, usage: .quarter),
                                           allowsLateCancellationCharge: true)
        let rightPractice = PracticeBilling(visitRate: 6_600, guest: .init(price: 1_700, usage: .half),
                                            allowsNoShowCharge: true)
        let leftClient = ClientBilling(visitRate: nil, guest: .init(price: 1_900, usage: .quarter))
        let rightClient = ClientBilling(visitRate: 7_000, guest: .init(price: 2_200, usage: .one))
        try left.store.setPracticeBilling(leftPractice)
        try left.store.setClientBilling(leftClient, clientID: fixture.clientID)
        try right.store.setPracticeBilling(rightPractice)
        try right.store.setClientBilling(rightClient, clientID: fixture.clientID)
        let leftEdits = try await fixture.upload(left)
        let rightEdits = try await fixture.upload(right)
        let leftIDs = try exactBilling(leftEdits, practice: leftPractice, client: leftClient, parentIDs: base)
        let rightIDs = try exactBilling(rightEdits, practice: rightPractice, client: rightClient, parentIDs: base)
        try await fixture.fetch(ids(leftEdits), on: right)
        try await fixture.fetch(ids(rightEdits).reversed(), on: left)
        let resolver = fromSecond ? right : left
        let receiver = fromSecond ? left : right
        let kept = fromSecond ? leftIDs : rightIDs
        let scopes: [UUID?] = [nil, fixture.clientID]
        for peer in [left, right] {
            let subjects = try peer.store.billingPolicyReviewSubjects()
            #expect(subjects.practice)
            #expect(subjects.clients.map(\.id) == [fixture.clientID])
        }
        for scope in scopes {
            let reviews = try resolver.store.billingPolicyFieldReviews(clientID: scope)
            #expect(reviews.map(\.field) == [.visitRate, .guestPrice])
            #expect(try receiver.store.billingPolicyFieldReviews(clientID: scope) == reviews)
            let expected: Set<UUID> = scope == nil ? [leftIDs.practice, rightIDs.practice] : [leftIDs.client, rightIDs.client]
            #expect(reviews.allSatisfy { $0.headIDs == expected && Set($0.alternatives.flatMap(\.revisionIDs)) == expected })
        }
        let open = try await fixture.restore(from: receiver.store)
        for scope in scopes {
            #expect(try open.second.store.billingPolicyFieldReviews(clientID: scope) == receiver.store.billingPolicyFieldReviews(clientID: scope))
        }
        #expect(throws: AttendanceError.billingTermsNeedReview) { try resolver.store.practiceBilling() }
        #expect(throws: AttendanceError.billingTermsNeedReview) { try resolver.store.clientBilling(clientID: fixture.clientID) }
        let practiceReview = try #require(try resolver.store.billingPolicyFieldReviews().first)
        let clientReview = try #require(try resolver.store.billingPolicyFieldReviews(clientID: fixture.clientID).first)
        let practiceChoice = try resolver.store.resolveBillingPolicyField(practiceReview, keeping: kept.practice)
        let clientChoice = try resolver.store.resolveBillingPolicyField(clientReview, keeping: kept.client, clientID: fixture.clientID)
        #expect(throws: AttendanceError.outcomeChanged) {
            try resolver.store.resolveBillingPolicyField(practiceReview, keeping: kept.practice)
        }
        let queued = try await fixture.pending(resolver)
        #expect(Set(ids(queued)) == [practiceChoice, clientChoice])
        for record in queued {
            let practice = record.operation.id == practiceChoice
            let compared: Set<UUID> = practice ? [leftIDs.practice, rightIDs.practice] : [leftIDs.client, rightIDs.client]
            let revision = try billing(record)
            #expect(revision.predecessors == compared)
            #expect(revision.policySelection?.field == .visitRate && revision.policySelection?.comparedRevisionIDs == compared)
            #expect(revision.policySelection?.selectedRevisionID == (practice ? kept.practice : kept.client))
        }
        let pending = try fixture.restoreLocal(from: resolver.store)
        #expect(try pendingBillingIDs(in: pending) == [practiceChoice, clientChoice])
        for scope in scopes {
            let stillOpen = try resolver.store.billingPolicyFieldReviews(clientID: scope)
            #expect(stillOpen.map(\.field) == [.guestPrice])
            #expect(try pending.billingPolicyFieldReviews(clientID: scope) == stillOpen)
        }
        #expect(try await fixture.upload(resolver) == queued)
        try await fixture.fetch(ids(queued), on: receiver)

        let restored = try await fixture.restore(from: receiver.store)
        for scope in scopes {
            let review = try #require(try restored.second.store.billingPolicyFieldReviews(clientID: scope).first)
            #expect(review.field == .guestPrice)
            #expect(try restored.first.store.billingPolicyFieldReviews(clientID: scope) == [review])
            let opposite = fromSecond ? rightIDs : leftIDs
            let selected = scope == nil ? opposite.practice : opposite.client
            try restored.second.store.resolveBillingPolicyField(review, keeping: selected, clientID: scope)
        }
        let finalOperations = try await restored.upload(restored.second)
        #expect(finalOperations.count == 2)
        try await restored.fetch(ids(finalOperations).reversed(), on: restored.first)
        for peer in [restored.first, restored.second] {
            let subjects = try peer.store.billingPolicyReviewSubjects()
            #expect(!subjects.practice && subjects.clients.isEmpty)
        }
        let practice = PracticeBilling(visitRate: fromSecond ? 6_300 : 6_600,
            guest: .init(price: fromSecond ? 1_700 : 1_400, usage: .half),
            allowsLateCancellationCharge: true, allowsNoShowCharge: true)
        let client = ClientBilling(visitRate: fromSecond ? nil : 7_000, guest: .init(price: fromSecond ? 2_200 : 1_900, usage: .one))
        try checkBilling(on: [restored.first, restored.second], fixture: restored, practice: practice, client: client)
        try checkBilling(on: [receiver, resolver], fixture: fixture, practiceOpen: [.guestPrice], clientOpen: [.guestPrice])
        try await restored.checkCaughtUp()
        try await fixture.checkCaughtUp()

        let settled = try await restored.restore(from: restored.first.store)
        try checkBilling(on: [settled.first, settled.second], fixture: settled, practice: practice, client: client)
        try await settled.checkCaughtUp()
    }

    private struct Revisions {
        let practice: UUID
        let client: UUID
    }

    private func seedBilling(in fixture: DevelopmentProfileCloudFixture) async throws -> Revisions {
        try fixture.first.store.setPracticeBilling(practiceBase)
        try fixture.first.store.setClientBilling(clientBase, clientID: fixture.clientID)
        let operations = try await fixture.upload(fixture.first)
        let base = try exactBilling(operations, practice: practiceBase, client: clientBase, parentIDs: nil)
        try await fixture.fetch(ids(operations), on: fixture.second)
        return base
    }

    private func exactBilling(_ operations: [PracticeSyncStoredOperation], practice: PracticeBilling,
                              client: ClientBilling, parentIDs: Revisions?) throws -> Revisions {
        #expect(operations.count == 2)
        let entries = try operations.map { try PracticeLedgerSyncWire.decode($0).entry }
        let policy = try #require(entries.first { $0.clientID == nil })
        let terms = try #require(entries.first { $0.clientID != nil })
        #expect(policy.fact == .billing(.init(change: .practice(practice), predecessors: Set([parentIDs?.practice].compactMap { $0 }))))
        #expect(terms.fact == .billing(.init(change: .client(client), predecessors: Set([parentIDs?.client].compactMap { $0 }))))
        #expect(operations.allSatisfy { $0.operation.recordType == PracticeLedgerSyncWire.ordinaryRecordType })
        return Revisions(practice: policy.id, client: terms.id)
    }

    private func billing(_ receipt: PracticeSyncStoredOperation) throws -> BillingRevision {
        #expect(receipt.operation.recordType == PracticeLedgerSyncWire.ordinaryRecordType)
        let entry = try PracticeLedgerSyncWire.decode(receipt).entry
        guard case .billing(let revision) = entry.fact else { throw PracticeSyncImportError.unsupportedPayload }
        return revision
    }

    private func ids(_ rows: [PracticeSyncStoredOperation]) -> [UUID] {
        rows.map(\.operation.id)
    }

    private func pendingBillingIDs(in store: PracticeStore) throws -> Set<UUID> {
        try store.db.read { db in try Set(UUID.fetchAll(db, sql: "SELECT op_id FROM ledger_outbox")) }
    }

    private func checkBilling(on peers: [DevelopmentProfileCloudFixture.Peer], fixture: DevelopmentProfileCloudFixture,
                              practice: PracticeBilling? = nil, client: ClientBilling? = nil,
                              practiceOpen: [BillingPolicyField] = [], clientOpen: [BillingPolicyField] = []) throws {
        for peer in peers {
            if let practice { #expect(try peer.store.practiceBilling() == practice) }
            if let client { #expect(try peer.store.clientBilling(clientID: fixture.clientID) == client) }
            #expect(try peer.store.billingPolicyFieldReviews().map(\.field) == practiceOpen)
            #expect(try peer.store.billingPolicyFieldReviews(clientID: fixture.clientID).map(\.field) == clientOpen)
            #expect(try pendingBillingIDs(in: peer.store).isEmpty)
        }
    }
}
