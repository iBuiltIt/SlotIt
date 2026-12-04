import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
import Testing

@Suite struct PracticeSyncReceiveTests {
    @Test func initialAdoptionAlsoAppliesLaterProfileAndBookingInEitherWireOrder() throws {
        let fixture = try Fixture()
        let delivery = try fixture.newClientAndBooking()
        let baseline = try fixture.baseline.verifiedBaseline(for: fixture.binding)
        for later in [[delivery.profile, delivery.booking], [delivery.booking, delivery.profile]] {
            let receiver = try PracticeStore(inMemoryWith: .gmt, now: Fixture.today)
            try receiver.importInitialSyncDownload(PracticeSyncDownload(binding: fixture.binding, baseline: baseline,
                                                                        laterOperations: later))
            #expect(try receiver.appointments() == [delivery.visit])
            #expect(try receiver.clientProfile(id: delivery.visit.client.id).client == delivery.visit.client)
        }
    }

    @Test func mixedExactAcknowledgmentsAreAtomicAndIdempotent() throws {
        let fixture = try Fixture()
        let sender = try fixture.peer()
        let time = try AppointmentTime(civilDate: "2026-12-03", minuteOfDay: 720, zone: .gmt, duration: 60)
        _ = try sender.book(clientID: fixture.knownClientID, at: time)
        _ = try sender.addClientProfile(name: "Robin Example")
        let booking = try #require(try sender.pendingBookingSyncOperations(for: fixture.binding).first)
        let profile = try #require(try sender.pendingProfileSyncOperations(for: fixture.binding).first)
        let obsolete = PracticeSyncBinding(account: fixture.binding.account, practiceID: fixture.binding.practiceID,
            generation: PracticeSyncGeneration(number: 2, zone: .init(ownerName: fixture.binding.account.userRecordName),
                                               baseline: try PracticeSyncBaseline(operations: [])))
        #expect(throws: PracticeSyncError.headChanged) {
            try sender.acknowledgePracticeSyncOperations([booking.address, obsolete.address(for: profile.operation.id)],
                                                         for: fixture.binding)
        }
        #expect(try sender.pendingBookingSyncOperations(for: fixture.binding) == [booking])
        #expect(try sender.pendingProfileSyncOperations(for: fixture.binding) == [profile])
        #expect(try sender.pendingPracticeSyncOperations(for: fixture.binding, includesClientProfiles: false) == [booking])

