import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
import Testing

@Suite struct PracticeSyncGroupBaselineTests {
    @Test func transfersAndHandoverKeepTheirOriginalIdentityAndHistoricalRoster() throws {
        let fixture = try Fixture()
        let source = fixture.store
        let alex = try source.addClient(name: "Alex Example")
        let blair = try source.addClient(name: "Blair Example")
        let cam = try source.addClient(name: "Cam Example")
        let firstDay = try Fixture.time("2026-12-02")
        let secondDay = try Fixture.time("2026-12-09")
        let slot = try source.addStandingSlot(clientID: alex.id, startingAt: firstDay)
        let soloVisit = try source.bookStandingVisit(slotID: slot.id, on: firstDay.start)
        let handover = try #require(try source.groupScheduleHandover(for: alex.id))
        let original = try source.createClientGroup(memberIDs: [alex.id, blair.id], defaults: fixture.defaults, handingOver: handover)
        let selected = try source.projectedStandingVisits(on: secondDay.start)
        let groupVisit = try #require(try source.bookStandingVisits(selected).first)
        let transferred = try source.transferGroupOwnership(groupID: original.id, expectedRevisionID: original.revisionID, to: blair.id)
        let current = try source.updateGroupDefaults(groupID: transferred.id, expectedRevisionID: transferred.revisionID,
            defaults: GroupDefaults(duration: 60, name: "Later partnership"), adding: [cam.id], removing: alex.id)
        let directSlot = try source.addGroupStandingSlot(groupID: current.id, expectedRevisionID: current.revisionID,
                                                         startingAt: Fixture.time("2026-12-11"))

        let futureValue = "1.234567890123456789"
        try source.db.write { db in
            let raw = try #require(try String.fetchOne(db, sql: "SELECT CAST(defaults AS TEXT) FROM client_group_revision WHERE id = ?",
                                                       arguments: [original.revisionID]))
            let extended = String(raw.dropLast()) + #", "futureNumber":"# + futureValue + "}"
            try db.execute(sql: "UPDATE client_group_revision SET defaults = ? WHERE id = ?",
                           arguments: [Data(extended.utf8), original.revisionID])
        }

        let snapshot = try source.captureInitialSyncSource()
        let revisions = snapshot.baseline.operations.filter { $0.recordType == "client-group-revision-v1" }
        #expect(Set(revisions.map(\.id)) == [original.revisionID, transferred.revisionID, current.revisionID])
        #expect(!snapshot.baseline.operations.contains { $0.id == original.id })
        let initial = try #require(revisions.first { $0.id == original.revisionID })
        #expect(initial.payloadJSON.contains(futureValue))

        let target = try fixture.importSnapshot(snapshot)
        #expect(try target.captureInitialSyncSource().baseline == snapshot.baseline)
        #expect(try target.clientGroups() == [current])
        #expect(current.members.map(\.id) == [blair.id, cam.id])
        #expect(current.ownerID == blair.id)
        #expect(try target.appointments() == [soloVisit, groupVisit])
        #expect(groupVisit.group == original.roster)
        let receivedHandover = try #require(try target.standingSlots().first { $0.id == slot.id })
        #expect(receivedHandover.group?.id == original.id)
        #expect(receivedHandover.groupStartsOn == handover.effectiveDate)
        #expect(try target.standingSlots().contains(directSlot))
        #expect(try target.db.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM client_group_outbox") } == 0)
    }

    @Test func disbandedGroupsPreserveHistoricalMembersAndAnUnconfirmedLegacyOwner() throws {
        let fixture = try Fixture()
        let alex = try fixture.store.addClient(name: "Alex Example")
        let blair = try fixture.store.addClient(name: "Blair Example")
        let group = try fixture.store.createClientGroup(memberIDs: [alex.id, blair.id], defaults: fixture.defaults)
        let visit = try fixture.store.book(groupID: group.id, expectedRevisionID: group.revisionID, at: Fixture.time("2026-12-01"))
        try fixture.store.disbandGroup(fixture.store.previewGroupDisband(groupID: group.id))
        // The ownership migration retained the earlier revisions with no owner.
        try fixture.store.db.write { try $0.execute(sql: "UPDATE client_group_revision SET owner_id = NULL") }
        let snapshot = try fixture.store.captureInitialSyncSource()
        let target = try fixture.importSnapshot(snapshot)
        let disbanded = try #require(try target.disbandedClientGroups().first)
        #expect(try target.clientGroups().isEmpty)
        #expect(disbanded.id == group.id && disbanded.members == group.members && disbanded.ownerID == nil)
        #expect(try target.appointments() == [visit])
        #expect(try target.captureInitialSyncSource().baseline == snapshot.baseline)
    }

    @Test func aManifestWithAHandoverForTheWrongHostCannotBeAdopted() throws {
        let fixture = try Fixture()
        let alex = try fixture.store.addClient(name: "Alex Example")
        let blair = try fixture.store.addClient(name: "Blair Example")
        let cam = try fixture.store.addClient(name: "Cam Example")
        let originalSlot = try fixture.store.addStandingSlot(clientID: alex.id, startingAt: Fixture.time("2026-12-02"))
        let unrelated = try fixture.store.addStandingSlot(clientID: cam.id, startingAt: Fixture.time("2026-12-05"))
        let handover = try #require(try fixture.store.groupScheduleHandover(for: alex.id))
        let group = try fixture.store.createClientGroup(memberIDs: [alex.id, blair.id], defaults: fixture.defaults, handingOver: handover)
        let snapshot = try fixture.store.captureInitialSyncSource()
        let altered = try PracticeSyncBaseline(operations: snapshot.baseline.operations.map { op in
            guard op.id == group.revisionID else { return op }
            let payload = op.payloadJSON.replacingOccurrences(of: originalSlot.id.uuidString, with: unrelated.id.uuidString,
                                                              options: .caseInsensitive)
            return PracticeSyncOperation(id: op.id, recordType: op.recordType, payloadJSON: payload)
        })
        #expect(altered.digest != snapshot.baseline.digest)
        let forged = PracticeSyncSource(practiceID: snapshot.practiceID, baseline: altered)
        let target = try PracticeStore(inMemoryWith: .gmt, now: Fixture.now)
        let (binding, contents) = fixture.download(forged)
        #expect(throws: PracticeSyncImportError.unsupportedPayload) { try target.importInitialSyncBaseline(contents, for: binding) }
        #expect(try target.clientGroups().isEmpty)
        #expect(try target.standingSlots().isEmpty)
        #expect(try target.syncInitializationStore.initializationState(for: binding.account).acceptedBinding == nil)
    }

    @Test func baselineRefusesStaleMembershipProvenanceEvenWhenTheRosterMatches() throws {
        let fixture = try Fixture()
        let alex = try fixture.store.addClient(name: "Alex Example")
        let blair = try fixture.store.addClient(name: "Blair Example")
        let cam = try fixture.store.addClient(name: "Cam Example")
        let original = try fixture.store.createClientGroup(memberIDs: [alex.id, blair.id, cam.id], defaults: fixture.defaults)
        let withoutCam = try fixture.store.updateGroupDefaults(groupID: original.id, expectedRevisionID: original.revisionID,
                                                               defaults: fixture.defaults, removing: cam.id)
        _ = try fixture.store.updateGroupDefaults(groupID: withoutCam.id, expectedRevisionID: withoutCam.revisionID,
                                                  defaults: fixture.defaults, adding: [cam.id])
        #expect(try fixture.store.captureInitialSyncSource().baseline.operations.count > 0)
        try fixture.store.db.write { db in
            try db.execute(sql: "UPDATE client_group_member SET added_revision_id = ? WHERE client_id = ?",
                           arguments: [original.revisionID, cam.id])
        }
        #expect(throws: PracticeSyncImportError.unsupportedPayload) { try fixture.store.captureInitialSyncSource() }
    }
}

