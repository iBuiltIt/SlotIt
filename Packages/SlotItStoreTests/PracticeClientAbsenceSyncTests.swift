import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
import Testing

@Suite struct PracticeClientAbsenceSyncTests {
    @Test func editsAndExactIntentsRollBackTogetherAndOnlyTheMatchingAcknowledgmentClears() throws {
        let fixture = try Fixture()
        let store = try fixture.peer()
        let id = UUID()
        try store.db.write { try $0.execute(sql: """
            CREATE TRIGGER interrupt_absence BEFORE INSERT ON practice_sync_client_absence_outbox
            BEGIN SELECT RAISE(ABORT, 'test interruption'); END;
            """) }
        #expect(throws: DatabaseError.self) {
            try store.saveClientAbsence(clientID: fixture.client.id, firstDate: "2026-03-08", lastDate: "2026-03-08", id: id)
        }
        #expect(try store.clientAbsences(for: fixture.client.id).isEmpty)
        #expect(try Fixture.rawPending(store).isEmpty)
        try store.db.write { try $0.execute(sql: "DROP TRIGGER interrupt_absence") }

        let saved = try store.saveClientAbsence(clientID: fixture.client.id, firstDate: "2026-03-08", lastDate: "2026-03-08", id: id)
        #expect(try store.saveClientAbsence(clientID: fixture.client.id, firstDate: "2026-03-08", lastDate: "2026-03-08", id: id) == saved)
        let partial = try store.saveClientAbsence(clientID: fixture.client.id, civilDate: "2026-03-08", localMinutes: 1380..<1440)
        let pending = try store.pendingClientAbsenceSyncOperations(for: fixture.binding)
        #expect(pending.map(\.operation.id) == [id, partial.id])
        let whole = try #require(pending.first)
        let last = try #require(pending.last)
        let otherGeneration = fixture.alternateBinding()
        #expect(throws: PracticeSyncError.headChanged) {
            try store.acknowledgeClientAbsenceSyncOperations([whole.address, otherGeneration.address(for: last.operation.id)], for: fixture.binding)
        }
        #expect(try store.pendingClientAbsenceSyncOperations(for: fixture.binding) == pending)
        try store.acknowledgeClientAbsenceSyncOperations([whole.address, whole.address], for: fixture.binding)
        #expect(try store.pendingClientAbsenceSyncOperations(for: fixture.binding) == [last])
        #expect(try Fixture.variants(whole, in: store) == [whole])

        let receiver = try fixture.peer()
        try receiver.applyReceivedClientAbsenceSyncOperations([last, whole, last], for: fixture.binding)
        #expect(try receiver.clientAbsences(for: fixture.client.id) == [saved, partial])
        #expect(saved.absence.interval.upperBound.timeIntervalSince(saved.absence.interval.lowerBound) == 23 * 3600)
        #expect(partial.absence.interval.upperBound == saved.absence.interval.upperBound)
        #expect(try Fixture.rawPending(receiver).isEmpty)
    }

    @Test func withdrawalWaitsAcrossReopenForItsClientAndExactAddition() throws {
        let fixture = try Fixture()
        let author = try fixture.peer()
        let client = try author.addClient(name: "Robin Example")
        let profile = try #require(try author.pendingProfileSyncOperations(for: fixture.binding).first)
        let added = try author.saveClientAbsence(clientID: client.id, civilDate: "2026-03-09", localMinutes: 720..<780)
        try author.withdrawClientAbsence(id: added.id)
        try author.withdrawClientAbsence(id: added.id)
        #expect(try author.pendingClientAbsenceSyncOperations(for: fixture.binding).isEmpty)
        try author.acknowledgeProfileSyncOperations([profile.address], for: fixture.binding)
        let pending = try author.pendingClientAbsenceSyncOperations(for: fixture.binding)
        #expect(pending.count == 2)
        let addition = try #require(pending.first)
        let withdrawal = try #require(pending.last)
        let exact = Fixture.withPayload(String(withdrawal.operation.payloadJSON.dropLast()) + #", "futureOptional":1.0000000000000007}"#,
                                        for: withdrawal)
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "absence.sqlite")
        do {
            let receiver = try fixture.peer(at: url)
            try receiver.applyReceivedClientAbsenceSyncOperations([exact, exact], for: fixture.binding)
            #expect(try Fixture.variants(exact, in: receiver) == [exact])
            #expect(try Fixture.stored(exact.operation.id, in: receiver) == nil)
        }
        let receiver = try PracticeStore(url: url, now: Fixture.now)
        try receiver.applyReceivedClientAbsenceSyncOperations([addition], for: fixture.binding)
        #expect(try Fixture.stored(addition.operation.id, in: receiver) == nil)
        try receiver.applyReceivedProfileSyncOperations([profile], for: fixture.binding)
        try receiver.applyReceivedClientAbsenceSyncOperations([], for: fixture.binding)
        #expect(try Fixture.stored(addition.operation.id, in: receiver) != nil)
        #expect(try Fixture.stored(exact.operation.id, in: receiver)?.change == .withdrawAbsence(added.id))
        #expect(try receiver.clientAbsences(for: client.id).isEmpty)
        #expect(try Fixture.variants(exact, in: receiver) == [exact])
        #expect(try Fixture.rawPending(receiver).isEmpty)
    }

    @Test(arguments: [false, true])
    func concurrentWithdrawalsPreserveBothIDsAndBookingReviewInEitherDeliveryOrder(bookingFirst: Bool) throws {
        let fixture = try Fixture()
        let left = try fixture.peer()
        let right = try fixture.peer()
        let author = try fixture.peer()
        let receiver = try fixture.peer()
        let day = fixture.slot.firstTime
        let booking = try author.bookStandingVisit(slotID: fixture.slot.id, on: day.start)
        let bookingEntries = try author.pendingBookingSyncOperations(for: fixture.binding)
        let original = try left.saveClientAbsence(clientID: fixture.client.id, firstDate: day.civilDate, lastDate: "2026-03-14")
        let other = try left.saveClientAbsence(clientID: fixture.client.id, civilDate: day.civilDate, localMinutes: 720..<750)
        let additions = try left.pendingClientAbsenceSyncOperations(for: fixture.binding)
        try left.acknowledgeClientAbsenceSyncOperations(additions.map(\.address), for: fixture.binding)
        try right.applyReceivedClientAbsenceSyncOperations(additions, for: fixture.binding)

        if bookingFirst { try receiver.applyReceivedBookingSyncOperations(bookingEntries, for: fixture.binding) }
        try receiver.applyReceivedClientAbsenceSyncOperations(additions, for: fixture.binding)
        if !bookingFirst { try receiver.applyReceivedBookingSyncOperations(bookingEntries, for: fixture.binding) }
        #expect(try receiver.appointmentsNeedingAbsenceReview() == [booking])
        #expect(try receiver.appointments() == [booking])
        let next = try AppointmentTime(civilDate: "2026-03-14", minuteOfDay: 720, zone: Fixture.zone, duration: 60)
        #expect(try receiver.projectedStandingVisits(on: next.start).isEmpty)

        try left.withdrawClientAbsence(id: original.id)
        try right.withdrawClientAbsence(id: original.id)
        let first = try #require(try left.pendingClientAbsenceSyncOperations(for: fixture.binding).first)
        let second = try #require(try right.pendingClientAbsenceSyncOperations(for: fixture.binding).first)
        #expect(first.operation.id != second.operation.id)
        try receiver.applyReceivedClientAbsenceSyncOperations(bookingFirst ? [first, second] : [second, first], for: fixture.binding)
        #expect(try Fixture.stored(first.operation.id, in: receiver)?.change == .withdrawAbsence(original.id))
        #expect(try Fixture.stored(second.operation.id, in: receiver)?.change == .withdrawAbsence(original.id))
        #expect(try receiver.clientAbsences(for: fixture.client.id) == [other])
        #expect(try receiver.appointmentsNeedingAbsenceReview() == [booking])
        #expect(try receiver.projectedStandingVisits(on: next.start).map(\.slot.id) == [fixture.slot.id])

        try right.withdrawClientAbsence(id: other.id)
        let last = try #require(try right.pendingClientAbsenceSyncOperations(for: fixture.binding).last)
        try receiver.applyReceivedClientAbsenceSyncOperations([last], for: fixture.binding)
        #expect(try receiver.appointmentsNeedingAbsenceReview().isEmpty)
        #expect(try receiver.appointments() == [booking])
        #expect(try Fixture.rawPending(receiver).isEmpty)

        let snapshot = try receiver.captureInitialSyncSource()
        let restoredBinding = PracticeSyncBinding(account: fixture.binding.account, practiceID: snapshot.practiceID,
            generation: .init(number: 2, zone: .init(ownerName: fixture.binding.account.userRecordName), baseline: snapshot.baseline))
        let contents = PracticeSyncZoneContents(manifest: .init(binding: restoredBinding), operations: snapshot.baseline.operations.map {
            PracticeSyncStoredOperation(operation: $0, address: restoredBinding.address(for: $0.id), isBaseline: true)
        })
        let restored = try PracticeStore(inMemoryWith: .gmt, now: Fixture.now)
        try restored.importInitialSyncBaseline(contents, for: restoredBinding)
        #expect(try restored.clientAbsences(for: fixture.client.id).isEmpty)
        #expect(try Fixture.stored(first.operation.id, in: restored)?.change == .withdrawAbsence(original.id))
        #expect(try Fixture.stored(second.operation.id, in: restored)?.change == .withdrawAbsence(original.id))
    }

    @Test func rejectedScopeAndWrongTargetsLeaveNoReceiptAndNoPartialApply() throws {
        let fixture = try Fixture()
        let receiver = try fixture.peer()
        let absence = try receiver.saveClientAbsence(clientID: fixture.client.id, firstDate: "2026-03-07", lastDate: "2026-03-07")
        try receiver.setWeeklyAvailability(WeeklyAvailability(weekday: 7, window: 480..<1200), for: fixture.client.id)
        let weekly = try #require(try receiver.pendingPracticeSyncOperations(for: fixture.binding, includesClientProfiles: false)
            .first { $0.operation.recordType == PracticeWeeklyScheduleSyncRevision.availabilityType })
        #expect(throws: PracticeSyncImportError.unsupportedStream(weekly.operation.recordType)) {
            try receiver.applyReceivedClientAbsenceSyncOperations([weekly], for: fixture.binding)
        }
        let rejected: [(client: UUID, target: UUID)] = [(fixture.other.id, absence.id), (fixture.client.id, weekly.operation.id)]
        for (client, target) in rejected {
            let removal = try fixture.entry(client, change: .withdrawAbsence(target))
            let addition = try fixture.entry(client, change: .addAbsence(firstDate: "2026-03-09", lastDate: "2026-03-09"))
            #expect(throws: PracticeSyncImportError.unsupportedPayload) {
                try receiver.applyReceivedClientAbsenceSyncOperations([addition, removal], for: fixture.binding)
            }
            #expect(try Fixture.variants(removal, in: receiver).isEmpty)
            #expect(try Fixture.variants(addition, in: receiver).isEmpty)
        }
        let valid = try fixture.entry(fixture.client.id, change: .withdrawAbsence(absence.id))
        #expect(throws: PracticeSyncError.wrongAccount) {
            try receiver.applyReceivedClientAbsenceSyncOperations([valid], for: fixture.alternateBinding(otherAccount: true))
        }
        #expect(throws: PracticeSyncError.headChanged) {
            try receiver.applyReceivedClientAbsenceSyncOperations([valid], for: fixture.alternateBinding())
        }
        let wrongZone = PracticeSyncStoredOperation(operation: valid.operation,
            address: fixture.alternateBinding().address(for: valid.operation.id), isBaseline: false)
        #expect(throws: PracticeSyncError.headChanged) {
            try receiver.applyReceivedClientAbsenceSyncOperations([wrongZone], for: fixture.binding)
        }
        #expect(try Fixture.variants(valid, in: receiver).isEmpty)
    }

    @Test func divergentBytesAreRetainedAndCannotAcknowledgeAnAbsenceOrApplyItsWithdrawal() throws {
        let fixture = try Fixture()
        let receiver = try fixture.peer()
        let absence = try receiver.saveClientAbsence(clientID: fixture.client.id, firstDate: "2026-03-07", lastDate: "2026-03-07")
        let exact = try #require(try receiver.pendingClientAbsenceSyncOperations(for: fixture.binding).first)
        let rival = Fixture.withPayload(String(exact.operation.payloadJSON.dropLast()) + #", "futureOptional":true}"#, for: exact)
        let removal = try fixture.entry(fixture.client.id, change: .withdrawAbsence(absence.id))
        try receiver.applyReceivedClientAbsenceSyncOperations([removal, rival], for: fixture.binding)
        #expect(Set(try Fixture.variants(exact, in: receiver).map(\.operation.payloadJSON)) == [exact.operation.payloadJSON, rival.operation.payloadJSON])
        try receiver.acknowledgeClientAbsenceSyncOperations([exact.address], for: fixture.binding)
        #expect(try receiver.pendingClientAbsenceSyncOperations(for: fixture.binding).isEmpty)
        #expect(try Fixture.rawPending(receiver) == [absence.id])
        #expect(try receiver.clientAbsences(for: fixture.client.id) == [absence])
        #expect(try Fixture.stored(removal.operation.id, in: receiver) == nil)
    }

    @Test func withdrawalOfAnUnenrolledPendingAdditionRemainsLocal() throws {
        let fixture = try Fixture()
        let store = try fixture.peer()
        let target = UUID()
        try store.db.write { db in
            try ClientScheduleRecords.insert(.addAbsence(firstDate: "2026-03-07", lastDate: "2026-03-07"),
                                             clientID: fixture.client.id, id: target, in: db)
            try db.execute(sql: "INSERT INTO client_schedule_outbox VALUES (?)", arguments: [target])
        }
        try store.withdrawClientAbsence(id: target)
        #expect(try store.pendingClientAbsenceSyncOperations(for: fixture.binding).isEmpty)
        #expect(try Fixture.rawPending(store).count == 2)
        #expect(try store.clientAbsences(for: fixture.client.id).isEmpty)
    }

    @Test func mixedReplayProjectsPreviouslyStagedAbsenceAndBookingAfterTheProfile() throws {
        let fixture = try Fixture()
        let delivery = try fixture.mixedDelivery()
        let receiver = try fixture.peer()
        try receiver.applyReceivedPracticeSyncOperations([delivery.absence, delivery.booking], for: fixture.binding)
        #expect(try Fixture.variants(delivery.absence, in: receiver) == [delivery.absence])
        #expect(try Fixture.stored(delivery.absence.operation.id, in: receiver) == nil)
        #expect(try receiver.appointments().isEmpty)

        try receiver.applyReceivedPracticeSyncOperations([delivery.profile], for: fixture.binding)
        #expect(try receiver.clientAbsences(for: delivery.visit.client.id) == [delivery.savedAbsence])
        #expect(try receiver.appointments() == [delivery.visit])
        #expect(try receiver.appointmentsNeedingAbsenceReview() == [delivery.visit])
        try receiver.applyReceivedPracticeSyncOperations([delivery.absence, delivery.booking, delivery.profile], for: fixture.binding)
        #expect(try receiver.clientAbsences(for: delivery.visit.client.id) == [delivery.savedAbsence])
        #expect(try Fixture.variants(delivery.absence, in: receiver) == [delivery.absence])
        #expect(try Fixture.rawPending(receiver).isEmpty)
    }

    @Test(arguments: [false, true])
    func sameIDAcrossStreamsHoldsBothExactReceiptsBeforeProjection(collisionWithProfile: Bool) throws {
        let fixture = try Fixture()
        let delivery = try fixture.mixedDelivery()
        let other = collisionWithProfile ? delivery.profile : delivery.booking
        let collision = PracticeSyncOperation(id: other.operation.id, recordType: delivery.absence.operation.recordType,
                                              payloadJSON: delivery.absence.operation.payloadJSON)
        let absence = PracticeSyncStoredOperation(operation: collision, address: other.address, isBaseline: false)
        let receiver = try fixture.peer()
        try receiver.applyReceivedPracticeSyncOperations([absence, delivery.booking, delivery.profile], for: fixture.binding)
        let variants = try Fixture.variants(other, in: receiver)
        #expect(variants.count == 2 && variants.contains(absence) && variants.contains(other))
        #expect(try receiver.bookingSyncCollisionCount(for: fixture.binding) == 1)
        #expect(try Fixture.stored(collision.id, in: receiver) == nil)
        #expect(try receiver.clientAbsences(for: delivery.visit.client.id).isEmpty)
        #expect(try receiver.clients().map(\.id).contains(delivery.visit.client.id) == !collisionWithProfile)
        #expect(try receiver.db.read { try BookingRecords.operations(in: $0).isEmpty })
        #expect(try receiver.appointments().isEmpty)
    }

    @Test func aMaterializedCrossStreamIDWithoutOrdinaryEvidenceIsRejected() throws {
        let fixture = try Fixture()
        let receiver = try fixture.peer()
        let oldProfile = try receiver.clientProfile(id: fixture.client.id)
        let absence = try fixture.entry(fixture.client.id, change: .addAbsence(firstDate: "2026-03-09", lastDate: "2026-03-09"),
                                        id: oldProfile.revisionID)
        let other = try fixture.entry(fixture.client.id, change: .addAbsence(firstDate: "2026-03-10", lastDate: "2026-03-10"))
        #expect(throws: PracticeSyncError.operationIdentityCollision) {
            try receiver.applyReceivedPracticeSyncOperations([other, absence], for: fixture.binding)
        }
        #expect(try receiver.clientProfile(id: fixture.client.id) == oldProfile)
        #expect(try receiver.clientAbsences(for: fixture.client.id).isEmpty)
        #expect(try Fixture.variants(absence, in: receiver).isEmpty)
        #expect(try Fixture.variants(other, in: receiver).isEmpty)
    }

    @Test func aMaterializedBookingKeepsItsOriginalHistoryWhenAnAbsenceReusesItsID() throws {
        let fixture = try Fixture()
        let delivery = try fixture.mixedDelivery()
        let receiver = try fixture.peer()
        try receiver.applyReceivedPracticeSyncOperations([delivery.booking, delivery.profile], for: fixture.binding)
        let original = try receiver.db.read { try BookingRecords.operations(in: $0) }
        #expect(original.count == 1)
        let absence = try fixture.entry(delivery.visit.client.id,
            change: .addAbsence(firstDate: "2026-03-09", lastDate: "2026-03-09"), id: delivery.booking.operation.id)
        try receiver.applyReceivedPracticeSyncOperations([absence], for: fixture.binding)
        let variants = try Fixture.variants(absence, in: receiver)
        #expect(variants.count == 2 && variants.contains(absence) && variants.contains(delivery.booking))
        #expect(try receiver.bookingSyncCollisionCount(for: fixture.binding) == 1)
        #expect(try receiver.db.read { try BookingRecords.operations(in: $0) } == original)
        #expect(try receiver.clientAbsences(for: delivery.visit.client.id).isEmpty)
    }

    @Test func anInvalidWithdrawalRollsBackProfilesBookingsAndAbsencesTogether() throws {
        let fixture = try Fixture()
        let delivery = try fixture.mixedDelivery()
        let receiver = try fixture.peer()
        let removal = try fixture.entry(delivery.visit.client.id, change: .withdrawAbsence(delivery.booking.operation.id))
        let entries = [removal, delivery.absence, delivery.booking, delivery.profile]
        try receiver.saveBookingSyncCheckpoint(Data([1]), for: fixture.binding)
        #expect(throws: PracticeSyncImportError.unsupportedPayload) {
            try receiver.applyReceivedPracticeSyncOperations(entries, for: fixture.binding)
        }
        for entry in entries { #expect(try Fixture.variants(entry, in: receiver).isEmpty) }
        #expect(try receiver.appointments().isEmpty)
        #expect(try receiver.clients().map(\.id).contains(delivery.visit.client.id) == false)
        #expect(try receiver.clientAbsences(for: delivery.visit.client.id).isEmpty)
        #expect(try receiver.practiceSyncReplayBlockReason(for: fixture.binding) == .malformedPayload)
        #expect(try receiver.bookingSyncCheckpoint(for: fixture.binding) == Data([1]))
    }

    @Test func datedAbsenceReceiveIsAlwaysOnWhileSendAndAcknowledgmentRequireOptIn() throws {
        let fixture = try Fixture()
        let author = try fixture.peer()
        let receiver = try fixture.peer()
        let saved = try author.saveClientAbsence(clientID: fixture.client.id, firstDate: "2026-03-09", lastDate: "2026-03-09")
        let pending = try #require(try author.pendingClientAbsenceSyncOperations(for: fixture.binding).first)
        #expect(try author.pendingPracticeSyncOperations(for: fixture.binding, includesClientProfiles: true).isEmpty)
        #expect(try author.pendingPracticeSyncOperations(for: fixture.binding, includesClientProfiles: true, includesDatedAbsences: true) == [pending])
        try author.acknowledgePracticeSyncOperations([pending.address], for: fixture.binding)
        #expect(try author.pendingClientAbsenceSyncOperations(for: fixture.binding) == [pending])

        let foreignBinding = fixture.alternateBinding(otherAccount: true)
        let oldBinding = fixture.alternateBinding()
        #expect(throws: PracticeSyncError.wrongAccount) {
            try receiver.applyReceivedPracticeSyncOperations([pending], for: foreignBinding)
        }
        #expect(throws: PracticeSyncError.headChanged) {
            try receiver.applyReceivedPracticeSyncOperations([pending], for: oldBinding)
        }
        let wrongAddress = PracticeSyncStoredOperation(operation: pending.operation,
            address: oldBinding.address(for: pending.operation.id), isBaseline: false)
        #expect(throws: PracticeSyncError.headChanged) {
            try receiver.applyReceivedPracticeSyncOperations([pending, wrongAddress], for: fixture.binding)
        }
        #expect(try Fixture.variants(pending, in: receiver).isEmpty)
        #expect(throws: PracticeSyncError.headChanged) {
            try author.acknowledgePracticeSyncOperations([pending.address, wrongAddress.address], for: fixture.binding, includesDatedAbsences: true)
        }
        #expect(try author.pendingClientAbsenceSyncOperations(for: fixture.binding) == [pending])

        try receiver.applyReceivedPracticeSyncOperations([pending], for: fixture.binding)
        try author.acknowledgePracticeSyncOperations([pending.address, pending.address], for: fixture.binding, includesDatedAbsences: true)
        #expect(try author.pendingClientAbsenceSyncOperations(for: fixture.binding).isEmpty)
        #expect(try receiver.clientAbsences(for: fixture.client.id) == [saved])
        #expect(try Fixture.rawPending(receiver).isEmpty)
    }

    @Test func verifiedReceiptsClearOnlyExactDatedAbsenceIntentsWithTheStreamEnabled() throws {
        let fixture = try Fixture()
        let author = try fixture.peer()
        let saved = try author.saveClientAbsence(clientID: fixture.client.id, firstDate: "2026-03-09", lastDate: "2026-03-09")
        try author.withdrawClientAbsence(id: saved.id)
        let entries = try author.pendingClientAbsenceSyncOperations(for: fixture.binding)
        let add = try #require(entries.first)
        let withdrawal = try #require(entries.last)
        #expect(add.operation.id == saved.id && add != withdrawal)
        try author.acknowledgeVerifiedPracticeSyncOperations(entries, for: fixture.binding, includesSessionNotes: true)
        #expect(try Fixture.rawPending(author) == Set(entries.map(\.operation.id)))

        let alteredWithdrawal = PracticeSyncStoredOperation(operation: PracticeSyncOperation(id: withdrawal.operation.id,
            recordType: withdrawal.operation.recordType, payloadJSON: withdrawal.operation.payloadJSON + "\n"),
            address: withdrawal.address, isBaseline: false)
        #expect(throws: PracticeSyncError.operationIdentityCollision) {
            try author.acknowledgeVerifiedPracticeSyncOperations([add, alteredWithdrawal], for: fixture.binding,
                                                               includesDatedAbsences: true, includesSessionNotes: false)
        }
        #expect(try Fixture.rawPending(author) == Set(entries.map(\.operation.id)))

        try author.acknowledgeVerifiedPracticeSyncOperations([withdrawal, add, withdrawal], for: fixture.binding,
                                                           includesDatedAbsences: true, includesSessionNotes: false)
        #expect(try Fixture.rawPending(author).isEmpty)
        #expect(try author.clientAbsences(for: fixture.client.id).isEmpty)
    }

    @Test func verifiedInitialDownloadAppliesTheMixedTailAndKeepsTheExactAbsenceReceipt() throws {
        let fixture = try Fixture()
        let delivery = try fixture.mixedDelivery()
        let receiver = try PracticeStore(inMemoryWith: .gmt, now: Fixture.now)
        let download = PracticeSyncZoneContents(manifest: fixture.contents.manifest,
            operations: fixture.contents.operations + [delivery.absence, delivery.booking, delivery.profile])
        try receiver.importInitialSyncBaseline(download, for: fixture.binding)

        #expect(receiver.timeZone == Fixture.zone)
        #expect(try receiver.appointments() == [delivery.visit])
        #expect(try receiver.clientAbsences(for: delivery.visit.client.id) == [delivery.savedAbsence])
        #expect(try receiver.appointmentsNeedingAbsenceReview() == [delivery.visit])
        #expect(try Fixture.variants(delivery.absence, in: receiver) == [delivery.absence])
        #expect(try receiver.pendingPracticeSyncOperations(for: fixture.binding, includesClientProfiles: true, includesDatedAbsences: true).isEmpty)
    }

    @Test func theExactDatedAbsenceCanClearAnOlderBuildsCompatibilityBlock() throws {
        let fixture = try Fixture()
        let receiver = try fixture.peer()
        let exact = try fixture.entry(fixture.client.id, change: .addAbsence(firstDate: "2026-03-09", lastDate: "2026-03-09"))
        let unrelated = try fixture.entry(fixture.client.id, change: .addAbsence(firstDate: "2026-03-10", lastDate: "2026-03-10"))
        try receiver.saveBookingSyncCheckpoint(Data([1]), for: fixture.binding)
        try receiver.db.write { db in
            try PracticeBookingSyncEngineState.recordRejectedReplay([exact], stream: exact.operation.recordType, for: fixture.binding, in: db)
        }
        try receiver.applyReceivedPracticeSyncOperations([unrelated], for: fixture.binding)
        #expect(try receiver.isPracticeSyncReplayBlocked(for: fixture.binding))

        try receiver.applyReceivedPracticeSyncOperations([exact], for: fixture.binding)
        #expect(try !receiver.isPracticeSyncReplayBlocked(for: fixture.binding))
        #expect(try receiver.bookingSyncCheckpoint(for: fixture.binding) == Data([1]))
        #expect(try Fixture.variants(exact, in: receiver) == [exact])
        #expect(try receiver.clientAbsences(for: fixture.client.id).count == 2)
    }
}