        let account = fixture.binding.account
        let attempt = PracticeSyncHead.Attempt(id: UUID(), target: obsolete.generation, prior: fixture.binding.generation)
        let staged = PracticeSyncHead(account: account, practiceID: fixture.binding.practiceID, phase: .staging(attempt),
                                      highestAllocatedGeneration: obsolete.generation.number)
        var fence = PracticeSyncWriteFence(binding: fixture.binding)
        _ = try fence.observe(.init(head: staged, changeTag: "stage"), verifiedAccount: account)
        try sender.saveBookingSyncWriteFence(fence, for: fixture.binding)
        #expect(try sender.pendingPracticeSyncOperations(for: fixture.binding, includesClientProfiles: true).isEmpty)
        #expect(throws: PracticeSyncError.headChanged) {
            try sender.acknowledgePracticeSyncOperations([booking.address, profile.address], for: fixture.binding)
        }
        let aborted = staged.replacingPhase(.active(fixture.binding.generation), disposition: .aborted(attempt.id))
        _ = try fence.observe(.init(head: aborted, changeTag: "abort"), verifiedAccount: account)
        try sender.saveBookingSyncWriteFence(fence, for: fixture.binding)
        #expect(try sender.pendingPracticeSyncOperations(for: fixture.binding, includesClientProfiles: true) == [profile, booking])
        for _ in 0..<2 {
            try sender.acknowledgePracticeSyncOperations([booking.address, profile.address], for: fixture.binding)
        }
        #expect(try sender.pendingBookingSyncOperations(for: fixture.binding).isEmpty)
        #expect(try sender.pendingProfileSyncOperations(for: fixture.binding).isEmpty)
    }

    @Test func bookingWaitsAcrossReopenAndExactDuplicatesReplayOnlyOnce() throws {
        let fixture = try Fixture()
        let delivery = try fixture.newClientAndBooking()
        let original = delivery.booking
        let booking = Fixture.replacingPayload(in: original, with:
            String(original.operation.payloadJSON.dropLast()) + #", "futureOptional": 1.00000000000001}"#)
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "practice.sqlite")
        let checkpoint = Data([1, 2, 3])
        do {
            let receiver = try fixture.peer(at: url)
            try receiver.applyReceivedPracticeSyncOperations([booking, booking], for: fixture.binding)
            try receiver.saveBookingSyncCheckpoint(checkpoint, for: fixture.binding)
            #expect(try Fixture.variants(for: booking, in: receiver) == [booking])
            #expect(try Fixture.bookingIDs(in: receiver).isEmpty)
        }
        let reopened = try PracticeStore(url: url, now: Fixture.today)
        #expect(try reopened.bookingSyncCheckpoint(for: fixture.binding) == checkpoint)
        #expect(try Fixture.variants(for: booking, in: reopened) == [booking])
        #expect(try Fixture.bookingIDs(in: reopened).isEmpty)
        try reopened.applyReceivedPracticeSyncOperations([delivery.profile], for: fixture.binding)
        try reopened.applyReceivedPracticeSyncOperations([delivery.profile, booking], for: fixture.binding)
        #expect(try Fixture.bookingIDs(in: reopened) == [booking.operation.id])
        #expect(try reopened.appointments() == [delivery.visit])
        #expect(try reopened.pendingBookingSyncOperations(for: fixture.binding).isEmpty)
        #expect(try Fixture.variants(for: booking, in: reopened) == [booking])
    }

    @Test func aDatedBookingKeepsItsUnknownWireFieldInBackupAndTheNextGeneration() throws {
        let fixture = try Fixture()
        let original = try fixture.ordinaryBooking(for: fixture.knownClientID, at: 540)
        let decomposedName = "Cafe\u{0301}"
        let payload = String(original.operation.payloadJSON.dropLast())
            + #", "futureOptional": {"source": "\#(decomposedName)", "value": 1.0000000000000000003}}"#
        let incoming = Fixture.replacingPayload(in: original, with: payload)
        let receiver = try fixture.peer()
        try receiver.applyReceivedPracticeSyncOperations([incoming, incoming], for: fixture.binding)
        let visit = try #require(try receiver.appointments().first)
        let captured = try receiver.captureInitialSyncSource()
        let baselineRecord = try #require(captured.baseline.operations.first { $0.id == incoming.operation.id })
        #expect(baselineRecord.recordType == PracticeBookingWireEvidence.baselineRecordType)

        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let backup = directory.appending(path: "Backup.json")
        _ = try receiver.exportBackup(to: backup)
        let restored = try PracticeStore(inMemoryWith: .gmt, now: Fixture.today)
        try restored.restoreBackup(restored.previewRestore(from: backup))
        #expect(try restored.appointments() == [visit])
        #expect(try restored.captureInitialSyncSource().baseline == captured.baseline)

        let target = Fixture.binding(for: captured, account: fixture.binding.account, generation: 2)
        let peer = try PracticeStore(inMemoryWith: .gmt, now: Fixture.today)
        try peer.importInitialSyncBaseline(Fixture.contents(from: captured, binding: target), for: target)
        #expect(try peer.appointments() == [visit])
        let carried = try peer.db.read { try PracticeBookingWireEvidence.snapshotPayloads(in: $0) }
        #expect(carried.map { Data($0.payload.utf8) } == [Data(payload.utf8)])
        #expect(try Fixture.variants(for: incoming, in: peer).isEmpty)
        #expect(try peer.pendingBookingSyncOperations(for: target).isEmpty)

        let changed = PracticeSyncOperation(id: baselineRecord.id, recordType: baselineRecord.recordType,
            payloadJSON: baselineRecord.payloadJSON.replacingOccurrences(of: #"\"minuteOfDay\":540"#, with: #"\"minuteOfDay\":600"#))
        #expect(changed != baselineRecord)
        let changedBaseline = try PracticeSyncBaseline(operations: captured.baseline.operations.map {
            $0.id == changed.id ? changed : $0
        })
        let changedGeneration = Fixture.binding(for: .init(practiceID: captured.practiceID, baseline: changedBaseline),
            account: fixture.binding.account, generation: 3)
        let empty = try PracticeStore(inMemoryWith: .gmt, now: Fixture.today)
        #expect(throws: PracticeSyncImportError.unsupportedPayload) {
            try empty.importInitialSyncDownload(.init(binding: changedGeneration, baseline: changedBaseline, laterOperations: []))
        }
        #expect(try empty.appointments().isEmpty)
    }

    @Test func unsupportedOrInvalidUnrelatedRecordLeavesEveryReceiptAndCheckpointUnchanged() throws {
        let fixture = try Fixture()
        let delivery = try fixture.newClientAndBooking()
        let receiver = try fixture.peer()
        let oldCheckpoint = Data([1])
        try receiver.saveBookingSyncCheckpoint(oldCheckpoint, for: fixture.binding)
        let unknown = PracticeSyncOperation(id: UUID(), recordType: "future-stream-v1", payloadJSON: "{}")
        let unsupported = PracticeSyncStoredOperation(operation: unknown, address: fixture.binding.address(for: unknown.id), isBaseline: false)
        func receive(_ operations: [PracticeSyncStoredOperation]) throws {
            try receiver.applyReceivedPracticeSyncOperations(operations, for: fixture.binding)
            try receiver.saveBookingSyncCheckpoint(Data([2]), for: fixture.binding)
        }
        #expect(throws: PracticeSyncImportError.unsupportedStream(unknown.recordType)) {
            try receive([delivery.booking, delivery.profile, unsupported])
        }

        let id = UUID()
        let wrongZone = try AppointmentTime(civilDate: "2026-12-03", minuteOfDay: 720,
                                            zone: try #require(TimeZone(identifier: "America/Vancouver")), duration: 60)
        let malformed = BookingOperation(id: id, appointmentID: UUID(), clientID: fixture.knownClientID,
                                         kind: .create, time: wrongZone, recordedAt: Fixture.today())
        let invalid = try PracticeBookingSyncWire.entry(for: malformed, binding: fixture.binding)
        #expect(throws: BookingError.invalidOperation) { try receive([delivery.booking, delivery.profile, invalid]) }
        #expect(try receiver.bookingSyncCheckpoint(for: fixture.binding) == oldCheckpoint)
        #expect(try Fixture.variants(for: delivery.booking, in: receiver).isEmpty)
        #expect(try Fixture.variants(for: delivery.profile, in: receiver).isEmpty)
        #expect(try Fixture.variants(for: invalid, in: receiver).isEmpty)
        #expect(try Fixture.bookingIDs(in: receiver).isEmpty)
        #expect(try receiver.clients().map(\.id) == [fixture.knownClientID])

        // A single mixed batch can supply the booking first and its profile second.
        try receiver.applyReceivedPracticeSyncOperations([delivery.booking, delivery.profile], for: fixture.binding)
        #expect(try receiver.appointments() == [delivery.visit])
        #expect(try receiver.isPracticeSyncReplayBlocked(for: fixture.binding))
        #expect(throws: PracticeSyncImportError.unsupportedStream(unknown.recordType)) {
            try receiver.saveBookingSyncCheckpoint(Data([2]), for: fixture.binding)
        }
        #expect(try receiver.bookingSyncCheckpoint(for: fixture.binding) == oldCheckpoint)
    }

    @Test func divergentStagedBookingsStayQuarantinedAfterTheirClientArrives() throws {
        let fixture = try Fixture()
        let delivery = try fixture.newClientAndBooking()
        let receiver = try fixture.peer()
        let booking = delivery.booking
        let divergent = Fixture.replacingPayload(in: booking, with:
            String(booking.operation.payloadJSON.dropLast()) + #", "futureOptional": 2}"#)
        let unrelated = try fixture.ordinaryBooking(for: fixture.knownClientID, at: 780)
        try receiver.applyReceivedPracticeSyncOperations([booking, unrelated], for: fixture.binding)
        try receiver.applyReceivedPracticeSyncOperations([divergent], for: fixture.binding)
        try receiver.applyReceivedPracticeSyncOperations([delivery.profile, booking], for: fixture.binding)
        let variants = try Fixture.variants(for: booking, in: receiver)
        #expect(variants.count == 2 && variants.contains(booking) && variants.contains(divergent))
        #expect(try receiver.bookingSyncCollisionCount(for: fixture.binding) == 1)
        #expect(try Fixture.bookingIDs(in: receiver) == [unrelated.operation.id])
    }

    @Test func crossStreamIdentityCollisionIsHeldBeforeEitherCandidateProjects() throws {
        let fixture = try Fixture()
        let delivery = try fixture.newClientAndBooking()
        let receiver = try fixture.peer()
        let root = try PracticeProfileSyncWire.projectedRevision(delivery.profile, zone: .gmt).wire
        let competingProfile = try root.entry(id: delivery.booking.operation.id, binding: fixture.binding)

        try receiver.applyReceivedPracticeSyncOperations([competingProfile, delivery.booking], for: fixture.binding)
        let variants = try Fixture.variants(for: competingProfile, in: receiver)
        #expect(variants.count == 2 && variants.contains(competingProfile) && variants.contains(delivery.booking))
        #expect(try receiver.profileSyncCollisionClientIDs(for: fixture.binding) == [root.clientID])
        #expect(try Fixture.bookingIDs(in: receiver).isEmpty)
        #expect(try receiver.clients().map(\.id) == [fixture.knownClientID])
    }

    @Test func rejectedAccountGenerationAndAddressCannotStageAnOperation() throws {
        let fixture = try Fixture()
        let delivery = try fixture.newClientAndBooking()
        let receiver = try fixture.peer()
        let account = PracticeSyncAccount(containerIdentifier: fixture.binding.account.containerIdentifier,
                                          environment: .development, userRecordName: "OtherFakeOwner")
        let wrongAccount = PracticeSyncBinding(account: account, practiceID: fixture.binding.practiceID, generation: fixture.binding.generation)
        let wrongGeneration = PracticeSyncBinding(account: fixture.binding.account, practiceID: fixture.binding.practiceID,
            generation: PracticeSyncGeneration(number: 2, zone: .init(ownerName: fixture.binding.account.userRecordName),
                                               baseline: try PracticeSyncBaseline(operations: [])))
        let oldAddress = PracticeSyncStoredOperation(operation: delivery.booking.operation,
            address: wrongGeneration.address(for: delivery.booking.operation.id), isBaseline: false)
        #expect(throws: PracticeSyncError.wrongAccount) {
            try receiver.applyReceivedPracticeSyncOperations([delivery.booking], for: wrongAccount)
        }
        #expect(throws: PracticeSyncError.headChanged) {
            try receiver.applyReceivedPracticeSyncOperations([delivery.booking], for: wrongGeneration)
        }
        #expect(throws: PracticeSyncError.headChanged) {
            try receiver.applyReceivedPracticeSyncOperations([delivery.profile, oldAddress], for: fixture.binding)
        }
        #expect(try Fixture.variants(for: delivery.profile, in: receiver).isEmpty)
        #expect(try Fixture.variants(for: delivery.booking, in: receiver).isEmpty)
    }

    @Test(arguments: [false, true], [false, true])
    func anOpenProfileUsesItsReadOnlyFallbackAndKeepsBothAlternatives(readFirst: Bool, reverse: Bool) async throws {
        let details = ClientDetails(nickname: "Original nickname", email: "taylor@example.invalid", phone: "555-0103",
                                    notes: "Fake saved profile notes")
        let fixture = try Fixture(knownDetails: details)
        let id = fixture.knownClientID
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: "Profile.sqlite")
        let detailStore = try fixture.peer(at: file)
        let detailReader = try PracticeReader(url: file, now: Fixture.today)
        let original = try detailStore.clientProfileForDisplay(id: id)
        #expect(try await detailReader.read { try $0.clientProfileForDisplay(id: id) } == original)
        #expect(!original.client.hasProfileConflict)

        let left = try fixture.peer()
        let right = try fixture.peer()
        for (author, nickname) in [(left, "Left nickname"), (right, "Right nickname")] {
            var edited = original.details
            edited.nickname = nickname
            _ = try author.updateClientProfile(clientID: id, expectedRevisionID: original.revisionID,
                                               name: original.client.name, details: edited)
        }
        let first = try #require(try left.pendingProfileSyncOperations(for: fixture.binding).first)
        let second = try #require(try right.pendingProfileSyncOperations(for: fixture.binding).first)
        let ordered = reverse ? [second, first] : [first, second]
        if readFirst {
            try detailStore.applyReceivedPracticeSyncOperations([ordered[0]], for: fixture.binding)
            let previous = try await detailReader.read { try $0.clientProfileForDisplay(id: id) }
            #expect(previous.revisionID == ordered[0].operation.id)
            #expect(previous.details.nickname == (reverse ? "Right nickname" : "Left nickname"))
            #expect(!previous.client.hasProfileConflict)
            try detailStore.applyReceivedPracticeSyncOperations([ordered[1]], for: fixture.binding)
        } else {
            try detailStore.applyReceivedPracticeSyncOperations(ordered, for: fixture.binding)
        }

        let saved = try detailStore.captureInitialSyncSource().baseline
        let macDisplay = try detailStore.clientProfileForDisplay(id: id)
        let phoneDisplay = try await detailReader.read { try $0.clientProfileForDisplay(id: id) }
        #expect(try detailStore.clientProfiles() == [macDisplay])
        #expect(macDisplay == phoneDisplay)
        #expect(macDisplay.revisionID != original.revisionID)
        #expect(macDisplay.client.hasProfileConflict && phoneDisplay.client.hasProfileConflict)
        #expect(macDisplay.details == original.details)
        let alternatives = try detailStore.clientProfileHeads(for: id)
        let headIDs = Set(alternatives.map(\.revisionID))
        #expect(headIDs == [first.operation.id, second.operation.id])
        #expect(Set(alternatives.compactMap(\.details.nickname)) == ["Left nickname", "Right nickname"])

        #expect(throws: PracticeRevisionConflict.client(id)) { try detailStore.clientProfile(id: id) }
        #expect(throws: PracticeRevisionConflict.client(id)) {
            try detailStore.updateClientProfile(clientID: id, expectedRevisionID: macDisplay.revisionID,
                                                name: macDisplay.client.name, details: macDisplay.details)
        }
        #expect(try detailStore.captureInitialSyncSource().baseline == saved)
        #expect(try detailStore.pendingProfileSyncOperations(for: fixture.binding).isEmpty)

        let backup = directory.appending(path: "Backup.json")
        _ = try detailStore.exportBackup(to: backup)
        let restored = try PracticeStore(inMemoryWith: .gmt, now: Fixture.today)
        try restored.restoreBackup(restored.previewRestore(from: backup))
        #expect(try restored.clientProfileForDisplay(id: id) == macDisplay)
        #expect(try restored.clientProfileHeads(for: id) == alternatives)

        try detailStore.resolveClientProfile(id, choosing: second.operation.id, observedHeads: headIDs)
        let resolved = try await detailReader.read { try $0.clientProfileForDisplay(id: id) }
        #expect(!resolved.client.hasProfileConflict && resolved.details.nickname == "Right nickname")
    }

    @Test func aBaselineRoundTripPreservesTheAdditionalParentOfAResolvedProfile() throws {
        let fixture = try Fixture()
        let first = try fixture.peer()
        let second = try fixture.peer()
        let original = try first.clientProfile(id: fixture.knownClientID)
        let left = try first.updateClientProfile(clientID: fixture.knownClientID, expectedRevisionID: original.revisionID,
                                                  name: "Taylor First", details: original.details)
        let right = try second.updateClientProfile(clientID: fixture.knownClientID, expectedRevisionID: original.revisionID,
                                                    name: "Taylor Second", details: original.details)
        try first.applyReceivedPracticeSyncOperations(second.pendingProfileSyncOperations(for: fixture.binding), for: fixture.binding)
        let resolved = UUID()
        let nameReview = try #require(first.clientProfileFieldReviews(for: fixture.knownClientID).first)
        #expect(nameReview.field == .name && nameReview.observedHeads == [left.revisionID, right.revisionID])
        try first.resolveClientProfileField(fixture.knownClientID, choosing: left.revisionID, in: nameReview, id: resolved)

        let source = try first.captureInitialSyncSource()
        let binding = Fixture.binding(for: source, account: fixture.binding.account, generation: 2)
        let restored = try PracticeStore(inMemoryWith: .gmt, now: Fixture.today)
        try restored.importInitialSyncBaseline(Fixture.contents(from: source, binding: binding), for: binding)
        #expect(try restored.clientProfile(id: fixture.knownClientID).revisionID == resolved)
        #expect(try restored.clientProfileHeads(for: fixture.knownClientID).map(\.revisionID) == [resolved])
        let row = try restored.db.read { try PracticeProfileSyncWire.storedRevision(resolved, in: $0) }
        #expect(row?.predecessor == left.revisionID && row?.otherParents == [right.revisionID])
    }

    private struct Fixture {
        let knownClientID: UUID
        let binding: PracticeSyncBinding
        let baseline: PracticeSyncZoneContents

        init(knownDetails: ClientDetails = ClientDetails()) throws {
            let initial = try PracticeStore(inMemoryWith: .gmt, now: Self.today)
            knownClientID = try initial.addClientProfile(name: "Taylor Example", details: knownDetails).client.id
            let source = try initial.captureInitialSyncSource()
            let account = PracticeSyncAccount(containerIdentifier: "iCloud.dev.slotit.Test", environment: .development,
                                              userRecordName: "FakeOwner")
            let binding = Self.binding(for: source, account: account, generation: 1)
            self.binding = binding
            baseline = Self.contents(from: source, binding: binding)
        }

        static func today() -> Date { Date(timeIntervalSince1970: 1_796_300_000) }

        static func binding(for source: PracticeSyncSource, account: PracticeSyncAccount,
                            generation: Int) -> PracticeSyncBinding {
            PracticeSyncBinding(account: account, practiceID: source.practiceID, generation:
                .init(number: generation, zone: .init(ownerName: account.userRecordName), baseline: source.baseline))
        }

        static func contents(from source: PracticeSyncSource, binding: PracticeSyncBinding) -> PracticeSyncZoneContents {
            PracticeSyncZoneContents(manifest: .init(binding: binding), operations: source.baseline.operations.map {
                PracticeSyncStoredOperation(operation: $0, address: binding.address(for: $0.id), isBaseline: true)
            })
        }

        func peer(at url: URL? = nil) throws -> PracticeStore {
            let store: PracticeStore
            if let url { store = try PracticeStore(url: url, initialTimeZone: .gmt, now: Self.today) }
            else { store = try PracticeStore(inMemoryWith: .gmt, now: Self.today) }
            try store.importInitialSyncBaseline(baseline, for: binding)
            return store
        }

        func newClientAndBooking() throws -> (profile: PracticeSyncStoredOperation, booking: PracticeSyncStoredOperation, visit: Appointment) {
            let sender = try peer()
            let added = try sender.addClientProfile(name: "Rowan Example")
            let profile = try #require(sender.pendingProfileSyncOperations(for: binding).first)
            try sender.acknowledgeProfileSyncOperations([profile.address], for: binding)
            let visit = try sender.book(clientID: added.client.id, at: Self.time(at: 600))
            let booking = try #require(sender.pendingBookingSyncOperations(for: binding).first)
            return (profile, booking, visit)
        }

        func ordinaryBooking(for clientID: UUID, at minute: Int) throws -> PracticeSyncStoredOperation {
            let sender = try peer()
            _ = try sender.book(clientID: clientID, at: Self.time(at: minute))
            return try #require(sender.pendingBookingSyncOperations(for: binding).first)
        }

        static func time(at minute: Int) throws -> AppointmentTime {
            try AppointmentTime(civilDate: "2026-12-03", minuteOfDay: minute, zone: .gmt, duration: 60)
        }

        static func replacingPayload(in entry: PracticeSyncStoredOperation, with payload: String) -> PracticeSyncStoredOperation {
            let wire = PracticeSyncOperation(id: entry.operation.id, recordType: entry.operation.recordType, payloadJSON: payload)
            return PracticeSyncStoredOperation(operation: wire, address: entry.address, isBaseline: entry.isBaseline)
        }

        static func variants(for entry: PracticeSyncStoredOperation, in store: PracticeStore) throws -> [PracticeSyncStoredOperation] {
            try store.db.read { try PracticeBookingSync.variants(for: entry.operation.id, in: $0) }
        }

        static func bookingIDs(in store: PracticeStore) throws -> [UUID] {
            try store.db.read { try BookingRecords.operations(in: $0).map(\.id) }
        }
    }
}
