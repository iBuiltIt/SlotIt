import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
@testable import SlotItSync
import Testing

@MainActor
struct DevelopmentWeeklyScheduleSyncTests {
    @Test(arguments: [false, true])
    func differentWindowsOnTheSameDayMergeAndRemainEditableAfterPendingRestore(reverse: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let base = [540..<660, 780..<900, 960..<1080]
        let author = reverse ? fixture.second : fixture.first
        let other = reverse ? fixture.first : fixture.second
        let root = try await establishHours(base, weekday: 2, in: fixture)
        let left = [570..<660, 780..<900, 960..<1080]
        let right = [540..<660, 780..<930, 960..<1080]
        try author.store.setPracticeHours(weekday: 2, windows: left)
        try other.store.setPracticeHours(weekday: 2, windows: right)
        let pending = try await fixture.pending(author)
        let leftID = try exactOperation(in: pending, of: .hours(weekday: 2, windows: left), parents: [root])
        let rightPending = try await fixture.pending(other)
        let rightID = try exactOperation(in: rightPending, of: .hours(weekday: 2, windows: right), parents: [root])
        #expect(pending.count == 1 && rightPending.count == 1)
        let local = try fixture.restoreLocal(from: author.store)
        #expect(try pendingIDs(local) == [leftID])
        #expect(try local.practiceHours().windows(on: 2) == left)
        try checkSaved(pending, in: local)

        #expect(try await fixture.upload(author) == pending)
        #expect(try await fixture.upload(other) == rightPending)
        try await fixture.fetch([leftID, leftID], on: other)
        try await fixture.fetch([rightID], on: author)
        let combined = [570..<660, 780..<930, 960..<1080]
        for peer in [author, other] {
            #expect(try peer.store.practiceHours().windows(on: 2) == combined)
            #expect(try peer.store.weeklyScheduleConflicts().isEmpty)
            try checkSaved(pending + rightPending, in: peer.store)
        }
        try await fixture.checkCaughtUp()

        let recovered = try await fixture.restore(from: other.store)
        #expect(try recovered.first.store.practiceHours().windows(on: 2) == combined)
        let laterLeft = [570..<680, 780..<930, 960..<1080]
        let laterRight = [570..<660, 780..<930, 990..<1080]
        try recovered.first.store.setPracticeHours(weekday: 2, windows: laterLeft)
        try recovered.second.store.setPracticeHours(weekday: 2, windows: laterRight)
        let first = try await recovered.upload(recovered.first)
        let second = try await recovered.upload(recovered.second)
        let newLeft = try exactOperation(in: first, of: .hours(weekday: 2, windows: laterLeft),
                                         parents: [leftID, rightID], writing: [.practiceHours])
        let newRight = try exactOperation(in: second, of: .hours(weekday: 2, windows: laterRight),
                                          parents: [leftID, rightID], writing: [.practiceHours])
        try await recovered.fetch([newRight], on: recovered.first)
        try await recovered.fetch([newLeft], on: recovered.second)
        for peer in [recovered.first, recovered.second] {
            #expect(try peer.store.practiceHours().windows(on: 2) == [570..<680, 780..<930, 990..<1080])
            #expect(try peer.store.weeklyScheduleConflicts().isEmpty)
        }
        try await recovered.checkCaughtUp()

        let fromPending = try await fixture.restore(from: local)
        #expect(try fromPending.second.store.practiceHours().windows(on: 2) == left)
        let afterRestore = [570..<660, 780..<900, 990..<1080]
        try fromPending.second.store.setPracticeHours(weekday: 2, windows: afterRestore)
        let subsequent = try await fromPending.upload(fromPending.second)
        let subsequentID = try exactOperation(in: subsequent, of: .hours(weekday: 2, windows: afterRestore), parents: [leftID])
        try await fromPending.fetch([subsequentID], on: fromPending.first)
        #expect(try fromPending.first.store.practiceHours().windows(on: 2) == afterRestore)
        try await fromPending.checkCaughtUp()
    }

