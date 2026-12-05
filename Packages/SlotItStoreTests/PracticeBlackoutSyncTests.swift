import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
import Testing

@Suite struct PracticeBlackoutSyncTests {
    @Test func oldSchemaMigrationKeepsTimedAllDayAndWithdrawnBlocksAndTheirForeignKeys() throws {
        let db = try DatabaseQueue()
        let timedID = UUID()
        let allDayID = UUID()
        let closedID = UUID()
        let oldWithdrawal = UUID()
        let newWithdrawal = UUID()
        let day = "2026-11-25"
        var details = TrainerBlock.Details()
        details.title = "Fake class"
        details.recordedAt = Fixture.now()
        let timed = try TrainerBlock(id: timedID, civilDate: day, localMinutes: 780..<840, zone: .gmt, details: details)
        let allDay = try TrainerBlock(id: allDayID, civilDate: "2026-11-26", localMinutes: 0..<1440, zone: .gmt)
        let closed = try TrainerBlock(id: closedID, civilDate: day, localMinutes: 600..<620, zone: .gmt)
        var migrator = DatabaseMigrator()
        migrator.registerMigration("trainer-block-records", migrate: TrainerBlockRecords.migrate)
        migrator.registerMigration("trainer-block-rules", migrate: TrainerBlockRecords.migrateRules)
        migrator.registerMigration(PracticeInitiatingReplacementHoldRecords.migration, migrate: PracticeInitiatingReplacementHoldRecords.migrate)
        migrator.registerMigration(PracticeBlackoutSync.migration, migrate: PracticeBlackoutSync.migrate)
        migrator.registerMigration(PracticeBlackoutSync.commandMigration, migrate: PracticeBlackoutSync.migrateCommands)
        try migrator.migrate(db, upTo: PracticeInitiatingReplacementHoldRecords.migration)
        try db.write { writer in
            try TrainerBlockRecords.insert(timed, in: writer)
            try writer.execute(sql: "INSERT INTO trainer_block_op (id, civil_date, start_minute, end_minute) VALUES (?, ?, 0, 1440)",
                               arguments: [allDayID, allDay.civilDate])
            try TrainerBlockRecords.insert(closed, in: writer)
            try TrainerBlockRecords.insertWithdrawal(oldWithdrawal, target: closedID, in: writer)
            for id in [timedID, allDayID, oldWithdrawal] {
                try writer.execute(sql: "INSERT INTO trainer_block_outbox VALUES (?)", arguments: [id])
            }
        }
        #expect(throws: DatabaseError.self) {
            try db.write { try TrainerBlockRecords.insertWithdrawal(newWithdrawal, target: closedID, in: $0) }
        }
        let oldDetails = try db.read { try Data.fetchOne($0, sql: "SELECT details FROM trainer_block_op WHERE id = ?", arguments: [timedID]) }

