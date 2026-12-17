import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
import Testing

@Suite struct PracticePreservedWorkSummaryTests {
    @Test func reviewAndExportIdentifyEarlierEditsAndDiscardLeavesLaterWorkAlone() throws {
        let fixture = try Fixture()
        let store = fixture.store
        let visits = fixture.visits
        _ = try store.move(appointmentID: visits[0].id, to: Fixture.time(780))
        try store.recordAttendance(.init(.attended), appointmentID: visits[1].id)
        let text = "First line\nSecond line • 你好"
        let payload = try JSONSerialization.data(withJSONObject: [
            "visitID": visits[2].id.uuidString, "start": visits[2].time.start.timeIntervalSinceReferenceDate,
            "duration": 60, "text": text, "originalText": "Private baseline"
        ])
        try store.saveLocalDraft(.init(id: UUID(), kind: .sessionNote, payload: payload))
        let binding = try fixture.adopt(after: fixture.source)
        let current = try PracticeStore(url: fixture.database, initialTimeZone: .gmt, now: Fixture.now)
        let review = try current.preservedWork(for: binding)
        #expect(review.entries.count == 3)
        #expect(review.summary == .init(moves: 1, attendanceChanges: 1, drafts: 1, otherChanges: 0))
        let move = try #require(review.entries.first { $0.title == "Visit move" })
        #expect(move.details.contains("From 2026-12-03 09:00"))
        #expect(move.details.contains("To 2026-12-03 13:00"))
        #expect(review.entries.allSatisfy { $0.details.contains("Avery Example") })
        #expect(review.entries.contains { $0.title == "Attended" && $0.details.contains("10:00") })
        #expect(review.entries.contains { $0.title == "Unfinished visit note" && $0.details.contains("11:00") && $0.text == text })
        let exported = String(decoding: try current.exportPreservedWork(review), as: UTF8.self)
        #expect(exported.contains(text) && exported.contains(move.details))
        #expect(!exported.contains("Private baseline") && !exported.contains(binding.account.userRecordName))
        #expect(try current.preservedWork(for: binding) == review)
        #expect(try current.pendingPracticeSyncOperations(for: binding, includesClientProfiles: true).isEmpty)
        #expect(try current.attendanceReview(appointmentID: visits[1].id).decision == nil)
        #expect(try current.localDraft() == nil)

        _ = try current.move(appointmentID: visits[0].id, to: Fixture.time(900))
        let draft = LocalPracticeDraft(id: UUID(), kind: .sessionNote, payload: Data("Later draft".utf8))
        try current.saveLocalDraft(draft)
        let pending = try current.pendingBookingSyncOperations(for: binding)
        #expect(pending.count == 1)
        try current.discardPreservedWork(review)
        #expect(try current.preservedWork(for: binding).entries.isEmpty)
        #expect(try current.localDraft() == draft)
        #expect(try current.pendingBookingSyncOperations(for: binding) == pending)
        #expect(try current.appointments().contains { $0.id == visits[0].id && $0.time.minuteOfDay == 900 })
        #expect(throws: PracticeSyncError.headChanged) { try current.exportPreservedWork(review) }
        #expect(throws: PracticeSyncError.headChanged) { try current.discardPreservedWork(review) }
        let remaining = try current.db.read {
            try PracticeObsoletePendingInventory.items(from: fixture.source, accessedFrom: binding, in: $0)
        }
        #expect(remaining.contains { if case .priorHistory = $0.record { true } else { false } })
    }

    @Test func preservedNoteFollowsTheLastOfSeveralUnsentMoves() throws {
        let fixture = try Fixture()
        let visit = fixture.visits[0]
        for minute in [780, 900, 1020] {
            _ = try fixture.store.move(appointmentID: visit.id, to: Fixture.time(minute))
        }
        try fixture.store.saveSessionNote("Latest time", for: visit.id, expectedRevisionID: nil)
        let binding = try fixture.adopt(after: fixture.source)
        let review = try fixture.store.preservedWork(for: binding)
        let note = try #require(review.entries.first { $0.text == "Latest time" })
        #expect(note.details.contains("17:00"))
        #expect(review.summary.moves == 3)
    }

