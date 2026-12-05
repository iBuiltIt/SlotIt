import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
import Testing

@Suite struct PracticeWeeklyScheduleSyncTests {
    @Test func availabilityAndHoursRollBackWithTheirExactPendingIntents() throws {
        let fixture = try Fixture()
        let store = try fixture.peer()
        let initial = try store.weeklyAvailability(for: fixture.client.id)
        let new = try WeeklyAvailability(weekday: 4, window: 480..<1200, preference: 600..<780)
        try store.db.write { db in
            try db.execute(sql: """
                CREATE TRIGGER interrupt_availability BEFORE INSERT ON practice_sync_availability_outbox
                BEGIN SELECT RAISE(ABORT, 'test interruption'); END;
                CREATE TRIGGER interrupt_hours BEFORE INSERT ON practice_sync_hours_outbox
                BEGIN SELECT RAISE(ABORT, 'test interruption'); END;
                """)
        }
        #expect(throws: DatabaseError.self) { try store.setWeeklyAvailability(new, for: fixture.client.id) }
        #expect(throws: DatabaseError.self) { try store.setPracticeHours(weekday: 4, windows: []) }
        #expect(try store.weeklyAvailability(for: fixture.client.id) == initial)
        #expect(try store.practiceHours().windows(on: 4) == [480..<1320])
        #expect(try Fixture.intentIDs(in: store).isEmpty)
        #expect(try store.appointments() == [fixture.appointment])
        try store.db.write { try $0.execute(sql: "DROP TRIGGER interrupt_availability; DROP TRIGGER interrupt_hours") }

        try store.setWeeklyAvailability(new, for: fixture.client.id)
        try store.setPracticeHours(weekday: 4, windows: [])
        try store.setWeeklyAvailability(new, for: fixture.client.id)
        try store.setPracticeHours(weekday: 4, windows: [])
        let entries = try fixture.pending(store)
        #expect(entries.count == 2)
        let availability = try #require(entries.first { $0.operation.recordType == PracticeWeeklyScheduleSyncRevision.availabilityType })
        let hours = try #require(entries.first { $0.operation.recordType == PracticeWeeklyScheduleSyncRevision.hoursType })
        #expect(try PracticeWeeklyScheduleSyncRevision.decode(availability).predecessorID == fixture.availabilityRoot)
        #expect(try PracticeWeeklyScheduleSyncRevision.decode(hours).predecessorID == nil)
        #expect(try store.appointments() == [fixture.appointment])

        let stale = fixture.bindingForGeneration(2)
        #expect(throws: PracticeSyncError.headChanged) {
            let wrongGeneration = PracticeSyncStoredOperation(operation: hours.operation,
                address: stale.address(for: hours.operation.id), isBaseline: false)
            try store.acknowledgeVerifiedPracticeSyncOperations([availability, wrongGeneration],
                                                               for: fixture.binding, includesSessionNotes: false)
        }
        #expect(try fixture.pending(store) == entries)
        try store.acknowledgeVerifiedPracticeSyncOperations([availability, availability], for: fixture.binding, includesSessionNotes: false)
        #expect(try fixture.pending(store) == [hours])
        #expect(try Fixture.variants(availability, in: store) == [availability])
    }

    @Test func outOfOrderAvailabilityWaitsForItsClientAndPredecessorAcrossReopen() throws {
        let fixture = try Fixture()
        let author = try fixture.peer()
        let late = try author.addClientProfile(name: "Rowan Example")
        let profile = try #require(try author.pendingProfileSyncOperations(for: fixture.binding).first)
        let original = try WeeklyAvailability(weekday: 6, window: 540..<1140, preference: 900..<960)
        let revised = try WeeklyAvailability(weekday: 6, window: 600..<1260, preference: nil)
        try author.setWeeklyAvailability(original, for: late.client.id)
        try author.setWeeklyAvailability(revised, for: late.client.id)
        #expect(try fixture.pending(author).isEmpty)
        try author.acknowledgeProfileSyncOperations([profile.address], for: fixture.binding)
        try author.setPracticeHours(weekday: 3, windows: [510..<1050])
        try author.setPracticeHours(weekday: 3, windows: [600..<930])
        let pending = try fixture.pending(author)
        let availability = pending.filter { $0.operation.recordType == PracticeWeeklyScheduleSyncRevision.availabilityType }
        let hours = pending.filter { $0.operation.recordType == PracticeWeeklyScheduleSyncRevision.hoursType }
        let availabilityRoot = try #require(availability.first)
        let availabilityChild = try #require(availability.last)
        let hoursRoot = try #require(hours.first)
        let hoursChild = try #require(hours.last)
        #expect(try PracticeWeeklyScheduleSyncRevision.decode(availabilityChild).predecessorID == availabilityRoot.operation.id)
        #expect(try PracticeWeeklyScheduleSyncRevision.decode(hoursChild).predecessorID == hoursRoot.operation.id)
        let exact = Fixture.replacingPayload(in: availabilityChild, with:
            String(availabilityChild.operation.payloadJSON.dropLast()) + #", "futureOptional":1.0000000000000007}"#)

        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "schedule.sqlite")
        do {
            let receiver = try fixture.peer(at: url)
            try receiver.applyReceivedPracticeSyncOperations([exact, hoursChild, exact], for: fixture.binding)
            #expect(try receiver.practiceHours().windows(on: 3) == [480..<1320])
            #expect(try Fixture.variants(exact, in: receiver) == [exact])
        }
        let receiver = try PracticeStore(url: url, now: Fixture.now)
        try receiver.applyReceivedPracticeSyncOperations([availabilityRoot, hoursRoot], for: fixture.binding)
        #expect(try receiver.practiceHours().windows(on: 3) == [600..<930])
        #expect(try receiver.weeklyAvailability(for: late.client.id).isEmpty)
        try receiver.applyReceivedProfileSyncOperations([profile], for: fixture.binding)
        try receiver.applyReceivedPracticeSyncOperations([], for: fixture.binding)
        #expect(try receiver.weeklyAvailability(for: late.client.id) == [revised])
        #expect(try Fixture.variants(exact, in: receiver) == [exact])
        #expect(try Fixture.intentIDs(in: receiver).isEmpty)
    }

    @Test func competingWeekdaysRemainReviewableAfterAcknowledgmentWhileIndependentEditsApply() throws {
        let fixture = try Fixture()
        let left = try fixture.peer()
        let right = try fixture.peer()
        let third = try fixture.peer()
        let receiver = try fixture.peer()
        let a = try WeeklyAvailability(weekday: 4, window: 600..<900, preference: nil)
        let b = try WeeklyAvailability(weekday: 4, window: 750..<1200, preference: 900..<960)
        let independent = try WeeklyAvailability(weekday: 5, window: 600..<960, preference: nil)
        try left.setWeeklyAvailability(a, for: fixture.client.id)
        try right.setWeeklyAvailability(b, for: fixture.client.id)
        try third.setWeeklyAvailability(independent, for: fixture.client.id)
        try left.setPracticeHours(weekday: 4, windows: [])
        try right.setPracticeHours(weekday: 4, windows: [480..<900])
        let first = try fixture.pending(left)
        let second = try fixture.pending(right)
        let extra = try fixture.pending(third)
        try receiver.applyReceivedPracticeSyncOperations(second + extra + first, for: fixture.binding)
        #expect(try Set(receiver.weeklyScheduleConflicts().map(\.id.subject)) == [
            .clientAvailability(clientID: fixture.client.id, weekday: 4), .practiceHours(weekday: 4),
        ])
        #expect(try receiver.weeklyAvailability(for: fixture.client.id) == [fixture.availability, independent])
        #expect(try receiver.practiceHours().windows(on: 4) == [480..<1320])
        #expect(try receiver.appointments() == [fixture.appointment])
        for entry in first + second { #expect(try Fixture.variants(entry, in: receiver) == [entry]) }

        try left.applyReceivedPracticeSyncOperations(second, for: fixture.binding)
        try left.acknowledgeVerifiedPracticeSyncOperations(first, for: fixture.binding, includesSessionNotes: false)
        #expect(try fixture.pending(left).isEmpty)
        #expect(try Fixture.intentIDs(in: left).isEmpty)
        #expect(try left.weeklyAvailability(for: fixture.client.id) == [fixture.availability])
        #expect(throws: PracticeWeeklyScheduleSyncError.conflictingRevisions) {
            try left.setPracticeHours(weekday: 4, windows: [540..<1260])
        }
        try left.setPracticeHours(weekday: 5, windows: [540..<1260])
        #expect(try fixture.pending(left).count == 1)
    }

    @Test func aDateExceptionCannotBecomeAnAvailabilityPredecessor() throws {
        let fixture = try Fixture()
        let store = try fixture.peer()
        let event = try store.saveClientAbsence(clientID: fixture.client.id, firstDate: "2026-12-04", lastDate: "2026-12-04")
        let checked = try WeeklyAvailability(weekday: 4, window: 540..<1260, preference: nil)
        let forged = try PracticeWeeklyScheduleSyncRevision(id: UUID(), predecessorID: event.id,
            value: .availability(clientID: fixture.client.id, checked)).entry(binding: fixture.binding)
        #expect(throws: PracticeSyncImportError.unsupportedPayload) {
            try store.applyReceivedPracticeSyncOperations([forged], for: fixture.binding)
        }
        #expect(try Fixture.variants(forged, in: store).isEmpty)
        #expect(try store.weeklyAvailability(for: fixture.client.id) == [fixture.availability])
        #expect(try store.clientAbsences(for: fixture.client.id) == [event])
        #expect(try fixture.pending(store).isEmpty)
    }

    @Test func legacyPendingAvailabilityCannotBeRetargetedByAnIncomingEcho() throws {
        let fixture = try Fixture()
        let store = try fixture.peer()
        let earlier = try WeeklyAvailability(weekday: 4, window: 540..<1200, preference: nil)
        let legacy = PracticeWeeklyScheduleSyncRevision(id: UUID(), predecessorID: fixture.availabilityRoot,
                                                        value: .availability(clientID: fixture.client.id, earlier))
        try store.db.write { db in
            try legacy.insert(in: db)
            try db.execute(sql: "INSERT INTO client_schedule_outbox VALUES (?)", arguments: [legacy.id])
        }
        let echo = try legacy.entry(binding: fixture.binding)
        try store.applyReceivedPracticeSyncOperations([echo], for: fixture.binding)
        try store.acknowledgeVerifiedPracticeSyncOperations([echo], for: fixture.binding, includesSessionNotes: false)
        try store.setWeeklyAvailability(try WeeklyAvailability(weekday: 4, window: 570..<1050, preference: nil), for: fixture.client.id)
        #expect(try Fixture.intentIDs(in: store).count == 2)
        #expect(try fixture.pending(store).isEmpty)
        #expect(try Fixture.variants(echo, in: store) == [echo])
    }
}

