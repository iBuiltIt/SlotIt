import Foundation
import SlotItDomain
@testable import SlotItStore
import Testing

@Suite @MainActor struct DevelopmentProfileConflictSyncTests {
    private typealias Fixture = DevelopmentProfileCloudFixture
    private typealias Peer = Fixture.Peer

    @Test(arguments: [false, true])
    func removingAnAssignedPlanKeepsTheSavedReferenceAndIndependentContactEdit(removeOnFirst: Bool) async throws {
        let retired = SessionPricing.Plan(name: "Retired fake plan", prices: [.init(duration: 60, people: 1, cents: 4_500)])
        let fixture = try await Fixture(additionalPlans: [retired])
        let removing = removeOnFirst ? fixture.first : fixture.second
        let editing = removeOnFirst ? fixture.second : fixture.first
        let original = try removing.store.sessionPricing()
        let updated = SessionPricing(durations: [60], plans: [fixture.originalPlan], defaultPlanID: fixture.originalPlan.id)
        let priceID = try removing.store.saveSessionPricing(updated, expectedRevisionID: original.revisionID)
        let editID = try fixture.edit(editing) { details in
            details.soloPricingPlanID = retired.id
            details.phone = "604-555-0142"
        }
        let removal = try await fixture.upload(removing)
        let edit = try await fixture.upload(editing)
        #expect(removal.map(\.operation.id) == [priceID])
        #expect(edit.map(\.operation.id) == [editID])
        let proof = try PracticeProfileSyncWire.projectedRevision(#require(edit.first), zone: .gmt)
        #expect(proof.details.soloPricingPlanID == retired.id && proof.details.phone == "604-555-0142")
        try await fixture.fetch([editID], on: removing)
        try await fixture.fetch([priceID], on: editing)
        for peer in [removing, editing] {
            let profile = try peer.store.clientProfile(id: fixture.clientID)
            #expect(profile.details.soloPricingPlanID == retired.id && profile.details.phone == "604-555-0142")
            #expect(try peer.store.packagePurchaseOffer(for: .personal(fixture.clientID)).plan == nil)
            #expect(try peer.store.pendingProfilePricingDependencyCount(for: fixture.binding) == 0)
        }
        try await fixture.checkCaughtUp()

        let restored = try await fixture.restore(from: removing.store)
        let replacement = try restored.edit(restored.second) { $0.soloPricingPlanID = fixture.originalPlan.id }
        let pending = try await restored.pending(restored.second)
        #expect(pending.map(\.operation.id) == [replacement])
        let copy = try restored.restoreLocal(from: restored.second.store)
        #expect(try copy.clientProfile(id: fixture.clientID).details.soloPricingPlanID == fixture.originalPlan.id)
        #expect(try await restored.upload(restored.second) == pending)
        try await restored.fetch([replacement], on: restored.first)
        #expect(try restored.first.store.clientProfile(id: fixture.clientID).details.phone == "604-555-0142")
        #expect(try restored.first.store.packagePurchaseOffer(for: .personal(fixture.clientID)).plan?.id == fixture.originalPlan.id)
        try await restored.checkCaughtUp()
    }

    @Test(arguments: [false, true])
    func eitherPeerCanKeepTheOtherPlanAssignmentAfterOnePlanRetires(keepRetired: Bool) async throws {
        let retired = SessionPricing.Plan(name: "Retired fake plan", prices: [.init(duration: 60, people: 1, cents: 4_500)])
        let active = SessionPricing.Plan(name: "Active fake plan", prices: [.init(duration: 60, people: 1, cents: 5_500)])
        let fixture = try await Fixture(additionalPlans: [retired, active])
        let left = try fixture.edit(fixture.first) {
            $0.soloPricingPlanID = retired.id
            $0.email = Fixture.independentEmail
        }
        let right = try fixture.edit(fixture.second) {
            $0.soloPricingPlanID = active.id
            $0.nickname = "Example nickname"
        }
        let prior = try fixture.second.store.sessionPricing()
        let pricing = SessionPricing(durations: [60], plans: [fixture.originalPlan, active], defaultPlanID: fixture.originalPlan.id)
        let removed = try fixture.second.store.saveSessionPricing(pricing, expectedRevisionID: prior.revisionID)
        let leftWire = try await fixture.upload(fixture.first)
        let rightWire = try await fixture.upload(fixture.second)
        #expect(leftWire.map(\.operation.id) == [left] && Set(rightWire.map(\.operation.id)) == [right, removed])
        try await fixture.fetch([removed, right], on: fixture.first)
        try await fixture.fetch([left], on: fixture.second)

        let open = try fixture.first.store.clientProfileFieldReviews(for: fixture.clientID)
        let field = try #require(open.first)
        #expect(open.count == 1 && field.field == .pricePlan && field.observedHeads == [left, right])
        #expect(Set(field.options.map(\.revisionID)) == [left, right])
        #expect(field.options.first { $0.revisionID == left }?.value == retired.id.uuidString)
        #expect(field.options.first { $0.revisionID == right }?.value == active.id.uuidString)
        #expect(try fixture.second.store.clientProfileFieldReviews(for: fixture.clientID) == open)
        try await fixture.checkCaughtUp()
        let openBackup = try fixture.restoreLocal(from: fixture.first.store)
        #expect(try openBackup.clientProfileFieldReviews(for: fixture.clientID) == open)

        let chooser = keepRetired ? fixture.second : fixture.first
        let receiver = keepRetired ? fixture.first : fixture.second
        let source = keepRetired ? left : right
        let selected = keepRetired ? retired.id : active.id
        let choice = UUID()
        try chooser.store.resolveClientProfileField(fixture.clientID, choosing: source, in: field, id: choice)
        let pending = try await fixture.pending(chooser)
        #expect(pending.map(\.operation.id) == [choice])
        let proof = try PracticeProfileSyncWire.projectedRevision(#require(pending.first), zone: .gmt)
        #expect(Set(proof.wire.parents) == [left, right] && proof.details.soloPricingPlanID == selected)
        #expect(proof.wire.choice?.scope == .pricePlan && proof.wire.choice?.chosen == source)
        #expect(Set(proof.wire.choice?.reviewed ?? []) == [left, right])
        func checkSelection(_ store: PracticeStore) throws {
            let profile = try store.clientProfile(id: fixture.clientID)
            #expect(profile.details.soloPricingPlanID == selected && profile.details.email == Fixture.independentEmail)
            #expect(profile.details.nickname == "Example nickname")
            #expect(try store.clientProfileFieldReviews(for: fixture.clientID).isEmpty)
            #expect(try store.packagePurchaseOffer(for: .personal(fixture.clientID)).plan?.id == (keepRetired ? nil : selected))
            #expect(try store.soloPackages(clientID: fixture.clientID).balances[Fixture.package] == Fixture.originalBalance)
        }
        let backup = try fixture.restoreLocal(from: chooser.store)
        #expect(try backup.prepareBackupExport().summary.pending == 1)
        try checkSelection(backup)
        #expect(try await fixture.upload(chooser) == pending)
        try await fixture.fetch([choice, choice], on: receiver)
        for peer in [chooser, receiver] { try checkSelection(peer.store) }
        try await fixture.checkCaughtUp()

        let restored = try await fixture.restore(from: backup)
        let followup = try restored.edit(restored.second) { $0.notes = "Example follow-up" }
        let edits = try await restored.upload(restored.second)
        #expect(edits.map(\.operation.id) == [followup])
        let edit = try PracticeProfileSyncWire.projectedRevision(#require(edits.first), zone: .gmt)
        #expect(edit.wire.parents == [choice] && edit.details.notes == "Example follow-up")
        try await restored.fetch([followup], on: restored.first)
        for peer in [restored.first, restored.second] {
            try checkSelection(peer.store)
            #expect(try peer.store.clientProfile(id: fixture.clientID).details.notes == "Example follow-up")
        }
        try await restored.checkCaughtUp()
    }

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
            expectedRevisionID: pricing.revisionID)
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
            .firstName: [.init(left, "Tess"), .init(right, "Teri")],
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
        let nameSource = startOnSecondPeer ? left : right
        let phoneSource = startOnSecondPeer ? right : left
        let selectedName = startOnSecondPeer ? leftName : rightName
        let selectedPhone = startOnSecondPeer ? rightPhone : nil
        let skipped = try fixture.first.store.clientProfileFieldReviews(for: fixture.clientID)
        #expect(try fixture.first.store.clientProfileFieldReviews(for: fixture.clientID) == skipped)
        #expect(try await fixture.pending(fixture.first).isEmpty)
        let nameChoice = try choose(.firstName, valueFrom: nameSource, for: fixture, on: nameChooser)
        let firstChoice = try await fixture.upload(nameChooser)
        #expect(firstChoice.map(\.operation.id) == [nameChoice])
        try await fixture.fetch([nameChoice], on: phoneChooser)
        let onlyPhone: [ClientProfileConflictField: Set<Alternative>] = [.phone: try #require(open[.phone])]
        for peer in [nameChooser, phoneChooser] {
            try checkProfile(fixture, on: peer, name: selectedName, phone: Fixture.originalPhone,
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
        #expect(choiceEvidence.scope == .firstName && choiceEvidence.chosen == nameSource)
        #expect(Set(choiceEvidence.reviewed) == [left, right])
        for peer in [restored.first, restored.second] {
            try checkProfile(restored, on: peer, name: selectedName, phone: Fixture.originalPhone,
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
            let phoneChoice = try choose(.phone, valueFrom: phoneSource, for: system, on: other)
            let secondChoice = try await system.upload(other)
            #expect(secondChoice.map(\.operation.id) == [phoneChoice])
            let replay = system.binding == fixture.binding ? [phoneChoice, nameChoice, phoneChoice] : [phoneChoice, phoneChoice]
            try await system.fetch(replay, on: chooser)
            for peer in [chooser, other] {
                try checkProfile(system, on: peer, name: selectedName, phone: selectedPhone, email: Fixture.independentEmail)
                #expect(try peer.store.clientProfile(id: system.clientID).details.firstName == (startOnSecondPeer ? "Tess" : "Teri"))
                try checkHeads(system, on: peer, are: [phoneChoice])
                try system.checkRetained(secondChoice, on: peer)
            }
            let further = try system.edit(chooser) { $0.notes = "Edited after review" }
            let furtherEntries = try await system.upload(chooser)
            #expect(furtherEntries.map(\.operation.id) == [further])
            try await system.fetch([further], on: other)
            for peer in [chooser, other] {
                try checkProfile(system, on: peer, name: selectedName, phone: selectedPhone, email: Fixture.independentEmail)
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

    @Test func aNotesReviewKeepsCompatibleContactEdits() async throws {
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
                             reviews: [.notes: [.init(left, "Mac update"), .init(right, "iPhone update")]])
            try checkHolds(fixture, on: peer)
        }
        let settled = try choose(.notes, valueFrom: right, for: fixture, on: fixture.second)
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

    @Test(arguments: [false, true])
    func compatibleProfileFieldsAndReferenceComponentsSurviveDeliveryAndRestore(reverseDelivery: Bool) async throws {
        let fixture = try await Fixture()
        let original = ClientReference(label: "Fake plan", target: .web(try url("original")))
        let referenceRevision = try await addReference(original, to: fixture)
        let leftReference = ClientReference(label: "Left reference", target: .web(try url("left")))
        let rightReference = ClientReference(label: "Right reference", target: .web(try url("right")))
        let newURL = try url("updated")
        let left = try fixture.edit(fixture.first, name: "Tess Example") {
            $0.birthday = "1992-12-01"
            $0.email = nil
            $0.noCharge = true
            $0.soloSessionLength = 75
            $0.activeFrom = "2025-12-01"
            $0.postalAddress = ClientAddress(line1: "1 Example Street", line2: "Unit 2")
            $0.references = [ClientReference(id: original.id, label: "Updated label", target: original.target), leftReference]
        }
        let right = try fixture.edit(fixture.second, name: "Taylor Sample") {
            $0.lastName = "Sample"
            $0.nickname = "Tay"
            $0.notes = "From the other device"
            $0.inactiveFrom = "2027-01-01"
            $0.postalAddress = ClientAddress(city: "Sample City", postalCode: "A1A 1A1")
            $0.references = [ClientReference(id: original.id, label: original.label, target: .web(newURL)), rightReference]
        }
        let authored = try [fixture.first, fixture.second].map { try $0.store.clientProfile(id: fixture.clientID).details }
        let backup = try fixture.restoreLocal(from: fixture.first.store)
        #expect(try backup.clientProfile(id: fixture.clientID).revisionID == left)
        #expect(try backup.clientProfile(id: fixture.clientID).details == authored[0])
        #expect(try backup.prepareBackupExport().summary.pending == 1)

        let sent = try await exchange(fixture, first: left, second: right, reverseDelivery: reverseDelivery)
        for (entry, expected) in zip(sent, authored) {
            let revision = try PracticeProfileSyncWire.projectedRevision(entry, zone: .gmt)
            #expect(revision.wire.parents == [referenceRevision])
            #expect(revision.details == expected)
            #expect(revision.wire.choice == nil)
        }
        let restored = try await fixture.restore(from: fixture.second.store)
        for system in [fixture, restored] {
            for peer in [system.first, system.second] {
                let profile = try peer.store.clientProfile(id: system.clientID)
                let details = profile.details
                #expect(profile.client.name == "Tess Sample" && details.firstName == "Tess" && details.lastName == "Sample")
                #expect(details.birthday == "1992-12-01" && details.email == nil && details.noCharge == true)
                #expect(details.soloSessionLength == 75 && details.nickname == "Tay" && details.notes == "From the other device")
                #expect(details.activeFrom == "2025-12-01" && details.inactiveFrom == "2027-01-01")
                #expect(details.postalAddress == ClientAddress(line1: "1 Example Street", line2: "Unit 2",
                                                               city: "Sample City", postalCode: "A1A 1A1"))
                #expect(details.references.first == ClientReference(id: original.id, label: "Updated label", target: .web(newURL)))
                #expect(Set(details.references.dropFirst().map(\.id)) == [leftReference.id, rightReference.id])
                #expect(try peer.store.clientProfileFieldReviews(for: system.clientID).isEmpty)
                try checkHeads(system, on: peer, are: [left, right])
            }
            let further = try system.edit(system.second) { $0.notes = "Edited after reopening" }
            #expect(try await system.upload(system.second).map(\.operation.id) == [further])
            try await system.fetch([further, further], on: system.first)
            #expect(try system.first.store.clientProfile(id: system.clientID) == system.second.store.clientProfile(id: system.clientID))
            try await checkProfileQueues(system)
        }
    }

    @Test(arguments: [false, true])
    func eachPeerCanKeepTheOtherPeersProfileChoicesAcrossRecovery(chooseOnSecondPeer: Bool) async throws {
        let fixture = try await Fixture()
        let original = ClientReference(label: "Fake plan", target: .web(try url("original")))
        _ = try await addReference(original, to: fixture)
        let renamed = ClientReference(id: original.id, label: "Updated plan", target: .web(try url("updated")))
        let left = try fixture.edit(fixture.first) {
            $0.activeFrom = "2026-12-20"
            $0.notes = "Left device"
            $0.email = Fixture.independentEmail
            $0.references = []
        }
        let right = try fixture.edit(fixture.second) {
            $0.inactiveFrom = "2026-12-12"
            $0.notes = "Right device"
            $0.nickname = "Tay"
            $0.references = [renamed]
        }
        _ = try await exchange(fixture, first: left, second: right, reverseDelivery: chooseOnSecondPeer)
        let expectedFields: [ClientProfileConflictField] = [.notes, .eligibility, .reference(original.id)]
        for peer in [fixture.first, fixture.second] {
            let view = try peer.store.clientProfileReview(for: fixture.clientID)
            #expect(view.fieldReviews.map(\.field) == expectedFields)
            #expect(view.profile.details.activeFrom == nil && view.profile.details.inactiveFrom == nil)
            #expect(view.profile.details.references == [original])
            #expect(view.profile.details.email == Fixture.independentEmail && view.profile.details.nickname == "Tay")
            for review in view.fieldReviews {
                #expect(Set(review.options.map(\.revisionID)) == [left, right])
            }
        }
        let chosen = chooseOnSecondPeer ? left : right
        let chooser = chooseOnSecondPeer ? fixture.second : fixture.first
        let receiver = chooseOnSecondPeer ? fixture.first : fixture.second
        let choice = try choose(.eligibility, valueFrom: chosen, for: fixture, on: chooser)
        let unsent = try await fixture.pending(chooser)
        let envelope = try #require(unsent.first)
        #expect(unsent.map(\.operation.id) == [choice])
        let wire = try PracticeProfileSyncWire.projectedRevision(envelope, zone: .gmt).wire
        #expect(Set(wire.parents) == [left, right])
        #expect(wire.choice?.chosen == chosen && wire.choice?.scope == .eligibility)
        #expect(Set(wire.choice?.reviewed ?? []) == [left, right])
        let recoveredLocal = try fixture.restoreLocal(from: chooser.store)
        #expect(try recoveredLocal.prepareBackupExport().summary.pending == 1)
        #expect(try recoveredLocal.clientProfileReview(for: fixture.clientID) == chooser.store.clientProfileReview(for: fixture.clientID))
        let recovered = try await fixture.restore(from: chooser.store)
        #expect(try await fixture.upload(chooser) == unsent)
        try await fixture.fetch([choice, choice], on: receiver)

        for system in [fixture, recovered] {
            let local = chooseOnSecondPeer ? system.second : system.first
            let remote = chooseOnSecondPeer ? system.first : system.second
            for peer in [local, remote] {
                let view = try peer.store.clientProfileReview(for: system.clientID)
                #expect(view.fieldReviews.map(\.field) == [.notes, .reference(original.id)])
                #expect(view.profile.details.activeFrom == (chooseOnSecondPeer ? "2026-12-20" : nil))
                #expect(view.profile.details.inactiveFrom == (chooseOnSecondPeer ? nil : "2026-12-12"))
            }
            let notes = try choose(.notes, valueFrom: chosen, for: system, on: local)
            #expect(try await system.upload(local).map(\.operation.id) == [notes])
            try await system.fetch([notes], on: remote)
            #expect(try remote.store.clientProfileFieldReviews(for: system.clientID).map(\.field) == [.reference(original.id)])
            let reference = try choose(.reference(original.id), valueFrom: chosen, for: system, on: local)
            #expect(try await system.upload(local).map(\.operation.id) == [reference])
            try await system.fetch([reference, reference], on: remote)
            let further = try system.edit(remote) { $0.phone = "604-555-0199" }
            #expect(try await system.upload(remote).map(\.operation.id) == [further])
            try await system.fetch([further], on: local)
            for peer in [local, remote] {
                let profile = try peer.store.clientProfile(id: system.clientID)
                #expect(profile.revisionID == further && profile.details.phone == "604-555-0199")
                #expect(profile.details.notes == (chooseOnSecondPeer ? "Left device" : "Right device"))
                #expect(profile.details.references == (chooseOnSecondPeer ? [] : [renamed]))
                #expect(profile.details.email == Fixture.independentEmail && profile.details.nickname == "Tay")
                #expect(try peer.store.clientProfileFieldReviews(for: system.clientID).isEmpty)
            }
            try await checkProfileQueues(system)
        }
    }

    @Test func archiveUndoAndRedoSendTheExactHistoryWhilePreservingAnotherField() async throws {
        let fixture = try await Fixture()
        let time = try AppointmentTime(civilDate: "2026-12-02", minuteOfDay: 540, zone: .gmt, duration: 60)
        let visit = try fixture.first.store.book(clientID: fixture.clientID, at: time)
        let bookingOperations = try await fixture.upload(fixture.first)
        #expect(bookingOperations.count == 1)
        try await fixture.fetch(bookingOperations.map(\.operation.id), on: fixture.second)
        let bookingHistory = try fixture.first.store.bookingHistory(appointmentID: visit.id)
        let ledgerHistory = try fixture.first.store.ledgerHistory()
        let original = try fixture.first.store.clientProfile(id: fixture.clientID)
        let archive = try fixture.first.store.editClientArchive(true, clientID: fixture.clientID,
                                                               expectedRevisionID: original.revisionID)
        let undo = try fixture.first.store.restoreClientProfileEdit(archive.before, ifCurrent: archive.after, originalEdit: archive)
        let redo = try fixture.first.store.restoreClientProfileEdit(archive.after, ifCurrent: undo, originalEdit: archive)
        let pendingArchive = try fixture.restoreLocal(from: fixture.first.store)
        #expect(try pendingArchive.prepareBackupExport().summary.pending == 3)
        #expect(try pendingArchive.clientProfile(id: fixture.clientID) == redo.profile)
        let contact = try fixture.edit(fixture.second) { $0.notes = "Independent note" }
        let local = try await fixture.upload(fixture.first)
        #expect(local.map(\.operation.id) == [archive.after.profile.revisionID, undo.profile.revisionID, redo.profile.revisionID])
        #expect(try await fixture.upload(fixture.second).map(\.operation.id) == [contact])
        for entry in local {
            let revision = try PracticeProfileSyncWire.projectedRevision(entry, zone: .gmt)
            #expect(revision.details.archivePeriods == (entry.operation.id == undo.profile.revisionID ? nil : archive.after.profile.details.archivePeriods))
        }
        try await fixture.fetch([contact], on: fixture.first)
        try await fixture.fetch(Array(local.map(\.operation.id).reversed()), on: fixture.second)
        for peer in [fixture.first, fixture.second] {
            let profile = try peer.store.clientProfile(id: fixture.clientID)
            #expect(profile.details.archivePeriods == archive.after.profile.details.archivePeriods)
            #expect(profile.details.notes == "Independent note")
            #expect(try peer.store.clientProfileFieldReviews(for: fixture.clientID).isEmpty)
            #expect(try peer.store.bookingHistory(appointmentID: visit.id) == bookingHistory)
            #expect(try peer.store.ledgerHistory() == ledgerHistory)
            let awaiting = try #require(try peer.store.sessionVisits(for: fixture.clientID, projecting: []).first { $0.id == visit.id })
            #expect(awaiting.attentionIssues(at: time.end).map(\.kind) == [.needsAttendance])
            #expect(awaiting.outcome == nil)
        }
        let restored = try await fixture.restore(from: fixture.first.store)
        let loaded = try restored.second.store.clientProfile(id: restored.clientID)
        let unarchived = try restored.second.store.editClientArchive(false, clientID: restored.clientID,
                                                                     expectedRevisionID: loaded.revisionID)
        let undoRestore = try restored.second.store.restoreClientProfileEdit(unarchived.before, ifCurrent: unarchived.after, originalEdit: unarchived)
        let redoRestore = try restored.second.store.restoreClientProfileEdit(unarchived.after, ifCurrent: undoRestore, originalEdit: unarchived)
        let restoreIDs = [unarchived.after.profile.revisionID, undoRestore.profile.revisionID, redoRestore.profile.revisionID]
        let pendingRestore = try restored.restoreLocal(from: restored.second.store)
        #expect(try pendingRestore.prepareBackupExport().summary.pending == 3)
        #expect(try pendingRestore.clientProfile(id: restored.clientID) == redoRestore.profile)
        #expect(try await restored.upload(restored.second).map(\.operation.id) == restoreIDs)
        try await restored.fetch(restoreIDs, on: restored.first)
        for peer in [restored.first, restored.second] {
            #expect(try peer.store.clientProfile(id: restored.clientID) == redoRestore.profile)
            #expect(try peer.store.bookingHistory(appointmentID: visit.id) == bookingHistory)
            #expect(try peer.store.ledgerHistory() == ledgerHistory)
            let awaiting = try #require(try peer.store.sessionVisits(for: restored.clientID, projecting: []).first { $0.id == visit.id })
            #expect(awaiting.attentionIssues(at: time.end).map(\.kind) == [.needsAttendance])
            #expect(awaiting.outcome == nil)
        }
        try await checkProfileQueues(fixture)
        try await checkProfileQueues(restored)
    }

    @Test(arguments: [false, true])
    func profileEditUndoAndRedoKeepAnIndependentEditFromTheOtherPeer(authorOnSecondPeer: Bool) async throws {
        let alternate = SessionPricing.Plan(name: "Alternate Example", prices: [.init(duration: 60, people: 1, cents: 6_500)])
        let fixture = try await Fixture(additionalPlans: [alternate])
        let local = authorOnSecondPeer ? fixture.second : fixture.first
        let remote = authorOnSecondPeer ? fixture.first : fixture.second
        let author = local.store
        let baseline = try fixture.edit(local) {
            $0.nickname = "Tay"
            $0.birthday = "1980-01-02"
            $0.address = "12 Legacy Example Street"
            $0.soloSessionLength = 60
            $0.soloPricingPlanID = fixture.originalPlan.id
            $0.noCharge = true
        }
        #expect(try await fixture.upload(local).map(\.operation.id) == [baseline])
        try await fixture.fetch([baseline], on: remote)
        let before = try author.clientProfile(id: fixture.clientID)
        #expect(before.details.address == "12 Legacy Example Street" && before.details.postalAddress == nil)
        var details = before.details
        details.phone = nil
        details.nickname = nil
        details.birthday = nil
        details.address = nil
        details.postalAddress = ClientAddress(line1: "34 Example Avenue", line2: "Unit 5", city: "Example City", postalCode: "A1A 1A1")
        details.soloSessionLength = nil
        details.soloPricingPlanID = alternate.id
        details.noCharge = nil
        let edit = try author.editClientProfile(clientID: before.client.id, expectedRevisionID: before.revisionID,
                                                 name: before.client.name, details: details, fileLocations: [:])
        let undo = try author.restoreClientProfileEdit(edit.before, ifCurrent: edit.after, originalEdit: edit)
        let redo = try author.restoreClientProfileEdit(edit.after, ifCurrent: undo, originalEdit: edit)
        #expect(edit.after.profile.details == details)
        #expect(undo.profile.details == before.details)
        #expect(redo.profile.details == details)
        let pending = try fixture.restoreLocal(from: author)
        #expect(try pending.prepareBackupExport().summary.pending == 3)
        #expect(try pending.clientProfile(id: fixture.clientID) == redo.profile)
        let recovered = try await fixture.restore(from: pending)
        let contact = try fixture.edit(remote) { $0.email = Fixture.independentEmail }
        let ids = [edit.after.profile.revisionID, undo.profile.revisionID, redo.profile.revisionID]
        let sent = try await fixture.upload(local)
        #expect(sent.map(\.operation.id) == ids)
        let changes = [(details, baseline), (before.details, ids[0]), (details, ids[1])]
        for (entry, change) in zip(sent, changes) {
            let revision = try PracticeProfileSyncWire.projectedRevision(entry, zone: .gmt)
            #expect(revision.details == change.0 && revision.wire.parents == [change.1])
            #expect(revision.wire.choice == nil)
        }
        #expect(try await fixture.upload(remote).map(\.operation.id) == [contact])
        try await fixture.fetch([contact], on: local)
        try await fixture.fetch(Array(ids.reversed()) + [ids[2]], on: remote)
        var merged = details
        merged.email = Fixture.independentEmail
        for peer in [local, remote] {
            #expect(try peer.store.clientProfile(id: fixture.clientID).details == merged)
            try checkHeads(fixture, on: peer, are: [contact, ids[2]])
            #expect(try peer.store.clientProfileFieldReviews(for: fixture.clientID).isEmpty)
        }
        for peer in [recovered.first, recovered.second] {
            #expect(try peer.store.clientProfile(id: fixture.clientID) == redo.profile)
            try checkBaseline(on: peer, includes: Set(ids))
        }
        let further = try recovered.edit(recovered.second) { $0.notes = "Changed after restore" }
        let outbound = try await recovered.upload(recovered.second)
        #expect(outbound.map(\.operation.id) == [further])
        let revision = try PracticeProfileSyncWire.projectedRevision(try #require(outbound.first), zone: .gmt)
        details.notes = "Changed after restore"
        #expect(revision.wire.parents == [ids[2]] && revision.details == details)
        try await recovered.fetch([further], on: recovered.first)
        #expect(try recovered.first.store.clientProfile(id: recovered.clientID).details == details)
        try await checkProfileQueues(fixture)
        try await checkProfileQueues(recovered)
    }

    @Test(arguments: [false, true])
    func profileUndoAndRedoPreserveReceivedIndependentFields(authorOnSecond: Bool) async throws {
        let fixture = try await Fixture()
        let local = authorOnSecond ? fixture.second : fixture.first
        let remote = authorOnSecond ? fixture.first : fixture.second
        let before = try local.store.clientProfile(id: fixture.clientID)
        var draft = before.details
        draft.phone = nil
        let edit = try local.store.editClientProfile(clientID: fixture.clientID, expectedRevisionID: before.revisionID,
            name: before.client.name, details: draft, fileLocations: [:])
        let editID = edit.after.profile.revisionID
        #expect(try await fixture.upload(local).map(\.operation.id) == [editID])
        try await fixture.fetch([editID], on: remote)
        let email = try fixture.edit(remote) { $0.email = Fixture.independentEmail }
        #expect(try await fixture.upload(remote).map(\.operation.id) == [email])
        try await fixture.fetch([email], on: local)

        let undo = try local.store.restoreClientProfileEdit(edit.before, ifCurrent: edit.after, originalEdit: edit)
        let undoID = undo.profile.revisionID
        let undoRecords = try await fixture.upload(local)
        let undoWire = try PracticeProfileSyncWire.projectedRevision(#require(undoRecords.first), zone: .gmt)
        #expect(undoRecords.map(\.operation.id) == [undoID] && undoWire.wire.parents == [email])
        #expect(undoWire.details.phone == before.details.phone && undoWire.details.email == Fixture.independentEmail)
        try await fixture.fetch([undoID], on: remote)
        let notes = try fixture.edit(remote) { $0.notes = "Notes saved before Redo" }
        #expect(try await fixture.upload(remote).map(\.operation.id) == [notes])
        try await fixture.fetch([notes], on: local)

        let redo = try local.store.restoreClientProfileEdit(edit.after, ifCurrent: undo, originalEdit: edit)
        let redoID = redo.profile.revisionID
        let pending = try await fixture.pending(local)
        let redoWire = try PracticeProfileSyncWire.projectedRevision(#require(pending.first), zone: .gmt)
        #expect(pending.map(\.operation.id) == [redoID] && redoWire.wire.parents == [notes])
        #expect(redoWire.details.phone == nil && redoWire.details.email == Fixture.independentEmail)
        #expect(redoWire.details.notes == "Notes saved before Redo")
        let backup = try fixture.restoreLocal(from: local.store)
        #expect(try backup.prepareBackupExport().summary.pending == 1)
        #expect(try backup.clientProfile(id: fixture.clientID) == redo.profile)
        #expect(try await fixture.upload(local) == pending)
        try await fixture.fetch([redoID, redoID], on: remote)
        #expect(try remote.store.clientProfile(id: fixture.clientID) == redo.profile)
        try await fixture.checkCaughtUp()

        let restored = try await fixture.restore(from: backup)
        let peerEdit = try restored.edit(restored.second) { $0.phone = "604-555-0199" }
        #expect(try await restored.upload(restored.second).map(\.operation.id) == [peerEdit])
        try await restored.fetch([peerEdit], on: restored.first)
        #expect(throws: ScheduleError.clientProfileChanged) {
            try restored.first.store.restoreClientProfileEdit(edit.before, ifCurrent: redo, originalEdit: edit)
        }
        #expect(try restored.first.store.clientProfile(id: fixture.clientID).details.phone == "604-555-0199")
        #expect(try restored.first.store.clientProfile(id: fixture.clientID).details.email == Fixture.independentEmail)
        try await restored.checkCaughtUp()
    }

    @Test(arguments: [false, true])
    func profileUndoAndRedoKeepAnUnrelatedProfileReviewOpen(authorOnSecond: Bool) async throws {
        let fixture = try await Fixture()
        let local = authorOnSecond ? fixture.second : fixture.first
        let remote = authorOnSecond ? fixture.first : fixture.second
        let localNickname = try fixture.edit(local) { $0.nickname = "First nickname" }
        let remoteNickname = try fixture.edit(remote) { $0.nickname = "Second nickname" }
        let before = try local.store.clientProfile(id: fixture.clientID)
        var draft = before.details
        draft.phone = nil
        let edit = try local.store.editClientProfile(clientID: fixture.clientID, expectedRevisionID: localNickname,
            name: before.client.name, details: draft, fileLocations: [:])
        let editID = edit.after.profile.revisionID
        #expect(try await fixture.upload(local).map(\.operation.id) == [localNickname, editID])
        #expect(try await fixture.upload(remote).map(\.operation.id) == [remoteNickname])
        try await fixture.fetch([remoteNickname], on: local)
        try await fixture.fetch([editID, localNickname], on: remote)
        func checkReview(_ store: PracticeStore, phone: String?, heads: Set<UUID>) throws {
            let review = try store.clientProfileReview(for: fixture.clientID)
            #expect(review.profile.details.phone == phone && review.observedHeads == heads)
            #expect(review.fieldReviews.map(\.field) == [.nickname])
            #expect(Set(review.fieldReviews.flatMap(\.options).map(\.revisionID)) == [localNickname, remoteNickname])
        }
        try checkReview(local.store, phone: nil, heads: [editID, remoteNickname])
        let undo = try local.store.restoreClientProfileEdit(edit.before, ifCurrent: edit.after, originalEdit: edit)
        let undoReceipt = try #require(try await fixture.upload(local).first)
        let undoID = undoReceipt.operation.id
        let undoWire = try PracticeProfileSyncWire.projectedRevision(undoReceipt, zone: .gmt)
        #expect(undoWire.wire.parents == [editID] && undoWire.details.phone == Fixture.originalPhone)
        try await fixture.fetch([undoID], on: remote)
        for peer in [local, remote] {
            try checkReview(peer.store, phone: Fixture.originalPhone, heads: [undoID, remoteNickname])
        }

        let redo = try local.store.restoreClientProfileEdit(edit.after, ifCurrent: undo, originalEdit: edit)
        let pending = try await fixture.pending(local)
        let redoReceipt = try #require(pending.first)
        let redoID = redoReceipt.operation.id
        let redoWire = try PracticeProfileSyncWire.projectedRevision(redoReceipt, zone: .gmt)
        #expect(redoWire.wire.parents == [undoID] && redoWire.details.phone == nil && pending.count == 1)
        #expect(redo.profile.details.phone == nil)
        let backup = try fixture.restoreLocal(from: local.store)
        #expect(try backup.prepareBackupExport().summary.pending == 1)
        try checkReview(backup, phone: nil, heads: [redoID, remoteNickname])
        #expect(try await fixture.upload(local) == pending)
        try await fixture.fetch([redoID, redoID], on: remote)
        try checkReview(remote.store, phone: nil, heads: [redoID, remoteNickname])
        try await fixture.checkCaughtUp()

        let restored = try await fixture.restore(from: backup)
        let field = try #require(try restored.second.store.clientProfileFieldReviews(for: fixture.clientID).first)
        let choice = UUID()
        try restored.second.store.resolveClientProfileField(fixture.clientID, choosing: remoteNickname, in: field, id: choice)
        #expect(try await restored.upload(restored.second).map(\.operation.id) == [choice])
        try await restored.fetch([choice], on: restored.first)
        let profile = try restored.first.store.clientProfile(id: fixture.clientID)
        #expect(profile.details.phone == nil && profile.details.nickname == "Second nickname")
        try await restored.checkCaughtUp()
    }

    @Test(arguments: [false, true])
    func scalarAndReferenceChoicesDoNotOverwriteOtherDisputedFields(reverseChoices: Bool) async throws {
        let alternate = SessionPricing.Plan(name: "Alternate Example", prices: [.init(duration: 60, people: 1, cents: 5_500)])
        let fixture = try await Fixture(additionalPlans: [alternate])
        let original = ClientReference(label: "Fake plan", target: .web(try url("original")))
        let baseline = try fixture.edit(fixture.first) {
            $0.nickname = "Earlier nickname"
            $0.birthday = "1989-02-03"
            $0.soloPricingPlanID = fixture.originalPlan.id
            $0.soloSessionLength = 60
            $0.references = [original]
        }
        #expect(try await fixture.upload(fixture.first).map(\.operation.id) == [baseline])
        try await fixture.fetch([baseline], on: fixture.second)
        let leftReference = ClientReference(id: original.id, label: "Left plan", target: .web(try url("left")))
        let rightReference = ClientReference(id: original.id, label: "Right plan", target: .web(try url("right")))
        let left = try fixture.edit(fixture.first, name: "Taylor Left") {
            $0.lastName = "Left"
            $0.email = nil
            $0.nickname = nil
            $0.birthday = nil
            $0.soloPricingPlanID = nil
            $0.soloSessionLength = nil
            $0.noCharge = true
            $0.postalAddress = ClientAddress(line1: "Left street", line2: "Left unit", city: "Left city", postalCode: "A1A 1A1")
            $0.archivePeriods = [.init(archivedFrom: "2026-10-01", restoredFrom: "2026-10-04")]
            $0.references = [leftReference]
        }
        let right = try fixture.edit(fixture.second, name: "Taylor Right") {
            $0.lastName = "Right"
            $0.email = Fixture.independentEmail
            $0.nickname = "T"
            $0.birthday = "1991-06-01"
            $0.soloPricingPlanID = alternate.id
            $0.soloSessionLength = 75
            $0.postalAddress = ClientAddress(line1: "Right street", line2: "Right unit", city: "Right city", postalCode: "B2B 2B2")
            $0.archivePeriods = [.init(archivedFrom: "2026-10-02", restoredFrom: "2026-10-05")]
            $0.references = [rightReference]
        }
        _ = try await exchange(fixture, first: left, second: right, reverseDelivery: true)
        let expected: [ClientProfileConflictField] = [.lastName, .email, .nickname, .birthday, .pricePlan, .sessionLength,
            .addressLine1, .addressLine2, .city, .postalCode, .archivePeriods, .referenceLabel(original.id), .referenceTarget(original.id)]
        for peer in [fixture.first, fixture.second] {
            let reviews = try peer.store.clientProfileFieldReviews(for: fixture.clientID)
            #expect(reviews.map(\.field) == expected)
            #expect(reviews.allSatisfy { Set($0.options.map(\.revisionID)) == [left, right] })
        }
        let firstChooser = reverseChoices ? fixture.first : fixture.second
        let firstReceiver = reverseChoices ? fixture.second : fixture.first
        let firstChoice = try choose(.lastName, valueFrom: reverseChoices ? right : left, for: fixture, on: firstChooser)
        let pending = try await fixture.pending(firstChooser)
        let pendingWire = try PracticeProfileSyncWire.projectedRevision(try #require(pending.first), zone: .gmt).wire
        #expect(pending.map(\.operation.id) == [firstChoice])
        #expect(Set(pendingWire.parents) == [left, right] && pendingWire.choice?.scope == .lastName)
        let pendingLocal = try fixture.restoreLocal(from: firstChooser.store)
        #expect(try pendingLocal.prepareBackupExport().summary.pending == 1)
        #expect(try pendingLocal.clientProfileReview(for: fixture.clientID) == firstChooser.store.clientProfileReview(for: fixture.clientID))
        let recovered = try await fixture.restore(from: pendingLocal)
        #expect(try await fixture.upload(firstChooser) == pending)
        try await fixture.fetch([firstChoice, firstChoice], on: firstReceiver)
        var choiceParents: Set<UUID> = [firstChoice]
        for (index, field) in expected.enumerated().dropFirst() {
            let keepLeft = index.isMultiple(of: 2) != reverseChoices
            let local = keepLeft ? recovered.second : recovered.first
            let remote = keepLeft ? recovered.first : recovered.second
            let resolution = try choose(field, valueFrom: keepLeft ? left : right, for: recovered, on: local)
            let sent = try await recovered.upload(local)
            #expect(sent.map(\.operation.id) == [resolution])
            let choice = try PracticeProfileSyncWire.projectedRevision(try #require(sent.first), zone: .gmt)
            #expect(Set(choice.wire.parents) == choiceParents)
            #expect(choice.wire.choice?.scope == field && choice.wire.choice?.chosen == (keepLeft ? left : right))
            #expect(Set(choice.wire.choice?.reviewed ?? []) == [left, right])
            #expect(choice.details.noCharge == true)
            choiceParents = [resolution]
            try await recovered.fetch([resolution], on: remote)
            for peer in [local, remote] {
                let remaining = try peer.store.clientProfileFieldReviews(for: fixture.clientID)
                #expect(remaining.map(\.field) == Array(expected.dropFirst(index + 1)))
                #expect(remaining.allSatisfy { Set($0.options.map(\.revisionID)) == [left, right] })
            }
        }
        let further = try recovered.edit(recovered.first) { $0.notes = "Restored review complete" }
        #expect(try await recovered.upload(recovered.first).map(\.operation.id) == [further])
        try await recovered.fetch([further], on: recovered.second)
        for peer in [recovered.first, recovered.second] {
            let profile = try peer.store.clientProfile(id: recovered.clientID)
            let details = profile.details
            #expect(profile.client.name == (reverseChoices ? "Taylor Right" : "Taylor Left"))
            #expect(details.email == (reverseChoices ? nil : Fixture.independentEmail))
            #expect(details.nickname == (reverseChoices ? "T" : nil))
            #expect(details.birthday == (reverseChoices ? nil : "1991-06-01"))
            #expect(details.soloPricingPlanID == (reverseChoices ? alternate.id : nil))
            #expect(details.soloSessionLength == (reverseChoices ? nil : 75))
            #expect(details.noCharge == true)
            let address = reverseChoices
                ? ClientAddress(line1: "Right street", line2: "Left unit", city: "Right city", postalCode: "A1A 1A1")
                : ClientAddress(line1: "Left street", line2: "Right unit", city: "Left city", postalCode: "B2B 2B2")
            #expect(details.postalAddress == address)
            let archive = reverseChoices ? ClientArchivePeriod(archivedFrom: "2026-10-02", restoredFrom: "2026-10-05")
                : ClientArchivePeriod(archivedFrom: "2026-10-01", restoredFrom: "2026-10-04")
            #expect(details.archivePeriods == [archive])
            let label = reverseChoices ? leftReference.label : rightReference.label
            let target = reverseChoices ? rightReference.target : leftReference.target
            #expect(details.references == [.init(id: original.id, label: label, target: target)])
            #expect(details.notes == "Restored review complete")
        }
        try await checkProfileQueues(fixture)
        try await checkProfileQueues(recovered)
    }

    @Test(arguments: [false, true])
    func aNormalProfileCreationSyncsTheReferenceButKeepsTheFileGrantLocal(authorOnSecondPeer: Bool) async throws {
        let fixture = try await Fixture()
        let author = authorOnSecondPeer ? fixture.second : fixture.first
        let recipient = authorOnSecondPeer ? fixture.first : fixture.second
        let local = author.store
        let original = try local.clientProfile(id: fixture.clientID)
        let file = ClientReference(label: "Fake checklist", target: .desktopFile)
        let web = ClientReference(label: "Fake website", target: .web(try url("checklist")))
        let location = ClientFileLocation(url: URL(fileURLWithPath: "/Example/LocalChecklist.txt"), bookmark: Data([1, 2, 3]))
        let address = ClientAddress(line1: "1 Example Avenue", line2: "Unit 4", city: "Example City", postalCode: "A1A 1A1")
        var details = ClientDetails(nickname: "Case", email: "casey@example.invalid", phone: "604-555-0188",
                                    notes: "Fake profile note", activeFrom: "2026-01-01", inactiveFrom: "2027-01-01",
                                    references: [file, web], firstName: "Casey", lastName: "Example", postalAddress: address,
                                    birthday: "1994-08-09", soloPricingPlanID: fixture.originalPlan.id,
                                    soloSessionLength: 60, noCharge: true)
        let added = try local.addClientProfile(name: "Casey Example", details: details, fileLocations: [file.id: location])
        #expect(added.details == details)
        let unsent = try fixture.restoreLocal(from: local)
        #expect(try unsent.prepareBackupExport().summary.pending == 1)
        #expect(try unsent.clientProfile(id: added.client.id) == added)
        #expect(try unsent.clientFileLocator(clientID: added.client.id, referenceID: file.id) == nil)
        let sent = try await fixture.upload(author)
        let envelope = try #require(sent.first)
        #expect(sent.map(\.operation.id) == [added.revisionID])
        let revision = try PracticeProfileSyncWire.projectedRevision(envelope, zone: .gmt)
        #expect(revision.wire.parents.isEmpty && revision.wire.clientID == added.client.id)
        #expect(revision.wire.name == "Casey Example" && revision.wire.choice == nil)
        #expect(revision.details == details)
        #expect(!envelope.operation.payloadJSON.contains("LocalChecklist.txt"))
        try await fixture.fetch([added.revisionID, added.revisionID], on: recipient)
        #expect(try local.clientFileLocator(clientID: added.client.id, referenceID: file.id) == location)
        #expect(try recipient.store.clientFileLocator(clientID: added.client.id, referenceID: file.id) == nil)
        #expect(try recipient.store.clientProfile(id: added.client.id) == added)

        let otherLocation = ClientFileLocation(url: URL(fileURLWithPath: "/Other/PrivateCopy.txt"), bookmark: Data([4, 5]))
        let linked = try recipient.store.editClientProfile(clientID: added.client.id,
            expectedRevisionID: added.revisionID, name: added.client.name, details: details,
            fileLocations: [file.id: otherLocation])
        #expect(linked.after.profile == added)
        #expect(try await fixture.upload(recipient).isEmpty)
        var renamed = details
        renamed.references[0] = ClientReference(id: file.id, label: "Updated checklist", target: .desktopFile)
        let edit = try recipient.store.editClientProfile(clientID: added.client.id,
            expectedRevisionID: added.revisionID, name: added.client.name, details: renamed, fileLocations: [:])
        let changes = try await fixture.upload(recipient)
        #expect(changes.map(\.operation.id) == [edit.after.profile.revisionID])
        #expect(!changes.contains { $0.operation.payloadJSON.contains("PrivateCopy.txt") })
        try await fixture.fetch([edit.after.profile.revisionID], on: author)
        #expect(try local.clientProfile(id: added.client.id).details == renamed)
        #expect(try local.clientFileLocator(clientID: added.client.id, referenceID: file.id) == location)
        #expect(try recipient.store.clientFileLocator(clientID: added.client.id, referenceID: file.id) == otherLocation)

        let recovered = try await fixture.restore(from: unsent)
        details.notes = "Added after restore"
        let followUp = try recovered.second.store.editClientProfile(clientID: added.client.id,
            expectedRevisionID: added.revisionID, name: added.client.name, details: details, fileLocations: [:])
            .after.profile.revisionID
        let further = try await recovered.upload(recovered.second)
        #expect(further.map(\.operation.id) == [followUp])
        let followUpWire = try PracticeProfileSyncWire.projectedRevision(try #require(further.first), zone: .gmt)
        #expect(followUpWire.wire.parents == [added.revisionID] && followUpWire.details == details)
        try await recovered.fetch([followUp], on: recovered.first)
        #expect(try recovered.first.store.clientProfile(id: added.client.id).details == details)
        for system in [fixture, recovered] {
            for peer in [system.first, system.second] {
                #expect(try peer.store.clientProfile(id: fixture.clientID) == original)
                #expect(try peer.store.clientProfileFieldReviews(for: added.client.id).isEmpty)
            }
        }
        try await checkProfileQueues(fixture)
        try await checkProfileQueues(recovered)
    }

    private func url(_ path: String) throws -> URL {
        try #require(URL(string: "https://example.invalid/\(path)"))
    }

    private func addReference(_ reference: ClientReference, to fixture: Fixture) async throws -> UUID {
        let revision = try fixture.edit(fixture.first) { $0.references = [reference] }
        #expect(try await fixture.upload(fixture.first).map(\.operation.id) == [revision])
        try await fixture.fetch([revision], on: fixture.second)
        return revision
    }

    private func checkProfileQueues(_ fixture: Fixture) async throws {
        try await fixture.checkCaughtUp()
        for peer in [fixture.first, fixture.second] {
            #expect(try peer.store.previewPendingProfileSyncOperations(for: fixture.binding).isEmpty)
            #expect(try peer.store.prepareBackupExport().summary.pending == 0)
        }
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
                              reviews expected: [ClientProfileConflictField: Set<Alternative>] = [:]) throws {
        let store = peer.store
        let profile = try store.clientProfileForDisplay(id: fixture.clientID)
        let hasReview = !expected.isEmpty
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
        #expect(snapshot.wholeProfileAlternatives.isEmpty)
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
