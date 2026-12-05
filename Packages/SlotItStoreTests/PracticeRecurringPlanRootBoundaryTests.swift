import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
import Testing

@Suite struct PracticeRecurringPlanRootBoundaryTests {
    @Test func quiescentEnrollmentCanBeProvedAndReplayedWithoutAReplacement() async throws {
        let fixture = try Fixture()
        let download = try await fixture.verifiedDownload()
        let source = try fixture.peer()
        let original = try fixture.author(in: source)
        let originalSnapshot = try source.captureInitialSyncSource().baseline
        let checkpoint = Data("Accepted source’s checkpoint".utf8)
        try source.saveBookingSyncCheckpoint(checkpoint, for: fixture.binding)
        let exact = try #require(try source.previewRecurringPlanRootSource(original.id, against: download))
        #expect(try source.captureInitialSyncSource().baseline == originalSnapshot)
        #expect(try source.bookingSyncCheckpoint(for: fixture.binding) == checkpoint)
        #expect(try await source.db.read { try PracticeBookingSync.variants(for: original.id, in: $0).isEmpty })
        #expect(try await source.db.read { try PracticeRecurringAttendeeOutbox.enrolled(original.id, for: fixture.binding, in: $0) } == exact)
        #expect(try source.pendingPracticeSyncOperations(for: fixture.binding, includesClientProfiles: true,
                                                          includesRecurringStopChoices: true) == [exact])

        let receiver = try fixture.peer()
        try receiver.applyReceivedPracticeSyncOperations([exact], for: fixture.binding)
        #expect(try receiver.scheduledDropInPlans(for: fixture.slot.id) == [original])
        try source.applyReceivedPracticeSyncOperations([exact], for: fixture.binding)
        let updatedDownload = try await fixture.verifiedDownload(tail: [exact])
        #expect(try source.previewRecurringPlanRootSource(original.id, against: updatedDownload) == nil)
        _ = try source.endScheduledDropIn(original)
        _ = try receiver.endScheduledDropIn(original)

        // Replay can receive the plan on both peers. The author's raw intent
        // still needs its own exact acknowledgment before it is remote proof.
        #expect(try source.pendingRecurringFirstStopSyncOperations(for: fixture.binding).isEmpty)
        #expect(try receiver.pendingRecurringFirstStopSyncOperations(for: fixture.binding).count == 1)
        #expect(try await source.db.read { try PracticeRecurringAttendeeOutbox.enrolled(original.id, for: fixture.binding, in: $0) } == exact)
        try source.acknowledgeVerifiedPracticeSyncOperations([exact], for: fixture.binding, includesSessionNotes: true)
        #expect(try source.pendingRecurringFirstStopSyncOperations(for: fixture.binding).count == 1)
    }

    @Test func settledOrdinaryTailCanBeProvedInTheSameGenerationWithoutReplacement() async throws {
        let fixture = try Fixture()
        let download = try await fixture.verifiedDownload()
        let source = try fixture.peer()
        let booked = try source.book(clientID: fixture.other.id, at: Fixture.time("2026-12-04"))
        let receipt = try #require(try source.pendingBookingSyncOperations(for: fixture.binding).first)
        let verifiedTail = try await fixture.verifiedDownload(tail: [receipt])
        let receiver = try PracticeStore(inMemoryWith: .gmt, now: Fixture.now)
        try receiver.importInitialSyncDownload(verifiedTail)
        let root = try fixture.author(in: source)
        #expect(try source.previewRecurringPlanRootSource(root.id, against: verifiedTail) == nil)
        try source.acknowledgeBookingSyncOperations([receipt.address], for: fixture.binding)

        #expect(try source.previewRecurringPlanRootSource(root.id, against: download) == nil)
        let exact = try #require(try source.previewRecurringPlanRootSource(root.id, against: verifiedTail))
        try receiver.applyReceivedPracticeSyncOperations([exact], for: fixture.binding)
        #expect(try receiver.appointments().first?.id == booked.id)
        #expect(try receiver.scheduledDropInPlans(for: fixture.slot.id) == [root])
    }

    @Test func relatedStandingDriftIsHeldByProofButTheV1ReceiverDoesNotDetectIt() async throws {
        let fixture = try Fixture()
        let download = try await fixture.verifiedDownload()
        let source = try fixture.peer()
        let original = try fixture.author(in: source)
        let exact = try #require(try source.previewRecurringPlanRootSource(original.id, against: download))

        let firstVisit = try Fixture.time("2026-12-03").start
        let changedOnSender = try source.previewStandingSeriesEnd(slotID: fixture.slot.id, from: firstVisit)
        _ = try source.saveStandingDeletion(changedOnSender, id: UUID())
        #expect(try source.previewRecurringPlanRootSource(original.id, against: download) == nil)

        let receiver = try fixture.peer()
        let changedOnReceiver = try receiver.previewStandingSeriesEnd(slotID: fixture.slot.id, from: firstVisit)
        _ = try receiver.saveStandingDeletion(changedOnReceiver, id: UUID())
        try receiver.applyReceivedPracticeSyncOperations([exact], for: fixture.binding)

        // V1 proves that a matching standing scope exists, not that the
        // installed scope still has the same occurrence timeline.
        #expect(try await receiver.db.read {
            try PracticeRecurringAttendeeWire.Plan.installed(original.id, in: $0) != nil
        })
        let received = try #require(try receiver.scheduledDropInPlans(for: fixture.slot.id).first)
        #expect(original.visits.count == 2)
        #expect(received.visits.isEmpty)
    }

    enum Hold: CaseIterable, Sendable { case rawOnly, typedOnly, firstStop, settledDescendant, unrelatedBooking, restorePause }

    @Test(arguments: Hold.allCases)
    func conservativeWholeBaselineProofRefusesUnprovenOrChangedHistory(hold: Hold) async throws {
        let fixture = try Fixture()
        let download = try await fixture.verifiedDownload()
        let store = try fixture.peer()
        let root = try fixture.author(in: store)
        #expect(try store.previewRecurringPlanRootSource(root.id, against: download) != nil)

        switch hold {
        case .rawOnly:
            try await store.db.write {
                try $0.execute(sql: "DELETE FROM \(PracticeRecurringAttendeeOutbox.planTable) WHERE op_id = ?", arguments: [root.id])
            }
        case .typedOnly:
            try await store.db.writeWithoutTransaction { db in
                try db.execute(sql: "PRAGMA foreign_keys = OFF")
                defer { try? db.execute(sql: "PRAGMA foreign_keys = ON") }
                try db.execute(sql: "DELETE FROM scheduled_drop_in_outbox WHERE op_id = ?", arguments: [root.id])
            }
            #expect(try await store.db.read { try PracticeRecurringAttendeeOutbox.enrolled(root.id, for: fixture.binding, in: $0) } != nil)
        case .firstStop:
            _ = try store.endScheduledDropIn(root)
        case .settledDescendant:
            _ = try store.endScheduledDropIn(root)
            try await store.db.write { try $0.execute(sql: "DELETE FROM scheduled_drop_in_stop_outbox") }
        case .unrelatedBooking:
            let booking = try store.book(clientID: fixture.other.id, at: Fixture.time("2026-12-04"))
            let pending = try #require(try store.pendingBookingSyncOperations(for: fixture.binding).first)
            let peer = try fixture.peer()
            try peer.applyReceivedPracticeSyncOperations([pending], for: fixture.binding)
            try store.acknowledgeBookingSyncOperations([pending.address], for: fixture.binding)
            #expect(try peer.appointments().first?.id == booking.id)
        case .restorePause:
            let target = PracticeSyncGeneration(number: 2, zone: .init(ownerName: fixture.binding.account.userRecordName),
                                                baseline: fixture.baseline)
            let attempt = PracticeSyncHead.Attempt(id: UUID(), target: target, prior: fixture.binding.generation)
            let head = PracticeSyncHead(account: fixture.binding.account, practiceID: fixture.binding.practiceID,
                                        phase: .staging(attempt), highestAllocatedGeneration: 2)
            #expect(try store.observeBookingSyncHead(.init(head: head, changeTag: "Fake restore"), for: fixture.binding,
                                                     verifiedAccount: fixture.binding.account) == .restoring)
        }
        #expect(try store.previewRecurringPlanRootSource(root.id, against: download) == nil)
    }

    @Test func anOlderReaderHoldsAnUnknownPlanVersionBeforeProjectionOrCheckpointAdvance() async throws {
        let fixture = try Fixture()
        let download = try await fixture.verifiedDownload()
        let source = try fixture.peer()
        let root = try fixture.author(in: source)
        let entry = try #require(try source.previewRecurringPlanRootSource(root.id, against: download))
        let receiver = try fixture.peer()
        let previous = Data("Last accepted cursor".utf8)
        let unknown = PracticeSyncOperation(id: UUID(), recordType: "scheduled-drop-in-plan-root-v2",
                                            payloadJSON: entry.operation.payloadJSON)
        let unsupported = PracticeSyncStoredOperation(operation: unknown,
            address: fixture.binding.address(for: unknown.id), isBaseline: false)
        try receiver.saveBookingSyncCheckpoint(previous, for: fixture.binding)
        #expect(throws: PracticeSyncImportError.unsupportedStream(unknown.recordType)) {
            try receiver.applyReceivedPracticeSyncOperations([entry, unsupported], for: fixture.binding)
        }
        #expect(try receiver.scheduledDropInPlans(for: fixture.slot.id).isEmpty)
        #expect(try receiver.practiceSyncReplayBlockReason(for: fixture.binding) == .unsupportedStream(unknown.recordType))
        #expect(throws: PracticeSyncImportError.unsupportedStream(unknown.recordType)) {
            try receiver.saveBookingSyncCheckpoint(Data("Rejected cursor".utf8), for: fixture.binding)
        }
        #expect(try receiver.bookingSyncCheckpoint(for: fixture.binding) == previous)
    }

    @Test func localImportsAndMissingManifestCannotProvideProof() async throws {
        let fixture = try Fixture()
        let source = try fixture.peer()
        let root = try fixture.author(in: source)
        let headless = PracticeSyncDownload(binding: fixture.binding, baseline: fixture.baseline, laterOperations: [])
        #expect(throws: PracticeSyncError.invalidBaseline) {
            try source.previewRecurringPlanRootSource(root.id, against: headless)
        }
        await #expect(throws: PracticeSyncError.invalidBaseline) {
            _ = try await fixture.verifiedDownload(includesManifest: false)
        }
        let laterBinding = PracticeSyncBinding(account: fixture.binding.account, practiceID: fixture.binding.practiceID,
            generation: .init(number: 2, zone: .init(ownerName: fixture.binding.account.userRecordName), baseline: fixture.baseline))
        let later = try await fixture.verifiedDownload(under: laterBinding)
        #expect(throws: PracticeSyncError.headChanged) {
            try source.previewRecurringPlanRootSource(root.id, against: later)
        }
    }

    @Test func anExactReceiptWithoutItsProjectedDependencyIsNotSettledProof() async throws {
        let fixture = try Fixture()
        let source = try fixture.peer()
        let remote = try fixture.peer()
        let localOnly = try remote.addClient(name: "Cameron Example")
        let booking = try remote.book(clientID: localOnly.id, at: Fixture.time("2026-12-04"))
        let bookingRoot = try #require(try remote.bookingHistory(appointmentID: booking.id).last)
        let receipt = try PracticeBookingSyncWire.entry(for: bookingRoot, binding: fixture.binding)
        let download = try await fixture.verifiedDownload(tail: [receipt])
        let root = try fixture.author(in: source)
        try source.applyReceivedPracticeSyncOperations([receipt], for: fixture.binding)

        #expect(try source.appointments().isEmpty)
        #expect(try await source.db.read { try PracticeBookingSync.variants(for: receipt.operation.id, in: $0) } == [receipt])
        #expect(try source.previewRecurringPlanRootSource(root.id, against: download) == nil)
    }

    @Test(arguments: [false, true])
    func anEstablishedButUnsupportedScopeCannotUseThisPreview(hasBookedOccurrence: Bool) async throws {
        let fixture = try Fixture(hasBookedOccurrence: hasBookedOccurrence)
        let download = try await fixture.verifiedDownload()
        let source = try fixture.peer()
        let plan = try fixture.author(in: source, person: hasBookedOccurrence ? .guest : .client(fixture.other.id))

        #expect(try source.previewRecurringPlanRootSource(plan.id, against: download) == nil)
        #expect(try source.scheduledDropInPlans(for: fixture.slot.id) == [plan])
    }

    private struct Fixture {
        let slot: StandingSlot
        let other: Client
        let baseline: PracticeSyncBaseline
        let binding: PracticeSyncBinding

        init(hasBookedOccurrence: Bool = false) throws {
            let seed = try PracticeStore(inMemoryWith: .gmt, now: Self.now)
            let host = try seed.addClient(name: "Taylor Example")
            other = try seed.addClient(name: "Robin Example")
            let first = try Self.time("2026-11-26")
            slot = try seed.addStandingSlot(clientID: host.id, startingAt: first)
            if hasBookedOccurrence { _ = try seed.bookStandingVisit(slotID: slot.id, on: first.start) }
            let verified = try seed.captureInitialSyncSource()
            baseline = verified.baseline
            let account = PracticeSyncAccount(containerIdentifier: "iCloud.dev.slotit.Fake", environment: .development,
                                              userRecordName: "FakePlanRootOwner")
            binding = PracticeSyncBinding(account: account, practiceID: verified.practiceID,
                generation: .init(number: 1, zone: .init(ownerName: account.userRecordName), baseline: baseline))
        }

        static func now() -> Date { Date(timeIntervalSince1970: 1_796_126_400) }

        static func time(_ day: String) throws -> AppointmentTime {
            try AppointmentTime(civilDate: day, minuteOfDay: 540, zone: .gmt, duration: 60)
        }

        func peer() throws -> PracticeStore {
            let store = try PracticeStore(inMemoryWith: .gmt, now: Self.now)
            try store.importInitialSyncDownload(.init(binding: binding, baseline: baseline, laterOperations: []))
            return store
        }

        func author(in store: PracticeStore, person: DropInPerson = .guest) throws -> ScheduledDropInPlan {
            let preview = try store.previewScheduledDropIn(slotID: slot.id, person: person, startDate: "2026-12-03",
                                                           ending: .visits(2), id: UUID())
            try store.saveScheduledDropIn(preview)
            return preview
        }

        func verifiedDownload(tail: [PracticeSyncStoredOperation] = [], under binding: PracticeSyncBinding? = nil,
                              includesManifest: Bool = true) async throws -> PracticeSyncDownload {
            let accepted = binding ?? self.binding
            let original = baseline.operations.map {
                PracticeSyncStoredOperation(operation: $0, address: accepted.address(for: $0.id), isBaseline: true)
            }
            let contents = PracticeSyncZoneContents(manifest: includesManifest ? .init(binding: accepted) : nil,
                                                    operations: original + tail)
            let head = PracticeSyncHead(account: accepted.account, practiceID: accepted.practiceID,
                                        phase: .active(accepted.generation), highestAllocatedGeneration: accepted.generation.number,
                                        latestDisposition: .published(UUID()))
            let transport = DownloadTransport(account: accepted.account, binding: accepted, contents: contents,
                                              revision: .init(head: head, changeTag: "Verified fake generation"))
            return try await PracticeSyncDownloader(transport: transport)
                .download(account: accepted.account, expectedPracticeID: accepted.practiceID)
        }
    }

    private struct DownloadTransport: PracticeSyncInitializationTransport {
        let account: PracticeSyncAccount
        let binding: PracticeSyncBinding
        let contents: PracticeSyncZoneContents
        let revision: PracticeSyncHeadRevision

        func verifiedAccount() async throws -> PracticeSyncAccount { account }

        func head(for account: PracticeSyncAccount) async throws -> PracticeSyncHeadRevision? {
            guard account == self.account else { throw PracticeSyncError.wrongAccount }
            return revision
        }

        func contents(of binding: PracticeSyncBinding) async throws -> PracticeSyncZoneContents? {
            guard binding == self.binding else { throw PracticeSyncError.headChanged }
            return contents
        }

        func saveHead(_ head: PracticeSyncHead, replacing revision: PracticeSyncHeadRevision?) async throws { try noWrite() }

        func createStagingZone(_ binding: PracticeSyncBinding, under staging: PracticeSyncHeadRevision) async throws {
            try noWrite()
        }

        func saveBaseline(_ baseline: PracticeSyncBaseline, in binding: PracticeSyncBinding,
                          under staging: PracticeSyncHeadRevision) async throws {
            try noWrite()
        }

        func saveManifest(_ manifest: PracticeSyncManifest, under staging: PracticeSyncHeadRevision) async throws {
            try noWrite()
        }

        private func noWrite() throws {
            Issue.record("The proof should use only verified download reads")
            throw PracticeSyncError.headChanged
        }
    }
}
