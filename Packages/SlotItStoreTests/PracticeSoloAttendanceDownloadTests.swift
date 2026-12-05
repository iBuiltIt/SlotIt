import Foundation
import SlotItDomain
@testable import SlotItStore
import Testing

@Suite struct PracticeSoloAttendanceDownloadTests {
    @Test func firstDownloadKeepsAHeldOutcomeUntilItsBookingCanBeReplayed() throws {
        let fixture = try Fixture()
        let recipient = try Fixture.makeStore()

        #expect(throws: PracticeSyncImportError.unsupportedStream(PracticeSoloAttendanceSyncWire.recordType)) {
            try recipient.importInitialSyncDownload(fixture.download([fixture.outcome]))
        }
        #expect(try recipient.syncInitializationStore.initializationState(for: fixture.binding.account).acceptedBinding == nil)

        try recipient.importInitialSyncDownload(fixture.download([fixture.outcome]), includesSoloAttendanceChoices: true)
        #expect(try recipient.appointments().isEmpty)
        #expect(throws: PracticeBackupError.attendanceChangesHeld) { try recipient.prepareBackupExport() }
        #expect(throws: PracticeBackupError.attendanceChangesHeld) { try recipient.captureInitialSyncSource() }

        try recipient.applyReceivedPracticeSyncOperations([fixture.booking], for: fixture.binding,
                                                         includesSoloAttendanceChoices: true)
        try fixture.expectInstalled(on: recipient)
    }

    @Test func replacementReplaysItsOwnBookingAndAttendanceTogether() throws {
        let fixture = try Fixture(generation: 2)
        let source = PracticeSyncBinding(account: fixture.binding.account, practiceID: fixture.binding.practiceID,
            generation: .init(number: 1, zone: .init(ownerName: fixture.binding.account.userRecordName), baseline: fixture.baseline))
        let recipient = try Fixture.makeStore()
        try recipient.importInitialSyncDownload(.init(binding: source, baseline: fixture.baseline, laterOperations: []))
        let head = PracticeSyncHeadRevision(head: .init(account: source.account, practiceID: source.practiceID,
            phase: .active(fixture.binding.generation), highestAllocatedGeneration: 2, latestDisposition: .published(UUID())),
            changeTag: "Replaced fake practice")
        let replacement = fixture.download([fixture.outcome, fixture.booking])

        #expect(throws: PracticeSyncImportError.unsupportedStream(PracticeSoloAttendanceSyncWire.recordType)) {
            try recipient.adoptVerifiedReplacement(replacement, from: source, authenticatedHead: head)
        }
        #expect(try recipient.syncInitializationStore.initializationState(for: source.account).acceptedBinding == source)
        #expect(try recipient.bookingSyncWriteFence(for: source)?.isRestorePending == true)

        try recipient.adoptVerifiedReplacement(replacement, from: source, authenticatedHead: head,
                                               includesSoloAttendanceChoices: true)
        try fixture.expectInstalled(on: recipient)
    }

    private struct Fixture {
        let baseline: PracticeSyncBaseline
        let binding: PracticeSyncBinding
        let visit: Appointment
        let booking: PracticeSyncStoredOperation
        let outcome: PracticeSyncStoredOperation

        init(generation: Int = 1) throws {
            let seed = try Self.makeStore()
            let client = try seed.addClientProfile(name: "Taylor Example", details: .init(noCharge: true)).client
            let source = try seed.captureInitialSyncSource()
            baseline = source.baseline
            let account = PracticeSyncAccount(containerIdentifier: "iCloud.dev.slotit.Fake", environment: .development,
                                              userRecordName: "Fake attendance download")
            let binding = PracticeSyncBinding(account: account, practiceID: source.practiceID,
                generation: .init(number: generation, zone: .init(ownerName: account.userRecordName), baseline: source.baseline))
            self.binding = binding
            let author = try Self.makeStore()
            try author.importInitialSyncDownload(.init(binding: binding, baseline: baseline, laterOperations: []))
            let time = try AppointmentTime(civilDate: "2026-12-03", minuteOfDay: 600, zone: .gmt, duration: 60)
            visit = try author.book(clientID: client.id, at: time)
            let creation = try #require(try author.pendingBookingSyncOperations(for: binding).first)
            booking = creation
            try author.applyReceivedBookingSyncOperations([creation], for: binding)
            try author.recordAttendance(.init(.attended), appointmentID: visit.id, soloAttendanceTrialBinding: binding)
            outcome = try #require(try author.pendingTypedSoloAttendanceSyncOperations(for: binding).first)
        }

        static func makeStore() throws -> PracticeStore {
            try PracticeStore(inMemoryWith: .gmt, now: { Date(timeIntervalSince1970: 1_798_560_000) })
        }

        func download(_ operations: [PracticeSyncStoredOperation]) -> PracticeSyncDownload {
            .init(binding: binding, baseline: baseline, laterOperations: operations)
        }

        func expectInstalled(on store: PracticeStore) throws {
            #expect(try store.syncInitializationStore.initializationState(for: binding.account).acceptedBinding == binding)
            #expect(try store.appointments() == [visit])
            let review = try store.attendanceReview(appointmentID: visit.id)
            #expect(review.headIDs == [outcome.operation.id])
            #expect(review.decision?.kind == .attended)
            #expect(review.decision?.quarterUnits == 0)
            #expect(try store.pendingPracticeSyncOperations(for: binding, includesClientProfiles: true,
                                                           includesSoloAttendanceChoices: true).isEmpty)
            #expect(try store.prepareBackupExport().summary.bookings == 1)
            #expect(try store.captureInitialSyncSource().practiceID == binding.practiceID)
        }
    }
}
