import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
import Testing

@Suite struct PracticeProfileSyncTests {
    @Test func unfinishedAncestryAndDuplicateDeliveryPreserveExactOptionalValues() throws {
        let pair = try Fixture()
        let reference = ClientReference(label: "Fake desktop document", target: .desktopFile)
        let first = try pair.first.addClientProfile(name: "Robin Example", details: ClientDetails(email: "robin@example.invalid",
                                                                                                   references: [reference]))
        var edited = first.details
        edited.phone = "555-0102"
        let second = try pair.first.updateClientProfile(clientID: first.client.id, expectedRevisionID: first.revisionID,
                                                        name: "Robin Example", details: edited)
        let prepared = try pair.first.previewPendingProfileSyncOperations(for: pair.binding)
        let root = try #require(prepared.first { $0.operation.id == first.revisionID })
        let newer = try #require(prepared.first { $0.operation.id == second.revisionID })
        let parsed = try PracticeProfileSyncWire.projectedRevision(newer, zone: .gmt)
        let precise = "12345678901234567890.123456789012345678901"
        let rawDetails = String(parsed.wire.detailsJSON.dropLast()) + ",\"newOptional\":{\"amount\":\(precise)}}"
        let extended = PracticeProfileSyncWire(clientID: parsed.wire.clientID, name: parsed.wire.name,
                                               predecessor: parsed.wire.predecessor, otherParents: parsed.wire.otherParents,
                                               detailsJSON: rawDetails)
        let extendedEntry = try extended.entry(id: newer.operation.id, binding: pair.binding)
        let extendedEnvelope = PracticeSyncOperation(id: extendedEntry.operation.id, recordType: extendedEntry.operation.recordType,
            payloadJSON: String(extendedEntry.operation.payloadJSON.dropLast()) + ",\"outerOptional\":\(precise)}")
        let received = PracticeSyncStoredOperation(operation: extendedEnvelope, address: extendedEntry.address, isBaseline: false)

        try pair.second.applyReceivedProfileSyncOperations([received, received], for: pair.binding)
        #expect(try pair.second.clients().map(\.id) == [pair.original.client.id])
        #expect(try pair.variants(for: newer.operation.id, in: pair.second) == [received])
        try pair.second.applyReceivedProfileSyncOperations([root, received], for: pair.binding)
        let updated = try pair.second.clientProfile(id: first.client.id)
        #expect(updated.revisionID == second.revisionID)
        #expect(updated.details.phone == "555-0102")
        #expect(updated.details.references == [reference])
        #expect(try pair.second.clientFileLocation(clientID: first.client.id, referenceID: reference.id) == nil)
        #expect(try pair.second.previewPendingProfileSyncOperations(for: pair.binding).isEmpty)
        #expect(try pair.variants(for: newer.operation.id, in: pair.second) == [received])

        var local = updated.details
        local.email = nil
        let successor = try pair.second.updateClientProfile(clientID: updated.client.id, expectedRevisionID: updated.revisionID,
                                                            name: updated.client.name, details: local)
        let outbound = try #require(pair.second.previewPendingProfileSyncOperations(for: pair.binding).first)
        let successorValues = try PracticeProfileSyncWire.projectedRevision(outbound, zone: .gmt)
        #expect(successorValues.id == successor.revisionID && successorValues.details.email == nil)
        #expect(successorValues.wire.detailsJSON.contains(precise))

        let backup = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: backup) }
        _ = try pair.second.exportBackup(to: backup)
        let restored = try PracticeStore(inMemoryWith: .gmt, now: Date.init)
        try restored.restoreBackup(restored.previewRestore(from: backup))
        let restoredWire = try restored.db.read { try PracticeProfileSyncWire.storedRevision(successor.revisionID, in: $0) }
        #expect(restoredWire?.detailsJSON.contains(precise) == true)
    }

    @Test func branchResolutionConvergesAndLeavesAnUnobservedHead() throws {
        let pair = try Fixture()
        let first = try pair.rename(to: "Taylor First", in: pair.first)
        let second = try pair.rename(to: "Taylor Second", in: pair.second)
        let laterPeer = try pair.newPeer()
        let later = try pair.rename(to: "Taylor Third", in: laterPeer)
        try pair.first.applyReceivedProfileSyncOperations([second], for: pair.binding)
        try pair.second.applyReceivedProfileSyncOperations([first], for: pair.binding)
        let client = pair.original.client.id
        let heads: Set = [first.operation.id, second.operation.id]
        #expect(try Set(pair.first.clientProfileHeads(for: client).map(\.revisionID)) == heads)
        #expect(try Set(pair.second.clientProfileHeads(for: client).map(\.revisionID)) == heads)
        #expect(throws: PracticeRevisionConflict.client(client)) { try pair.first.clientProfile(id: client) }
        let nameReview = try #require(pair.first.clientProfileFieldReviews(for: client).first)
        #expect(nameReview.field == .name)
        #expect(nameReview.observedHeads == heads)
        #expect(throws: PracticeRevisionConflict.headsChanged) {
            try pair.first.resolveClientProfile(client, choosing: first.operation.id, observedHeads: heads)
        }

        let resolutionID = UUID()
        try pair.first.db.write { db in
            try db.execute(sql: """
                CREATE TRIGGER interrupt_profile_choice BEFORE INSERT ON practice_data_outbox
                BEGIN SELECT RAISE(ABORT, 'interrupted'); END;
                """)
        }
        #expect(throws: DatabaseError.self) {
            try pair.first.resolveClientProfileField(client, choosing: first.operation.id, in: nameReview, id: resolutionID)
        }
        #expect(try pair.first.clientProfileFieldReviews(for: client) == [nameReview])
        #expect(try pair.first.pendingProfileSyncOperations(for: pair.binding) == [first])
        try pair.first.db.write { try $0.execute(sql: "DROP TRIGGER interrupt_profile_choice") }
        try pair.first.resolveClientProfileField(client, choosing: first.operation.id, in: nameReview, id: resolutionID)
        let resolved = try #require(pair.first.pendingProfileSyncOperations(for: pair.binding).first { $0.operation.id == resolutionID })
        try pair.first.resolveClientProfileField(client, choosing: first.operation.id, in: nameReview, id: resolutionID)
        #expect(try pair.first.pendingProfileSyncOperations(for: pair.binding) == [first, resolved])
        try pair.second.applyReceivedProfileSyncOperations([resolved, second, first], for: pair.binding)
        #expect(try pair.second.clientProfile(id: client).client.name == "Taylor First")
        #expect(try pair.second.clientProfileHeads(for: client).map(\.revisionID) == [resolutionID])

        try pair.first.applyReceivedProfileSyncOperations([later, resolved], for: pair.binding)
        try laterPeer.applyReceivedProfileSyncOperations([resolved, second, first], for: pair.binding)
        let remaining: Set = [resolutionID, later.operation.id]
        #expect(try Set(pair.first.clientProfileHeads(for: client).map(\.revisionID)) == remaining)
        #expect(try Set(laterPeer.clientProfileHeads(for: client).map(\.revisionID)) == remaining)
    }

    @Test func undoAfterAMergedProfileEditKeepsBothEarlierEdits() throws {
        let pair = try Fixture()
        let client = pair.original.client.id
        let name = try pair.rename(to: "Taylor Renamed", in: pair.first)
        var phoneDetails = pair.original.details
        phoneDetails.phone = "604-555-0101"
        let phone = try pair.second.updateClientProfile(clientID: client, expectedRevisionID: pair.original.revisionID,
                                                       name: pair.original.client.name, details: phoneDetails)
        try pair.first.applyReceivedProfileSyncOperations(pair.second.pendingProfileSyncOperations(for: pair.binding),
                                                         for: pair.binding)
        let merged = try pair.first.clientProfile(id: client)
        var details = merged.details
        details.email = "taylor@example.invalid"
        let edit = try pair.first.editClientProfile(clientID: client, expectedRevisionID: merged.revisionID,
                                                    name: merged.client.name, details: details, fileLocations: [:])
        let undone = try pair.first.restoreClientProfileEdit(edit.before, ifCurrent: edit.after)
        #expect(undone.profile.client.name == "Taylor Renamed")
        #expect(undone.profile.details.phone == "604-555-0101")
        #expect(undone.profile.details.email == nil)
        let redone = try pair.first.restoreClientProfileEdit(edit.after, ifCurrent: undone)
        #expect(redone.profile.client == undone.profile.client)
        #expect(redone.profile.details == details)
        let saved = try pair.first.db.read { try PracticeProfileSyncWire.storedRevision(edit.after.profile.revisionID, in: $0) }
        #expect(Set(try #require(saved).parents) == [name.operation.id, phone.revisionID])
    }

    @Test func divergentSameIDIsQuarantinedWithoutProjectingEitherCandidate() throws {
        let pair = try Fixture()
        let candidate = try pair.rename(to: "Taylor First", in: pair.first)
        let payload = try PracticeProfileSyncWire.projectedRevision(candidate, zone: .gmt).wire
        let other = PracticeProfileSyncWire(clientID: payload.clientID, name: "Taylor Second", predecessor: payload.predecessor,
                                            otherParents: payload.otherParents, detailsJSON: payload.detailsJSON)
        let divergent = try other.entry(id: candidate.operation.id, binding: pair.binding)
        try pair.second.applyReceivedProfileSyncOperations([candidate, divergent], for: pair.binding)
        try pair.second.applyReceivedProfileSyncOperations([candidate], for: pair.binding)
        #expect(try pair.second.clientProfileHeads(for: pair.original.client.id).map(\.revisionID) == [pair.original.revisionID])
        #expect(try pair.second.profileSyncCollisionClientIDs(for: pair.binding) == [pair.original.client.id])
        let variants = try pair.variants(for: candidate.operation.id, in: pair.second)
        #expect(variants.count == 2 && variants.contains(candidate) && variants.contains(divergent))
    }

    @Test func unsafeCrossStreamDependenciesAndMalformedBranchesLeaveThePriorProfile() throws {
        let pair = try Fixture()
        let originalID = pair.original.client.id
        let missingPlan = UUID()
        var details = pair.original.details
        details.soloPricingPlanID = missingPlan
        let invalidPrice = try pair.child(for: originalID, parent: pair.original.revisionID, details: details)
        #expect(throws: PracticeProfileSyncError.missingPricingPlan(missingPlan)) {
            try pair.second.applyReceivedProfileSyncOperations([invalidPrice], for: pair.binding)
        }
        let invalidParent = try pair.child(for: UUID(), parent: pair.original.revisionID, details: pair.original.details)
        #expect(throws: PracticeProfileSyncError.invalidAncestry(invalidParent.operation.id)) {
            try pair.second.applyReceivedProfileSyncOperations([invalidParent], for: pair.binding)
        }
        let unexpectedRoot = try pair.child(for: originalID, parent: nil, details: pair.original.details)
        #expect(throws: PracticeProfileSyncError.duplicateClientRoot(originalID)) {
            try pair.second.applyReceivedProfileSyncOperations([unexpectedRoot], for: pair.binding)
        }
        let plan = SessionPricing.Plan(name: "Fake pricing", prices: [.init(duration: 60, people: 1, cents: 5_000)])
        try pair.second.saveSessionPricing(SessionPricing(durations: [60], maximumPeople: 2, plans: [plan]), expectedRevisionID: nil)
        let additional = try pair.second.addClient(name: "Avery Example")
        _ = try pair.second.createClientGroup(memberIDs: [originalID, additional.id], defaults: .init(planID: plan.id, duration: 60))
        let before = try pair.second.clientProfile(id: originalID)
        var archive = before.details
        archive.archive(from: "2026-12-03")
        let invalidOwner = try pair.child(for: originalID, parent: before.revisionID, details: archive)
        #expect(throws: PracticeProfileSyncError.inactiveGroupOwner(originalID)) {
            try pair.second.applyReceivedProfileSyncOperations([invalidOwner], for: pair.binding)
        }
        #expect(try pair.second.clientProfile(id: originalID) == before)
        #expect(try pair.variants(for: invalidOwner.operation.id, in: pair.second).isEmpty)
    }

    @Test func ordinaryBookingSurvivesAProfileWaitingForAnExactPricingPlan() throws {
        let originalPlan = SessionPricing.Plan(name: "Original fake pricing", prices: [.init(duration: 60, people: 1, cents: 5_000)])
        let newPlan = SessionPricing.Plan(name: "New fake pricing", prices: [.init(duration: 60, people: 1, cents: 7_000)])
        let pair = try Fixture(initialPricing: SessionPricing(durations: [60], plans: [originalPlan]))
        let binding = pair.binding
        let client = pair.original.client.id
        var assigned = pair.original.details
        assigned.soloPricingPlanID = newPlan.id
        let blocked = try pair.child(for: client, parent: pair.original.revisionID, details: assigned)
        var descendantDetails = pair.original.details
        descendantDetails.phone = "555-0123"
        let descendant = try pair.child(for: client, parent: blocked.operation.id, details: descendantDetails)
        let invalidParent = try pair.child(for: UUID(), parent: blocked.operation.id, details: assigned)
        let time = try AppointmentTime(civilDate: "2026-12-03", minuteOfDay: 540, zone: .gmt, duration: 60)
        let visit = try pair.first.book(clientID: client, at: time)
        let booking = try #require(pair.first.pendingBookingSyncOperations(for: binding).first)

        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: "Fake profile dependencies.sqlite")
        let receiver = try PracticeStore(url: file, initialTimeZone: .gmt, now: Fixture.today)
        try receiver.importInitialSyncBaseline(pair.baseline, for: binding)
        #expect(throws: PracticeProfileSyncError.invalidAncestry(invalidParent.operation.id)) {
            try receiver.applyReceivedPracticeSyncOperations([descendant, booking, invalidParent, blocked], for: binding)
        }
        #expect(try receiver.appointments().isEmpty)
        #expect(try pair.variants(for: blocked.operation.id, in: receiver).isEmpty)
        try receiver.applyReceivedPracticeSyncOperations([descendant, booking, blocked, blocked], for: binding)
        #expect(try receiver.appointments().map(\.id) == [visit.id])
        #expect(try receiver.clientProfile(id: client) == pair.original)
        #expect(try receiver.pendingProfilePricingDependencyCount(for: binding) == 1)
        #expect(throws: PracticeBackupError.self) { try receiver.prepareBackupExport() }

        let cold = try PracticeStore(url: file, initialTimeZone: .gmt, now: Fixture.today)
        try cold.applyReceivedPracticeSyncOperations([booking, blocked, descendant], for: binding)
        #expect(try cold.appointments().map(\.id) == [visit.id])
        #expect(try cold.clientProfile(id: client) == pair.original)
        for receipt in [blocked, descendant] {
            #expect(try pair.variants(for: receipt.operation.id, in: cold) == [receipt])
        }
        let current = try cold.sessionPricing()
        try cold.saveSessionPricing(SessionPricing(durations: [60], plans: [originalPlan, newPlan],
                                                   defaultPlanID: originalPlan.id), expectedRevisionID: current.revisionID)
        #expect(try cold.pendingProfilePricingDependencyCount(for: binding) == 0)
        #expect(throws: PracticeBackupError.self) { try cold.prepareBackupExport() }
        try cold.applyReceivedPracticeSyncOperations([], for: binding)
        #expect(try cold.clientProfile(id: client).revisionID == descendant.operation.id)
        #expect(try cold.clientProfile(id: client).details.phone == "555-0123")
        #expect(try cold.db.read { try PracticeStore.hasStagedProfileReceipts(in: $0) } == false)
        #expect(try cold.appointments().map(\.id) == [visit.id])
        _ = try cold.prepareBackupExport()
    }

    @Test func aLateParentThatCreatesACycleCannotReplaceThePreviouslyStagedRecord() throws {
        let pair = try Fixture()
        let firstID = UUID(), secondID = UUID()
        let client = pair.original.client.id
        let details = pair.original.details
        let first = try pair.child(id: firstID, for: client, parent: secondID, details: details)
        let second = try pair.child(id: secondID, for: client, parent: firstID, details: details)
        try pair.second.applyReceivedProfileSyncOperations([first], for: pair.binding)
        #expect(throws: PracticeProfileSyncError.self) {
            try pair.second.applyReceivedProfileSyncOperations([second], for: pair.binding)
        }
        #expect(try pair.variants(for: firstID, in: pair.second) == [first])
        #expect(try pair.variants(for: secondID, in: pair.second).isEmpty)
        #expect(try pair.second.clientProfile(id: client).revisionID == pair.original.revisionID)
    }

    private struct Fixture {
        let original: ClientProfile
        let binding: PracticeSyncBinding
        let baseline: PracticeSyncZoneContents
        let first: PracticeStore
        let second: PracticeStore

        init(initialPricing: SessionPricing? = nil) throws {
            let source = try PracticeStore(inMemoryWith: .gmt, now: Self.today)
            if let initialPricing { try source.saveSessionPricing(initialPricing, expectedRevisionID: nil) }
            original = try source.addClientProfile(name: "Taylor Example")
            let records = try source.captureInitialSyncSource()
            let account = PracticeSyncAccount(containerIdentifier: "iCloud.dev.slotit.Test", environment: .development,
                                              userRecordName: "FakeAppleID")
            let generation = PracticeSyncGeneration(number: 1, zone: PracticeSyncZoneID(ownerName: account.userRecordName),
                                                    baseline: records.baseline)
            let binding = PracticeSyncBinding(account: account, practiceID: records.practiceID, generation: generation)
            self.binding = binding
            let baseline = PracticeSyncZoneContents(manifest: PracticeSyncManifest(binding: binding), operations: records.baseline.operations.map {
                PracticeSyncStoredOperation(operation: $0, address: binding.address(for: $0.id), isBaseline: true)
            })
            self.baseline = baseline
            first = try Self.peer(for: binding, contents: baseline)
            second = try Self.peer(for: binding, contents: baseline)
        }

        static func today() -> Date { Date(timeIntervalSince1970: 1_796_300_000) }

        private static func peer(for binding: PracticeSyncBinding, contents: PracticeSyncZoneContents) throws -> PracticeStore {
            let store = try PracticeStore(inMemoryWith: .gmt, now: today)
            try store.importInitialSyncBaseline(contents, for: binding)
            return store
        }

        func newPeer() throws -> PracticeStore { try Self.peer(for: binding, contents: baseline) }

        func rename(to name: String, in store: PracticeStore) throws -> PracticeSyncStoredOperation {
            let current = try store.clientProfile(id: original.client.id)
            let updated = try store.updateClientProfile(clientID: current.client.id, expectedRevisionID: current.revisionID,
                                                         name: name, details: current.details)
            return try #require(store.previewPendingProfileSyncOperations(for: binding).first { $0.operation.id == updated.revisionID })
        }

        func variants(for id: UUID, in store: PracticeStore) throws -> [PracticeSyncStoredOperation] {
            try store.db.read { try PracticeBookingSync.variants(for: id, in: $0) }
        }

        func child(id: UUID = UUID(), for client: UUID, parent: UUID?, details: ClientDetails) throws -> PracticeSyncStoredOperation {
            let raw = String(decoding: try JSONEncoder().encode(details), as: UTF8.self)
            return try PracticeProfileSyncWire(clientID: client, name: "Taylor Example", predecessor: parent, otherParents: [],
                                               detailsJSON: raw).entry(id: id, binding: binding)
        }
    }
}
