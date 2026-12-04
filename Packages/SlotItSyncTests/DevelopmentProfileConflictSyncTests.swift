import Foundation
import SlotItDomain
@testable import SlotItStore
import Testing

@Suite @MainActor struct DevelopmentProfileConflictSyncTests {
    private typealias Fixture = DevelopmentProfileCloudFixture
    private typealias Peer = Fixture.Peer

    private struct Alternative: Hashable {
        let id: UUID
        let value: String?

        init(_ id: UUID, _ value: String?) {
            self.id = id
            self.value = value
        }
    }

    @Test(arguments: [false, true])
    func compatibleNameAndPhoneMergeAndTheNextEditObservesBothSources(reverseDelivery: Bool) async throws {
        let fixture = try await Fixture()
        let name = "Tess Example"
        let phone = "604-555-0101"
        let nameID = try fixture.edit(fixture.first, name: name)
        let phoneID = try fixture.edit(fixture.second) { $0.phone = phone }
        let entries = try await exchange(fixture, first: nameID, second: phoneID, reverseDelivery: reverseDelivery)
        for peer in [fixture.first, fixture.second] {
            try checkProfile(fixture, on: peer, name: name, phone: phone)
            #expect(try peer.store.clientProfile(id: fixture.clientID).details.firstName == "Tess")
            try checkHeads(fixture, on: peer, are: [nameID, phoneID])
            try fixture.checkRetained(entries, on: peer)
        }

        let restored = try await fixture.restore(from: fixture.first.store)
        for peer in [restored.first, restored.second] {
            try checkProfile(restored, on: peer, name: name, phone: phone)
            try checkHeads(restored, on: peer, are: [nameID, phoneID])
            try checkBaseline(on: peer, includes: [fixture.originalRevisionID, nameID, phoneID])
        }
        for system in [fixture, restored] {
            let followUp = try system.edit(system.second) { $0.notes = "Follow-up confirmed" }
            let outbound = try await system.upload(system.second)
            let entry = try #require(outbound.first)
            #expect(outbound.map(\.operation.id) == [followUp])
            let wire = try PracticeProfileSyncWire.projectedRevision(entry, zone: .gmt).wire
            #expect(Set(wire.parents) == [nameID, phoneID])
            try await system.fetch([followUp, followUp], on: system.first)
            for peer in [system.first, system.second] {
                try checkProfile(system, on: peer, name: name, phone: phone)
                #expect(try peer.store.clientProfile(id: system.clientID).details.notes == "Follow-up confirmed")
                try checkHeads(system, on: peer, are: [followUp])
                try system.checkRetained([entry], on: peer)
            }
            try await system.checkCaughtUp()
        }
    }

    @Test(arguments: [false, true])
    func equivalentEditsAndAnExplicitClearConvergeWithDuplicateDelivery(reverseDelivery: Bool) async throws {
        let fixture = try await Fixture()
        let phone = "604-555-0102"
        let first = try fixture.edit(fixture.first) { $0.phone = phone }
        let second = try fixture.edit(fixture.second) { $0.phone = phone }
        let matching = try await exchange(fixture, first: first, second: second, reverseDelivery: reverseDelivery)
        for peer in [fixture.first, fixture.second] {
            try checkProfile(fixture, on: peer, name: Fixture.originalName, phone: phone)
            try checkHeads(fixture, on: peer, are: [first, second])
        }

        let clear = try fixture.edit(fixture.first) { $0.phone = nil }
        let name = "Teri Example"
        let rename = try fixture.edit(fixture.second, name: name)
        let edits = try await exchange(fixture, first: clear, second: rename, reverseDelivery: reverseDelivery)
        for peer in [fixture.first, fixture.second] {
            try checkProfile(fixture, on: peer, name: name, phone: nil)
            try checkHeads(fixture, on: peer, are: [clear, rename])
            try fixture.checkRetained(matching + edits, on: peer)
        }
        try await fixture.checkCaughtUp()
    }