    @Test func earlierClientMissingFromReplacementAndFailedDiscard() throws {
        let fixture = try Fixture()
        let store = fixture.store
        let client = try store.addClient(name: "Morgan Example")
        let visit = try store.book(clientID: client.id, at: Fixture.time(780))
        _ = try store.move(appointmentID: visit.id, to: Fixture.time(900))
        let binding = try fixture.adopt(after: fixture.source)
        let current = try PracticeStore(url: fixture.database, initialTimeZone: .gmt, now: Fixture.now)
        let review = try current.preservedWork(for: binding)
        let move = try #require(review.entries.first { $0.title == "Visit move" })
        #expect(move.details.contains("Morgan Example") && move.details.contains("13:00") && move.details.contains("15:00"))
        #expect(try !current.clients().contains { $0.id == client.id })
        try current.db.write { db in
            let count = try #require(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM practice_obsolete_pending"))
            try db.execute(sql: """
                CREATE TRIGGER interrupt_discard BEFORE DELETE ON practice_obsolete_pending
                WHEN (SELECT COUNT(*) FROM practice_obsolete_pending) < \(count)
                BEGIN SELECT RAISE(ABORT, 'interrupted'); END;
                """)
        }
        #expect(throws: DatabaseError.self) { try current.discardPreservedWork(review) }
        #expect(try current.preservedWork(for: binding) == review)
    }

    @Test func equalCountsCannotAuthorizeDiscardOfChangedArchiveBytes() throws {
        let fixture = try Fixture()
        let id = UUID()
        try fixture.store.saveLocalDraft(.init(id: id, kind: .sessionNote, payload: Data("Original".utf8)))
        let binding = try fixture.adopt(after: fixture.source)
        let current = try PracticeStore(url: fixture.database, initialTimeZone: .gmt, now: Fixture.now)
        let review = try current.preservedWork(for: binding)
        let changed = PracticeObsoletePendingInventory.Record.localDraft(kind: "sessionNote", payload: Data("Updated".utf8))
        try current.db.write { db in
            try db.execute(sql: "UPDATE practice_obsolete_pending SET record = ? WHERE op_id = ?",
                           arguments: [try JSONEncoder().encode(changed), id])
        }
        #expect(try current.preservedWorkSummary(for: binding) == review.summary)
        #expect(throws: PracticeSyncError.headChanged) { try current.exportPreservedWork(review) }
        #expect(throws: PracticeSyncError.headChanged) { try current.discardPreservedWork(review) }
        #expect(try current.preservedWork(for: binding).entries.first?.text == "Updated")
    }

    @Test func reviewCannotFollowAnAccountOrGenerationChange() throws {
        let fixture = try Fixture()
        _ = try fixture.store.move(appointmentID: fixture.visits[0].id, to: Fixture.time(780))
        let second = try fixture.adopt(after: fixture.source)
        let current = try PracticeStore(url: fixture.database, initialTimeZone: .gmt, now: Fixture.now)
        let review = try current.preservedWork(for: second)
        let other = PracticeSyncBinding(account: Fixture.otherAccount, practiceID: second.practiceID, generation: second.generation)
        #expect(throws: PracticeSyncError.wrongAccount) { try current.preservedWork(for: other) }
        let third = try fixture.adopt(after: second, in: current)
        let reopened = try PracticeStore(url: fixture.database, initialTimeZone: .gmt, now: Fixture.now)
        #expect(throws: PracticeSyncError.headChanged) { try reopened.exportPreservedWork(review) }
        #expect(throws: PracticeSyncError.headChanged) { try reopened.discardPreservedWork(review) }
        #expect(try reopened.preservedWork(for: third).summary.moves == 1)
    }

    @Test func discardClearsOlderArchivesAndCurrentUnsentWorkButKeepsNewEdits() throws {
        let fixture = try Fixture()
        let store = fixture.store
        let visit = fixture.visits[0]
        _ = try store.move(appointmentID: visit.id, to: Fixture.time(780))
        let second = try fixture.adopt(after: fixture.source)
        #expect(try store.preservedWorkSummary(for: second).moves == 1)

        let secondStore = try PracticeStore(url: fixture.database, initialTimeZone: .gmt, now: Fixture.now)
        _ = try secondStore.move(appointmentID: visit.id, to: Fixture.time(900))
        try secondStore.saveSessionNote("Unsent example note", for: visit.id, expectedRevisionID: nil)
        try secondStore.saveLocalDraft(.init(id: UUID(), kind: .sessionNote, payload: Data("Old example draft".utf8)))
        let third = try fixture.adopt(after: second, in: secondStore, discardUnsentThrough: second.generation.number)

        let reopened = try PracticeStore(url: fixture.database, initialTimeZone: .gmt, now: Fixture.now)
        #expect(try reopened.preservedWorkSummary(for: third).total == 0)
        #expect(try reopened.pendingPracticeSyncOperations(for: third, includesClientProfiles: true).isEmpty)
        #expect(try reopened.appointments().first { $0.id == visit.id }?.time == visit.time)
        #expect(try reopened.db.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM local_practice_draft") } == 0)
        try reopened.saveSessionNote("New example note", for: visit.id, expectedRevisionID: nil)
        #expect(try reopened.pendingPracticeSyncOperations(for: third, includesClientProfiles: true, includesSessionNotes: true).count == 1)
    }

