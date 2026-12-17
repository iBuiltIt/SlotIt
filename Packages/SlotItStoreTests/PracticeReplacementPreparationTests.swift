import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
import Testing

@Suite struct PracticeReplacementPreparationTests {
    @Test func connectedReaderPreviewsWithoutReplacingAndAdoptionKeepsPendingWork() async throws {
        let fixture = try Fixture()
        let binding = fixture.binding
        let url = fixture.directory.appending(path: "Phone.sqlite")
        let store = try PracticeStore(url: url)
        try store.importInitialSyncDownload(.init(binding: binding, baseline: fixture.source.baseline, laterOperations: []))
        let file = try fixture.export(store)
        let moved = try store.move(appointmentID: fixture.visit.id, to: fixture.time(minute: 720))
        let draft = LocalPracticeDraft(id: UUID(), kind: .sessionNote, payload: Data("Draft".utf8))
        try store.saveLocalDraft(draft)
        let reader = try PracticeReader(url: url)
        let preview = try await reader.read { try $0.preparePracticeReplacement(from: file, replacing: binding) }
        #expect(!preview.isStartOver)
        #expect(try store.appointments() == [moved])
        #expect(try store.localPracticeSyncPendingCount(for: binding) == 1)
        #expect(try store.localDraft() == draft)

        let next = fixture.generation(2, baseline: preview.baseline)
        let head = PracticeSyncHeadRevision(head: .init(account: next.account, practiceID: next.practiceID,
            phase: .active(next.generation), highestAllocatedGeneration: next.generation.number,
            latestDisposition: .published(UUID())), changeTag: "Fake phone restore")
        let download = PracticeSyncDownload(binding: next, baseline: preview.baseline, laterOperations: [])
        try store.adoptVerifiedReplacement(download, from: preview.binding, authenticatedHead: head)
        #expect(try store.appointments() == [fixture.visit])
        #expect(try store.preservedWorkSummary(for: next).moves == 1)
        #expect(try store.preservedWorkSummary(for: next).drafts == 1)
        #expect(throws: PracticeSyncError.headChanged) { try store.localPracticeSyncPendingCount(for: preview.binding) }
        #expect(try store.localPracticeSyncPendingCount(for: next) == 0)
        let reopened = try PracticeStore(url: url)
        _ = try reopened.move(appointmentID: fixture.visit.id, to: fixture.time(minute: 780))
        #expect(try reopened.localPracticeSyncPendingCount(for: next) == 1)
    }