private struct Fixture {
    static let zone = TimeZone(identifier: "America/Vancouver")!
    static func now() -> Date { Date(timeIntervalSince1970: 1_772_820_000) }

    let client: Client
    let other: Client
    let slot: StandingSlot
    let binding: PracticeSyncBinding
    let baseline: PracticeSyncBaseline
    let contents: PracticeSyncZoneContents

    init() throws {
        let original = try PracticeStore(inMemoryWith: Self.zone, now: Self.now)
        client = try original.addClient(name: "Casey Example")
        other = try original.addClient(name: "Taylor Example")
        let time = try AppointmentTime(civilDate: "2026-03-07", minuteOfDay: 720, zone: Self.zone, duration: 60)
        slot = try original.addStandingSlot(clientID: client.id, startingAt: time)
        let snapshot = try original.captureInitialSyncSource()
        let account = PracticeSyncAccount(containerIdentifier: "iCloud.dev.slotit.Fake", environment: .development, userRecordName: "FakeOwner")
        let binding = PracticeSyncBinding(account: account, practiceID: snapshot.practiceID, generation:
            .init(number: 1, zone: .init(ownerName: account.userRecordName), baseline: snapshot.baseline))
        self.binding = binding
        baseline = snapshot.baseline
        contents = PracticeSyncZoneContents(manifest: .init(binding: binding), operations: snapshot.baseline.operations.map {
            PracticeSyncStoredOperation(operation: $0, address: binding.address(for: $0.id), isBaseline: true)
        })
    }