    @Test func countsLocalActionsOnceAcrossEnvelopesAndRawRows() throws {
        let fixture = try Fixture()
        let store = fixture.store
        let visits = fixture.visits
        _ = try store.move(appointmentID: visits[0].id, to: Fixture.time(780))
        _ = try store.move(appointmentID: visits[1].id, to: Fixture.time(900))
        try store.recordAttendance(.init(.attended), appointmentID: visits[2].id)
        try store.saveSessionNote("Example note", for: visits[2].id, expectedRevisionID: nil)
        let absence = try store.saveClientAbsence(clientID: fixture.clientID, firstDate: "2026-12-04", lastDate: "2026-12-04")
        let block = try TrainerBlock(id: UUID(), civilDate: "2026-12-04", localMinutes: 540..<600, zone: .gmt)
        let blackout = try store.saveBlackout(store.previewBlackout(block))
        try store.saveLocalDraft(.init(id: UUID(), kind: .sessionNote, payload: Data("Example draft".utf8)))
        try store.db.write { db in
            let first = try #require(try UUID.fetchOne(db,
                sql: "SELECT id FROM appointment_op WHERE appointment_id = ? AND kind = 'move'", arguments: [visits[0].id]))
            let second = try #require(try UUID.fetchOne(db,
                sql: "SELECT id FROM appointment_op WHERE appointment_id = ? AND kind = 'move'", arguments: [visits[1].id]))
            // A blocked copy may retain both its pending envelope and a received variant.
            try db.execute(sql: "UPDATE practice_sync_received SET quarantined = 1 WHERE op_id = ?", arguments: [first])
            // The older dated visit has a local pending row without an enrollment.
            try db.execute(sql: "DELETE FROM practice_sync_booking_outbox WHERE op_id = ?", arguments: [second])
        }

        let replacement = try fixture.adopt(after: fixture.source)
        let items = try store.db.read {
            try PracticeObsoletePendingInventory.items(from: fixture.source, accessedFrom: replacement, in: $0)
        }
        #expect(items.contains { if case .receivedEnvelope(_, quarantined: true) = $0.record { true } else { false } })
        #expect(items.contains { if case .enrolledEnvelope(table: PracticeSessionNoteSyncOutbox.table, _) = $0.record { true } else { false } })
        #expect(items.contains { if case .localPending(let pending) = $0.record { pending.operation.table == "session_note_op" } else { false } })
        #expect(items.contains { item in
            guard case .enrolledEnvelope(table: PracticeClientAbsenceSync.table, _) = item.record else { return false }
            return item.id == absence.id
        })
        #expect(items.contains { item in
            guard case .enrolledEnvelope(table: PracticeBlackoutSync.table, _) = item.record else { return false }
            return item.id == blackout.id
        })
        let summary = try store.preservedWorkSummary(for: replacement)
        #expect(summary == PracticePreservedWorkSummary(moves: 2, attendanceChanges: 1, drafts: 1, otherChanges: 3))
        #expect(summary.total == 7)
        #expect(try store.preservedWorkSummary(for: replacement) == summary)
        let review = try store.preservedWork(for: replacement)
        #expect(review.entries.count == 7)
        #expect(review.entries.contains { $0.title == "Visit move" && $0.details.contains("From 2026-12-03 10:00")
            && $0.details.contains("To 2026-12-03 15:00") })
        #expect(review.entries.filter { $0.text == "Example note" }.count == 1)
        #expect(review.entries.contains { $0.text == "Example draft" })
        #expect(try store.pendingPracticeSyncOperations(for: replacement, includesClientProfiles: true).isEmpty)
    }

    @Test func countsATypedNoShowAndItsLedgerRowAsOneAttendanceChange() throws {
        let fixture = try Fixture()
        let store = fixture.store
        let visit = try store.book(clientID: fixture.clientID, at: Fixture.time(720))
        let creates = try store.pendingBookingSyncOperations(for: fixture.source)
        try store.acknowledgeVerifiedPracticeSyncOperations(creates, for: fixture.source, includesSessionNotes: false)
        let id = UUID()
        try store.recordAttendance(.init(.noShow), appointmentID: visit.id, soloAttendanceTrialBinding: fixture.source, id: id)
        #expect(try store.pendingTypedSoloAttendanceSyncOperations(for: fixture.source).map(\.operation.id) == [id])

        let replacement = try fixture.adopt(after: fixture.source)
        let items = try store.db.read {
            try PracticeObsoletePendingInventory.items(from: fixture.source, accessedFrom: replacement, in: $0)
        }.filter { $0.id == id }
        #expect(items.contains { if case .ledgerRow = $0.record { true } else { false } })
        #expect(items.contains {
            if case .enrolledEnvelope(table: PracticeSoloAttendanceTypedOutbox.table, _) = $0.record { true } else { false }
        })
        #expect(try store.preservedWorkSummary(for: replacement) == .init(moves: 0, attendanceChanges: 1, drafts: 0, otherChanges: 0))
        let review = try store.preservedWork(for: replacement)
        #expect(review.entries.map(\.title) == ["No-show"])
        #expect(review.entries.first?.details.contains("12:00") == true)
    }

    @Test func combinesOlderSourcesAndRequiresTheCurrentExactBinding() throws {
        let fixture = try Fixture()
        let store = fixture.store
        #expect(try store.preservedWorkSummary(for: fixture.source).total == 0)
        _ = try store.move(appointmentID: fixture.visits[0].id, to: Fixture.time(780))
        let second = try fixture.adopt(after: fixture.source)
        let reopened = try PracticeStore(url: fixture.database, initialTimeZone: .gmt, now: Fixture.now)
        try reopened.saveLocalDraft(.init(id: UUID(), kind: .clientProfile, payload: Data("Example profile draft".utf8)))
        let third = try fixture.adopt(after: second, in: reopened)
        let summary = try reopened.preservedWorkSummary(for: third)
        #expect(summary == PracticePreservedWorkSummary(moves: 1, attendanceChanges: 0, drafts: 1, otherChanges: 0))
        #expect(throws: PracticeSyncError.headChanged) { try reopened.preservedWorkSummary(for: second) }
        let foreign = PracticeSyncBinding(account: Fixture.otherAccount, practiceID: third.practiceID, generation: third.generation)
        #expect(throws: PracticeSyncError.wrongAccount) { try reopened.preservedWorkSummary(for: foreign) }
        let otherPractice = PracticeSyncBinding(account: third.account, practiceID: UUID(), generation: third.generation)
        #expect(throws: PracticeSyncError.headChanged) { try reopened.preservedWorkSummary(for: otherPractice) }
    }

    @Test func aPendingNoteResolutionKeepsItsParentsAndCountsAsOneEdit() throws {
        let fixture = try Fixture()
        let store = fixture.store
        let visit = fixture.visits[0]
        try store.saveSessionNote("Original fake note", for: visit.id, expectedRevisionID: nil)
        let previous = try #require(try store.calendarSessionNotes(for: [visit], proposals: []).current[visit.id])
        let edited = try PracticeSessionNoteSyncWire(visitID: visit.id, predecessorID: previous.revisionID, body: "Later fake note")
            .entry(id: UUID(), binding: fixture.source)
        let cleared = try PracticeSessionNoteSyncWire(visitID: visit.id, predecessorID: previous.revisionID, body: nil)
            .entry(id: UUID(), binding: fixture.source)
        try store.applyReceivedSessionNoteSyncOperations([edited, cleared], for: fixture.source)
        let resolution = try store.resolveSessionNoteConflict(for: visit.id, keeping: cleared.operation.id,
            expectedHeads: [edited.operation.id, cleared.operation.id], binding: fixture.source)

        let replacement = try fixture.adopt(after: fixture.source)
        let archive = try store.db.read {
            try PracticeObsoletePendingInventory.items(from: fixture.source, accessedFrom: replacement, in: $0)
        }
        let records = archive.filter { $0.id == resolution.revisionID }.map(\.record)
        #expect(records.contains { record in
            if case .enrolledEnvelope(table: PracticeSessionNoteResolutionRecords.outboxTable, _) = record { return true }
            return false
        })
        #expect(records.contains { record in
            guard case .localPending(let pending) = record else { return false }
            return pending.relations.filter { $0.table == PracticeSessionNoteResolutionRecords.parentsTable }.count == 2
        })
        #expect(try store.preservedWorkSummary(for: replacement).otherChanges == 2)
    }

    @Test func rejectsArchiveSourcesFromADifferentPracticeOrOwner() throws {
        let fixture = try Fixture()
        try fixture.store.saveLocalDraft(.init(id: UUID(), kind: .sessionNote, payload: Data("Example draft".utf8)))
        let replacement = try fixture.adopt(after: fixture.source)
        let wrong = PracticeSyncBinding(account: fixture.source.account, practiceID: UUID(), generation: fixture.source.generation)
        try fixture.store.db.write { db in
            try db.execute(sql: "UPDATE practice_obsolete_pending SET source_binding = ?", arguments: [try JSONEncoder().encode(wrong)])
        }
        #expect(throws: PracticeSyncError.wrongPractice) { try fixture.store.preservedWorkSummary(for: replacement) }

        let unownedZone = PracticeSyncZoneID(ownerName: Fixture.otherAccount.userRecordName)
        let wrongGeneration = PracticeSyncGeneration(number: 1, zone: unownedZone, baseline: fixture.baseline)
        let wrongOwner = PracticeSyncBinding(account: fixture.source.account, practiceID: fixture.source.practiceID,
                                             generation: wrongGeneration)
        try fixture.store.db.write { db in
            try db.execute(sql: "UPDATE practice_obsolete_pending SET source_binding = ?", arguments: [try JSONEncoder().encode(wrongOwner)])
        }
        #expect(throws: PracticeSyncError.wrongAccount) { try fixture.store.preservedWorkSummary(for: replacement) }
    }
}