        try migrator.migrate(db)
        try db.write { writer in
            #expect(try Bool.fetchOne(writer, sql: "PRAGMA foreign_keys") == true)
            #expect(try TrainerBlockRecords.active(in: writer, zone: .gmt) == [timed, allDay])
            #expect(try Data.fetchOne(writer, sql: "SELECT details FROM trainer_block_op WHERE id = ?", arguments: [timedID]) == oldDetails)
            #expect(try Data.fetchOne(writer, sql: "SELECT details FROM trainer_block_op WHERE id = ?", arguments: [allDayID]) == nil)
            #expect(try Set(UUID.fetchAll(writer, sql: "SELECT op_id FROM trainer_block_outbox")) == [timedID, allDayID, oldWithdrawal])
            #expect(try writer.foreignKeys(on: "trainer_block_outbox").first?.destinationTable == "trainer_block_op")
            #expect(try writer.foreignKeys(on: "trainer_block_op").first?.destinationTable == "trainer_block_op")
            #expect(try writer.foreignKeys(on: PracticeBlackoutSync.table).first?.destinationTable == "trainer_block_outbox")
            try TrainerBlockRecords.insertWithdrawal(newWithdrawal, target: closedID, in: writer)
            try TrainerBlockRecords.withdraw(id: closedID, in: writer)
            #expect(try Fixture.withdrawals(of: closedID, in: writer) == [oldWithdrawal, newWithdrawal])
            try writer.checkForeignKeys()
            try writer.execute(sql: "INSERT INTO practice_initiating_replacement_hold VALUES (1, X'00')")
        }
        #expect(throws: DatabaseError.self) {
            try db.write { try $0.execute(sql: "INSERT INTO trainer_block_outbox VALUES (?)", arguments: [newWithdrawal]) }
        }
        #expect(throws: DatabaseError.self) {
            try db.write { try TrainerBlockRecords.insertWithdrawal(UUID(), target: UUID(), in: $0) }
        }
    }

    @Test(arguments: [false, true])
    func replayRetainsBothConcurrentWithdrawalsAcrossReopenAndBaselineRoundTrip(reverse: Bool) throws {
        let fixture = try Fixture()
        let left = try fixture.peer()
        let right = try fixture.peer()
        let timed = try TrainerBlock(civilDate: "2026-11-25", localMinutes: 750..<810, zone: .gmt, title: "Fake class")
        let review = try left.previewBlackout(timed)
        let saved = try left.saveBlackout(review)
        let addition = try #require(try left.pendingBlackoutSyncOperations(for: fixture.binding).first)
        try right.applyReceivedBlackoutSyncOperations([addition], for: fixture.binding)
        try left.withdrawTrainerBlock(id: saved.id)
        let leftIntents = try left.pendingBlackoutSyncOperations(for: fixture.binding)
        #expect(leftIntents.first == addition)
        let first = try #require(leftIntents.last)
        #expect(first != addition)
        try right.withdrawTrainerBlock(id: saved.id)
        let second = try #require(try right.pendingBlackoutSyncOperations(for: fixture.binding).first)
        #expect(first.operation.id != second.operation.id)
        let exactPayload = PracticeSyncOperation(id: second.operation.id, recordType: second.operation.recordType,
            payloadJSON: String(second.operation.payloadJSON.dropLast()) + #", "futureOptional":1.0000000000000007}"#)
        let exact = PracticeSyncStoredOperation(operation: exactPayload, address: second.address, isBaseline: false)

        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "closures.sqlite")
        let order = reverse ? [exact, first] : [first, exact]
        do {
            let receiver = try fixture.peer(at: url)
            try receiver.applyReceivedBlackoutSyncOperations(order, for: fixture.binding)
            #expect(try receiver.db.read { try Fixture.withdrawals(of: saved.id, in: $0).isEmpty })
        }
        let receiver = try PracticeStore(url: url, now: Fixture.now)
        try receiver.applyReceivedBlackoutSyncOperations([addition, addition] + order, for: fixture.binding)
        #expect(try receiver.trainerBlocks().isEmpty)
        #expect(try receiver.db.read { try Fixture.withdrawals(of: saved.id, in: $0) } == Set(order.map(\.operation.id)))
        #expect(try Fixture.variants(exact, in: receiver) == [exact])
        #expect(try receiver.appointments() == [fixture.booking])
        #expect(try receiver.appointmentsNeedingTrainerBlockReview().isEmpty)
        #expect(try Fixture.rawPending(receiver).isEmpty)

        let restored = try Fixture.restore(try receiver.captureInitialSyncSource(), account: fixture.binding.account, number: 2)
        #expect(try restored.trainerBlocks().isEmpty)
        #expect(try restored.db.read { try Fixture.withdrawals(of: saved.id, in: $0) } == Set(order.map(\.operation.id)))
        try restored.withdrawTrainerBlock(id: saved.id)
        #expect(try Fixture.rawPending(restored).isEmpty)
        #expect(try restored.appointments() == [fixture.booking])
    }

    @Test func delayedReplayUsesTheAuthorCutoffAndKeepsTheConfirmedBookingAndLedgerIntact() throws {
        let fixture = try Fixture()
        let author = try fixture.peer()
        let receiver = try fixture.peer(now: Fixture.later)
        let block = try TrainerBlock(civilDate: "2026-11-25", localMinutes: 750..<810, zone: .gmt, title: "Fake class")
        let saved = try author.saveBlackout(author.previewBlackout(block))
        let operation = try #require(try author.pendingBlackoutSyncOperations(for: fixture.binding).first)
        let ledgerBefore = try receiver.db.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM ledger_op") }
        try receiver.applyReceivedBlackoutSyncOperations([operation], for: fixture.binding)
        #expect(try receiver.trainerBlocks() == [saved])
        #expect(saved.details.recordedAt == Fixture.now())
        #expect(try receiver.appointmentsNeedingTrainerBlockReview() == [fixture.booking])
        #expect(try receiver.bookingStates().first?.phase == .confirmed)
        #expect(throws: ScheduleError.trainerBlocked) {
            try receiver.recordAttendance(AttendanceInput(.attended), appointmentID: fixture.booking.id)
        }
        #expect(try receiver.appointments() == [fixture.booking])
        #expect(try receiver.db.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM ledger_op") } == ledgerBefore)
    }

    @Test func mixedDeliveryRequiresAnOptInAndExactBlackoutReceipts() throws {
        let fixture = try Fixture()
        let author = try fixture.peer()
        let receiver = try fixture.peer()
        let saved = try author.saveTrainerBlock(civilDate: "2026-11-25", localMinutes: 750..<810)
        try author.withdrawTrainerBlock(id: saved.id)
        let entries = try author.pendingBlackoutSyncOperations(for: fixture.binding)
        let addition = try #require(entries.first)
        let withdrawal = try #require(entries.last)
        #expect(addition.operation.id == saved.id && addition != withdrawal)
        #expect(try author.pendingPracticeSyncOperations(for: fixture.binding, includesClientProfiles: true).isEmpty)
        #expect(try author.pendingPracticeSyncOperations(for: fixture.binding, includesClientProfiles: true,
                                                         includesDatedBlackouts: true) == entries)

        try receiver.applyReceivedPracticeSyncOperations([withdrawal, addition], for: fixture.binding)
        #expect(try receiver.trainerBlocks().isEmpty)
        for entry in entries { #expect(try Fixture.variants(entry, in: receiver) == [entry]) }
        try author.acknowledgeVerifiedPracticeSyncOperations(entries, for: fixture.binding, includesSessionNotes: true)
        #expect(try Fixture.rawPending(author) == Set(entries.map(\.operation.id)))

        let altered = PracticeSyncStoredOperation(operation: PracticeSyncOperation(id: withdrawal.operation.id,
            recordType: withdrawal.operation.recordType, payloadJSON: withdrawal.operation.payloadJSON + "\n"),
            address: withdrawal.address, isBaseline: false)
        #expect(throws: PracticeSyncError.operationIdentityCollision) {
            try author.acknowledgeVerifiedPracticeSyncOperations([addition, altered], for: fixture.binding,
                                                               includesDatedBlackouts: true, includesSessionNotes: false)
        }
        #expect(try Fixture.rawPending(author) == Set(entries.map(\.operation.id)))
        try author.acknowledgeVerifiedPracticeSyncOperations([withdrawal, addition, withdrawal], for: fixture.binding,
                                                           includesDatedBlackouts: true, includesSessionNotes: false)
        #expect(try Fixture.rawPending(author).isEmpty)
        #expect(try author.trainerBlocks().isEmpty)
    }

    @Test func localAndReceivedFailuresRollBackExactReceiptsAndProjectionTogether() throws {
        let fixture = try Fixture()
        let author = try fixture.peer()
        let receiver = try fixture.peer()
        let id = UUID()
        func interruptLocalIntent() throws {
            try author.db.write { try $0.execute(sql: """
                CREATE TRIGGER interrupt_blackout_intent BEFORE INSERT ON practice_sync_blackout_outbox
                BEGIN SELECT RAISE(ABORT, 'test interruption'); END;
                """) }
        }
        try interruptLocalIntent()
        #expect(throws: DatabaseError.self) {
            try author.saveTrainerBlock(civilDate: "2026-11-25", localMinutes: 750..<810, id: id)
        }
        #expect(try author.trainerBlocks().isEmpty)
        #expect(try Fixture.rawPending(author).isEmpty)
        try author.db.write { try $0.execute(sql: "DROP TRIGGER interrupt_blackout_intent") }
        let saved = try author.saveTrainerBlock(civilDate: "2026-11-25", localMinutes: 750..<810, id: id)
        #expect(try author.saveTrainerBlock(civilDate: "2026-11-25", localMinutes: 750..<810, id: id) == saved)
        try interruptLocalIntent()
        #expect(throws: DatabaseError.self) { try author.withdrawTrainerBlock(id: id) }
        #expect(try author.trainerBlocks() == [saved])
        #expect(try Fixture.rawPending(author) == [id])
        try author.db.write { try $0.execute(sql: "DROP TRIGGER interrupt_blackout_intent") }
        try author.withdrawTrainerBlock(id: id)
        try author.withdrawTrainerBlock(id: id)
        let pending = try author.pendingBlackoutSyncOperations(for: fixture.binding)
        #expect(pending.count == 2)
        try receiver.db.write { try $0.execute(sql: """
            CREATE TRIGGER interrupt_received_withdrawal BEFORE INSERT ON trainer_block_op
            WHEN NEW.withdraws_id IS NOT NULL BEGIN SELECT RAISE(ABORT, 'test interruption'); END;
            """) }
        #expect(throws: DatabaseError.self) { try receiver.applyReceivedBlackoutSyncOperations(Array(pending.reversed()), for: fixture.binding) }
        #expect(try receiver.trainerBlocks().isEmpty)
        for entry in pending { #expect(try Fixture.variants(entry, in: receiver).isEmpty) }
        try receiver.db.write { try $0.execute(sql: "DROP TRIGGER interrupt_received_withdrawal") }
        try receiver.applyReceivedBlackoutSyncOperations(Array(pending.reversed()), for: fixture.binding)
        #expect(try receiver.trainerBlocks().isEmpty)
        for entry in pending { #expect(try Fixture.variants(entry, in: receiver) == [entry]) }
        let first = try #require(pending.first)
        let last = try #require(pending.last)
        let wrongZone = fixture.nextBinding().address(for: last.operation.id)
        #expect(throws: PracticeSyncError.headChanged) {
            try author.acknowledgeBlackoutSyncOperations([first.address, wrongZone], for: fixture.binding)
        }
        #expect(try author.pendingBlackoutSyncOperations(for: fixture.binding) == pending)
        try author.acknowledgeBlackoutSyncOperations([first.address], for: fixture.binding)
        #expect(try author.pendingBlackoutSyncOperations(for: fixture.binding) == [last])
    }

    @Test(arguments: [false, true])
    func aMixedFetchKeepsTheBookingAndRequestsBlackoutReview(reverse: Bool) throws {
        let fixture = try Fixture()
        let source = try fixture.peer()
        let time = try AppointmentTime(civilDate: "2026-11-25", minuteOfDay: 780, zone: .gmt, duration: 60)
        let visit = try source.book(clientID: fixture.booking.client.id, at: time)
        let booking = try #require(try source.pendingBookingSyncOperations(for: fixture.binding).first)
        let block = try TrainerBlock(civilDate: time.civilDate, localMinutes: 810..<840, zone: .gmt, title: "Fake class")
        let saved = try source.saveBlackout(source.previewBlackout(block))
        let blackout = try #require(try source.pendingBlackoutSyncOperations(for: fixture.binding).first)
        let batch = reverse ? [blackout, booking] : [booking, blackout]

        let receiver = try PracticeStore(inMemoryWith: .gmt, now: Fixture.later)
        try receiver.importInitialSyncDownload(.init(binding: fixture.binding, baseline: fixture.source.baseline, laterOperations: batch))
        try receiver.applyReceivedPracticeSyncOperations(batch, for: fixture.binding)
        #expect(try receiver.trainerBlocks() == [saved])
        #expect(try receiver.appointments().map(\.id) == [fixture.booking.id, visit.id])
        #expect(try receiver.appointmentsNeedingTrainerBlockReview().map(\.id) == [visit.id])
        #expect(throws: ScheduleError.trainerBlocked) {
            try receiver.recordAttendance(.init(.attended), appointmentID: visit.id)
        }
        #expect(try Fixture.variants(blackout, in: receiver) == [blackout])
        #expect(try source.pendingPracticeSyncOperations(for: fixture.binding, includesClientProfiles: true) == [booking])
    }

    @Test func anEarlyWithdrawalOfABookingHoldsTheBatchWhenItsTargetArrives() throws {
        let fixture = try Fixture()
        let source = try fixture.peer()
        let time = try AppointmentTime(civilDate: "2026-11-25", minuteOfDay: 780, zone: .gmt, duration: 60)
        _ = try source.book(clientID: fixture.booking.client.id, at: time)
        let booking = try #require(try source.pendingBookingSyncOperations(for: fixture.binding).first)
        let withdrawal = try PracticeBlackoutSyncWire.entry(.withdraw(booking.operation.id), id: UUID(), binding: fixture.binding)
        let receiver = try fixture.peer()
        try receiver.applyReceivedPracticeSyncOperations([withdrawal], for: fixture.binding)
        #expect(throws: PracticeSyncImportError.unsupportedPayload) {
            try receiver.applyReceivedPracticeSyncOperations([booking], for: fixture.binding)
        }
        #expect(try receiver.appointments() == [fixture.booking])
        #expect(try receiver.trainerBlocks().isEmpty)
        #expect(try Fixture.variants(booking, in: receiver).isEmpty)
        #expect(try Fixture.variants(withdrawal, in: receiver) == [withdrawal])
        #expect(try receiver.practiceSyncReplayBlockReason(for: fixture.binding) == .malformedPayload)
        let evidence = try receiver.db.read { try PracticeBookingSyncEngineState.readReplayBlock(for: fixture.binding, in: $0) }
        #expect(evidence.count == 2 && evidence.contains(booking) && evidence.contains(withdrawal))
    }

    @Test func divergentAndWrongStreamRecordsCannotReplaceAProjectedBlock() throws {
        let fixture = try Fixture()
        let receiver = try fixture.peer()
        let saved = try receiver.saveTrainerBlock(civilDate: "2026-11-25", localMinutes: 750..<810)
        let exact = try #require(try receiver.pendingBlackoutSyncOperations(for: fixture.binding).first)
        let divergent = PracticeSyncOperation(id: exact.operation.id, recordType: exact.operation.recordType,
            payloadJSON: String(exact.operation.payloadJSON.dropLast()) + #", "futureOptional":1.0000000000000007}"#)
        let rival = PracticeSyncStoredOperation(operation: divergent, address: exact.address, isBaseline: false)
        let withdrawal = try PracticeBlackoutSyncWire.entry(.withdraw(saved.id), id: UUID(), binding: fixture.binding)
        try receiver.applyReceivedBlackoutSyncOperations([rival, withdrawal], for: fixture.binding)
        #expect(Set(try Fixture.variants(exact, in: receiver).map(\.operation.payloadJSON)) == [exact.operation.payloadJSON, divergent.payloadJSON])
        #expect(try receiver.trainerBlocks() == [saved])
        #expect(try receiver.pendingBlackoutSyncOperations(for: fixture.binding).isEmpty)
        try receiver.acknowledgeBlackoutSyncOperations([exact.address], for: fixture.binding)
        #expect(try Fixture.rawPending(receiver) == [saved.id])

        let unrelated = PracticeSyncOperation(id: UUID(), recordType: "fake-unrelated", payloadJSON: "{}")
        let entry = PracticeSyncStoredOperation(operation: unrelated, address: fixture.binding.address(for: unrelated.id), isBaseline: false)
        #expect(throws: PracticeSyncImportError.unsupportedStream(unrelated.recordType)) {
            try receiver.applyReceivedBlackoutSyncOperations([entry], for: fixture.binding)
        }
        #expect(throws: PracticeSyncError.headChanged) {
            try receiver.applyReceivedBlackoutSyncOperations([exact], for: fixture.nextBinding())
        }
        let other = PracticeSyncAccount(containerIdentifier: fixture.binding.account.containerIdentifier,
                                        environment: .development, userRecordName: "OtherFakeOwner")
        #expect(throws: PracticeSyncError.wrongAccount) {
            try receiver.applyReceivedBlackoutSyncOperations([exact], for: fixture.nextBinding(account: other))
        }
        #expect(try Fixture.variants(entry, in: receiver).isEmpty)
    }

    @Test func aBoundedAllDayRangeReplaysAsOneImmutableBlock() throws {
        let fixture = try Fixture()
        let author = try fixture.peer()
        let receiver = try fixture.peer()
        let block = try TrainerBlock(civilDate: "2026-11-25", localMinutes: 0..<1440, zone: .gmt,
                                     title: "Fake conference", lastDate: "2026-11-26")
        let saved = try author.saveBlackout(author.previewBlackout(block))
        let entries = try author.pendingBlackoutSyncOperations(for: fixture.binding)
        #expect(entries.count == 1)
        try receiver.applyReceivedBlackoutSyncOperations(entries, for: fixture.binding)
        #expect(try receiver.trainerBlocks() == [saved])
        let secondDay = try AppointmentTime(civilDate: "2026-11-26", minuteOfDay: 720, zone: .gmt, duration: 60)
        let expectedDay = secondDay.start.addingTimeInterval(-43200)..<secondDay.start.addingTimeInterval(43200)
        #expect(saved.occurrence(on: secondDay.start)?.interval == expectedDay)
    }

    @Test func recurringAndCompoundChangesSendAllLinkedRowsInOneOperation() throws {
        let fixture = try Fixture()
        let store = try fixture.peer()
        let receiver = try fixture.peer()
        let date = "2026-11-25"
        let timed = try TrainerBlock(civilDate: date, localMinutes: 780..<840, zone: .gmt)
        let original = try store.saveBlackout(store.previewBlackout(timed))
        #expect(try store.pendingBlackoutSyncOperations(for: fixture.binding).map(\.operation.id) == [original.id])
        let day = try AppointmentTime(civilDate: date, minuteOfDay: 720, zone: .gmt, duration: 60)
        let occurrence = try #require(original.occurrence(on: day.start))
        let replacement = try TrainerBlock(civilDate: date, localMinutes: 840..<900, zone: .gmt)
        let edited = try store.saveBlackout(store.previewBlackout(replacement, replacing: occurrence))
        let afterEdit = try store.pendingBlackoutSyncOperations(for: fixture.binding)
        #expect(Set(afterEdit.map(\.operation.id)) == [original.id, edited.id])
        let edit = try #require(afterEdit.first { $0.operation.recordType == PracticeBlackoutSyncWire.commandType })
        let editCommand = try PracticeBlackoutCommandWire.decode(edit, zone: .gmt)
        #expect(editCommand.kind == .edit)
        #expect(editCommand.withdrawals == [original.id])
        #expect(editCommand.parts.count == 2)
        #expect(try store.trainerBlocks() == [edited])

        let repeatBlock = try TrainerBlock(civilDate: date, localMinutes: 660..<720, zone: .gmt, recurrence: .weekly)
        let recurring = try store.saveBlackout(store.previewBlackout(repeatBlock))
        try store.removeBlackout(try #require(recurring.occurrence(on: day.start)))
        let pending = try store.pendingBlackoutSyncOperations(for: fixture.binding)
        #expect(pending.count == 4)
        #expect(try Fixture.rawPending(store).count == 6)
        try receiver.applyReceivedPracticeSyncOperations(Array(pending.reversed()), for: fixture.binding)
        #expect(try receiver.trainerBlocks() == store.trainerBlocks())
        #expect(try receiver.blackoutSyncConflicts().isEmpty)
        try store.acknowledgeVerifiedPracticeSyncOperations(pending, for: fixture.binding,
                                                            includesDatedBlackouts: true, includesSessionNotes: false)
        #expect(try Fixture.rawPending(store).isEmpty)
    }
}