    func peer(at url: URL? = nil) throws -> PracticeStore {
        let store = try url.map { try PracticeStore(url: $0, initialTimeZone: .gmt, now: Self.now) }
            ?? PracticeStore(inMemoryWith: .gmt, now: Self.now)
        try store.importInitialSyncBaseline(contents, for: binding)
        return store
    }

    func entry(_ clientID: UUID, change: ClientScheduleRecords.Change, id: UUID = UUID()) throws -> PracticeSyncStoredOperation {
        try #require(PracticeClientAbsenceSyncWire(clientID: clientID, change: change)).entry(id: id, binding: binding)
    }

    func mixedDelivery() throws -> (profile: PracticeSyncStoredOperation, booking: PracticeSyncStoredOperation,
                                     absence: PracticeSyncStoredOperation, visit: Appointment, savedAbsence: ClientAbsenceRecord) {
        let author = try peer()
        let newClient = try author.addClient(name: "Robin Example")
        let profile = try #require(try author.pendingProfileSyncOperations(for: binding).first)
        try author.acknowledgeProfileSyncOperations([profile.address], for: binding)
        let time = try AppointmentTime(civilDate: "2026-03-09", minuteOfDay: 660, zone: Self.zone, duration: 60)
        let visit = try author.book(clientID: newClient.id, at: time)
        let booking = try #require(try author.pendingBookingSyncOperations(for: binding).first)
        let saved = try author.saveClientAbsence(clientID: newClient.id, firstDate: time.civilDate, lastDate: time.civilDate)
        let absence = try #require(try author.pendingClientAbsenceSyncOperations(for: binding).first)
        return (profile, booking, absence, visit, saved)
    }

