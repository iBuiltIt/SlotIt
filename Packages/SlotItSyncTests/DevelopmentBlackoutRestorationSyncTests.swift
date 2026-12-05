import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
@testable import SlotItSync
import Testing

@MainActor
struct DevelopmentBlackoutRestorationSyncTests {
    @Test(arguments: [false, true])
    func removeBlackoutLeavesTheBookedVisitAndRecoveryAcceptsAnotherEdit(removeOnFirst: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let author = removeOnFirst ? fixture.first : fixture.second
        let receiver = removeOnFirst ? fixture.second : fixture.first
        let date = "2026-12-10"
        let visit = try await bookVisit(on: date, author: author, receiver: receiver, fixture: fixture)
        let history = try author.store.bookingHistory(appointmentID: visit.id)
        let block = try await publishBlackout(on: date, author: author, receiver: receiver, fixture: fixture)
        #expect(try receiver.store.appointmentsNeedingTrainerBlockReview() == [visit])

        try author.store.removeBlackout(try #require(block.occurrence(on: try noon(date))))
        let queued = try await fixture.pending(author)
        let withdrawal = try #require(queued.first)
        #expect(queued.count == 1)
        #expect(withdrawal.operation.recordType == PracticeBlackoutSyncWire.commandType)
        let removal = try PracticeBlackoutCommandWire.decode(withdrawal, zone: .gmt)
        #expect(removal.kind == .remove)
        #expect(removal.sourceID == block.id)
        #expect(removal.effectiveDate == date)
        #expect(try removal.parts.map { try $0.operation(zone: .gmt) } == [.withdraw(block.id)])
        let pendingRestore = try fixture.restoreLocal(from: author.store)
        #expect(try blackoutOutbox(in: pendingRestore) == [withdrawal.operation.id])
        #expect(try pendingRestore.trainerBlocks().isEmpty)
        #expect(try pendingRestore.blackoutSyncConflicts().isEmpty)
        #expect(try pendingRestore.appointments() == [visit])
        #expect(try pendingRestore.bookingHistory(appointmentID: visit.id) == history)

        let sent = try await fixture.upload(author)
        #expect(sent == queued)
        try await fixture.fetch([withdrawal.operation.id, withdrawal.operation.id], on: receiver)
        for peer in [author, receiver] {
            #expect(try peer.store.trainerBlocks().isEmpty)
            #expect(try peer.store.blackoutSyncConflicts().isEmpty)
            #expect(try peer.store.appointmentsNeedingTrainerBlockReview().isEmpty)
            #expect(try peer.store.appointments() == [visit])
            #expect(try peer.store.bookingHistory(appointmentID: visit.id) == history)
        }
        try await fixture.checkCaughtUp()

        let recovered = try await fixture.restore(from: pendingRestore)
        #expect(try recovered.second.store.trainerBlocks().isEmpty)
        #expect(try recovered.second.store.appointments() == [visit])
        let further = try await publishBlackout(on: "2026-12-11", author: recovered.second,
                                                receiver: recovered.first, fixture: recovered)
        for peer in [recovered.first, recovered.second] {
            #expect(try peer.store.trainerBlocks() == [further])
            #expect(try peer.store.blackoutSyncConflicts().isEmpty)
            #expect(try peer.store.bookingHistory(appointmentID: visit.id) == history)
        }
        try await recovered.checkCaughtUp()
    }

    @Test(arguments: [false, true])
    func restoreSkippedOccurrenceMergesAnotherSkipAndKeepsTheBookedVisit(restoreOnFirst: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let author = restoreOnFirst ? fixture.first : fixture.second
        let other = restoreOnFirst ? fixture.second : fixture.first
        let restoredDate = "2026-12-17"
        let otherDate = "2026-12-24"
        let original = try await publishBlackout(on: "2026-12-10", author: author, receiver: other,
                                                 fixture: fixture, repeats: true)
        let selected = try #require(original.occurrence(on: try noon(restoredDate)))
        try author.store.removeBlackout(selected)
        let firstSkip = try #require(try await fixture.upload(author).first)
        try await fixture.fetch([firstSkip.operation.id], on: other)
        let skipped = try #require(try author.store.trainerBlocks().first)
        #expect(try other.store.trainerBlocks() == [skipped])
        #expect(try skipped.occurrence(on: noon(restoredDate)) == nil)
        let visit = try await bookVisit(on: restoredDate, author: other, receiver: author, fixture: fixture)
        let visitHistory = try author.store.bookingHistory(appointmentID: visit.id)

        let restoration = try #require(skipped.skippedOccurrence(on: try noon(restoredDate)))
        let restored = try author.store.restoreSkippedBlackout(restoration)
        #expect(throws: BlackoutError.changed) { try author.store.restoreSkippedBlackout(restoration) }
        #expect(try restored.occurrence(on: noon(restoredDate))?.interval == selected.interval)
        #expect(try author.store.appointmentsNeedingTrainerBlockReview() == [visit])
        let locallyQueued = try await fixture.pending(author)
        let restorationEntry = try #require(locallyQueued.first)
        let wire = try PracticeBlackoutCommandWire.decode(restorationEntry, zone: .gmt)
        #expect(locallyQueued.map(\.operation.id) == [restored.id])
        #expect(wire.kind == .restore)
        #expect(wire.sourceID == skipped.id)
        #expect(wire.effectiveDate == restoredDate)
        #expect(wire.withdrawals == [skipped.id])
        #expect(try wire.parts.map { try $0.operation(zone: .gmt) } == [.add(restored), .withdraw(skipped.id)])
        let pendingRestore = try fixture.restoreLocal(from: author.store)
        #expect(try blackoutOutbox(in: pendingRestore) == Set(wire.parts.map(\.id)))
        #expect(try await pendingRestore.db.read { db in
            try PracticeBlackoutCommandWire.stored(restored.id, zone: .gmt, in: db)?.payloadJSON()
        } == restorationEntry.operation.payloadJSON)
        #expect(try pendingRestore.trainerBlocks() == [restored])
        #expect(try pendingRestore.blackoutSyncConflicts().isEmpty)
        #expect(try pendingRestore.appointmentsNeedingTrainerBlockReview() == [visit])
        #expect(try pendingRestore.bookingHistory(appointmentID: visit.id) == visitHistory)

