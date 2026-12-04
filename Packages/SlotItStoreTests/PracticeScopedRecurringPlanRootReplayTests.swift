import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
import Testing

@Suite struct PracticeScopedRecurringPlanRootReplayTests {
    private typealias Fixture = PracticeRecurringPlanRootReceivePreviewTests.Fixture

    @Test func waitingRootAndVerifiedProofSurviveReopenWithoutLosingBytes() throws {
        let fixture = try Fixture()
        let root = try fixture.scopedRoot(extra: #", "futureOptional":1.0000000000000000001"#)
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "Practice.sqlite")
        let checkpoint = Data("Last verified cursor".utf8)
        do {
            let peer = try fixture.peer(at: url)
            try peer.saveBookingSyncCheckpoint(checkpoint, for: fixture.binding)
            try peer.db.write { try $0.execute(sql: "UPDATE practice_sync_state SET recurring_baseline_membership = NULL") }
            try peer.applyReceivedScopedRecurringPlanRoots([root], for: fixture.binding)
            expectUnexportable(peer, fixture: fixture)
            #expect(try peer.scheduledDropInPlans(for: fixture.slot.id).isEmpty)
        }

        let reopened = try PracticeStore(url: url, initialTimeZone: .gmt, now: Fixture.clock)
        #expect(try reopened.bookingSyncCheckpoint(for: fixture.binding) == checkpoint)
        #expect(try variants(root, in: reopened) == [root])
        expectUnexportable(reopened, fixture: fixture)

        try reopened.db.write { try PracticeRecurringBaselineMembership.record(fixture.baseline, for: fixture.binding, in: $0) }
        try reopened.applyReceivedScopedRecurringPlanRoots([], for: fixture.binding)
        #expect(try represented(root, in: reopened) == root.operation)
        #expect(try reopened.scheduledDropInPlans(for: fixture.slot.id).map(\.id) == [root.operation.id])
        #expect(try reopened.bookingSyncCheckpoint(for: fixture.binding) == checkpoint)
        _ = try reopened.prepareBackupExport()
        _ = try reopened.captureInitialSyncSource()
        try proveCheckpointEvidence(in: reopened, fixture: fixture)
    }

    @Test(arguments: [false, true])
    func sameIDV1AndV2QuarantineBeforeEitherProjection(reverse: Bool) throws {
        let fixture = try Fixture()
        let peer = try fixture.peer()
        let scoped = try fixture.scopedRoot()
        let legacy = try v1(fixture)
        let entries = reverse ? [scoped, legacy] : [legacy, scoped]
        try peer.applyReceivedScopedRecurringPlanRoots(entries, for: fixture.binding)
        #expect(try variants(scoped, in: peer).count == 2)
        #expect(try variants(scoped, in: peer).contains(scoped))
        #expect(try variants(scoped, in: peer).contains(legacy))
        #expect(try peer.db.read { try PracticeBookingSync.isQuarantined(scoped.operation.id, in: $0) })
        #expect(try represented(scoped, in: peer) == nil)
        #expect(try peer.scheduledDropInPlans(for: fixture.slot.id).isEmpty)
        expectUnexportable(peer, fixture: fixture)
    }