    func alternateBinding(otherAccount: Bool = false) -> PracticeSyncBinding {
        let account = otherAccount ? PracticeSyncAccount(containerIdentifier: binding.account.containerIdentifier,
            environment: .development, userRecordName: "OtherFakeOwner") : binding.account
        return PracticeSyncBinding(account: account, practiceID: binding.practiceID, generation:
            .init(number: 2, zone: .init(ownerName: account.userRecordName), baseline: baseline))
    }

    static func rawPending(_ store: PracticeStore) throws -> Set<UUID> {
        try store.db.read { try Set(UUID.fetchAll($0, sql: "SELECT op_id FROM client_schedule_outbox")) }
    }

    static func stored(_ id: UUID, in store: PracticeStore) throws -> ClientScheduleRecords.Operation? {
        try store.db.read { try ClientScheduleRecords.storedOperation(id, in: $0) }
    }

    static func variants(_ entry: PracticeSyncStoredOperation, in store: PracticeStore) throws -> [PracticeSyncStoredOperation] {
        try store.db.read { try PracticeBookingSync.variants(for: entry.operation.id, in: $0) }
    }

    static func withPayload(_ bytes: String, for entry: PracticeSyncStoredOperation) -> PracticeSyncStoredOperation {
        let operation = PracticeSyncOperation(id: entry.operation.id, recordType: entry.operation.recordType, payloadJSON: bytes)
        return PracticeSyncStoredOperation(operation: operation, address: entry.address, isBaseline: false)
    }
}
