import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
import Testing

@Suite struct PracticeRecurringPlanRootReceivePreviewTests {
    @Test func theScopedReceiverResumesAnOldHoldAndKeepsTheUnrelatedLocalBooking() throws {
        let fixture = try Fixture()
        let binding = fixture.binding
        let writer = try fixture.peer()
        let occurrence = try Fixture.time("2026-12-03")
        let booked = try writer.bookStandingVisit(slotID: fixture.slot.id, on: occurrence.start)
        let create = try #require(try writer.pendingBookingSyncOperations(for: binding).first)
        let peer = try fixture.peer()
        try peer.applyReceivedPracticeSyncOperations([create], for: binding)
        let local = try peer.book(clientID: fixture.other.id, at: Fixture.time("2026-12-04"))
        let pending = try #require(try peer.pendingBookingSyncOperations(for: binding).first)
        let root = try fixture.scopedRoot(extra: #", "futureOptional":1.0000000000000000001"#)
        let cursor = Data("Older signed reader checkpoint".utf8)
        try peer.saveBookingSyncCheckpoint(cursor, for: binding)

        #expect(throws: PracticeSyncImportError.unsupportedStream(root.operation.recordType)) {
            try peer.applyReceivedPracticeSyncOperations([root], for: binding)
        }
        #expect(try peer.bookingSyncCheckpoint(for: binding) == cursor)
        #expect(try peer.pendingPracticeSyncOperations(for: binding, includesClientProfiles: false).isEmpty)
        #expect(try peer.scheduledDropInPlans(for: fixture.slot.id).isEmpty)

        try peer.applyReceivedPracticeSyncOperations([root], for: binding, includesScopedRecurringPlanRoots: true)
        try peer.applyReceivedPracticeSyncOperations([root], for: binding, includesScopedRecurringPlanRoots: true)
        #expect(try peer.scheduledDropInPlans(for: fixture.slot.id).map(\.id) == [root.operation.id])
        #expect(try peer.db.read { try PracticeBookingSync.variants(for: root.operation.id, in: $0) } == [root])
        #expect(try peer.db.read { try PracticeScopedRecurringPlanRootEvidence.stored(root.operation.id, in: $0) } == root.operation)
        #expect(try peer.pendingPracticeSyncOperations(for: binding, includesClientProfiles: false,
            includesScopedRecurringPlanRoots: true) == [pending])
        #expect(try Set(peer.appointments().map(\.id)) == [booked.id, local.id])
        #expect(try peer.ledgerHistory().isEmpty)
    }

    @Test(arguments: [false, true])
    func competingScopedGuestsHoldTheRosterForNewAttendance(arrivesAfterProjection: Bool) throws {
        let fixture = try Fixture()
        let binding = fixture.binding
        let writer = try fixture.peer()
        let time = try Fixture.time("2026-12-03")
        let booked = try writer.bookStandingVisit(slotID: fixture.slot.id, on: time.start)
        let create = try #require(try writer.pendingBookingSyncOperations(for: binding).first)
        let original = try fixture.scopedRoot()
        let rival = try fixture.scopedRoot(operationID: UUID())
        let peer = try fixture.peer()
        try peer.applyReceivedPracticeSyncOperations([create], for: binding)
        if arrivesAfterProjection {
            try peer.applyReceivedPracticeSyncOperations([original], for: binding, includesScopedRecurringPlanRoots: true)
        }
        try peer.applyReceivedPracticeSyncOperations([rival, original], for: binding, includesScopedRecurringPlanRoots: true)

        #expect(try peer.scheduledDropInPlans(for: fixture.slot.id).map(\.id) == (arrivesAfterProjection ? [original.operation.id] : []))
        #expect(try peer.appointments() == [booked])
        #expect(try peer.ledgerHistory().isEmpty)
        let booking = try #require(try peer.bookingStates().first)
        #expect(throws: AttendanceError.attendeesNeedReview) {
            try peer.db.read { try peer.requireCertainRecurringAttendees(for: booking, in: $0) }
        }
        #expect(throws: RecurringAttendeeReplayError.portableEvidenceRequired) { try peer.captureInitialSyncSource() }
    }

    @Test func exactCandidateProofLeavesTheUnknownStreamHoldAndCheckpointInPlace() throws {
        let fixture = try Fixture()
        let peer = try fixture.peer()
        let entry = try fixture.scopedRoot(extra: #", "futureOptional":1.0000000000000000001"#)
        let cursor = Data("Accepted cursor".utf8)
        try peer.saveBookingSyncCheckpoint(cursor, for: fixture.binding)
        #expect(try peer.previewReceivedRecurringPlanRoot(entry, for: fixture.binding) == .ready(entry))
        #expect(try peer.db.read { try PracticeBookingSync.variants(for: entry.operation.id, in: $0).isEmpty })

        #expect(throws: PracticeSyncImportError.unsupportedStream(entry.operation.recordType)) {
            try peer.applyReceivedPracticeSyncOperations([entry], for: fixture.binding)
        }
        #expect(try peer.previewReceivedRecurringPlanRoot(entry, for: fixture.binding) == .ready(entry))
        #expect(try peer.db.read { try PracticeBookingSyncEngineState.readReplayBlock(for: fixture.binding, in: $0) } == [entry])
        #expect(try peer.bookingSyncCheckpoint(for: fixture.binding) == cursor)
        #expect(throws: PracticeSyncImportError.unsupportedStream(entry.operation.recordType)) {
            try peer.saveBookingSyncCheckpoint(Data("Unaccepted cursor".utf8), for: fixture.binding)
        }
        #expect(try peer.scheduledDropInPlans(for: fixture.slot.id).isEmpty)
    }

    @Test func absentIndexWaitsThenTheExactProofAllowsUnrelatedSettledWork() throws {
        let fixture = try Fixture()
        let peer = try fixture.peer()
        let scoped = try fixture.scopedRoot()
        try peer.db.write { try $0.execute(sql: "UPDATE practice_sync_state SET recurring_baseline_membership = NULL") }
        #expect(try peer.previewReceivedRecurringPlanRoot(scoped, for: fixture.binding) == .waitingForVerifiedScope)

        let writer = try fixture.peer()
        let other = try writer.book(clientID: fixture.other.id, at: Fixture.time("2026-12-04"))
        let unrelated = try #require(try writer.pendingBookingSyncOperations(for: fixture.binding).first)
        try peer.applyReceivedPracticeSyncOperations([unrelated], for: fixture.binding)
        #expect(try peer.appointments().map(\.id) == [other.id])
        try peer.db.write { try PracticeRecurringBaselineMembership.record(fixture.baseline, for: fixture.binding, in: $0) }
        #expect(try peer.previewReceivedRecurringPlanRoot(scoped, for: fixture.binding) == .ready(scoped))
        #expect(try peer.scheduledDropInPlans(for: fixture.slot.id).isEmpty)
    }

    enum Drift: CaseIterable, Sendable { case ended, rawStanding, ownerRevision, stagedOwnerRevision, opaqueOriginalBaseline }

    @Test(arguments: Drift.allCases)
    func exactStandingAndOwnerContextMustStillMatch(drift: Drift) throws {
        let fixture = try Fixture(opaque: drift == .opaqueOriginalBaseline)
        let peer = try fixture.peer()
        let entry = try fixture.scopedRoot()
        switch drift {
        case .ended:
            let date = try Fixture.time("2026-12-03").start
            let end = try peer.previewStandingSeriesEnd(slotID: fixture.slot.id, from: date)
            _ = try peer.saveStandingDeletion(end, id: UUID())
        case .rawStanding:
            try peer.db.write {
                try $0.execute(sql: "UPDATE standing_slot SET duration = 90 WHERE id = ?", arguments: [fixture.slot.id])
            }
        case .ownerRevision:
            let owner = fixture.owner
            _ = try peer.editClientProfile(clientID: owner.client.id, expectedRevisionID: owner.revisionID,
                                          name: "Updated Example", details: owner.details, fileLocations: [:])
        case .stagedOwnerRevision:
            let owner = fixture.owner
            let details = String(decoding: try JSONEncoder().encode(owner.details), as: UTF8.self)
            let wire = PracticeProfileSyncWire(clientID: owner.client.id, name: "Future Example", predecessor: UUID(),
                                               otherParents: [], detailsJSON: details)
            try peer.applyReceivedPracticeSyncOperations([wire.entry(id: UUID(), binding: fixture.binding)],
                                                         for: fixture.binding)
            #expect(try peer.clientProfile(id: owner.client.id).revisionID == owner.revisionID)
        case .opaqueOriginalBaseline:
            break
        }
        #expect(try peer.previewReceivedRecurringPlanRoot(entry, for: fixture.binding) == .standingOrOwnerChanged)
    }

    enum BookingEvidence: CaseIterable, Sendable { case booked, staged, quarantined }

    @Test(arguments: BookingEvidence.allCases)
    func linkedOccurrencesHoldTheProposalEvenWithoutAMaterializedBooking(evidence: BookingEvidence) throws {
        let fixture = try Fixture()
        let peer = try fixture.peer()
        let entry = try fixture.scopedRoot()
        let occurrence = try #require(fixture.slot.visit(on: Fixture.time("2026-12-03").start))
        let time = try #require(occurrence.time)
        let id = UUID()
        switch evidence {
        case .booked:
            _ = try peer.bookStandingVisit(slotID: fixture.slot.id, on: time.start)
        case .staged:
            let move = BookingOperation(id: id, appointmentID: occurrence.id, clientID: fixture.owner.client.id,
                kind: .move, time: time, predecessors: [UUID()], standingSlotID: fixture.slot.id,
                occurrenceDate: occurrence.civilDate, recordedAt: Fixture.clock())
            try peer.applyReceivedPracticeSyncOperations([PracticeBookingSyncWire.entry(for: move, binding: fixture.binding)],
                                                         for: fixture.binding)
            #expect(try peer.appointments().isEmpty)
            #expect(try peer.db.read { try PracticeBookingSync.stagedOperations(for: fixture.binding, in: $0).count == 1 })
        case .quarantined:
            let first = BookingOperation(id: id, appointmentID: occurrence.id, clientID: fixture.owner.client.id, kind: .create,
                time: time, standingSlotID: fixture.slot.id, occurrenceDate: occurrence.civilDate, recordedAt: Fixture.clock())
            let second = BookingOperation(id: id, appointmentID: occurrence.id, clientID: fixture.owner.client.id, kind: .create,
                time: time, standingSlotID: fixture.slot.id, occurrenceDate: occurrence.civilDate,
                recordedAt: Fixture.clock().addingTimeInterval(1))
            try peer.applyReceivedPracticeSyncOperations([first, second].map {
                try PracticeBookingSyncWire.entry(for: $0, binding: fixture.binding)
            }, for: fixture.binding)
            #expect(try peer.appointments().isEmpty)
            #expect(try peer.db.read { try PracticeBookingSync.heldOperations(in: $0).count == 2 })
        }
        #expect(try peer.previewReceivedRecurringPlanRoot(entry, for: fixture.binding) == .linkedBookingNeedsReview)
    }

    @Test func v1ProjectionAndHeldByteAliasesCannotBeTreatedAsNewV2Roots() throws {
        let fixture = try Fixture()
        let v1Peer = try fixture.peer()
        let operation = try PracticeRecurringAttendeeWire.plan(fixture.plan).operation(id: fixture.rootID)
        let v1 = PracticeSyncStoredOperation(operation: operation,
            address: fixture.binding.address(for: operation.id), isBaseline: false)
        #expect(throws: PracticeSyncImportError.unsupportedStream(operation.recordType)) {
            try v1Peer.previewReceivedRecurringPlanRoot(v1, for: fixture.binding)
        }
        try v1Peer.applyReceivedPracticeSyncOperations([v1], for: fixture.binding)
        #expect(try v1Peer.scheduledDropInPlans(for: fixture.slot.id).map(\.id) == [fixture.rootID])
        let scoped = try fixture.scopedRoot()
        #expect(throws: PracticeSyncError.operationIdentityCollision) {
            try v1Peer.previewReceivedRecurringPlanRoot(scoped, for: fixture.binding)
        }

        let peer = try fixture.peer()
        let alias = try fixture.scopedRoot(extra: #", "futureOptional":1.0000000000000000001"#)
        #expect(throws: PracticeSyncImportError.unsupportedStream(alias.operation.recordType)) {
            try peer.applyReceivedPracticeSyncOperations([alias], for: fixture.binding)
        }
        #expect(throws: PracticeSyncError.operationIdentityCollision) {
            try peer.previewReceivedRecurringPlanRoot(scoped, for: fixture.binding)
        }
        #expect(try peer.db.read { try PracticeBookingSyncEngineState.readReplayBlock(for: fixture.binding, in: $0) } == [alias])
    }

    @Test func malformedOrWrongBoundClaimsNeverProvideScope() throws {
        let fixture = try Fixture()
        let peer = try fixture.peer()
        for malformed in [
            try fixture.scopedRoot(digest: fixture.scopeDigest.uppercased()),
            try fixture.scopedRoot(digest: String(repeating: "0", count: 64)),
            try fixture.scopedRoot(ownerRootID: UUID()),
            try fixture.scopedRoot(namedGuest: fixture.other.id),
        ] {
            #expect(throws: PracticeSyncImportError.unsupportedPayload) {
                try peer.previewReceivedRecurringPlanRoot(malformed, for: fixture.binding)
            }
        }
        let otherBinding = PracticeSyncBinding(account: fixture.binding.account, practiceID: fixture.binding.practiceID,
            generation: .init(number: 2, zone: .init(ownerName: fixture.binding.account.userRecordName), baseline: fixture.baseline))
        let different = try fixture.scopedRoot(under: otherBinding)
        #expect(throws: PracticeSyncError.headChanged) {
            try peer.previewReceivedRecurringPlanRoot(different, for: fixture.binding)
        }
        let scoped = try fixture.scopedRoot()
        let unknown = PracticeSyncOperation(id: UUID(), recordType: "future-standing-v100", payloadJSON: "{}")
        let held = PracticeSyncStoredOperation(operation: unknown,
            address: fixture.binding.address(for: unknown.id), isBaseline: false)
        #expect(throws: PracticeSyncImportError.unsupportedStream(unknown.recordType)) {
            try peer.applyReceivedPracticeSyncOperations([held], for: fixture.binding)
        }
        #expect(try peer.previewReceivedRecurringPlanRoot(scoped, for: fixture.binding) == .waitingForReplay)
        #expect(try peer.scheduledDropInPlans(for: fixture.slot.id).isEmpty)
    }

    struct Fixture {
        let owner: ClientProfile
        let other: Client
        let slot: StandingSlot
        let baseline: PracticeSyncBaseline
        let binding: PracticeSyncBinding
        let scopeDigest: String
        let rootID = UUID()

        init(opaque: Bool = false) throws {
            let seed = try PracticeStore(inMemoryWith: .gmt, now: Self.clock)
            owner = try seed.addClientProfile(name: "Taylor Example")
            other = try seed.addClient(name: "Robin Example")
            let original = try seed.addStandingSlot(clientID: owner.client.id, startingAt: Self.time("2026-11-26"))
            slot = original
            let source = try seed.captureInitialSyncSource()
            baseline = try PracticeSyncBaseline(operations: source.baseline.operations.map { operation in
                guard opaque, operation.id == original.id else { return operation }
                let exact = String(operation.payloadJSON.dropLast()) + #", "futureOptional":1.0000000000000000001}"#
                return .init(id: operation.id, recordType: operation.recordType, payloadJSON: exact)
            })
            let ids = [slot.id, owner.revisionID]
            scopeDigest = try PracticeSyncBaseline(operations: baseline.operations.filter { ids.contains($0.id) }).digest
            let account = PracticeSyncAccount(containerIdentifier: "iCloud.dev.slotit.Fake", environment: .development,
                                              userRecordName: "FakeScopeReceiver")
            binding = PracticeSyncBinding(account: account, practiceID: source.practiceID,
                generation: .init(number: 1, zone: .init(ownerName: account.userRecordName), baseline: baseline))
        }

        static func clock() -> Date { Date(timeIntervalSince1970: 1_796_126_400) }

        static func time(_ day: String) throws -> AppointmentTime {
            try AppointmentTime(civilDate: day, minuteOfDay: 540, zone: .gmt, duration: 60)
        }

        var plan: PracticeRecurringAttendeeWire.Plan { makePlan(guest: nil) }

        func peer(at url: URL? = nil) throws -> PracticeStore {
            let peer = try url.map { try PracticeStore(url: $0, initialTimeZone: .gmt, now: Self.clock) }
                ?? PracticeStore(inMemoryWith: .gmt, now: Self.clock)
            let contents = PracticeSyncZoneContents(manifest: .init(binding: binding), operations: baseline.operations.map {
                PracticeSyncStoredOperation(operation: $0, address: binding.address(for: $0.id), isBaseline: true)
            })
            try peer.importInitialSyncBaseline(contents, for: binding)
            return peer
        }

        func scopedRoot(digest: String? = nil, ownerRootID: UUID? = nil, namedGuest: UUID? = nil,
                        extra: String = "", under binding: PracticeSyncBinding? = nil,
                        operationID: UUID? = nil) throws -> PracticeSyncStoredOperation {
            struct Body: Encodable {
                let plan: PracticeRecurringAttendeeWire.Plan
                let ownerRootID: UUID
                let scopeDigest: String
            }
            let body = Body(plan: makePlan(guest: namedGuest), ownerRootID: ownerRootID ?? owner.revisionID,
                            scopeDigest: digest ?? scopeDigest)
            let json = String(decoding: try JSONEncoder().encode(body), as: UTF8.self)
            let operation = PracticeSyncOperation(id: operationID ?? rootID, recordType: PracticeRecurringScopedPlanRootWire.recordType,
                                                  payloadJSON: String(json.dropLast()) + extra + "}")
            return .init(operation: operation, address: (binding ?? self.binding).address(for: operation.id), isBaseline: false)
        }

        private func makePlan(guest: UUID?) -> PracticeRecurringAttendeeWire.Plan {
            .init(seriesID: slot.id, groupID: nil, soloHostID: owner.client.id, clientID: guest,
                  startDate: "2026-12-03", visitCount: 2, endDate: nil, usesOwnSessions: false)
        }
    }
}