        try other.store.removeBlackout(try #require(skipped.occurrence(on: try noon(otherDate))))
        let remotelyQueued = try await fixture.pending(other)
        let secondSkip = try #require(remotelyQueued.first)
        #expect(remotelyQueued.count == 1)
        let skip = try PracticeBlackoutCommandWire.decode(secondSkip, zone: .gmt)
        #expect(skip.kind == .skip)
        #expect(skip.sourceID == skipped.id)
        #expect(skip.effectiveDate == otherDate)
        #expect(skip.withdrawals == [skipped.id])
        #expect(try await fixture.upload(author) == locallyQueued)
        #expect(try await fixture.upload(other) == remotelyQueued)
        try await fixture.fetch([restored.id, restored.id], on: other)
        try await fixture.fetch([secondSkip.operation.id], on: author)
        let combined = try #require(try other.store.trainerBlocks().first)
        for peer in [author, other] {
            #expect(try peer.store.trainerBlocks() == [combined])
            #expect(try peer.store.blackoutSyncConflicts().isEmpty)
            #expect(try peer.store.appointmentsNeedingTrainerBlockReview() == [visit])
            #expect(try peer.store.appointments() == [visit])
            #expect(try peer.store.bookingHistory(appointmentID: visit.id) == visitHistory)
        }
        #expect(try combined.occurrence(on: noon(restoredDate))?.interval == selected.interval)
        #expect(try combined.occurrence(on: noon(otherDate)) == nil)
        try await fixture.checkCaughtUp()

        let recovered = try await fixture.restore(from: author.store)
        #expect(try recovered.second.store.trainerBlocks() == [combined])
        let secondRestoration = try #require(combined.skippedOccurrence(on: try noon(otherDate)))
        let further = try recovered.second.store.restoreSkippedBlackout(secondRestoration)
        let sent = try await recovered.upload(recovered.second)
        #expect(sent.map(\.operation.id) == [further.id])
        let nextCommand = try PracticeBlackoutCommandWire.decode(try #require(sent.first), zone: .gmt)
        #expect(nextCommand.withdrawals == [restored.id, secondSkip.operation.id])
        #expect(nextCommand.effectiveDate == otherDate)
        try await recovered.fetch([further.id], on: recovered.first)
        for peer in [recovered.first, recovered.second] {
            #expect(try peer.store.trainerBlocks() == [further])
            #expect(try further.occurrence(on: noon(restoredDate))?.interval == selected.interval)
            #expect(try further.occurrence(on: noon(otherDate))?.interval == secondRestoration.interval)
            #expect(try peer.store.blackoutSyncConflicts().isEmpty)
            #expect(try peer.store.appointmentsNeedingTrainerBlockReview() == [visit])
            #expect(try peer.store.bookingHistory(appointmentID: visit.id) == visitHistory)
        }
        try await recovered.checkCaughtUp()

        let withPendingRestoration = try await fixture.restore(from: pendingRestore)
        #expect(try withPendingRestoration.second.store.trainerBlocks() == [restored])
        #expect(try withPendingRestoration.second.store.appointmentsNeedingTrainerBlockReview() == [visit])
        try withPendingRestoration.second.store.removeBlackout(
            try #require(restored.occurrence(on: try noon(otherDate)))
        )
        let later = try await withPendingRestoration.upload(withPendingRestoration.second)
        let operation = try #require(later.first)
        let laterSkip = try PracticeBlackoutCommandWire.decode(operation, zone: .gmt)
        #expect(later.count == 1)
        #expect(laterSkip.sourceID == restored.id)
        #expect(laterSkip.effectiveDate == otherDate)
        try await withPendingRestoration.fetch([operation.operation.id], on: withPendingRestoration.first)
        for peer in [withPendingRestoration.first, withPendingRestoration.second] {
            let final = try #require(try peer.store.trainerBlocks().first)
            #expect(final.id == operation.operation.id)
            #expect(try final.occurrence(on: noon(restoredDate))?.interval == selected.interval)
            #expect(try final.skippedOccurrence(on: noon(otherDate)) != nil)
            #expect(try peer.store.blackoutSyncConflicts().isEmpty)
            #expect(try peer.store.bookingHistory(appointmentID: visit.id) == visitHistory)
        }
        try await withPendingRestoration.checkCaughtUp()
    }

    @Test(arguments: [false, true])
    func restoreSkippedOccurrenceMergesACompatibleSeriesEditOrLaterCutoff(cutOffLater: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let firstDate = "2026-12-10"
        let restoredDate = "2026-12-17"
        let original = try await publishBlackout(on: firstDate, author: fixture.first, receiver: fixture.second,
                                                 fixture: fixture, repeats: true)
        try fixture.first.store.removeBlackout(try #require(original.occurrence(on: try noon(restoredDate))))
        let firstSkip = try #require(try await fixture.upload(fixture.first).first)
        try await fixture.fetch([firstSkip.operation.id], on: fixture.second)
        let skipped = try #require(try fixture.first.store.trainerBlocks().first)
        let selected = try #require(skipped.skippedOccurrence(on: try noon(restoredDate)))
        let restored = try fixture.first.store.restoreSkippedBlackout(selected)
        let candidate = try TrainerBlock(civilDate: firstDate, localMinutes: 630..<690, zone: .gmt,
                                        title: "New hours", recurrence: .weekly)
        if cutOffLater {
            try fixture.second.store.removeBlackout(try #require(skipped.occurrence(on: try noon("2026-12-24"))), future: true)
        } else {
            let preview = try fixture.second.store.previewBlackout(candidate,
                replacing: try #require(skipped.occurrence(on: try noon(firstDate))))
            try fixture.second.store.saveBlackout(preview)
        }
        let change = try #require(try await fixture.upload(fixture.second).first)
        try await fixture.upload(fixture.first)
        try await fixture.fetch([change.operation.id], on: fixture.first)
        try await fixture.fetch([restored.id], on: fixture.second)
        let combined = try #require(try fixture.first.store.trainerBlocks().first)
        #expect(try fixture.second.store.trainerBlocks() == [combined])
        #expect(combined.title == (cutOffLater ? original.title : candidate.title))
        #expect(combined.localMinutes == (cutOffLater ? original.localMinutes : candidate.localMinutes))
        #expect(combined.effectiveLastDate == (cutOffLater ? "2026-12-23" : nil))
        #expect(try combined.occurrence(on: noon(restoredDate)) != nil)
        #expect(try fixture.first.store.blackoutSyncConflicts().isEmpty)
        #expect(try fixture.second.store.blackoutSyncConflicts().isEmpty)
        try await fixture.checkCaughtUp()
    }

    @Test(arguments: [false, true])
    func eitherPeerCanChooseTheOtherEffectWhenRestoreCompetesWithEndingTheSeries(chooseOnFirst: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let restoredDate = "2026-12-17"
        let cutoff = "2026-12-10"
        let original = try await publishBlackout(on: "2026-12-10", author: fixture.first, receiver: fixture.second,
                                                 fixture: fixture, repeats: true)
        try fixture.first.store.removeBlackout(try #require(original.occurrence(on: try noon(restoredDate))))
        let firstSkip = try #require(try await fixture.upload(fixture.first).first)
        try await fixture.fetch([firstSkip.operation.id], on: fixture.second)
        let skipped = try #require(try fixture.first.store.trainerBlocks().first)
        let selected = try #require(skipped.skippedOccurrence(on: try noon(restoredDate)))
        let restored = try fixture.first.store.restoreSkippedBlackout(selected)
        try fixture.second.store.removeBlackout(try #require(skipped.occurrence(on: try noon(cutoff))), future: true)
        #expect(try fixture.second.store.trainerBlocks().isEmpty)
        let endEntry = try #require(try await fixture.upload(fixture.second).first)
        try await fixture.upload(fixture.first)
        try await fixture.fetch([endEntry.operation.id], on: fixture.first)
        try await fixture.fetch([restored.id], on: fixture.second)
        let review = try #require(try fixture.first.store.blackoutSyncConflicts().first)
        #expect(try fixture.second.store.blackoutSyncConflicts() == [review])
        #expect(Set(review.options.map(\.id)) == [restored.id, endEntry.operation.id])
        #expect(review.options.first { $0.id == restored.id }?.occurrenceChange == .restore(restoredDate))
        #expect(review.options.first { $0.id == endEntry.operation.id }?.blocks == [])

        let chooser = chooseOnFirst ? fixture.first : fixture.second
        let receiver = chooseOnFirst ? fixture.second : fixture.first
        let otherEffect = chooseOnFirst ? endEntry.operation.id : restored.id
        let expectedBlocks = chooseOnFirst ? [] : [restored]
        let choice = try chooser.store.resolveBlackoutSyncConflict(review, keeping: otherEffect)
        let saved = try fixture.restoreLocal(from: chooser.store)
        #expect(try blackoutOutbox(in: saved) == [choice])
        #expect(try saved.trainerBlocks() == expectedBlocks)
        #expect(try saved.blackoutSyncConflicts().isEmpty)
        let sent = try await fixture.upload(chooser)
        #expect(sent.map(\.operation.id) == [choice])
        let wire = try PracticeBlackoutCommandWire.decode(try #require(sent.first), zone: .gmt)
        #expect(wire.kind == .choose)
        #expect(wire.keeping == otherEffect)
        #expect(Set(wire.compared ?? []) == [restored.id, endEntry.operation.id])
        try await fixture.fetch([choice], on: receiver)
        for peer in [chooser, receiver] {
            #expect(try peer.store.trainerBlocks() == expectedBlocks)
            #expect(try peer.store.blackoutSyncConflicts().isEmpty)
        }
        try await fixture.checkCaughtUp()
    }

    @Test(arguments: [false, true])
    func eitherPeerCanChooseTheOtherEffectWhenRemovalCompetesWithAnEdit(chooseOnFirst: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let date = "2026-12-10"
        let original = try await publishBlackout(on: date, author: fixture.first, receiver: fixture.second, fixture: fixture)
        let occurrence = try #require(original.occurrence(on: try noon(date)))
        try fixture.first.store.removeBlackout(occurrence)
        let independentBlock = try TrainerBlock(civilDate: "2026-12-11", localMinutes: 660..<720, zone: .gmt, title: "Away")
        let independent = try fixture.first.store.saveBlackout(fixture.first.store.previewBlackout(independentBlock))
        let changedTime = try TrainerBlock(civilDate: date, localMinutes: 630..<690, zone: .gmt, title: "Moved blackout")
        let edited = try fixture.second.store.saveBlackout(fixture.second.store.previewBlackout(changedTime, replacing: occurrence))
        let first = try await fixture.upload(fixture.first)
        #expect(first.count == 2)
        let removed = try #require(first.first { $0.operation.recordType == PracticeBlackoutSyncWire.commandType })
        let removal = try PracticeBlackoutCommandWire.decode(removed, zone: .gmt)
        #expect(removal.kind == .remove)
        #expect(removal.withdrawals == [original.id])
        try await fixture.upload(fixture.second)
        try await fixture.fetch([removed.operation.id, independent.id], on: fixture.second)
        try await fixture.fetch([edited.id], on: fixture.first)
        let review = try #require(try fixture.first.store.blackoutSyncConflicts().first)
        #expect(try fixture.second.store.blackoutSyncConflicts() == [review])
        #expect(Set(review.options.map(\.id)) == [removed.operation.id, edited.id])
        #expect(review.options.first { $0.id == edited.id }?.blocks == [edited])
        #expect(review.options.first { $0.id == removed.operation.id }?.blocks == [])

        let chooser = chooseOnFirst ? fixture.first : fixture.second
        let receiver = chooseOnFirst ? fixture.second : fixture.first
        let otherEffect = chooseOnFirst ? edited.id : removed.operation.id
        let expectedBlocks = chooseOnFirst ? [edited, independent] : [independent]
        let choice = try chooser.store.resolveBlackoutSyncConflict(review, keeping: otherEffect)
        let restored = try fixture.restoreLocal(from: chooser.store)
        #expect(try blackoutOutbox(in: restored) == [choice])
        #expect(try restored.trainerBlocks() == expectedBlocks)
        #expect(try restored.blackoutSyncConflicts().isEmpty)
        let sent = try await fixture.upload(chooser)
        #expect(sent.map(\.operation.id) == [choice])
        let resolution = try PracticeBlackoutCommandWire.decode(try #require(sent.first), zone: .gmt)
        #expect(resolution.kind == .choose)
        #expect(resolution.keeping == otherEffect)
        #expect(Set(resolution.compared ?? []) == [removed.operation.id, edited.id])
        try await fixture.fetch([choice], on: receiver)
        for peer in [chooser, receiver] {
            #expect(try peer.store.trainerBlocks() == expectedBlocks)
            #expect(try peer.store.blackoutSyncConflicts().isEmpty)
        }
        try await fixture.checkCaughtUp()
    }

    private func bookVisit(on date: String, author: DevelopmentProfileCloudFixture.Peer,
                           receiver: DevelopmentProfileCloudFixture.Peer,
                           fixture: DevelopmentProfileCloudFixture) async throws -> Appointment {
        let time = try AppointmentTime(civilDate: date, minuteOfDay: 600, zone: .gmt, duration: 60)
        let visit = try author.store.book(clientID: fixture.clientID, at: time)
        let entries = try await fixture.upload(author)
        try await fixture.fetch(entries.map(\.operation.id), on: receiver)
        return visit
    }

    private func publishBlackout(on date: String, author: DevelopmentProfileCloudFixture.Peer,
                                 receiver: DevelopmentProfileCloudFixture.Peer,
                                 fixture: DevelopmentProfileCloudFixture, repeats: Bool = false) async throws -> TrainerBlock {
        let proposal = try TrainerBlock(civilDate: date, localMinutes: 600..<660, zone: .gmt,
                                        title: "Unavailable", recurrence: repeats ? .weekly : nil)
        let saved = try author.store.saveBlackout(author.store.previewBlackout(proposal))
        let entries = try await fixture.upload(author)
        #expect(entries.map(\.operation.id) == [saved.id])
        #expect(try PracticeBlackoutSyncWire.decode(try #require(entries.first), zone: .gmt) == .add(saved))
        try await fixture.fetch([saved.id], on: receiver)
        return saved
    }

    private func noon(_ date: String) throws -> Date {
        try AppointmentTime(civilDate: date, minuteOfDay: 720, zone: .gmt, duration: 1).start
    }

    private func blackoutOutbox(in store: PracticeStore) throws -> Set<UUID> {
        try store.db.read { db in try Set(UUID.fetchAll(db, sql: "SELECT op_id FROM trainer_block_outbox")) }
    }
}
