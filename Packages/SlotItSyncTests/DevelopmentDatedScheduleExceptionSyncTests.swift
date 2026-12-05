import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
@testable import SlotItSync
import Testing

@MainActor
struct DevelopmentDatedScheduleExceptionSyncTests {
    @Test func fullAndPartialAbsenceAndDatedBlackoutUseOrdinaryDeliveryAndBackup() async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let absence = try fixture.first.store.saveClientAbsence(clientID: fixture.clientID,
                                                                  firstDate: "2026-12-08", lastDate: "2026-12-09")
        let partial = try fixture.second.store.saveClientAbsence(clientID: fixture.clientID,
                                                                  civilDate: "2026-12-10", localMinutes: 780..<930)
        let candidate = try TrainerBlock(civilDate: "2026-12-12", localMinutes: 0..<1440, zone: .gmt,
                                          title: "Away", lastDate: "2026-12-14")
        let block = try fixture.first.store.saveBlackout(fixture.first.store.previewBlackout(candidate))
        let firstPending = try await fixture.pending(fixture.first)
        let secondPending = try await fixture.pending(fixture.second)
        let whole = try #require(firstPending.first { $0.operation.id == absence.id })
        let blackout = try #require(firstPending.first { $0.operation.id == block.id })
        let partialEntry = try #require(secondPending.first { $0.operation.id == partial.id })
        #expect(firstPending.count == 2)
        #expect(secondPending.count == 1)
        #expect(try PracticeClientAbsenceSyncWire.decode(whole, zone: .gmt).change ==
                .addAbsence(firstDate: "2026-12-08", lastDate: "2026-12-09"))
        #expect(try PracticeClientAbsenceSyncWire.decode(partialEntry, zone: .gmt).change ==
                .addPartialDayAbsence(civilDate: "2026-12-10", localMinutes: 780..<930))
        guard case .add(let emittedBlock) = try PracticeBlackoutSyncWire.decode(blackout, zone: .gmt) else {
            Issue.record("Expected a saved blackout")
            return
        }
        #expect(emittedBlock == block)

        let unsentRestore = try fixture.restoreLocal(from: fixture.first.store)
        #expect(try pendingIDs(in: unsentRestore) == [absence.id, block.id])
        #expect(try unsentRestore.trainerBlocks() == [block])
        #expect(try unsentRestore.clientAbsences(for: fixture.clientID) == [absence])

        _ = try await fixture.upload(fixture.first)
        _ = try await fixture.upload(fixture.second)
        try await fixture.fetch([partial.id], on: fixture.first)
        try await fixture.fetch([block.id, absence.id, block.id], on: fixture.second)
        for peer in [fixture.first, fixture.second] {
            #expect(try peer.store.clientAbsences(for: fixture.clientID) == [absence, partial])
            #expect(try peer.store.trainerBlocks() == [block])
        }

        try fixture.second.store.withdrawClientAbsence(id: absence.id)
        let blackoutDate = try AppointmentTime(civilDate: block.civilDate, minuteOfDay: 720, zone: .gmt, duration: 1).start
        let occurrence = try #require(block.occurrence(on: blackoutDate))
        try fixture.second.store.removeBlackout(occurrence)
        let withdrawals = try await fixture.upload(fixture.second)
        #expect(withdrawals.count == 2)
        let withdrewAbsence = try #require(withdrawals.first { $0.operation.recordType == PracticeClientAbsenceSyncWire.recordType })
        let withdrewBlock = try #require(withdrawals.first { $0.operation.recordType == PracticeBlackoutSyncWire.commandType })
        #expect(try PracticeClientAbsenceSyncWire.decode(withdrewAbsence, zone: .gmt).change == .withdrawAbsence(absence.id))
        let removal = try PracticeBlackoutCommandWire.decode(withdrewBlock, zone: .gmt)
        #expect(removal.kind == .remove)
        #expect(removal.withdrawals == [block.id])
        try await fixture.fetch(withdrawals.map(\.operation.id), on: fixture.first)
        for peer in [fixture.first, fixture.second] {
            #expect(try peer.store.clientAbsences(for: fixture.clientID) == [partial])
            #expect(try peer.store.trainerBlocks().isEmpty)
            #expect(try pendingIDs(in: peer.store).isEmpty)
        }
        try await fixture.checkCaughtUp()
        let restored = try await fixture.restore(from: fixture.first.store)
        let otherBlock = try TrainerBlock(civilDate: "2026-12-16", localMinutes: 600..<690, zone: .gmt, title: "Appointment")
        let saved = try restored.first.store.saveBlackout(restored.first.store.previewBlackout(otherBlock))
        let sent = try await restored.upload(restored.first)
        #expect(sent.map(\.operation.id) == [saved.id])
        try await restored.fetch([saved.id], on: restored.second)
        #expect(try restored.second.store.trainerBlocks() == [saved])
        #expect(try restored.second.store.clientAbsences(for: fixture.clientID) == [partial])
        try await restored.checkCaughtUp()
    }

    @Test(arguments: [false, true])
    func bookingAndConcurrentBlackoutBothSurviveUntilEitherPeerCancels(cancelOnFirst: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let time = try AppointmentTime(civilDate: "2026-12-20", minuteOfDay: 600, zone: .gmt, duration: 60)
        let visit = try fixture.first.store.book(clientID: fixture.clientID, at: time)
        let candidate = try TrainerBlock(civilDate: time.civilDate, localMinutes: 600..<620, zone: .gmt, title: "Unavailable")
        let block = try fixture.second.store.saveBlackout(fixture.second.store.previewBlackout(candidate))
        let booked = try await fixture.upload(fixture.first)
        let blackout = try await fixture.upload(fixture.second)
        try await fixture.fetch(booked.map(\.operation.id), on: fixture.second)
        try await fixture.fetch(blackout.map(\.operation.id), on: fixture.first)
        for peer in [fixture.first, fixture.second] {
            #expect(try peer.store.appointmentsNeedingTrainerBlockReview() == [visit])
            #expect(try peer.store.trainerBlocks() == [block])
            #expect(try peer.store.appointments() == [visit])
            #expect(throws: ScheduleError.trainerBlocked) {
                try peer.store.book(clientID: fixture.recipientID, at: time)
            }
        }
        let local = cancelOnFirst ? fixture.first : fixture.second
        let remote = cancelOnFirst ? fixture.second : fixture.first
        let state = try #require(try local.store.bookingStates().first)
        try local.store.cancelUnrecordedBooking(visit, expectedRevisionIDs: state.headIDs, reason: "Time blocked", requiringBlackout: true)
        let sent = try await fixture.upload(local)
        #expect(sent.count == 1)
        let choice = try PracticeBookingSyncWire.booking(try #require(sent.first))
        #expect(choice.kind == .cancel)
        #expect(choice.reason == "Time blocked")
        #expect(choice.appointmentID == visit.id)
        try await fixture.fetch(sent.map(\.operation.id), on: remote)
        for peer in [local, remote] {
            #expect(try peer.store.appointmentsNeedingTrainerBlockReview().isEmpty)
            #expect(try peer.store.appointments().isEmpty)
            #expect(try peer.store.trainerBlocks() == [block])
            #expect(try pendingIDs(in: peer.store).isEmpty)
        }
        try await fixture.checkCaughtUp()
    }

    @Test func recurringBlackoutEditsSkipAndEndDeliverLinkedRowsAtomicallyAndRestore() async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let root = try saveBlock(fixture.first.store, date: "2026-12-10", minutes: 600..<660, title: "Unavailable",
                                 recurrence: .weekly)
        let replacement = try replaceBlock(fixture.first.store, old: root, occurrence: "2026-12-17",
            date: "2026-12-17", minutes: 660..<750, title: "Later hours", recurrence: .everyOtherWeek)
        let outbound = try await fixture.pending(fixture.first)
        let original = try #require(outbound.first { $0.operation.id == root.id })
        let edit = try #require(outbound.first { $0.operation.id == replacement.id })
        #expect(outbound.count == 2)
        #expect(try PracticeBlackoutSyncWire.decode(original, zone: .gmt) == .add(root))
        let editWire = try PracticeBlackoutCommandWire.decode(edit, zone: .gmt)
        #expect(editWire.kind == .edit)
        #expect(editWire.sourceID == root.id)
        #expect(editWire.effectiveDate == "2026-12-17")
        #expect(editWire.withdrawals == [root.id])
        #expect(editWire.parts.count == 3)
        let restoredPending = try fixture.restoreLocal(from: fixture.first.store)
        #expect(try pendingIDs(in: restoredPending) == Set([root.id] + editWire.parts.map(\.id)))
        #expect(try restoredPending.trainerBlocks() == fixture.first.store.trainerBlocks())
        #expect(try await fixture.upload(fixture.first) == outbound)
        try await fixture.fetch([edit.operation.id], on: fixture.second)
        #expect(try fixture.second.store.trainerBlocks().isEmpty)
        try await fixture.fetch([root.id], on: fixture.second)
        #expect(try fixture.second.store.trainerBlocks() == fixture.first.store.trainerBlocks())

        try fixture.second.store.removeBlackout(try occurrence(replacement, on: "2026-12-31"))
        let skipped = try await fixture.upload(fixture.second)
        let skipEntry = try #require(skipped.first)
        let skip = try PracticeBlackoutCommandWire.decode(skipEntry, zone: .gmt)
        #expect(skipped.count == 1)
        #expect(skip.kind == .skip)
        #expect(skip.withdrawals == [replacement.id])
        #expect(skip.parts.count == 2)
        try await fixture.fetch([skipEntry.operation.id], on: fixture.first)

        let active = try #require(try fixture.first.store.trainerBlocks().first { $0.civilDate == "2026-12-17" })
        #expect(active.occurrence(on: try day("2026-12-31")) == nil)
        try fixture.first.store.removeBlackout(try occurrence(active, on: "2027-01-14"), future: true)
        let ended = try await fixture.upload(fixture.first)
        let endEntry = try #require(ended.first)
        let end = try PracticeBlackoutCommandWire.decode(endEntry, zone: .gmt)
        #expect(ended.count == 1)
        #expect(end.kind == .end)
        #expect(end.withdrawals == [active.id])
        #expect(end.parts.count == 2)
        try await fixture.fetch([endEntry.operation.id], on: fixture.second)
        let result = try fixture.second.store.trainerBlocks()
        #expect(result.count == 2)
        #expect(result.last?.effectiveLastDate == "2027-01-13")
        #expect(try fixture.first.store.trainerBlocks() == result)
        try await fixture.checkCaughtUp()

        let recovered = try await fixture.restore(from: fixture.second.store)
        #expect(try recovered.first.store.trainerBlocks() == result)
        #expect(try recovered.second.store.trainerBlocks() == result)
        let next = try saveBlock(recovered.second.store, date: "2027-02-05", minutes: 780..<840, title: "After restore")
        _ = try await recovered.upload(recovered.second)
        try await recovered.fetch([next.id], on: recovered.first)
        #expect(try recovered.first.store.trainerBlocks() == result + [next])
        try await recovered.checkCaughtUp()
    }

    @Test(arguments: [false, true], [false, true])
    func compatibleBlackoutTitleAndTimeChangesMergeAndTheNextEditRetiresBothParents(reverse: Bool, future: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let date = "2026-12-10"
        let selected = future ? "2026-12-17" : date
        let recurrence: StandingRecurrence? = future ? .weekly : nil
        let root = try await publishBlock(fixture, date: date, recurrence: recurrence)
        let named = try replaceBlock(fixture.first.store, old: root, occurrence: selected, date: selected,
                                     minutes: root.localMinutes, title: "Expected closure", recurrence: recurrence)
        let moved = try replaceBlock(fixture.second.store, old: root, occurrence: selected, date: selected,
                                     minutes: 840..<930, title: root.title, recurrence: recurrence)
        try await exchange(fixture, left: named.id, right: moved.id, reverse: reverse)
        let projected = try fixture.first.store.trainerBlocks()
        let merged = try #require(projected.last)
        let prefix = Array(projected.dropLast())
        #expect(merged.title == named.title)
        #expect(merged.localMinutes == moved.localMinutes)
        #expect(prefix.count == (future ? 1 : 0))
        if future { #expect(prefix.first?.effectiveLastDate == "2026-12-16") }
        for peer in [fixture.first, fixture.second] {
            #expect(try peer.store.trainerBlocks() == projected)
            #expect(try peer.store.blackoutSyncConflicts().isEmpty)
        }
        let recovered = try await fixture.restore(from: fixture.first.store)
        #expect(try recovered.second.store.trainerBlocks() == projected)
        let further = try replaceBlock(recovered.second.store, old: merged, occurrence: selected, date: selected,
                                       minutes: merged.localMinutes, title: "Confirmed closure", recurrence: recurrence)
        let batch = try await recovered.upload(recovered.second)
        let confirmation = try PracticeBlackoutCommandWire.decode(try #require(batch.first), zone: .gmt)
        #expect(confirmation.withdrawals == [named.id, moved.id])
        #expect(batch.count == 1)
        try await recovered.fetch([further.id], on: recovered.first)
        for peer in [recovered.first, recovered.second] {
            #expect(try peer.store.trainerBlocks() == prefix + [further])
            #expect(try peer.store.blackoutSyncConflicts().isEmpty)
        }
        try await recovered.checkCaughtUp()
    }

    @Test(arguments: [false, true])
    func eitherPeerCanKeepTheOtherBlackoutChangeAndBothCandidatesBlockTimeUntilTheChoice(chooseOnFirst: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let date = "2026-12-10"
        let root = try await publishBlock(fixture, date: date)
        let early = try replaceBlock(fixture.first.store, old: root, occurrence: date, date: date,
                                     minutes: 540..<600, title: root.title)
        let late = try replaceBlock(fixture.second.store, old: root, occurrence: date, date: date,
                                    minutes: 900..<960, title: root.title)
        let independent = try saveBlock(fixture.second.store, date: "2026-12-11", minutes: 600..<660, title: "Away")
        try await exchange(fixture, left: early.id, right: late.id, reverse: chooseOnFirst)
        try await fixture.fetch([independent.id], on: fixture.first)
        let review = try #require(try fixture.first.store.blackoutSyncConflicts().first)
        #expect(review.id == root.id)
        #expect(review.original == root)
        #expect(Set(review.options.map(\.id)) == [early.id, late.id])
        for peer in [fixture.first, fixture.second] {
            #expect(try peer.store.blackoutSyncConflicts() == [review])
            #expect(try peer.store.trainerBlocks() == [early, late, independent])
            for minute in [540, 900] {
                let time = try AppointmentTime(civilDate: date, minuteOfDay: minute, zone: .gmt, duration: 60)
                #expect(throws: ScheduleError.trainerBlocked) {
                    try peer.store.book(clientID: fixture.clientID, at: time)
                }
            }
        }
        let openRestore = try fixture.restoreLocal(from: fixture.first.store)
        #expect(try openRestore.blackoutSyncConflicts() == [review])
        #expect(try openRestore.trainerBlocks() == [early, late, independent])
        #expect(try pendingIDs(in: openRestore).isEmpty)
        let chooser = chooseOnFirst ? fixture.first : fixture.second
        let other = chooseOnFirst ? fixture.second : fixture.first
        let kept = chooseOnFirst ? late : early
        let choice = try chooser.store.resolveBlackoutSyncConflict(review, keeping: kept.id)
        let localRestore = try fixture.restoreLocal(from: chooser.store)
        #expect(try pendingIDs(in: localRestore) == [choice])
        #expect(try localRestore.trainerBlocks() == [kept, independent])
        #expect(try localRestore.blackoutSyncConflicts().isEmpty)
        let sent = try await fixture.upload(chooser)
        #expect(sent.map(\.operation.id) == [choice])
        let resolution = try PracticeBlackoutCommandWire.decode(try #require(sent.first), zone: .gmt)
        #expect(resolution.keeping == kept.id)
        #expect(Set(resolution.compared ?? []) == [early.id, late.id])
        try await fixture.fetch([choice], on: other)
        for peer in [chooser, other] {
            #expect(try peer.store.trainerBlocks() == [kept, independent])
            #expect(try peer.store.blackoutSyncConflicts().isEmpty)
        }
        try await fixture.checkCaughtUp()
    }

    @Test func independentRecurringSkipsCoalesceAndTheNextSkipNamesBothNativeVariants() async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let root = try await publishBlock(fixture, date: "2026-12-10", recurrence: .weekly)
        try fixture.first.store.removeBlackout(try occurrence(root, on: "2026-12-17"))
        try fixture.second.store.removeBlackout(try occurrence(root, on: "2026-12-24"))
        let first = try await fixture.upload(fixture.first)
        let second = try await fixture.upload(fixture.second)
        let left = try #require(first.first?.operation.id)
        let right = try #require(second.first?.operation.id)
        try await fixture.fetch([left], on: fixture.second)
        try await fixture.fetch([right], on: fixture.first)
        let active = try #require(try fixture.second.store.trainerBlocks().first)
        #expect(try fixture.first.store.trainerBlocks() == [active])
        #expect(try fixture.second.store.blackoutSyncConflicts().isEmpty)
        #expect(try active.occurrence(on: day("2026-12-17")) == nil)
        #expect(try active.occurrence(on: day("2026-12-24")) == nil)
        try fixture.second.store.removeBlackout(try occurrence(active, on: "2026-12-31"))
        let further = try await fixture.upload(fixture.second)
        let saved = try #require(further.first)
        let skip = try PracticeBlackoutCommandWire.decode(saved, zone: .gmt)
        #expect(skip.withdrawals == [left, right])
        #expect(further.count == 1)
        try await fixture.fetch([saved.operation.id], on: fixture.first)
        let after = try #require(try fixture.first.store.trainerBlocks().first)
        #expect(try fixture.second.store.trainerBlocks() == [after])
        #expect(try after.occurrence(on: day("2026-12-31")) == nil)
        #expect(try fixture.first.store.blackoutSyncConflicts().isEmpty)
        try await fixture.checkCaughtUp()
    }

    @Test(arguments: [false, true])
    func concurrentBlackoutChoicesRetainBothComparisonsAndReopenOnlyWhenTheyDiffer(equal: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let date = "2026-12-10"
        let root = try await publishBlock(fixture, date: date)
        let early = try replaceBlock(fixture.first.store, old: root, occurrence: date, date: date,
                                     minutes: 540..<600, title: root.title)
        let late = try replaceBlock(fixture.second.store, old: root, occurrence: date, date: date,
                                    minutes: 900..<960, title: root.title)
        try await exchange(fixture, left: early.id, right: late.id, reverse: false)
        let original = try #require(try fixture.first.store.blackoutSyncConflicts().first)
        let left = try fixture.first.store.resolveBlackoutSyncConflict(original, keeping: late.id)
        let right = try fixture.second.store.resolveBlackoutSyncConflict(original, keeping: equal ? late.id : early.id)
        try await exchange(fixture, left: left, right: right, reverse: true)
        if !equal {
            let reopened = try #require(try fixture.first.store.blackoutSyncConflicts().first)
            #expect(reopened.id == original.id)
            #expect(reopened.comparedChoices == [left, right])
            #expect(try fixture.second.store.blackoutSyncConflicts() == [reopened])
            #expect(try fixture.second.store.trainerBlocks() == [early, late])
            let final = try fixture.second.store.resolveBlackoutSyncConflict(reopened, keeping: late.id)
            _ = try await fixture.upload(fixture.second)
            try await fixture.fetch([final], on: fixture.first)
        }
        for peer in [fixture.first, fixture.second] {
            #expect(try peer.store.trainerBlocks() == [late])
            #expect(try peer.store.blackoutSyncConflicts().isEmpty)
        }
        try await fixture.checkCaughtUp()
    }

    private func publishBlock(_ fixture: DevelopmentProfileCloudFixture, date: String,
                              recurrence: StandingRecurrence? = nil) async throws -> TrainerBlock {
        let root = try saveBlock(fixture.first.store, date: date, minutes: 600..<660, title: "Unavailable", recurrence: recurrence)
        _ = try await fixture.upload(fixture.first)
        try await fixture.fetch([root.id], on: fixture.second)
        return root
    }

    private func exchange(_ fixture: DevelopmentProfileCloudFixture, left: UUID, right: UUID, reverse: Bool) async throws {
        let first = reverse ? fixture.second : fixture.first
        let second = reverse ? fixture.first : fixture.second
        _ = try await fixture.upload(first)
        _ = try await fixture.upload(second)
        try await fixture.fetch([reverse ? right : left], on: second)
        try await fixture.fetch([reverse ? left : right], on: first)
    }

    private func saveBlock(_ store: PracticeStore, date: String, minutes: Range<Int>, title: String?,
                           recurrence: StandingRecurrence? = nil) throws -> TrainerBlock {
        let block = try TrainerBlock(civilDate: date, localMinutes: minutes, zone: .gmt, title: title, recurrence: recurrence)
        return try store.saveBlackout(store.previewBlackout(block))
    }

    private func replaceBlock(_ store: PracticeStore, old: TrainerBlock, occurrence selected: String, date: String,
                              minutes: Range<Int>, title: String?, recurrence: StandingRecurrence? = nil) throws -> TrainerBlock {
        let proposal = try TrainerBlock(civilDate: date, localMinutes: minutes, zone: .gmt, title: title, recurrence: recurrence)
        return try store.saveBlackout(store.previewBlackout(proposal, replacing: occurrence(old, on: selected)))
    }

    private func day(_ date: String) throws -> Date {
        try AppointmentTime(civilDate: date, minuteOfDay: 720, zone: .gmt, duration: 1).start
    }

    private func occurrence(_ block: TrainerBlock, on date: String) throws -> TrainerBlock.Occurrence {
        try #require(block.occurrence(on: try day(date)))
    }

    private func pendingIDs(in store: PracticeStore) throws -> Set<UUID> {
        try store.db.read { db in
            try Set(UUID.fetchAll(db, sql: "SELECT op_id FROM client_schedule_outbox UNION SELECT op_id FROM trainer_block_outbox"))
        }
    }
}