    @Test(arguments: [false, true])
    func isolatedPracticeHoursSplitMergesWithAnAfternoonEditAndRestoresPendingWork(reverseDelivery: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let base = [540..<660, 780..<900, 960..<1080]
        let root = try await establishHours(base, weekday: 5, in: fixture)
        let splitAuthor = reverseDelivery ? fixture.second : fixture.first
        let afternoonAuthor = reverseDelivery ? fixture.first : fixture.second
        let split = [540..<600, 630..<660, 780..<900, 960..<1080]
        let afternoon = [540..<660, 780..<930, 960..<1080]
        try splitAuthor.store.setPracticeHours(weekday: 5, windows: split)
        try afternoonAuthor.store.setPracticeHours(weekday: 5, windows: afternoon)
        let pendingSplit = try await fixture.pending(splitAuthor)
        let pendingAfternoon = try await fixture.pending(afternoonAuthor)
        #expect(pendingSplit.count == 1 && pendingAfternoon.count == 1)
        let splitID = try exactOperation(in: pendingSplit, of: .hours(weekday: 5, windows: split), parents: [root])
        let afternoonID = try exactOperation(in: pendingAfternoon, of: .hours(weekday: 5, windows: afternoon), parents: [root])
        let local = try fixture.restoreLocal(from: splitAuthor.store)
        #expect(try pendingIDs(local) == [splitID])
        #expect(try local.practiceHours().windows(on: 5) == split)
        try checkSaved(pendingSplit, in: local)

        let deliveries = [(splitAuthor, pendingSplit, splitID, afternoonAuthor),
                          (afternoonAuthor, pendingAfternoon, afternoonID, splitAuthor)]
        for (sender, operations, id, receiver) in reverseDelivery ? Array(deliveries.reversed()) : deliveries {
            #expect(try await fixture.upload(sender) == operations)
            try await fixture.fetch([id, id], on: receiver)
        }
        let merged = [540..<600, 630..<660, 780..<930, 960..<1080]
        for peer in [fixture.first, fixture.second] {
            #expect(try peer.store.practiceHours().windows(on: 5) == merged)
            #expect(try peer.store.weeklyScheduleConflicts().isEmpty)
            try checkSaved(pendingSplit + pendingAfternoon, in: peer.store)
        }
        try await fixture.checkCaughtUp()

        let recovered = try await fixture.restore(from: local)
        #expect(try recovered.second.store.practiceHours().windows(on: 5) == split)
        try recovered.second.store.setPracticeHours(weekday: 5, windows: merged)
        let fromPending = try await recovered.upload(recovered.second)
        let recoveredID = try exactOperation(in: fromPending, of: .hours(weekday: 5, windows: merged), parents: [splitID])
        try await recovered.fetch([recoveredID], on: recovered.first)
        #expect(try recovered.first.store.practiceHours().windows(on: 5) == merged)
        #expect(try recovered.first.store.weeklyScheduleConflicts().isEmpty)
        try await recovered.checkCaughtUp()

        let restoredMerge = try await fixture.restore(from: afternoonAuthor.store)
        let later = [540..<600, 645..<660, 780..<930, 960..<1080]
        try restoredMerge.first.store.setPracticeHours(weekday: 5, windows: later)
        let submitted = try await restoredMerge.upload(restoredMerge.first)
        let laterID = try exactOperation(in: submitted, of: .hours(weekday: 5, windows: later),
                                          parents: [splitID, afternoonID], writing: [.practiceHours])
        try await restoredMerge.fetch([laterID], on: restoredMerge.second)
        #expect(try restoredMerge.second.store.practiceHours().windows(on: 5) == later)
        #expect(try restoredMerge.second.store.weeklyScheduleConflicts().isEmpty)
        try await restoredMerge.checkCaughtUp()
    }