private struct Fixture {
    let client: Client
    let appointment: Appointment
    let availability: WeeklyAvailability
    let availabilityRoot: UUID
    let contents: PracticeSyncZoneContents
    let binding: PracticeSyncBinding
    let baseline: PracticeSyncBaseline

    init() throws {
        let store = try PracticeStore(inMemoryWith: .gmt, now: Self.now)
        client = try store.addClient(name: "Taylor Example")
        availability = try WeeklyAvailability(weekday: 4, window: 540..<1200, preference: 630..<810)
        try store.setWeeklyAvailability(availability, for: client.id)
        availabilityRoot = try #require(try store.db.read {
            try UUID.fetchOne($0, sql: "SELECT id FROM client_schedule_op")
        })
        let time = try AppointmentTime(civilDate: "2026-12-02", minuteOfDay: 600, zone: .gmt, duration: 60)
        appointment = try store.book(clientID: client.id, at: time)
        let snapshot = try store.captureInitialSyncSource()
        baseline = snapshot.baseline
        let account = PracticeSyncAccount(containerIdentifier: "iCloud.dev.slotit.Test", environment: .development,
                                          userRecordName: "FakeOwner")
        let binding = PracticeSyncBinding(account: account, practiceID: snapshot.practiceID, generation:
            .init(number: 1, zone: .init(ownerName: account.userRecordName), baseline: snapshot.baseline))
        self.binding = binding
        contents = PracticeSyncZoneContents(manifest: .init(binding: binding), operations: snapshot.baseline.operations.map {
            PracticeSyncStoredOperation(operation: $0, address: binding.address(for: $0.id), isBaseline: true)
        })
    }

    static func now() -> Date { Date(timeIntervalSince1970: 1_796_202_000) }

    func peer(at url: URL? = nil) throws -> PracticeStore {
        let store: PracticeStore
        if let url { store = try PracticeStore(url: url, initialTimeZone: .gmt, now: Self.now) }
        else { store = try PracticeStore(inMemoryWith: .gmt, now: Self.now) }
        try store.importInitialSyncBaseline(contents, for: binding)
        return store
    }

    func pending(_ store: PracticeStore) throws -> [PracticeSyncStoredOperation] {
        try store.pendingPracticeSyncOperations(for: binding, includesClientProfiles: false)
            .filter { PracticeWeeklyScheduleSyncRevision.recordTypes.contains($0.operation.recordType) }
    }

    func bindingForGeneration(_ number: Int) -> PracticeSyncBinding {
        PracticeSyncBinding(account: binding.account, practiceID: binding.practiceID,
                            generation: .init(number: number, zone: .init(ownerName: binding.account.userRecordName), baseline: baseline))
    }

    static func variants(_ entry: PracticeSyncStoredOperation, in store: PracticeStore) throws -> [PracticeSyncStoredOperation] {
        try store.db.read { try PracticeBookingSync.variants(for: entry.operation.id, in: $0) }
    }

    static func intentIDs(in store: PracticeStore) throws -> Set<UUID> {
        try store.db.read { db in
            try Set(UUID.fetchAll(db, sql: """
                SELECT op_id FROM client_schedule_outbox UNION SELECT hours_op_id FROM practice_data_outbox WHERE hours_op_id IS NOT NULL
                """))
        }
    }

    static func replacingPayload(in entry: PracticeSyncStoredOperation, with payload: String) -> PracticeSyncStoredOperation {
        let operation = PracticeSyncOperation(id: entry.operation.id, recordType: entry.operation.recordType, payloadJSON: payload)
        return PracticeSyncStoredOperation(operation: operation, address: entry.address, isBaseline: false)
    }
}