private struct Fixture {
    let store: PracticeStore
    let defaults = GroupDefaults(duration: 60, name: "Example group")

    init() throws {
        store = try PracticeStore(inMemoryWith: .gmt, now: Self.now)
        let plan = SessionPricing.Plan(name: "Fake plan", prices: [
            .init(duration: 60, people: 1, cents: 5_000), .init(duration: 60, people: 2, cents: 7_500),
            .init(duration: 60, people: 3, cents: 10_000),
        ])
        try store.saveSessionPricing(SessionPricing(durations: [60], maximumPeople: 3, plans: [plan]), expectedRevisionID: nil)
    }

    static func now() -> Date { Date(timeIntervalSince1970: 1_796_202_000) }

    static func time(_ date: String) throws -> AppointmentTime {
        try AppointmentTime(civilDate: date, minuteOfDay: 600, zone: .gmt, duration: 60)
    }

    func download(_ source: PracticeSyncSource) -> (PracticeSyncBinding, PracticeSyncZoneContents) {
        let account = PracticeSyncAccount(containerIdentifier: "iCloud.dev.slotit.Test", environment: .development,
                                          userRecordName: "FakeOwner")
        let generation = PracticeSyncGeneration(number: 1, zone: .init(ownerName: account.userRecordName), baseline: source.baseline)
        let binding = PracticeSyncBinding(account: account, practiceID: source.practiceID, generation: generation)
        let contents = PracticeSyncZoneContents(manifest: .init(binding: binding), operations: source.baseline.operations.map {
            PracticeSyncStoredOperation(operation: $0, address: binding.address(for: $0.id), isBaseline: true)
        })
        return (binding, contents)
    }

    func importSnapshot(_ source: PracticeSyncSource) throws -> PracticeStore {
        let target = try PracticeStore(inMemoryWith: .gmt, now: Self.now)
        let (binding, contents) = download(source)
        try target.importInitialSyncBaseline(contents, for: binding)
        return target
    }
}