    @Test(arguments: [false, true])
    func choosingTheOtherPeersDisputedWindowKeepsIndependentWindowsAndOtherReviews(chooseOnFirst: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let base = [540..<660, 780..<900, 960..<1080]
        let root = try await establishHours(base, weekday: 3, in: fixture)
        _ = try await establishAvailability(fixture)
        let left = [510..<660, 810..<900, 960..<1080]
        let right = [570..<670, 780..<900, 975..<1080]
        try fixture.first.store.setPracticeHours(weekday: 3, windows: left)
        try fixture.second.store.setPracticeHours(weekday: 3, windows: right)
        try fixture.first.store.setPracticeHours(weekday: 4, windows: [])
        try fixture.second.store.setPracticeHours(weekday: 4, windows: [600..<1200])
        try fixture.first.store.setWeeklyAvailability(.init(weekday: 3, window: 540..<1200, preference: 630..<750), for: fixture.clientID)
        try fixture.second.store.setWeeklyAvailability(.init(weekday: 3, window: 480..<1170, preference: 630..<750), for: fixture.clientID)
        let leftEntries = try await fixture.upload(fixture.first)
        let rightEntries = try await fixture.upload(fixture.second)
        let leftID = try exactOperation(in: leftEntries, of: .hours(weekday: 3, windows: left), parents: [root])
        let rightID = try exactOperation(in: rightEntries, of: .hours(weekday: 3, windows: right), parents: [root])
        try await fixture.fetch(rightEntries.map(\.operation.id), on: fixture.first)
        try await fixture.fetch(leftEntries.map(\.operation.id), on: fixture.second)

        let reviews = try fixture.first.store.weeklyScheduleConflicts()
        #expect(try fixture.second.store.weeklyScheduleConflicts() == reviews)
        #expect(reviews.count == 3)
        let hours = try #require(reviews.first { $0.id.subject == .practiceHours(weekday: 3) })
        let unresolved = reviews.filter { $0.id != hours.id }
        let leftOption = [510..<660, 810..<900, 975..<1080]
        let rightOption = [570..<670, 810..<900, 975..<1080]
        #expect(hours.observedRevisions == [leftID, rightID])
        #expect(hours.options.first { $0.revisions == [leftID] }?.windows == leftOption)
        #expect(hours.options.first { $0.revisions == [rightID] }?.windows == rightOption)
        for peer in [fixture.first, fixture.second] {
            #expect(try peer.store.practiceHours().windows(on: 3) == [540..<660, 810..<900, 975..<1080])
        }

        let chooser = chooseOnFirst ? fixture.first : fixture.second
        let other = chooseOnFirst ? fixture.second : fixture.first
        let selected = chooseOnFirst ? rightOption : leftOption
        let choice = try chooser.store.resolveWeeklyScheduleConflict(hours, keeping: chooseOnFirst ? rightID : leftID)
        let pending = try await fixture.pending(chooser)
        #expect(pending.count == 1)
        #expect(try exactOperation(in: pending, of: .hours(weekday: 3, windows: selected),
                                   parents: [leftID, rightID], writing: [.practiceHours]) == choice)
        let local = try fixture.restoreLocal(from: chooser.store)
        #expect(try local.weeklyScheduleConflicts() == unresolved)
        #expect(try local.practiceHours().windows(on: 3) == selected)
        #expect(try pendingIDs(local) == [choice])
        try checkSaved(pending, in: local)
        #expect(try await fixture.upload(chooser) == pending)
        try await fixture.fetch([choice], on: other)
        #expect(try other.store.weeklyScheduleConflicts() == unresolved)
        #expect(try other.store.practiceHours().windows(on: 3) == selected)
        try await fixture.checkCaughtUp()

        let recovered = try await fixture.restore(from: local)
        let further = Array(selected.dropLast()) + [975..<1100]
        try recovered.second.store.setPracticeHours(weekday: 3, windows: further)
        let sent = try await recovered.upload(recovered.second)
        let furtherID = try exactOperation(in: sent, of: .hours(weekday: 3, windows: further), parents: [choice])
        try await recovered.fetch([furtherID], on: recovered.first)
        #expect(try recovered.first.store.weeklyScheduleConflicts() == unresolved)
        #expect(try recovered.first.store.practiceHours().windows(on: 3) == further)
        try await recovered.checkCaughtUp()
    }

    @Test func overlappingNeighborEditsStayTogetherWhileAnIndependentWindowMerges() async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let base = [540..<660, 780..<900, 960..<1080]
        let root = try await establishHours(base, weekday: 4, in: fixture)
        let left = [540..<745, 780..<900, 975..<1080]
        let right = [540..<660, 700..<900, 960..<1080]
        try fixture.first.store.setPracticeHours(weekday: 4, windows: left)
        try fixture.second.store.setPracticeHours(weekday: 4, windows: right)
        let first = try await fixture.upload(fixture.first)
        let second = try await fixture.upload(fixture.second)
        let leftID = try exactOperation(in: first, of: .hours(weekday: 4, windows: left), parents: [root])
        let rightID = try exactOperation(in: second, of: .hours(weekday: 4, windows: right), parents: [root])
        try await fixture.fetch([leftID], on: fixture.second)
        try await fixture.fetch([rightID], on: fixture.first)
        let review = try #require(try fixture.first.store.weeklyScheduleConflicts().first)
        let rightOption = [540..<660, 700..<900, 975..<1080]
        #expect(review.options.first { $0.revisions == [leftID] }?.windows == left)
        #expect(review.options.first { $0.revisions == [rightID] }?.windows == rightOption)
        #expect(try fixture.second.store.weeklyScheduleConflicts() == [review])
        #expect(try fixture.second.store.practiceHours().windows(on: 4) == [540..<660, 780..<900, 975..<1080])
        let choice = try fixture.first.store.resolveWeeklyScheduleConflict(review, keeping: rightID)
        let sent = try await fixture.upload(fixture.first)
        #expect(try exactOperation(in: sent, of: .hours(weekday: 4, windows: rightOption),
                                   parents: [leftID, rightID], writing: [.practiceHours]) == choice)
        try await fixture.fetch([choice], on: fixture.second)
        #expect(try fixture.second.store.practiceHours().windows(on: 4) == rightOption)
        #expect(try fixture.second.store.weeklyScheduleConflicts().isEmpty)
        try await fixture.checkCaughtUp()
    }

    enum AmbiguousHoursEdit: CaseIterable, Sendable {
        case unanchoredMove, changedOutsideBoundary, bothEditTheSplitWindow
    }

    @Test(arguments: AmbiguousHoursEdit.allCases)
    func ambiguousSplitsAndUnanchoredMovesKeepTheAuthoredWholeDayChoices(edit: AmbiguousHoursEdit) async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let base = [540..<660, 780..<900]
        let root = try await establishHours(base, weekday: 5, in: fixture)
        let left = switch edit {
        case .unanchoredMove: [400..<500, 780..<900]
        case .changedOutsideBoundary: [540..<600, 630..<650, 780..<900]
        case .bothEditTheSplitWindow: [540..<600, 630..<660, 780..<900]
        }
        let right = [edit == .bothEditTheSplitWindow ? 550..<660 : 540..<660, 780..<940]
        try fixture.first.store.setPracticeHours(weekday: 5, windows: left)
        try fixture.second.store.setPracticeHours(weekday: 5, windows: right)
        let first = try await fixture.upload(fixture.first)
        let second = try await fixture.upload(fixture.second)
        let leftID = try exactOperation(in: first, of: .hours(weekday: 5, windows: left), parents: [root])
        let rightID = try exactOperation(in: second, of: .hours(weekday: 5, windows: right), parents: [root])
        try await fixture.fetch([leftID], on: fixture.second)
        try await fixture.fetch([rightID], on: fixture.first)
        let review = try #require(try fixture.first.store.weeklyScheduleConflicts().first)
        #expect(review.options.first { $0.revisions == [leftID] }?.windows == left)
        #expect(review.options.first { $0.revisions == [rightID] }?.windows == right)
        for peer in [fixture.first, fixture.second] {
            #expect(try peer.store.weeklyScheduleConflicts() == [review])
            #expect(try peer.store.practiceHours().windows(on: 5) == base)
        }
        try await fixture.checkCaughtUp()
    }

    @Test(arguments: [false, true])
    func restoringAndReapplyingScheduleValuesUsesNewRevisions(restoreReapply: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let author = fixture.first
        let peer = fixture.second
        let original = try WeeklyAvailability(weekday: 3, window: 480..<1200)
        let edited = try WeeklyAvailability(weekday: 3, window: 600..<1200, preference: 660..<720)
        let originalHours = try author.store.practiceHours().windows(on: 2)
        let editedHours = [600..<720, 780..<1080]
        try author.store.setWeeklyAvailability(original, for: fixture.clientID)
        let root = try await fixture.upload(author)
        try await fixture.fetch(root.map(\.operation.id), on: peer)
        let rootAvailability = try exactOperation(in: root, of: .availability(clientID: fixture.clientID, original), parents: [])

        try author.store.setPracticeHours(weekday: 2, windows: editedHours)
        try author.store.setWeeklyAvailability(edited, for: fixture.clientID)
        let edits = try await fixture.upload(author)
        let hoursEdit = try exactOperation(in: edits, of: .hours(weekday: 2, windows: editedHours), parents: [])
        let availabilityEdit = try exactOperation(in: edits, of: .availability(clientID: fixture.clientID, edited), parents: [rootAvailability])
        try await fixture.fetch(edits.map(\.operation.id), on: peer)
        try peer.store.setPracticeHours(weekday: 5, windows: [660..<900])
        let independent = try await fixture.upload(peer)
        try await fixture.fetch(independent.map(\.operation.id), on: author)

        try author.store.setPracticeHours(weekday: 2, windows: originalHours)
        try author.store.setWeeklyAvailability(original, for: fixture.clientID)
        let undo = try await fixture.pending(author)
        let hoursUndo = try exactOperation(in: undo, of: .hours(weekday: 2, windows: originalHours), parents: [hoursEdit])
        let availabilityUndo = try exactOperation(in: undo, of: .availability(clientID: fixture.clientID, original), parents: [availabilityEdit])
        if restoreReapply {
            #expect(try await fixture.upload(author) == undo)
            try await fixture.fetch(undo.map(\.operation.id), on: peer)
            try author.store.setPracticeHours(weekday: 2, windows: editedHours)
            try author.store.setWeeklyAvailability(edited, for: fixture.clientID)
        }
        let pending = try await fixture.pending(author)
        #expect(pending.count == 2)
        if restoreReapply {
            _ = try exactOperation(in: pending, of: .hours(weekday: 2, windows: editedHours), parents: [hoursUndo])
            _ = try exactOperation(in: pending, of: .availability(clientID: fixture.clientID, edited), parents: [availabilityUndo])
        }
        let expectedHours = restoreReapply ? editedHours : originalHours
        let expectedAvailability = restoreReapply ? edited : original
        let local = try fixture.restoreLocal(from: author.store)
        #expect(try pendingIDs(local) == Set(pending.map(\.operation.id)))
        #expect(try local.practiceHours().windows(on: 2) == expectedHours)
        #expect(try local.weeklyAvailability(for: fixture.clientID) == [expectedAvailability])
        #expect(try await fixture.upload(author) == pending)
        try await fixture.fetch(pending.map(\.operation.id), on: peer)
        #expect(try peer.store.practiceHours().windows(on: 5) == [660..<900])
        #expect(try peer.store.practiceHours().windows(on: 2) == expectedHours)
        #expect(try peer.store.weeklyAvailability(for: fixture.clientID) == [expectedAvailability])
        try await fixture.checkCaughtUp()

        let restored = try await fixture.restore(from: author.store)
        try restored.second.store.setPracticeHours(weekday: 5, windows: [])
        let further = try await restored.upload(restored.second)
        #expect(further.count == 1)
        try await restored.fetch(further.map(\.operation.id), on: restored.first)
        #expect(try restored.first.store.practiceHours().windows(on: 5).isEmpty)
        #expect(try restored.first.store.weeklyAvailability(for: fixture.clientID) == [expectedAvailability])
        try await restored.checkCaughtUp()
    }

    @Test(arguments: [false, true])
    func compatibleChangesSendThroughTheAppAdapterAndRestoreWithPendingWork(reverseFetch: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let root = try await establishAvailability(fixture)
        let window = 600..<1230
        try fixture.first.store.setWeeklyAvailability(.init(weekday: 3, window: window, preference: 630..<750), for: fixture.clientID)
        try fixture.second.store.setWeeklyAvailability(.init(weekday: 3, window: 480..<1200), for: fixture.clientID)
        try fixture.first.store.setPracticeHours(weekday: 2, windows: [600..<720, 780..<1140])
        try fixture.second.store.setPracticeHours(weekday: 4, windows: [])
        let left = try await fixture.pending(fixture.first)
        let right = try await fixture.pending(fixture.second)
        let leftAvailability = try exactOperation(in: left, of: .availability(clientID: fixture.clientID,
            .init(weekday: 3, window: window, preference: 630..<750)), parents: [root])
        _ = try exactOperation(in: left, of: .hours(weekday: 2, windows: [600..<720, 780..<1140]), parents: [])
        let rightAvailability = try exactOperation(in: right, of: .availability(clientID: fixture.clientID,
            .init(weekday: 3, window: 480..<1200)), parents: [root])
        _ = try exactOperation(in: right, of: .hours(weekday: 4, windows: []), parents: [])
        #expect(left.count == 2)
        #expect(right.count == 2)

        let pendingBackup = try fixture.restoreLocal(from: fixture.first.store)
        #expect(try pendingIDs(pendingBackup) == Set(left.map(\.operation.id)))
        try checkSaved(left, in: pendingBackup)

        if reverseFetch {
            #expect(try await fixture.upload(fixture.second) == right)
            try await fixture.fetch(right.map(\.operation.id), on: fixture.first)
            #expect(try await fixture.upload(fixture.first, acknowledge: false) == left)
            try await fixture.fetch(left.map(\.operation.id) + [leftAvailability], on: fixture.second)
        } else {
            #expect(try await fixture.upload(fixture.first, acknowledge: false) == left)
            try await fixture.fetch(left.map(\.operation.id), on: fixture.second)
            #expect(try await fixture.upload(fixture.second) == right)
            try await fixture.fetch(right.map(\.operation.id) + [rightAvailability], on: fixture.first)
        }
        #expect(try await fixture.upload(fixture.first) == left)
        try await fixture.checkCaughtUp()
        let matching = try WeeklyAvailability(weekday: 3, window: window)
        for peer in [fixture.first, fixture.second] {
            #expect(try peer.store.weeklyAvailability(for: fixture.clientID) == [matching])
            #expect(try peer.store.practiceHours().windows(on: 2) == [600..<720, 780..<1140])
            #expect(try peer.store.practiceHours().windows(on: 4) == [])
            #expect(try peer.store.weeklyScheduleConflicts() == [])
            #expect(try pendingIDs(peer.store).isEmpty)
            try checkSaved(left + right, in: peer.store)
        }

        let recovered = try await fixture.restore(from: fixture.first.store)
        let followUp = try WeeklyAvailability(weekday: 3, window: window, preference: 660..<720)
        try recovered.first.store.setWeeklyAvailability(followUp, for: recovered.clientID)
        let next = try await recovered.upload(recovered.first)
        _ = try exactOperation(in: next, of: .availability(clientID: recovered.clientID, followUp),
                               parents: [leftAvailability, rightAvailability], writing: [.preferredWindow])
        try await recovered.fetch(next.map(\.operation.id), on: recovered.second)
        #expect(try recovered.second.store.weeklyAvailability(for: recovered.clientID) == [followUp])
        try await recovered.checkCaughtUp()
    }

    @Test(arguments: [false, true])
    func eitherPeerCanKeepTheOtherPeersValueAndPreserveOtherReviews(chooseOnFirst: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let root = try await establishAvailability(fixture)
        let leftValue = try WeeklyAvailability(weekday: 3, window: 540..<1110, preference: 660..<750)
        let rightValue = try WeeklyAvailability(weekday: 3, window: 630..<1170)
        try fixture.first.store.setWeeklyAvailability(leftValue, for: fixture.clientID)
        try fixture.second.store.setWeeklyAvailability(rightValue, for: fixture.clientID)
        try fixture.first.store.setPracticeHours(weekday: 4, windows: [])
        try fixture.second.store.setPracticeHours(weekday: 4, windows: [540..<1080])
        try fixture.second.store.setPracticeHours(weekday: 5, windows: [600..<900])
        let right = try await fixture.upload(fixture.second)
        try await fixture.fetch(right.map(\.operation.id), on: fixture.first)
        let left = try await fixture.upload(fixture.first)
        try await fixture.fetch(left.map(\.operation.id), on: fixture.second)
        let leftID = try exactOperation(in: left, of: .availability(clientID: fixture.clientID, leftValue), parents: [root])
        let rightID = try exactOperation(in: right, of: .availability(clientID: fixture.clientID, rightValue), parents: [root])
        let leftHoursID = try exactOperation(in: left, of: .hours(weekday: 4, windows: []), parents: [])
        let rightHoursID = try exactOperation(in: right, of: .hours(weekday: 4, windows: [540..<1080]), parents: [])
        let edits = [leftID, rightID]
        let reviews = try fixture.first.store.weeklyScheduleConflicts()
        #expect(try fixture.second.store.weeklyScheduleConflicts() == reviews)
        #expect(Set(reviews.map(\.id.field)) == [.availabilityWindow, .preferredWindow, .practiceHours])
        let window = try #require(reviews.first { $0.id.field == .availabilityWindow })
        #expect(window.id.subject == .clientAvailability(clientID: fixture.clientID, weekday: 3))
        #expect(window.observedRevisions == Set(edits))
        #expect(Set(window.options.map(\.windows)) == [[540..<1110], [630..<1170]])
        let preference = try #require(reviews.first { $0.id.field == .preferredWindow })
        #expect(preference.id.subject == window.id.subject)
        #expect(Set(preference.options.map(\.windows)) == [[660..<750], []])
        let hours = try #require(reviews.first { $0.id.field == .practiceHours })
        #expect(hours.id.subject == .practiceHours(weekday: 4))
        #expect(hours.observedRevisions == [leftHoursID, rightHoursID])
        #expect(Set(hours.options.map(\.windows)) == [[], [540..<1080]])

        let local = chooseOnFirst ? fixture.first : fixture.second
        let other = chooseOnFirst ? fixture.second : fixture.first
        let selected = chooseOnFirst ? rightValue : leftValue
        let selectedID = chooseOnFirst ? rightID : leftID
        let selectedHours = chooseOnFirst ? [540..<1080] : []
        let selectedHoursID = chooseOnFirst ? rightHoursID : leftHoursID
        let choice = try local.store.resolveWeeklyScheduleConflict(window, keeping: selectedID)
        let remaining = try local.store.weeklyScheduleConflicts()
        #expect(Set(remaining.map(\.id.field)) == [.preferredWindow, .practiceHours])
        #expect(throws: PracticeWeeklyScheduleSyncError.conflictChanged) {
            try local.store.resolveWeeklyScheduleConflict(window, keeping: selectedID)
        }
        let pendingChoice = try await fixture.pending(local)
        #expect(pendingChoice.map(\.operation.id) == [choice])
        _ = try exactOperation(in: pendingChoice, of: .availability(clientID: fixture.clientID,
            .init(weekday: 3, window: selected.window, preference: 630..<750)), parents: Set(edits), writing: [.availabilityWindow])

        let restored = try fixture.restoreLocal(from: local.store)
        #expect(try pendingIDs(restored) == [choice])
        #expect(try restored.weeklyScheduleConflicts() == remaining)
        try checkSaved(left + right + pendingChoice, in: restored)
        let sent = try await fixture.upload(local)
        try await fixture.fetch(sent.map(\.operation.id), on: other)
        #expect(try other.store.weeklyScheduleConflicts() == remaining)

        let followUps = try remaining.map { dispute in
            try local.store.resolveWeeklyScheduleConflict(dispute, keeping: dispute.id.field == .practiceHours ? selectedHoursID : selectedID)
        }
        let decisions = try await fixture.upload(local)
        #expect(Set(decisions.map(\.operation.id)) == Set(followUps))
        try await fixture.fetch(decisions.map(\.operation.id).reversed(), on: other)
        for peer in [local, other] {
            #expect(try peer.store.weeklyAvailability(for: fixture.clientID) == [selected])
            #expect(try peer.store.practiceHours().windows(on: 4) == selectedHours)
            #expect(try peer.store.practiceHours().windows(on: 5) == [600..<900])
            #expect(try peer.store.weeklyScheduleConflicts() == [])
            #expect(try pendingIDs(peer.store).isEmpty)
        }
        try await fixture.checkCaughtUp()
    }

    @Test(arguments: [false, true])
    func concurrentWeekdayChoicesMergeWhenEqualAndKeepBothAuthorsWhenDifferent(equal: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let early = [480..<900]
        let late = [780..<1200]
        try fixture.first.store.setPracticeHours(weekday: 4, windows: early)
        try fixture.second.store.setPracticeHours(weekday: 4, windows: late)
        let first = try await fixture.upload(fixture.first)
        let second = try await fixture.upload(fixture.second)
        let firstID = try #require(first.first?.operation.id)
        let secondID = try #require(second.first?.operation.id)
        try await fixture.fetch([secondID], on: fixture.first)
        try await fixture.fetch([firstID], on: fixture.second)
        let review = try #require(try fixture.first.store.weeklyScheduleConflicts().first)
        #expect(try fixture.second.store.weeklyScheduleConflicts() == [review])

        let firstChoice = try fixture.first.store.resolveWeeklyScheduleConflict(review, keeping: secondID)
        let secondChoice = try fixture.second.store.resolveWeeklyScheduleConflict(review, keeping: equal ? secondID : firstID)
        #expect(try await fixture.upload(fixture.first).map(\.operation.id) == [firstChoice])
        #expect(try await fixture.upload(fixture.second).map(\.operation.id) == [secondChoice])
        try await fixture.fetch([secondChoice], on: fixture.first)
        try await fixture.fetch([firstChoice], on: fixture.second)

        if !equal {
            let reopened = try #require(try fixture.first.store.weeklyScheduleConflicts().first)
            #expect(try fixture.second.store.weeklyScheduleConflicts() == [reopened])
            #expect(reopened.id == review.id)
            #expect(reopened.observedRevisions == [firstChoice, secondChoice])
            #expect(Set(reopened.options.map(\.windows)) == [early, late])
            let decision = try fixture.second.store.resolveWeeklyScheduleConflict(reopened, keeping: firstChoice)
            #expect(try await fixture.upload(fixture.second).map(\.operation.id) == [decision])
            try await fixture.fetch([decision], on: fixture.first)
        }
        for peer in [fixture.first, fixture.second] {
            #expect(try peer.store.practiceHours().windows(on: 4) == late)
            #expect(try peer.store.weeklyScheduleConflicts().isEmpty)
            #expect(try pendingIDs(peer.store).isEmpty)
        }
        try await fixture.checkCaughtUp()
    }

    private func establishHours(_ windows: [Range<Int>], weekday: Int, in fixture: DevelopmentProfileCloudFixture) async throws -> UUID {
        try fixture.first.store.setPracticeHours(weekday: weekday, windows: windows)
        let operations = try await fixture.upload(fixture.first)
        #expect(operations.count == 1)
        let root = try exactOperation(in: operations, of: .hours(weekday: weekday, windows: windows), parents: [])
        try await fixture.fetch([root], on: fixture.second)
        return root
    }

    private func establishAvailability(_ fixture: DevelopmentProfileCloudFixture) async throws -> UUID {
        try fixture.first.store.setWeeklyAvailability(.init(weekday: 3, window: 480..<1200, preference: 630..<750),
                                                      for: fixture.clientID)
        let sent = try await fixture.upload(fixture.first)
        let root = try #require(sent.first?.operation.id)
        #expect(sent.count == 1)
        try await fixture.fetch([root], on: fixture.second)
        return root
    }

    private func exactOperation(in candidates: [PracticeSyncStoredOperation], of value: PracticeWeeklyScheduleValue,
                                parents: Set<UUID>, writing: Set<PracticeWeeklyScheduleField>? = nil) throws -> UUID {
        let matching = try candidates.filter { try PracticeWeeklyScheduleSyncRevision.decode($0).value.subject == value.subject }
        #expect(matching.count == 1)
        let entry = try #require(matching.first)
        let revision = try PracticeWeeklyScheduleSyncRevision.decode(entry)
        #expect(revision.value == value)
        #expect(revision.predecessors == parents)
        #expect(revision.writing == writing)
        return revision.id
    }

    private func pendingIDs(_ store: PracticeStore) throws -> Set<UUID> {
        try store.db.read { db in
            try Set(UUID.fetchAll(db, sql: """
                SELECT op_id FROM client_schedule_outbox
                UNION SELECT hours_op_id FROM practice_data_outbox WHERE hours_op_id IS NOT NULL
                """))
        }
    }

    private func checkSaved(_ entries: [PracticeSyncStoredOperation], in store: PracticeStore) throws {
        let history = try store.db.read { try PracticeWeeklyScheduleSyncHistory(in: $0) }
        for entry in entries { #expect(history.exactWire[entry.operation.id] == entry.operation) }
    }
}