    @Test func childBeforeParentThenPricingWaitsAndLostAcknowledgmentResendsTheExactRecords() async throws {
        let fixture = try await Fixture()
        let sender = fixture.first
        let receiver = fixture.second
        let binding = fixture.binding
        let newPlan = SessionPricing.Plan(name: "Fake alternate", prices: [.init(duration: 60, people: 1, cents: 7_000)])
        let pricing = try sender.store.sessionPricing()
        let (_, updated) = try sender.store.editSessionPricing(.init(durations: [60], plans: [fixture.originalPlan, newPlan]),
            expectedRevisionID: pricing.revisionID, sessionPricingSyncBinding: binding)
        let pricingID = try #require(updated.revisionID)
        let name = "Tess Example"
        let parent = try fixture.edit(sender, name: name)
        let phone = "604-555-0103"
        let child = try fixture.edit(sender) { $0.phone = phone }
        let assignment = try fixture.edit(sender) { $0.soloPricingPlanID = newPlan.id }
        let submitted = try await fixture.upload(sender, acknowledge: false)
        #expect(submitted.count == 4 && Set(submitted.map(\.operation.id)) == [parent, child, assignment, pricingID])
        #expect(try await fixture.pending(sender) == submitted)

        try await fixture.fetch([child, child], on: receiver)
        try checkProfile(fixture, on: receiver, name: Fixture.originalName, phone: Fixture.originalPhone)
        try checkHeads(fixture, on: receiver, are: [fixture.originalRevisionID])
        #expect(try receiver.store.pendingProfilePricingDependencyCount(for: binding) == 0)
        try fixture.checkRetained(submitted.filter { $0.operation.id == child }, on: receiver)
        #expect(throws: PracticeBackupError.profileChangesHeld) { try receiver.store.prepareBackupExport() }

        try await fixture.fetch([parent], on: receiver)
        try checkProfile(fixture, on: receiver, name: name, phone: phone)
        try checkHeads(fixture, on: receiver, are: [child])
        #expect(try receiver.store.pendingProfilePricingDependencyCount(for: binding) == 0)
        #expect(try await receiver.store.db.read { try !PracticeStore.hasStagedProfileReceipts(in: $0) })

        try await fixture.fetch([assignment, assignment], on: receiver)
        try checkProfile(fixture, on: receiver, name: name, phone: phone)
        try checkHeads(fixture, on: receiver, are: [child])
        #expect(try receiver.store.pendingProfilePricingDependencyCount(for: binding) == 1)
        #expect(try receiver.store.clientProfile(id: fixture.clientID).details.soloPricingPlanID == fixture.originalPlan.id)
        #expect(try await fixture.pending(receiver).isEmpty)

        let resent = try await fixture.upload(sender)
        #expect(resent == submitted)
        try await fixture.fetch([pricingID], on: receiver)
        for peer in [sender, receiver] {
            try checkProfile(fixture, on: peer, name: name, phone: phone)
            try checkHeads(fixture, on: peer, are: [assignment])
            #expect(try peer.store.clientProfile(id: fixture.clientID).details.soloPricingPlanID == newPlan.id)
            #expect(try peer.store.sessionPricing().revisionID == pricingID)
            try fixture.checkRetained(resent, on: peer)
        }
        try await fixture.fetch([assignment, child, parent, pricingID], on: receiver)
        try await fixture.checkCaughtUp()
    }