extension PracticePreservedWorkSummaryTests {
    private struct Fixture {
        let store: PracticeStore
        let database: URL
        let source: PracticeSyncBinding
        let baseline: PracticeSyncBaseline
        let clientID: UUID
        let visits: [Appointment]
        private let cleanup: Cleanup

        init() throws {
            let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
            cleanup = Cleanup(directory)
            database = directory.appending(path: "practice.sqlite", directoryHint: .notDirectory)
            let seed = try PracticeStore(inMemoryWith: .gmt, now: Self.now)
            let client = try seed.addClientProfile(name: "Avery Example").client
            clientID = client.id
            visits = try [540, 600, 660].map { try seed.book(clientID: client.id, at: Self.time($0)) }
            let initial = try seed.captureInitialSyncSource()
            baseline = initial.baseline
            let account = PracticeSyncAccount(containerIdentifier: "iCloud.dev.slotit.Test", environment: .development, userRecordName: "RestoreExample")
            source = PracticeSyncBinding(account: account, practiceID: initial.practiceID,
                generation: PracticeSyncGeneration(number: 1, zone: PracticeSyncZoneID(ownerName: account.userRecordName), baseline: baseline))
            store = try PracticeStore(url: database, initialTimeZone: .gmt, now: Self.now)
            try store.importInitialSyncDownload(.init(binding: source, baseline: baseline, laterOperations: []))
        }