    @Test func lateAliasQuarantinesPortableV2WithoutReplacingItsBytes() throws {
        let fixture = try Fixture()
        let source = try fixture.peer()
        let scoped = try fixture.scopedRoot(extra: #", "futureOptional":1.0000000000000000001"#)
        try source.applyReceivedScopedRecurringPlanRoots([scoped], for: fixture.binding)
        let snapshot = try source.captureInitialSyncSource().baseline
        let binding = PracticeSyncBinding(account: fixture.binding.account, practiceID: fixture.binding.practiceID,
            generation: .init(number: 2, zone: .init(ownerName: fixture.binding.account.userRecordName), baseline: snapshot))
        let restored = try PracticeStore(inMemoryWith: .gmt, now: Fixture.clock)
        let contents = PracticeSyncZoneContents(manifest: .init(binding: binding), operations: snapshot.operations.map {
            .init(operation: $0, address: binding.address(for: $0.id), isBaseline: true)
        })
        try restored.importInitialSyncBaseline(contents, for: binding)
        #expect(try variants(scoped, in: restored).isEmpty)
        let legacy = try v1(fixture, for: binding)
        try restored.applyReceivedScopedRecurringPlanRoots([legacy], for: binding)
        #expect(try represented(scoped, in: restored) == scoped.operation)
        #expect(try variants(scoped, in: restored).contains(legacy))
        #expect(try variants(scoped, in: restored).contains {
            $0.operation == scoped.operation && $0.address == binding.address(for: scoped.operation.id)
        })
        #expect(try restored.db.read { try PracticeBookingSync.isQuarantined(scoped.operation.id, in: $0) })
        #expect(throws: RecurringAttendeeReplayError.portableEvidenceRequired) { try restored.prepareBackupExport() }
    }

    @Test func normalizedV1CanReserveAnIDWithoutInventingAnExactEnvelope() throws {
        let fixture = try Fixture()
        let peer = try fixture.peer()
        let scoped = try fixture.scopedRoot()
        try peer.db.write { try fixture.plan.insert(id: scoped.operation.id, in: $0) }
        try peer.applyReceivedScopedRecurringPlanRoots([scoped], for: fixture.binding)
        #expect(try variants(scoped, in: peer) == [scoped])
        #expect(try peer.db.read { try PracticeBookingSync.isQuarantined(scoped.operation.id, in: $0) })
        #expect(try represented(scoped, in: peer) == nil)
        #expect(try peer.scheduledDropInPlans(for: fixture.slot.id).map(\.id) == [scoped.operation.id])
        expectUnexportable(peer, fixture: fixture)
    }

    @Test func locallyEnrolledV1ContributesItsExactBytesWithoutAPreviousReceipt() throws {
        let fixture = try Fixture()
        let peer = try fixture.peer()
        let scoped = try fixture.scopedRoot()
        let plan = try peer.previewScheduledDropIn(slotID: fixture.slot.id, person: .guest, startDate: "2026-12-03",
                                                   ending: .visits(2), id: scoped.operation.id)
        try peer.saveScheduledDropIn(plan)
        let enrolled = try #require(try peer.db.read {
            try PracticeRecurringAttendeeOutbox.enrolled(scoped.operation.id, for: fixture.binding, in: $0)
        })
        #expect(try variants(scoped, in: peer).isEmpty)
        try peer.applyReceivedScopedRecurringPlanRoots([scoped], for: fixture.binding)
        #expect(try variants(scoped, in: peer).contains(enrolled))
        #expect(try variants(scoped, in: peer).contains(scoped))
        #expect(try peer.db.read { try PracticeBookingSync.isQuarantined(scoped.operation.id, in: $0) })
        #expect(try peer.db.read {
            try PracticeRecurringAttendeeOutbox.enrolled(scoped.operation.id, for: fixture.binding, in: $0)
        } == enrolled)
        #expect(try represented(scoped, in: peer) == nil)
        expectUnexportable(peer, fixture: fixture)
    }

    @Test func changedBytesQuarantineButExactDuplicateDoesNotRequireCurrentScopeAgain() throws {
        let fixture = try Fixture()
        let peer = try fixture.peer()
        let root = try fixture.scopedRoot(extra: #", "futureOptional":1.0000000000000000001"#)
        try peer.applyReceivedScopedRecurringPlanRoots([root], for: fixture.binding)
        _ = try peer.editClientProfile(clientID: fixture.owner.client.id, expectedRevisionID: fixture.owner.revisionID,
                                       name: "Updated Example", details: fixture.owner.details, fileLocations: [:])
        try peer.applyReceivedScopedRecurringPlanRoots([root, root], for: fixture.binding)
        #expect(try variants(root, in: peer) == [root])
        #expect(try represented(root, in: peer) == root.operation)
        try proveCheckpointEvidence(in: peer, fixture: fixture)

        let alias = PracticeSyncOperation(id: root.operation.id, recordType: root.operation.recordType,
            payloadJSON: root.operation.payloadJSON.replacingOccurrences(of: "1.0000000000000000001", with: "1.0000000000000000002"))
        let incoming = PracticeSyncStoredOperation(operation: alias, address: root.address, isBaseline: false)
        try peer.applyReceivedScopedRecurringPlanRoots([incoming], for: fixture.binding)
        #expect(try variants(root, in: peer).contains(incoming))
        #expect(try peer.db.read { try PracticeBookingSync.isQuarantined(root.operation.id, in: $0) })
        #expect(try represented(root, in: peer) == root.operation)
        expectUnexportable(peer, fixture: fixture)
    }

    @Test func exactReplayOfTwoOldHeldRootsDoesNotClearTheEngineHold() throws {
        let fixture = try Fixture()
        let peer = try fixture.peer()
        let first = try fixture.scopedRoot()
        let second = try fixture.scopedRoot(operationID: UUID())
        let accepted = Data("Last verified cursor".utf8)
        try peer.saveBookingSyncCheckpoint(accepted, for: fixture.binding)
        #expect(throws: PracticeSyncImportError.unsupportedStream(first.operation.recordType)) {
            try peer.applyReceivedPracticeSyncOperations([first, second], for: fixture.binding)
        }
        expectUnexportable(peer, fixture: fixture)
        #expect(try variants(first, in: peer).isEmpty)
        #expect(try variants(second, in: peer).isEmpty)
        try peer.applyReceivedScopedRecurringPlanRoots([first], for: fixture.binding)
        #expect(try represented(first, in: peer) == nil)
        expectUnexportable(peer, fixture: fixture)
        try peer.applyReceivedScopedRecurringPlanRoots([second, first], for: fixture.binding)
        #expect(try represented(first, in: peer) == first.operation)
        #expect(try represented(second, in: peer) == second.operation)
        #expect(try peer.practiceSyncReplayBlockReason(for: fixture.binding) == .unsupportedStream(first.operation.recordType))
        #expect(try peer.bookingSyncCheckpoint(for: fixture.binding) == accepted)
        #expect(throws: PracticeSyncImportError.unsupportedStream(first.operation.recordType)) {
            try peer.saveBookingSyncCheckpoint(Data("Newer cursor".utf8), for: fixture.binding)
        }
        try proveCheckpointEvidence(in: peer, fixture: fixture)
        _ = try peer.prepareBackupExport()
    }

    @Test func aDifferentOrdinaryHoldAllowsStagingAndKeepsItsOriginalEvidence() throws {
        let fixture = try Fixture()
        let peer = try fixture.peer()
        let root = try fixture.scopedRoot()
        let legacy = try v1(fixture, operationID: UUID())
        let unknown = PracticeSyncOperation(id: UUID(), recordType: "future-recurring-context-v100", payloadJSON: "{}")
        let hold = PracticeSyncStoredOperation(operation: unknown, address: fixture.binding.address(for: unknown.id), isBaseline: false)
        #expect(throws: PracticeSyncImportError.unsupportedStream(unknown.recordType)) {
            try peer.applyReceivedPracticeSyncOperations([hold], for: fixture.binding)
        }
        try peer.applyReceivedScopedRecurringPlanRoots([root, legacy], for: fixture.binding)
        #expect(try variants(root, in: peer) == [root])
        #expect(try variants(legacy, in: peer) == [legacy])
        #expect(try peer.scheduledDropInPlans(for: fixture.slot.id).isEmpty)
        #expect(try peer.db.read { try PracticeBookingSyncEngineState.readReplayBlock(for: fixture.binding, in: $0) } == [hold])
        expectUnexportable(peer, fixture: fixture)
    }

    @Test(arguments: [false, true])
    func aSupportedFirstStopAndItsScopedRootSettleInBothOrders(stopFirst: Bool) throws {
        let fixture = try Fixture()
        let peer = try fixture.peer()
        let root = try fixture.scopedRoot()
        let wire = PracticeRecurringAttendeeWire.Stop(planID: root.operation.id, effectiveDate: "2026-12-10")
        let operation = try PracticeRecurringAttendeeWire.stop(wire).operation(id: wire.id)
        let stop = PracticeSyncStoredOperation(operation: operation, address: fixture.binding.address(for: wire.id), isBaseline: false)
        let entries = stopFirst ? [stop, root] : [root, stop]
        try peer.applyReceivedScopedRecurringPlanRoots([entries[0]], for: fixture.binding)
        if stopFirst {
            #expect(try peer.scheduledDropInPlans(for: fixture.slot.id).isEmpty)
            #expect(throws: RecurringAttendeeReplayError.portableEvidenceRequired) { try peer.captureInitialSyncSource() }
        }
        try peer.applyReceivedScopedRecurringPlanRoots([entries[1]], for: fixture.binding)
        #expect(try represented(root, in: peer) == root.operation)
        #expect(try peer.reviewRecurringAttendeeStops(for: root.operation.id, binding: fixture.binding).visibleStopDate == wire.effectiveDate)
        _ = try peer.captureInitialSyncSource()
    }

    @Test func theReceivedOriginalBookingAndPlanHaveTheSameRosterAfterReopenInEitherOrder() throws {
        let fixture = try Fixture()
        let writer = try fixture.peer()
        let time = try Fixture.time("2026-12-03")
        let visit = try writer.bookStandingVisit(slotID: fixture.slot.id, on: time.start)
        let booking = try #require(try writer.pendingBookingSyncOperations(for: fixture.binding).first)
        let root = try fixture.scopedRoot(extra: #", "futureOptional":1.0000000000000000001"#)
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let afterVisit = time.end.addingTimeInterval(300)

        func receive(bookingFirst: Bool, file: URL) throws -> PracticeStore {
            let peer = try fixture.peer(at: file)
            if bookingFirst {
                try peer.applyReceivedPracticeSyncOperations([booking], for: fixture.binding)
                try peer.applyReceivedScopedRecurringPlanRoots([root], for: fixture.binding)
            } else {
                try peer.applyReceivedScopedRecurringPlanRoots([root], for: fixture.binding)
                try peer.applyReceivedPracticeSyncOperations([booking], for: fixture.binding)
            }
            return try PracticeStore(url: file, initialTimeZone: .gmt, now: { afterVisit })
        }

        let first = try receive(bookingFirst: false, file: folder.appending(path: "Plan first.sqlite"))
        let second = try receive(bookingFirst: true, file: folder.appending(path: "Booking first.sqlite"))
        let expectedBooking = try PracticeBookingSyncWire.booking(booking)
        for store in [first, second] {
            #expect(try store.appointments().map(\.id) == [visit.id])
            #expect(try store.bookingHistory(appointmentID: visit.id) == [expectedBooking])
            #expect(try represented(root, in: store) == root.operation)
        }

        let firstRoster = try first.reviewPlannedAttendees(for: .booking(visit))
        let secondRoster = try second.reviewPlannedAttendees(for: .booking(visit))
        #expect(firstRoster.dropIns.map(\.id) == [root.operation.id])
        #expect(secondRoster.dropIns == firstRoster.dropIns)
        #expect(secondRoster.group.members == firstRoster.group.members)
        #expect(firstRoster.group.members.map(\.id) == [fixture.owner.client.id])

        func attendance(_ store: PracticeStore) throws -> GroupAttendancePreview {
            let session = try store.groupAttendanceSession(for: visit)
            return try store.previewGroupAttendance([fixture.owner.client.id], guestCount: session.scheduledDropIns.count, in: session)
        }
        let firstPreview = try attendance(first)
        let secondPreview = try attendance(second)
        #expect(firstPreview.operation.decision?.guestCount == 1)
        #expect(secondPreview.operation.decision == firstPreview.operation.decision)
        #expect(secondPreview.operation.bookingHeads == firstPreview.operation.bookingHeads)
        #expect(try first.ledgerHistory().isEmpty)
        #expect(try second.ledgerHistory().isEmpty)
        #expect(try second.captureInitialSyncSource().baseline == first.captureInitialSyncSource().baseline)
    }

    @Test(arguments: [true, false])
    func aReceivedBookingWithSavedOrStagedAttendanceStillHoldsThePlan(saved: Bool) throws {
        let fixture = try Fixture()
        let writer = try fixture.peer()
        let time = try Fixture.time("2026-12-03")
        let visit = try writer.bookStandingVisit(slotID: fixture.slot.id, on: time.start)
        let booking = try #require(try writer.pendingBookingSyncOperations(for: fixture.binding).first)
        let root = try fixture.scopedRoot()
        let afterVisit = time.end.addingTimeInterval(300)
        func nextPeer() throws -> PracticeStore {
            let peer = try PracticeStore(inMemoryWith: .gmt, now: { afterVisit })
            try peer.importInitialSyncDownload(.init(binding: fixture.binding, baseline: fixture.baseline, laterOperations: []))
            try peer.applyReceivedPracticeSyncOperations([booking], for: fixture.binding)
            return peer
        }
        let peer = try nextPeer()
        let author = saved ? peer : try nextPeer()
        let id = UUID()
        try author.recordAttendance(.init(.noShow), appointmentID: visit.id, id: id)
        if !saved {
            let raw = try #require(try author.db.read { try PracticeLedgerSyncWire.stored(id, in: $0) })
            let outcome = PracticeLedgerSyncWire.envelope(raw, for: fixture.binding)
            try peer.db.write { try PracticeLedgerSyncReplay.remember([outcome], for: fixture.binding, in: $0) }
        }

        let originalHistory = try peer.ledgerHistory()
        try peer.applyReceivedScopedRecurringPlanRoots([root], for: fixture.binding)
        #expect(try represented(root, in: peer) == nil)
        #expect(try variants(root, in: peer) == [root])
        #expect(try peer.ledgerHistory() == originalHistory)
        #expect(try peer.appointments().map(\.id) == [visit.id])
        expectUnexportable(peer, fixture: fixture)
    }

    @Test(arguments: [true, false])
    func anEarlyPrepaidChoiceHoldsEitherLinkedVisitBeforeAttendanceArrives(kept: Bool) throws {
        let fixture = try Fixture()
        let writer = try fixture.peer()
        let peer = try fixture.peer()
        let time = try Fixture.time("2026-12-03")
        let visit = try writer.bookStandingVisit(slotID: fixture.slot.id, on: time.start)
        let booking = try #require(try writer.pendingBookingSyncOperations(for: fixture.binding).first)
        try peer.applyReceivedPracticeSyncOperations([booking], for: fixture.binding)

        let root = try fixture.scopedRoot()
        let linked = DirectPrepaidSettlement.Claim(visitID: visit.id, bookingCreateID: booking.operation.id, attendanceID: UUID())
        let other = DirectPrepaidSettlement.Claim(visitID: UUID(), bookingCreateID: UUID(), attendanceID: UUID())
        let choiceID = UUID()
        let choice = DirectPrepaidSettlement(purchaseID: UUID(), kept: kept ? linked : other, released: kept ? other : linked, id: choiceID)
        let paid = AttendanceDecision(input: .init(.attended), scheduled: time, regularValue: 0, guestValue: 0,
                                      guestUsage: .none, policyRevision: nil, packagePayment: .prepaid(choice.purchaseID))
        let audit = LedgerEntry(id: choiceID, clientID: fixture.owner.client.id, recordedAt: time.end, fact: .settleDirectPrepaid(choice))
        let release = LedgerEntry(id: choice.releaseID, clientID: fixture.owner.client.id, recordedAt: time.end,
                                  fact: .outcome(choice.releasedPayment(from: paid, settlementID: choiceID)))
        // The typed receipt is well-formed. Its funding and attendance rows have not arrived.
        struct Payload: Encodable {
            let auditPayload: Data
            let releasePayload: Data
            let purchaseDigest = Data(repeating: 1, count: 32)
            let keptDigest = Data(repeating: 2, count: 32)
            let releasedDigest = Data(repeating: 3, count: 32)
        }
        let encoder = JSONEncoder()
        let payload = try Payload(auditPayload: encoder.encode(audit), releasePayload: encoder.encode(release))
        let operation = PracticeSyncOperation(id: choiceID, recordType: PracticeDirectPrepaidChoiceSync.recordType,
                                              payloadJSON: String(decoding: try encoder.encode(payload), as: UTF8.self))
        let receipt = PracticeSyncStoredOperation(operation: operation, address: fixture.binding.address(for: choiceID), isBaseline: false)
        #expect(try peer.applyReceivedDirectPrepaidChoiceSyncOperations([receipt], for: fixture.binding) == 0)
        try peer.applyReceivedScopedRecurringPlanRoots([root], for: fixture.binding)
        #expect(try represented(root, in: peer) == nil)
        #expect(try variants(root, in: peer) == [root])
        #expect(try variants(receipt, in: peer) == [receipt])
        #expect(try peer.ledgerHistory().isEmpty)
        #expect(try peer.appointments().map(\.id) == [visit.id])
    }

    @Test func linkedBookingHoldsTheRootWithoutChangingTheBooking() throws {
        let fixture = try Fixture()
        let peer = try fixture.peer()
        let booked = try peer.bookStandingVisit(slotID: fixture.slot.id, on: Fixture.time("2026-12-03").start)
        let before = try peer.appointments()
        let root = try fixture.scopedRoot()
        try peer.applyReceivedScopedRecurringPlanRoots([root], for: fixture.binding)
        #expect(try represented(root, in: peer) == nil)
        #expect(try variants(root, in: peer) == [root])
        #expect(try peer.appointments() == before)
        #expect(try peer.appointments().contains { $0.id == booked.id })
        expectUnexportable(peer, fixture: fixture)
    }

    @Test func wrongScopeAndInterruptedSidecarRollBackTheClosedBatch() throws {
        let fixture = try Fixture()
        let peer = try fixture.peer()
        let valid = try fixture.scopedRoot()
        let lie = try fixture.scopedRoot(digest: String(repeating: "0", count: 64), operationID: UUID())
        #expect(throws: PracticeSyncImportError.unsupportedPayload) {
            try peer.applyReceivedScopedRecurringPlanRoots([valid, lie], for: fixture.binding)
        }
        #expect(try variants(valid, in: peer).isEmpty)
        #expect(try variants(lie, in: peer).isEmpty)
        #expect(try peer.scheduledDropInPlans(for: fixture.slot.id).isEmpty)
        try peer.db.write {
            try $0.execute(sql: """
                CREATE TRIGGER fail_evidence BEFORE INSERT ON \(PracticeScopedRecurringPlanRootEvidence.table)
                BEGIN SELECT RAISE(ABORT, 'Fake interruption'); END;
                """)
        }
        #expect(throws: DatabaseError.self) {
            try peer.applyReceivedScopedRecurringPlanRoots([valid], for: fixture.binding)
        }
        #expect(try represented(valid, in: peer) == nil)
        #expect(try variants(valid, in: peer).isEmpty)
        #expect(try peer.scheduledDropInPlans(for: fixture.slot.id).isEmpty)
    }

    private func v1(_ fixture: Fixture, for binding: PracticeSyncBinding? = nil, operationID: UUID? = nil)
        throws -> PracticeSyncStoredOperation {
        let operation = try PracticeRecurringAttendeeWire.plan(fixture.plan).operation(id: operationID ?? fixture.rootID)
        return .init(operation: operation, address: (binding ?? fixture.binding).address(for: operation.id), isBaseline: false)
    }

    private func expectUnexportable(_ peer: PracticeStore, fixture: Fixture) {
        #expect(throws: RecurringAttendeeReplayError.portableEvidenceRequired) { try proveCheckpointEvidence(in: peer, fixture: fixture) }
        #expect(throws: RecurringAttendeeReplayError.portableEvidenceRequired) { try peer.prepareBackupExport() }
        #expect(throws: RecurringAttendeeReplayError.portableEvidenceRequired) { try peer.captureInitialSyncSource() }
    }

    private func proveCheckpointEvidence(in peer: PracticeStore, fixture: Fixture) throws {
        try peer.db.read { try PracticeScopedRecurringPlanRootReplay.requireProjectedEvidence(for: fixture.binding, zone: .gmt, in: $0) }
    }

    private func variants(_ root: PracticeSyncStoredOperation, in peer: PracticeStore) throws -> [PracticeSyncStoredOperation] {
        try peer.db.read { try PracticeBookingSync.variants(for: root.operation.id, in: $0) }
    }

    private func represented(_ root: PracticeSyncStoredOperation, in peer: PracticeStore) throws -> PracticeSyncOperation? {
        try peer.db.read { try PracticeScopedRecurringPlanRootEvidence.stored(root.operation.id, in: $0) }
    }
}