    @Test(arguments: [false, true])
    func oppositeFieldChoicesKeepTheIndependentEditAndASecondOpenReview(startOnSecondPeer: Bool) async throws {
        let fixture = try await Fixture()
        let leftName = "Tess Example"
        let rightName = "Teri Example"
        let rightPhone = "604-555-0104"
        let left = try fixture.edit(fixture.first, name: leftName) {
            $0.phone = nil
            $0.email = Fixture.independentEmail
        }
        let right = try fixture.edit(fixture.second, name: rightName) { $0.phone = rightPhone }
        let inputs = try await exchange(fixture, first: left, second: right, reverseDelivery: startOnSecondPeer)
        let open: [ClientProfileConflictField: Set<Alternative>] = [
            .name: [.init(left, leftName), .init(right, rightName)],
            .phone: [.init(left, nil), .init(right, rightPhone)],
        ]
        for peer in [fixture.first, fixture.second] {
            try checkProfile(fixture, on: peer, name: Fixture.originalName, phone: Fixture.originalPhone,
                             email: Fixture.independentEmail, reviews: open)
            try checkHolds(fixture, on: peer)
            try fixture.checkRetained(inputs, on: peer)
        }
        try await fixture.checkCaughtUp()

        let nameChooser = startOnSecondPeer ? fixture.second : fixture.first
        let phoneChooser = startOnSecondPeer ? fixture.first : fixture.second
        let skipped = try fixture.first.store.clientProfileFieldReviews(for: fixture.clientID)
        #expect(try fixture.first.store.clientProfileFieldReviews(for: fixture.clientID) == skipped)
        #expect(try await fixture.pending(fixture.first).isEmpty)
        let nameChoice = try choose(.name, valueFrom: left, for: fixture, on: nameChooser)
        let firstChoice = try await fixture.upload(nameChooser)
        #expect(firstChoice.map(\.operation.id) == [nameChoice])
        try await fixture.fetch([nameChoice], on: phoneChooser)
        let onlyPhone: [ClientProfileConflictField: Set<Alternative>] = [.phone: try #require(open[.phone])]
        for peer in [nameChooser, phoneChooser] {
            try checkProfile(fixture, on: peer, name: leftName, phone: Fixture.originalPhone,
                             email: Fixture.independentEmail, reviews: onlyPhone)
            try checkHolds(fixture, on: peer)
            try fixture.checkRetained(firstChoice, on: peer)
        }
        let stalePhoneReview = try #require(skipped.first { $0.field == .phone })
        #expect(throws: PracticeRevisionConflict.headsChanged) {
            try phoneChooser.store.resolveClientProfileField(fixture.clientID, choosing: right, in: stalePhoneReview)
        }
        #expect(try await fixture.pending(phoneChooser).isEmpty)

        let restored = try await fixture.restore(from: fixture.second.store)
        let choiceWire = try #require(await nameChooser.store.db.read {
            try PracticeProfileSyncWire.storedRevision(nameChoice, in: $0)
        })
        let choiceEvidence = try #require(choiceWire.choice)
        #expect(choiceEvidence.scope == .name && choiceEvidence.chosen == left)
        #expect(Set(choiceEvidence.reviewed) == [left, right])
        for peer in [restored.first, restored.second] {
            try checkProfile(restored, on: peer, name: leftName, phone: Fixture.originalPhone,
                             email: Fixture.independentEmail, reviews: onlyPhone)
            try checkHeads(restored, on: peer, are: [nameChoice])
            try checkBaseline(on: peer, includes: [fixture.originalRevisionID, left, right, nameChoice])
            let restoredWire = try #require(await peer.store.db.read {
                try PracticeProfileSyncWire.storedRevision(nameChoice, in: $0)
            })
            #expect(Set(restoredWire.parents) == [left, right])
            #expect(restoredWire.choice == choiceEvidence)
        }

        for system in [fixture, restored] {
            let chooser = startOnSecondPeer ? system.second : system.first
            let other = startOnSecondPeer ? system.first : system.second
            let phoneChoice = try choose(.phone, valueFrom: right, for: system, on: other)
            let secondChoice = try await system.upload(other)
            #expect(secondChoice.map(\.operation.id) == [phoneChoice])
            let replay = system.binding == fixture.binding ? [phoneChoice, nameChoice, phoneChoice] : [phoneChoice, phoneChoice]
            try await system.fetch(replay, on: chooser)
            for peer in [chooser, other] {
                try checkProfile(system, on: peer, name: leftName, phone: rightPhone, email: Fixture.independentEmail)
                #expect(try peer.store.clientProfile(id: system.clientID).details.firstName == "Tess")
                try checkHeads(system, on: peer, are: [phoneChoice])
                try system.checkRetained(secondChoice, on: peer)
            }
            let further = try system.edit(chooser) { $0.notes = "Edited after review" }
            let furtherEntries = try await system.upload(chooser)
            #expect(furtherEntries.map(\.operation.id) == [further])
            try await system.fetch([further], on: other)
            for peer in [chooser, other] {
                try checkProfile(system, on: peer, name: leftName, phone: rightPhone, email: Fixture.independentEmail)
                #expect(try peer.store.clientProfile(id: system.clientID).details.notes == "Edited after review")
                try checkHeads(system, on: peer, are: [further])
            }
            try await system.checkCaughtUp()
        }
    }

    @Test(arguments: [false, true])
    func concurrentChoicesSettleEqualValuesOrReopenOnlyTheDisputedField(differentChoices: Bool) async throws {
        let fixture = try await Fixture()
        let keptName = "Tess Example"
        let priorPhone = "604-555-0110"
        let competingPhone = "604-555-0105"
        let priorEdit = try fixture.edit(fixture.first) { $0.phone = priorPhone }
        let shared = try await fixture.upload(fixture.first)
        #expect(shared.map(\.operation.id) == [priorEdit])
        try await fixture.fetch([priorEdit], on: fixture.second)
        for peer in [fixture.first, fixture.second] {
            try checkProfile(fixture, on: peer, name: Fixture.originalName, phone: priorPhone)
        }
        let left = try fixture.edit(fixture.first, name: keptName) { $0.phone = nil }
        let right = try fixture.edit(fixture.second) { $0.phone = competingPhone }
        _ = try await exchange(fixture, first: left, second: right, reverseDelivery: differentChoices)
        let open: [ClientProfileConflictField: Set<Alternative>] = [
            .phone: [.init(left, nil), .init(right, competingPhone)],
        ]
        for peer in [fixture.first, fixture.second] {
            try checkProfile(fixture, on: peer, name: keptName, phone: priorPhone, reviews: open)
        }

        let firstChoice = try choose(.phone, valueFrom: left, for: fixture, on: fixture.first)
        let secondChoice = try choose(.phone, valueFrom: differentChoices ? right : left, for: fixture, on: fixture.second)
        let choices = try await exchange(fixture, first: firstChoice, second: secondChoice, reverseDelivery: differentChoices)
        for peer in [fixture.first, fixture.second] {
            try checkHeads(fixture, on: peer, are: [firstChoice, secondChoice])
            try fixture.checkRetained(choices, on: peer)
        }
        if differentChoices {
            for peer in [fixture.first, fixture.second] {
                try checkProfile(fixture, on: peer, name: keptName, phone: priorPhone,
                                 reviews: [.phone: [.init(firstChoice, nil), .init(secondChoice, competingPhone)]])
                try checkHolds(fixture, on: peer)
            }
            let final = try choose(.phone, valueFrom: firstChoice, for: fixture, on: fixture.second)
            let outbound = try await fixture.upload(fixture.second)
            #expect(outbound.map(\.operation.id) == [final])
            try await fixture.fetch([final, final], on: fixture.first)
        }
        for peer in [fixture.first, fixture.second] { try checkProfile(fixture, on: peer, name: keptName, phone: nil) }
        try await fixture.checkCaughtUp()
    }

    @Test func delayedThirdAlternativeRefreshesTheExactReviewAndRejectsStaleSave() async throws {
        let fixture = try await Fixture()
        let delayed = try await fixture.anotherPeer()
        let phoneA = "604-555-0106"
        let phoneB = "604-555-0107"
        let phoneC = "604-555-0108"
        let first = try fixture.edit(fixture.first) { $0.phone = phoneA }
        let second = try fixture.edit(fixture.second) { $0.phone = phoneB }
        let third = try fixture.edit(delayed) { $0.phone = phoneC }
        _ = try await exchange(fixture, first: first, second: second, reverseDelivery: false)
        let stale = try #require(fixture.first.store.clientProfileFieldReviews(for: fixture.clientID).first)
        let thirdEntry = try await fixture.upload(delayed)
        #expect(thirdEntry.map(\.operation.id) == [third])
        for peer in [fixture.first, fixture.second] {
            try await fixture.fetch([third, third], on: peer)
            try checkProfile(fixture, on: peer, name: Fixture.originalName, phone: Fixture.originalPhone,
                             reviews: [.phone: [.init(first, phoneA), .init(second, phoneB), .init(third, phoneC)]])
            try checkHeads(fixture, on: peer, are: [first, second, third])
            #expect(throws: PracticeRevisionConflict.headsChanged) {
                try peer.store.resolveClientProfileField(fixture.clientID, choosing: first, in: stale)
            }
            #expect(try await fixture.pending(peer).isEmpty)
        }
        let chosen = try choose(.phone, valueFrom: third, for: fixture, on: fixture.first)
        let confirmed = try await fixture.upload(fixture.first)
        #expect(confirmed.map(\.operation.id) == [chosen])
        try await fixture.fetch([chosen], on: fixture.second)
        for peer in [fixture.first, fixture.second] {
            try checkProfile(fixture, on: peer, name: Fixture.originalName, phone: phoneC)
            try checkHeads(fixture, on: peer, are: [chosen])
            try fixture.checkRetained(thirdEntry + confirmed, on: peer)
        }
        try await fixture.checkCaughtUp()
    }

    @Test func theExistingReviewForOtherDetailsKeepsCompatibleContactEdits() async throws {
        let fixture = try await Fixture()
        let name = "Tess Example"
        let phone = "604-555-0109"
        let left = try fixture.edit(fixture.first, name: name) { $0.notes = "Mac update" }
        let right = try fixture.edit(fixture.second) { details in
            details.notes = "iPhone update"
            details.phone = phone
        }
        _ = try await exchange(fixture, first: left, second: right, reverseDelivery: false)
        for peer in [fixture.first, fixture.second] {
            try checkProfile(fixture, on: peer, name: name, phone: phone,
                             otherOptions: [left: "Mac update", right: "iPhone update"])
            try checkHolds(fixture, on: peer)
        }
        let settled = UUID()
        try fixture.second.store.resolveClientProfile(fixture.clientID, choosing: right, observedHeads: [left, right], id: settled)
        let confirmed = try await fixture.upload(fixture.second)
        #expect(confirmed.map(\.operation.id) == [settled])
        try await fixture.fetch([settled], on: fixture.first)
        for peer in [fixture.first, fixture.second] {
            try checkProfile(fixture, on: peer, name: name, phone: phone)
            #expect(try peer.store.clientProfile(id: fixture.clientID).details.notes == "iPhone update")
            try fixture.checkRetained(confirmed, on: peer)
        }
        try await fixture.checkCaughtUp()
    }

    @Test func anInterruptedChoiceLeavesTheExactReviewAndCanRetryWithTheSameOperationID() async throws {
        let fixture = try await Fixture()
        let firstPhone = "604-555-0111"
        let secondPhone = "604-555-0112"
        let first = try fixture.edit(fixture.first) { $0.phone = firstPhone }
        let second = try fixture.edit(fixture.second) { $0.phone = secondPhone }
        _ = try await exchange(fixture, first: first, second: second, reverseDelivery: true)
        let author = fixture.first.store
        let review = try #require(author.clientProfileFieldReviews(for: fixture.clientID).first)
        let operationID = UUID()
        try await author.db.write { db in
            try db.execute(sql: """
                CREATE TEMP TRIGGER fail_profile_choice_outbox BEFORE INSERT ON practice_data_outbox
                BEGIN SELECT RAISE(ABORT, 'Interrupted profile choice'); END;
                """)
        }
        #expect(throws: (any Error).self) {
            try author.resolveClientProfileField(fixture.clientID, choosing: second, in: review, id: operationID)
        }
        try await author.db.write { try $0.execute(sql: "DROP TRIGGER fail_profile_choice_outbox") }
        #expect(try author.clientProfileFieldReviews(for: fixture.clientID) == [review])
        #expect(try await fixture.pending(fixture.first).isEmpty)
        #expect(try await author.db.read { try PracticeProfileSyncWire.storedRevision(operationID, in: $0) } == nil)

        try author.resolveClientProfileField(fixture.clientID, choosing: second, in: review, id: operationID)
        try author.resolveClientProfileField(fixture.clientID, choosing: second, in: review, id: operationID)
        let confirmed = try await fixture.upload(fixture.first)
        #expect(confirmed.map(\.operation.id) == [operationID])
        try await fixture.fetch([operationID], on: fixture.second)
        for peer in [fixture.first, fixture.second] {
            try checkProfile(fixture, on: peer, name: Fixture.originalName, phone: secondPhone)
            try checkHeads(fixture, on: peer, are: [operationID])
            try fixture.checkRetained(confirmed, on: peer)
        }
        try await fixture.checkCaughtUp()
    }

    private func exchange(_ fixture: Fixture, first: UUID, second: UUID, reverseDelivery: Bool) async throws
        -> [PracticeSyncStoredOperation] {
        let firstEntries = try await fixture.upload(fixture.first)
        let secondEntries = try await fixture.upload(fixture.second)
        #expect(firstEntries.map(\.operation.id) == [first])
        #expect(secondEntries.map(\.operation.id) == [second])
        let ordered = reverseDelivery ? [second, first] : [first, second]
        try await fixture.fetch(ordered + [second], on: fixture.first)
        try await fixture.fetch(Array(ordered.reversed()) + [first], on: fixture.second)
        return firstEntries + secondEntries
    }

    private func choose(_ field: ClientProfileConflictField, valueFrom alternative: UUID,
                        for fixture: Fixture, on peer: Peer) throws -> UUID {
        let review = try #require(peer.store.clientProfileFieldReviews(for: fixture.clientID).first { $0.field == field })
        let id = UUID()
        try peer.store.resolveClientProfileField(fixture.clientID, choosing: alternative, in: review, id: id)
        return id
    }

    private func checkProfile(_ fixture: Fixture, on peer: Peer, name: String, phone: String?,
                              email: String = Fixture.originalEmail,
                              reviews expected: [ClientProfileConflictField: Set<Alternative>] = [:],
                              otherOptions: [UUID: String] = [:]) throws {
        let store = peer.store
        let profile = try store.clientProfileForDisplay(id: fixture.clientID)
        let hasReview = !expected.isEmpty || !otherOptions.isEmpty
        #expect(profile.client.id == fixture.clientID)
        #expect(profile.client.name == name)
        #expect(profile.details.phone == phone)
        #expect(profile.details.email == email)
        #expect(profile.client.hasProfileConflict == hasReview)
        let clients = try store.clients()
        #expect(clients.map(\.name).sorted() == ["Robin Example", name].sorted())
        #expect(clients.filter(\.hasProfileConflict).map(\.id) == (hasReview ? [fixture.clientID] : []))
        let snapshot = try store.clientProfileReview(for: fixture.clientID)
        #expect(snapshot.profile == profile)
        let reviews = snapshot.fieldReviews
        #expect(reviews.count == expected.count)
        #expect(Set(reviews.map(\.field)) == Set(expected.keys))
        let heads = try Set(store.clientProfileHeads(for: fixture.clientID).map(\.revisionID))
        #expect(snapshot.observedHeads == heads)
        for review in reviews {
            let actual = review.options.map { Alternative($0.revisionID, $0.value) }
            #expect(review.observedHeads == heads)
            #expect(actual.count == expected[review.field]?.count)
            #expect(Set(actual) == expected[review.field])
            #expect(review.options.allSatisfy { $0.sourceRevisionIDs == [$0.revisionID] })
        }
        #expect(snapshot.wholeProfileAlternatives.count == otherOptions.count)
        #expect(Set(snapshot.wholeProfileAlternatives.map(\.revisionID)) == Set(otherOptions.keys))
        for option in snapshot.wholeProfileAlternatives {
            #expect(option.details.notes == otherOptions[option.revisionID])
            #expect(option.client.name == name && option.details.phone == phone && option.details.email == email)
        }
        #expect(try store.soloPackageBalances()[fixture.clientID]?[Fixture.package] == Fixture.originalBalance)
        #expect(try store.sessionLog(for: fixture.clientID).map(\.id) == [.transaction(fixture.purchaseID)])
    }

    private func checkHolds(_ fixture: Fixture, on peer: Peer) throws {
        let store = peer.store
        let id = fixture.clientID
        let display = try store.clientProfileForDisplay(id: id)
        #expect(throws: PracticeRevisionConflict.client(id)) {
            try store.updateClientProfile(clientID: id, expectedRevisionID: display.revisionID,
                                          name: display.client.name, details: display.details)
        }
        #expect(throws: PracticeRevisionConflict.client(id)) { try store.packagePurchaseOffer(for: .personal(id)) }
        let time = try AppointmentTime(civilDate: "2026-12-05", minuteOfDay: 540, zone: .gmt, duration: 60)
        #expect(throws: PracticeRevisionConflict.client(id)) { try store.book(clientID: id, at: time) }
    }

    private func checkHeads(_ fixture: Fixture, on peer: Peer, are expected: Set<UUID>) throws {
        #expect(try Set(peer.store.clientProfileHeads(for: fixture.clientID).map(\.revisionID)) == expected)
    }

    private func checkBaseline(on peer: Peer, includes expected: Set<UUID>) throws {
        let source = try peer.store.captureInitialSyncSource()
        let found = Set(source.baseline.operations.filter { expected.contains($0.id) }.map(\.id))
        #expect(found == expected)
    }
}