        static let otherAccount = PracticeSyncAccount(containerIdentifier: "iCloud.dev.slotit.Test",
            environment: .development, userRecordName: "UnrelatedExample")

        func adopt(after prior: PracticeSyncBinding, in store: PracticeStore? = nil,
                   discardUnsentThrough: Int? = nil) throws -> PracticeSyncBinding {
            let number = prior.generation.number + 1
            let next = PracticeSyncGeneration(number: number, zone: PracticeSyncZoneID(ownerName: prior.account.userRecordName),
                                              baseline: baseline, discardUnsentThroughGeneration: discardUnsentThrough)
            let binding = PracticeSyncBinding(account: prior.account, practiceID: prior.practiceID, generation: next)
            let head = PracticeSyncHeadRevision(head: PracticeSyncHead(account: prior.account, practiceID: prior.practiceID,
                phase: .active(next), highestAllocatedGeneration: number, latestDisposition: .published(UUID())), changeTag: "example-\(number)")
            try (store ?? self.store).adoptVerifiedReplacement(.init(binding: binding, baseline: baseline, laterOperations: []),
                                                               from: prior, authenticatedHead: head)
            return binding
        }

        static func now() -> Date { Date(timeIntervalSince1970: 1_796_320_000) }

        static func time(_ minute: Int) throws -> AppointmentTime {
            try AppointmentTime(civilDate: "2026-12-03", minuteOfDay: minute, zone: .gmt, duration: 60)
        }
    }

    private final class Cleanup {
        let directory: URL

        init(_ directory: URL) { self.directory = directory }

        deinit { try? FileManager.default.removeItem(at: directory) }
    }
}