private struct Fixture {
    static func now() -> Date { Date(timeIntervalSince1970: 1_795_540_400) }
    static func later() -> Date { now().addingTimeInterval(3 * 86400) }

    let binding: PracticeSyncBinding
    let contents: PracticeSyncZoneContents
    let source: PracticeSyncSource
    let booking: Appointment

    init() throws {
        let seed = try PracticeStore(inMemoryWith: .gmt, now: Self.now)
        let client = try seed.addClient(name: "Taylor Example")
        let time = try AppointmentTime(civilDate: "2026-11-25", minuteOfDay: 720, zone: .gmt, duration: 60)
        booking = try seed.book(clientID: client.id, at: time)
        try seed.confirm(appointmentID: booking.id)
        source = try seed.captureInitialSyncSource()
        let account = PracticeSyncAccount(containerIdentifier: "iCloud.dev.slotit.Fake", environment: .development, userRecordName: "FakeOwner")
        binding = Self.makeBinding(source, account: account, number: 1)
        contents = Self.makeContents(source, binding: binding)
    }

    func peer(at url: URL? = nil, now: @escaping @Sendable () -> Date = Self.now) throws -> PracticeStore {
        let store = try url.map { try PracticeStore(url: $0, initialTimeZone: .gmt, now: now) }
            ?? PracticeStore(inMemoryWith: .gmt, now: now)
        try store.importInitialSyncBaseline(contents, for: binding)
        return store
    }