    @Test func freshDeviceCanPreviewBackupWithoutOpeningTheSharedPractice() throws {
        let fixture = try Fixture()
        let file = try fixture.export()
        let preview = try PracticeStore.previewPracticeReplacement(from: file, replacing: fixture.binding)
        #expect(!preview.isStartOver)
        #expect(preview.baseline == fixture.source.baseline)
        #expect(preview.summary.clients == 1)
        let other = PracticeSyncBinding(account: fixture.binding.account, practiceID: UUID(), generation: fixture.binding.generation)
        #expect(throws: PracticeSyncError.wrongPractice) {
            try PracticeStore.previewPracticeReplacement(from: file, replacing: other)
        }
    }

    @Test func startingOverPreparesAnEmptyReplacementWithoutEditingTheOpenPractice() throws {
        let fixture = try Fixture()
        let prepared = try fixture.current.prepareEmptyPracticeReplacement(replacing: fixture.binding)
        #expect(prepared.isStartOver)
        let replacement = try fixture.makeStore()
        let next = fixture.generation(2, baseline: prepared.baseline)
        try replacement.importInitialSyncDownload(.init(binding: next, baseline: prepared.baseline, laterOperations: []))
        #expect(prepared.summary.clients == 0 && prepared.summary.bookings == 0)
        #expect(try replacement.clients().isEmpty)
        #expect(try replacement.appointments().isEmpty)
        #expect(try replacement.standingSlots().isEmpty)
        #expect(try replacement.captureInitialSyncSource().practiceID == fixture.binding.practiceID)
        #expect(try fixture.current.appointments() == [fixture.visit])
    }

    @Test func startingOverEnablesPaymentTrackingInTheAdoptedWorkspace() throws {
        let fixture = try Fixture()
        let store = fixture.current
        try store.setTracksPayments(false)
        let prepared = try store.prepareEmptyPracticeReplacement(replacing: fixture.binding)
        #expect(try !store.workspaceSnapshot().tracksPayments)

        let target = fixture.generation(2, baseline: prepared.baseline, discardingUnsent: true)
        let head = PracticeSyncHeadRevision(head: .init(account: target.account, practiceID: target.practiceID,
            phase: .active(target.generation), highestAllocatedGeneration: target.generation.number,
            latestDisposition: .published(UUID())), changeTag: "Fake Start Over publication")
        let download = PracticeSyncDownload(binding: target, baseline: prepared.baseline, laterOperations: [])
        try store.adoptVerifiedReplacement(download, from: fixture.binding, authenticatedHead: head)

        let workspace = try store.workspaceSnapshot()
        #expect(workspace.tracksPayments)
        #expect(workspace.profiles.isEmpty)
        #expect(workspace.appointments.isEmpty)
    }

    @Test func preparesOnlyTheSelectedVerifiedBackup() throws {
        let fixture = try Fixture()
        let saved = try fixture.original.move(appointmentID: fixture.visit.id, to: fixture.time(minute: 600))
        let selectedBaseline = try fixture.original.captureInitialSyncSource().baseline
        let file = try fixture.export()
        let bytes = try Data(contentsOf: file)
        let moved = try fixture.current.move(appointmentID: fixture.visit.id, to: fixture.time(minute: 720))
        let pending = try fixture.current.pendingBookingSyncOperations(for: fixture.binding)
        let currentBaseline = try fixture.current.captureInitialSyncSource().baseline

        let prepared = try fixture.current.preparePracticeReplacement(from: file, replacing: fixture.binding)

        #expect(prepared.binding == fixture.binding)
        #expect(prepared.baseline == selectedBaseline)
        #expect(prepared.baseline.digest != fixture.binding.generation.baselineDigest)
        #expect(prepared.baseline != currentBaseline)
        #expect(prepared.summary.clients == 1 && prepared.summary.bookings == 1)
        let replacement = try fixture.makeStore()
        let next = fixture.generation(2, baseline: prepared.baseline)
        try replacement.importInitialSyncDownload(.init(binding: next, baseline: prepared.baseline, laterOperations: []))
        #expect(try replacement.appointments() == [saved])
        #expect(try replacement.calendarSessionNotes(for: [saved], proposals: []).current[saved.id]?.text == "Backup note")

        #expect(try fixture.current.appointments() == [moved])
        #expect(try fixture.current.pendingBookingSyncOperations(for: fixture.binding) == pending)
        #expect(try fixture.current.lastVerifiedBackup() == nil)
        #expect(try fixture.current.syncInitializationStore.initializationState(for: fixture.binding.account).acceptedBinding == fixture.binding)
        #expect(try Data(contentsOf: file) == bytes)
    }

    @Test func refusesADifferentPracticeAndADamagedSelectedFile() throws {
        let fixture = try Fixture()
        let other = try fixture.makeStore()
        _ = try other.addClient(name: "Robin Example")
        let different = try fixture.export(other, name: "Other.json")
        let differentBytes = try Data(contentsOf: different)
        #expect(throws: PracticeSyncError.wrongPractice) {
            try fixture.current.preparePracticeReplacement(from: different, replacing: fixture.binding)
        }

        let selected = try fixture.export()
        let backup = try String(contentsOf: selected, encoding: .utf8)
        let damaged = Data(backup.replacingOccurrences(of: "Backup note", with: "Changed note").utf8)
        #expect(damaged != Data(backup.utf8))
        try damaged.write(to: selected)
        #expect(throws: PracticeBackupError.damaged) {
            try fixture.current.preparePracticeReplacement(from: selected, replacing: fixture.binding)
        }
        #expect(try Data(contentsOf: different) == differentBytes)
        #expect(try Data(contentsOf: selected) == damaged)
        #expect(try fixture.current.captureInitialSyncSource().baseline == fixture.source.baseline)
    }

    @Test func preservesARecurringAttendeePlanFromTheSelectedBackup() throws {
        let fixture = try Fixture()
        let plan = try fixture.original.previewScheduledDropIn(slotID: fixture.slot.id, person: .guest,
            startDate: fixture.visit.time.civilDate, ending: .visits(2), id: UUID())
        try fixture.original.saveScheduledDropIn(plan)
        let file = try fixture.export()
        let bytes = try Data(contentsOf: file)

        let prepared = try fixture.current.preparePracticeReplacement(from: file, replacing: fixture.binding)
        let replacement = try fixture.makeStore()
        let next = fixture.generation(2, baseline: prepared.baseline)
        try replacement.importInitialSyncDownload(.init(binding: next, baseline: prepared.baseline, laterOperations: []))
        #expect(try replacement.scheduledDropInPlans(for: fixture.slot.seriesID).map(\.id) == [plan.id])
        #expect(try Data(contentsOf: file) == bytes)
        #expect(try fixture.original.scheduledDropInPlans(for: fixture.slot.seriesID).map(\.id) == [plan.id])
        #expect(try fixture.current.captureInitialSyncSource().baseline == fixture.source.baseline)
    }

    @Test func checksExactAcceptedIdentityBeforeReadingTheFile() throws {
        let fixture = try Fixture()
        let missing = fixture.directory.appending(path: "Missing.json")
        let account = fixture.binding.account
        let differentIdentity = PracticeSyncAccount(containerIdentifier: account.containerIdentifier,
            environment: account.environment, userRecordName: "Other Example Account")
        let otherAccount = PracticeSyncBinding(account: differentIdentity,
            practiceID: fixture.binding.practiceID, generation: fixture.binding.generation)
        let otherPractice = PracticeSyncBinding(account: account, practiceID: UUID(), generation: fixture.binding.generation)
        let otherZone = fixture.generation(1, baseline: fixture.source.baseline)
        let otherGeneration = fixture.generation(2, baseline: fixture.source.baseline)

        #expect(throws: PracticeSyncError.wrongAccount) {
            try fixture.current.preparePracticeReplacement(from: missing, replacing: otherAccount)
        }
        #expect(throws: PracticeSyncError.wrongPractice) {
            try fixture.current.preparePracticeReplacement(from: missing, replacing: otherPractice)
        }
        for mismatch in [otherZone, otherGeneration] {
            #expect(throws: PracticeSyncError.headChanged) {
                try fixture.current.preparePracticeReplacement(from: missing, replacing: mismatch)
            }
        }
        #expect(throws: PracticeSyncError.headChanged) {
            try fixture.original.preparePracticeReplacement(from: missing, replacing: fixture.binding)
        }
    }

    @Test func detectsAChangedAcceptedBindingDuringPreparation() throws {
        let fixture = try Fixture()
        let file = try fixture.export()
        let bytes = try Data(contentsOf: file)
        let new = fixture.generation(2, baseline: fixture.source.baseline)
        #expect(throws: PracticeSyncError.headChanged) {
            try fixture.current.preparePracticeReplacement(replacing: fixture.binding) { temporary in
                let preview = try temporary.previewRestore(from: file)
                // Simulate another writer adopting a newer binding during the read.
                let replacement = try JSONEncoder().encode(PracticeSyncInitializationState(acceptedBinding: new))
                try fixture.current.db.write {
                    try $0.execute(sql: "UPDATE practice_sync_state SET state = ? WHERE id = 1", arguments: [replacement])
                }
                return preview
            }
        }
        #expect(try fixture.current.syncInitializationStore.initializationState(for: new.account).acceptedBinding == new)
        #expect(try fixture.current.appointments() == [fixture.visit])
        #expect(try Data(contentsOf: file) == bytes)
    }

    private final class Fixture {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let original: PracticeStore
        let current: PracticeStore
        let source: PracticeSyncSource
        let binding: PracticeSyncBinding
        let visit: Appointment
        let slot: StandingSlot
        private let clock: Date
        private static let zone = TimeZone(identifier: "America/Vancouver")!

        init() throws {
            let first = try AppointmentTime(civilDate: "2026-12-03", minuteOfDay: 540, zone: Self.zone, duration: 60)
            let clock = first.start.addingTimeInterval(-86_400)
            self.clock = clock
            let original = try PracticeStore(inMemoryWith: Self.zone, now: { clock })
            let current = try PracticeStore(inMemoryWith: .gmt, now: { clock })
            let client = try original.addClient(name: "Avery Example")
            let slot = try original.addStandingSlot(clientID: client.id, startingAt: first)
            let visit = try original.bookStandingVisit(slotID: slot.id, on: first.start)
            try original.saveSessionNote("Backup note", for: visit.id, expectedRevisionID: nil)
            let source = try original.captureInitialSyncSource()
            let account = PracticeSyncAccount(containerIdentifier: "iCloud.dev.slotit.ReplacementTest",
                                              environment: .development, userRecordName: "Fake Owner")
            let generation = PracticeSyncGeneration(number: 1, zone: PracticeSyncZoneID(ownerName: account.userRecordName),
                                                    baseline: source.baseline)
            let binding = PracticeSyncBinding(account: account, practiceID: source.practiceID, generation: generation)
            try current.importInitialSyncDownload(.init(binding: binding, baseline: source.baseline, laterOperations: []))
            self.original = original
            self.current = current
            self.slot = slot
            self.visit = visit
            self.source = source
            self.binding = binding
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }

        deinit { try? FileManager.default.removeItem(at: directory) }

        func makeStore() throws -> PracticeStore {
            try PracticeStore(inMemoryWith: .gmt, now: { [clock] in clock })
        }

        func time(minute: Int) throws -> AppointmentTime {
            try AppointmentTime(civilDate: visit.time.civilDate, minuteOfDay: minute, zone: Self.zone, duration: 60)
        }

        func generation(_ number: Int, baseline: PracticeSyncBaseline,
                        discardingUnsent: Bool = false) -> PracticeSyncBinding {
            let zone = PracticeSyncZoneID(ownerName: binding.account.userRecordName)
            let generation = PracticeSyncGeneration(number: number, zone: zone, baseline: baseline,
                discardUnsentThroughGeneration: discardingUnsent ? binding.generation.number : nil)
            return PracticeSyncBinding(account: binding.account, practiceID: binding.practiceID, generation: generation)
        }

        func export(_ store: PracticeStore? = nil, name: String = "Selected.json") throws -> URL {
            let file = directory.appending(path: name)
            _ = try (store ?? original).exportBackup(to: file)
            return file
        }
    }
}