    func nextBinding(account: PracticeSyncAccount? = nil) -> PracticeSyncBinding {
        Self.makeBinding(source, account: account ?? binding.account, number: 2)
    }

    static func restore(_ source: PracticeSyncSource, account: PracticeSyncAccount, number: Int) throws -> PracticeStore {
        let binding = makeBinding(source, account: account, number: number)
        let store = try PracticeStore(inMemoryWith: .gmt, now: now)
        try store.importInitialSyncBaseline(makeContents(source, binding: binding), for: binding)
        return store
    }

    static func variants(_ entry: PracticeSyncStoredOperation, in store: PracticeStore) throws -> [PracticeSyncStoredOperation] {
        try store.db.read { try PracticeBookingSync.variants(for: entry.operation.id, in: $0) }
    }

    static func rawPending(_ store: PracticeStore) throws -> Set<UUID> {
        try store.db.read { try Set(UUID.fetchAll($0, sql: "SELECT op_id FROM trainer_block_outbox")) }
    }

    static func withdrawals(of target: UUID, in db: Database) throws -> Set<UUID> {
        try Set(UUID.fetchAll(db, sql: "SELECT id FROM trainer_block_op WHERE withdraws_id = ?", arguments: [target]))
    }

    private static func makeBinding(_ source: PracticeSyncSource, account: PracticeSyncAccount, number: Int) -> PracticeSyncBinding {
        PracticeSyncBinding(account: account, practiceID: source.practiceID, generation:
            .init(number: number, zone: .init(ownerName: account.userRecordName), baseline: source.baseline))
    }

    private static func makeContents(_ source: PracticeSyncSource, binding: PracticeSyncBinding) -> PracticeSyncZoneContents {
        PracticeSyncZoneContents(manifest: .init(binding: binding), operations: source.baseline.operations.map {
            PracticeSyncStoredOperation(operation: $0, address: binding.address(for: $0.id), isBaseline: true)
        })
    }
}
