import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
import Testing

@Suite struct PracticeMixedNoteSyncTests {
    @Test(arguments: [false, true])
    func mixedReceiptsWaitForTheProfileBookingAndNoteParents(reverse: Bool) throws {
        let fixture = try MixedNoteFixture()
        let receiver = try fixture.peer()
        let draft = LocalPracticeDraft(id: UUID(), kind: .sessionNote, payload: Data("Fake unfinished draft".utf8))
        try receiver.saveLocalDraft(draft)
        let waiting = fixture.entries.filter { $0 != fixture.profile }
        try receiver.applyReceivedPracticeSyncOperations(reverse ? Array(waiting.reversed()) : waiting, for: fixture.binding)
        #expect(try receiver.appointments().isEmpty)
        #expect(try fixture.note(in: receiver) == nil)
        #expect(try fixture.variants(for: fixture.choice, in: receiver) == [fixture.choice])

        try receiver.applyReceivedPracticeSyncOperations([fixture.profile], for: fixture.binding)
        try fixture.checkProjected(in: receiver)
        try receiver.applyReceivedPracticeSyncOperations(Array(fixture.entries.reversed()) + fixture.entries, for: fixture.binding)
        try fixture.checkProjected(in: receiver)
        for entry in fixture.entries {
            #expect(try fixture.variants(for: entry, in: receiver) == [entry])
        }
        #expect(try receiver.localDraft() == draft)
        #expect(try receiver.ledgerHistory().isEmpty)
        #expect(try receiver.pendingPracticeSyncOperations(for: fixture.binding, includesClientProfiles: true, includesDatedAbsences: true).isEmpty)
        #expect(try receiver.pendingSessionNoteConflictResolutions(for: fixture.binding).isEmpty)
    }

    @Test(arguments: [false, true])
    func mixedSameIDVariantsAreReservedBeforeEitherProjection(reverse: Bool) throws {
        let fixture = try MixedNoteFixture()
        for other in [fixture.profile, fixture.booking, fixture.absence] {
            for note in [fixture.original, fixture.choice] {
                let alias = fixture.alias(note, id: other.operation.id)
                let receiver = try fixture.peer()
                let operations = fixture.entries.filter { $0 != note } + [alias]
                try receiver.applyReceivedPracticeSyncOperations(reverse ? Array(operations.reversed()) : operations, for: fixture.binding)
                let variants = try fixture.variants(for: other, in: receiver)
                #expect(variants.count == 2 && variants.contains(other) && variants.contains(alias))
                #expect(try receiver.db.read { try PracticeBookingSync.isQuarantined(other.operation.id, in: $0) })
                #expect(try receiver.db.read { try PracticeSessionNoteSyncInbox.materializedRecordType(for: other.operation.id, in: $0) } == nil)
                #expect(try fixture.note(in: receiver) == nil)
                if other == fixture.profile {
                    #expect(try receiver.clients().isEmpty)
                } else if other == fixture.booking {
                    #expect(try receiver.appointments().isEmpty)
                } else {
                    #expect(try receiver.clientAbsences(for: fixture.visit.client.id).isEmpty)
                }
            }
        }
    }

    @Test func aQuarantinedProfileRootHoldsNotesOnItsAlreadyMaterializedBooking() throws {
        let fixture = try MixedNoteFixture()
        let receiver = try fixture.peer()
        try receiver.applyReceivedPracticeSyncOperations([fixture.booking, fixture.profile], for: fixture.binding)
        #expect(try receiver.appointments() == [fixture.visit])
        let alias = fixture.alias(fixture.absence, id: fixture.profile.operation.id)
        try receiver.applyReceivedPracticeSyncOperations([fixture.original, alias], for: fixture.binding)
        #expect(try fixture.variants(for: fixture.original, in: receiver) == [fixture.original])
        #expect(try fixture.note(in: receiver) == nil)
        #expect(try receiver.reviewSessionNoteConflict(for: fixture.visit.id, binding: fixture.binding).status == .unavailable(.quarantined))
    }

    @Test func exactPortableEvidenceLetsAnInstalledNoteQuarantineAMixedAlias() throws {
        let fixture = try MixedNoteFixture()
        let first = try fixture.peer()
        try first.applyReceivedPracticeSyncOperations(fixture.entries, for: fixture.binding)
        let snapshot = try first.captureInitialSyncSource()
        let binding = fixture.nextBinding(for: snapshot.baseline)
        let installed = try fixture.peer(baseline: snapshot.baseline, binding: binding)
        let alias = fixture.alias(fixture.absence, id: fixture.choice.operation.id, binding: binding)
        #expect(try fixture.variants(for: alias, in: installed).isEmpty)
        try installed.applyReceivedPracticeSyncOperations([alias], for: binding)
        let variants = try fixture.variants(for: alias, in: installed)
        #expect(variants.count == 2 && variants.contains(alias))
        #expect(variants.contains { $0.operation == fixture.choice.operation && $0.address == alias.address })
        #expect(try installed.reviewSessionNoteConflict(for: fixture.visit.id, binding: binding).status == .unavailable(.quarantined))
        #expect(try fixture.note(in: installed)?.revisionID == fixture.choice.operation.id)
        #expect(try installed.clientAbsences(for: fixture.visit.client.id).count == 1)
    }

    @Test func aMixedAliasWithoutExactInstalledNoteEvidenceRollsBack() throws {
        let fixture = try MixedNoteFixture()
        let first = try fixture.peer()
        try first.applyReceivedPracticeSyncOperations([fixture.profile, fixture.booking, fixture.original], for: fixture.binding)
        let snapshot = try first.captureInitialSyncSource()
        let binding = fixture.nextBinding(for: snapshot.baseline)
        let installed = try fixture.peer(baseline: snapshot.baseline, binding: binding)
        let alias = fixture.alias(fixture.absence, id: fixture.original.operation.id, binding: binding)
        let independent = fixture.alias(fixture.absence, id: UUID(), binding: binding)
        #expect(throws: PracticeSyncError.operationIdentityCollision) {
            try installed.applyReceivedPracticeSyncOperations([independent, alias], for: binding)
        }
        #expect(try fixture.variants(for: alias, in: installed).isEmpty)
        #expect(try fixture.variants(for: independent, in: installed).isEmpty)
        #expect(try fixture.note(in: installed)?.revisionID == fixture.original.operation.id)
        #expect(try installed.clientAbsences(for: fixture.visit.client.id).isEmpty)
    }

    @Test func aVerifiedInitialTailIncludesNotesAndKeepsSendingOffByDefault() throws {
        let fixture = try MixedNoteFixture()
        let receiver = try fixture.peer(tail: Array(fixture.entries.reversed()))
        try fixture.checkProjected(in: receiver)
        #expect(try receiver.pendingSessionNoteConflictResolutions(for: fixture.binding).isEmpty)

        let author = try fixture.peer(tail: [fixture.profile, fixture.booking])
        try author.saveSessionNote("Unsent fake note", for: fixture.visit.id, expectedRevisionID: nil)
        let pending = try #require(try author.pendingSessionNoteSyncOperations(for: fixture.binding).first)
        #expect(try author.pendingPracticeSyncOperations(for: fixture.binding, includesClientProfiles: true, includesDatedAbsences: true).isEmpty)
        try author.acknowledgePracticeSyncOperations([pending.address], for: fixture.binding, includesDatedAbsences: true)
        #expect(try author.pendingSessionNoteSyncOperations(for: fixture.binding) == [pending])

        #expect(try author.pendingPracticeSyncOperations(for: fixture.binding, includesClientProfiles: true,
                                                         includesSessionNotes: true) == [pending])
        try author.acknowledgeVerifiedPracticeSyncOperations([pending], for: fixture.binding, includesSessionNotes: false)
        #expect(try author.pendingSessionNoteSyncOperations(for: fixture.binding) == [pending])
        let changed = PracticeSyncStoredOperation(operation: PracticeSyncOperation(id: pending.operation.id,
            recordType: pending.operation.recordType, payloadJSON: pending.operation.payloadJSON + "\n"),
            address: pending.address, isBaseline: false)
        #expect(throws: PracticeSyncError.operationIdentityCollision) {
            try author.acknowledgeVerifiedPracticeSyncOperations([changed], for: fixture.binding, includesSessionNotes: true)
        }
        #expect(try author.pendingSessionNoteSyncOperations(for: fixture.binding) == [pending])
        try author.acknowledgeVerifiedPracticeSyncOperations([pending], for: fixture.binding, includesSessionNotes: true)
        #expect(try author.pendingPracticeSyncOperations(for: fixture.binding, includesClientProfiles: true,
                                                         includesSessionNotes: true).isEmpty)
    }

    @Test(arguments: [true, false])
    func bothPeersCanReviewAndEitherCanResolveAfterFetchingBeforeSending(chooseOnFirst: Bool) throws {
        let fixture = try MixedNoteFixture()
        let first = try fixture.noteAuthor()
        let second = try fixture.noteAuthor()
        try first.saveSessionNote("First fake alternative", for: fixture.visit.id, expectedRevisionID: fixture.original.operation.id,
                                  inBoundPractice: fixture.binding)
        try second.saveSessionNote("", for: fixture.visit.id, expectedRevisionID: fixture.original.operation.id,
                                   inBoundPractice: fixture.binding)
        let edited = try #require(try fixture.connectedPending(in: first).first)
        let clear = try #require(try fixture.connectedPending(in: second).first)
        var published: [PracticeSyncStoredOperation] = []

        #expect(try fixture.sync(first, published: &published) == [edited])
        #expect(try fixture.sync(second, published: &published) == [clear])
        #expect(try fixture.sync(first, published: &published).isEmpty)

        let heads = Set([edited.operation.id, clear.operation.id])
        for peer in [first, second] {
            let review = try peer.reviewSessionNoteConflict(for: fixture.visit.id, binding: fixture.binding)
            guard case .choices(let choices) = review.status else {
                Issue.record("Expected both saved alternatives in review")
                return
            }
            #expect(choices.count == 2)
            #expect(choices.contains(SessionNote(revisionID: edited.operation.id, text: "First fake alternative")))
            #expect(choices.contains(SessionNote(revisionID: clear.operation.id, text: nil)))
            #expect(try fixture.variants(for: edited, in: peer) == [edited])
            #expect(try fixture.variants(for: clear, in: peer) == [clear])
            #expect(throws: SessionNoteError.changed) {
                try peer.saveSessionNote("An edit during review", for: fixture.visit.id,
                    expectedRevisionID: review.visibleNote?.revisionID, inBoundPractice: fixture.binding)
            }
            #expect(try fixture.connectedPending(in: peer).isEmpty)
        }

        let chooser = chooseOnFirst ? first : second
        let other = chooseOnFirst ? second : first
        let kept = chooseOnFirst ? clear : edited
        let saved = try chooser.resolveSessionNoteConflict(for: fixture.visit.id, keeping: kept.operation.id,
            expectedHeads: heads, binding: fixture.binding)
        let finalSends = try fixture.sync(chooser, published: &published)
        let settlement = try #require(finalSends.first)
        #expect(finalSends.count == 1)
        #expect(settlement.operation.id == saved.revisionID)
        #expect(try fixture.sync(other, published: &published).isEmpty)
        for peer in [first, second] {
            #expect(try peer.reviewSessionNoteConflict(for: fixture.visit.id, binding: fixture.binding).status == .noConflict)
            #expect(try fixture.note(in: peer) == saved)
            #expect(try fixture.variants(for: settlement, in: peer) == [settlement])
        }
        #expect(saved.text == (chooseOnFirst ? nil : "First fake alternative"))
    }

    @Test(arguments: [false, true])
    func aPublishedChoiceAndAnIndependentQueuedEditBecomeReviewableOnBothPeers(keepPublishedChoice: Bool) throws {
        let fixture = try MixedNoteFixture()
        let author = try fixture.noteAuthor()
        let settledPeer = try fixture.noteAuthor()
        let alternateText = "Independent fake alternative"
        try author.saveSessionNote(alternateText, for: fixture.visit.id, expectedRevisionID: fixture.original.operation.id,
                                   inBoundPractice: fixture.binding)
        let edit = try #require(try fixture.connectedPending(in: author).first)
        var published = [fixture.edited, fixture.cleared, fixture.choice]
        #expect(try fixture.sync(settledPeer, published: &published).isEmpty)
        let previousChoice = SessionNote(revisionID: fixture.choice.operation.id, text: nil)
        #expect(try fixture.note(in: settledPeer) == previousChoice)

        #expect(try fixture.sync(author, published: &published) == [edit])
        #expect(try fixture.note(in: author)?.revisionID == edit.operation.id)
        #expect(try fixture.sync(settledPeer, published: &published).isEmpty)
        #expect(try fixture.note(in: settledPeer) == previousChoice)

        let expectedHeads: Set<UUID> = [edit.operation.id, previousChoice.revisionID]
        for peer in [author, settledPeer] {
            let review = try peer.reviewSessionNoteConflict(for: fixture.visit.id, binding: fixture.binding)
            guard case .choices(let choices) = review.status else {
                Issue.record("Expected the queued edit and the previously published choice in review")
                return
            }
            #expect(Set(choices.map(\.revisionID)) == expectedHeads)
            #expect(choices.contains(previousChoice))
            #expect(choices.contains(SessionNote(revisionID: edit.operation.id, text: alternateText)))
            #expect(try fixture.variants(for: edit, in: peer) == [edit])
            #expect(try fixture.variants(for: fixture.choice, in: peer) == [fixture.choice])
        }

        let keeper = keepPublishedChoice ? previousChoice.revisionID : edit.operation.id
        let chooser = keepPublishedChoice ? author : settledPeer
        let other = keepPublishedChoice ? settledPeer : author
        let saved = try chooser.resolveSessionNoteConflict(for: fixture.visit.id, keeping: keeper,
            expectedHeads: expectedHeads, binding: fixture.binding)
        let finalSends = try fixture.sync(chooser, published: &published)
        let settlement = try #require(finalSends.first)
        #expect(finalSends.count == 1 && settlement.operation.id == saved.revisionID)
        #expect(try fixture.sync(other, published: &published).isEmpty)
        for peer in [author, settledPeer] {
            #expect(try peer.reviewSessionNoteConflict(for: fixture.visit.id, binding: fixture.binding).status == .noConflict)
            #expect(try fixture.note(in: peer) == saved)
            #expect(try fixture.variants(for: settlement, in: peer) == [settlement])
        }
        #expect(saved.text == (keepPublishedChoice ? nil : alternateText))
    }

    @Test(arguments: [false, true])
    func aStagedChoiceLeavesTheQueueHeldUntilItsParentsAreProven(quarantine: Bool) throws {
        let fixture = try MixedNoteFixture()
        let author = try fixture.noteAuthor()
        try author.saveSessionNote("Independent fake alternative", for: fixture.visit.id,
                                   expectedRevisionID: fixture.original.operation.id, inBoundPractice: fixture.binding)
        let edit = try #require(try fixture.connectedPending(in: author).first)
        var published = [fixture.choice, fixture.edited]
        #expect(try fixture.sync(author, published: &published).isEmpty)
        #expect(try author.reviewSessionNoteConflict(for: fixture.visit.id, binding: fixture.binding).status ==
            .unavailable(.missingPredecessors([fixture.cleared.operation.id])))
        #expect(try fixture.variants(for: fixture.choice, in: author) == [fixture.choice])

        published.append(fixture.cleared)
        if quarantine {
            let variant = fixture.alias(fixture.edited, id: fixture.cleared.operation.id)
            published.append(variant)
            #expect(try fixture.sync(author, published: &published).isEmpty)
            #expect(try author.reviewSessionNoteConflict(for: fixture.visit.id, binding: fixture.binding).status == .unavailable(.quarantined))
        } else {
            #expect(try fixture.sync(author, published: &published) == [edit])
        }
        #expect(try fixture.note(in: author)?.revisionID == edit.operation.id)
    }

    @Test func aComparableBranchSendsItsQueuedParentsAndHoldsUnprovenHistory() throws {
        let fixture = try MixedNoteFixture()
        let author = try fixture.noteAuthor()
        try author.saveSessionNote("First queued edit", for: fixture.visit.id, expectedRevisionID: fixture.original.operation.id,
                                   inBoundPractice: fixture.binding)
        let parent = try #require(try fixture.connectedPending(in: author).first)
        try author.saveSessionNote("Second queued edit", for: fixture.visit.id, expectedRevisionID: parent.operation.id,
                                   inBoundPractice: fixture.binding)
        let queued = try fixture.connectedPending(in: author)
        #expect(queued.count == 2 && queued.first == parent)
        try author.applyReceivedPracticeSyncOperations([fixture.cleared], for: fixture.binding)
        #expect(try fixture.connectedPending(in: author) == queued)

        let missing = UUID()
        let waiting = try PracticeSessionNoteSyncWire(visitID: fixture.visit.id, predecessorID: missing, body: "Missing parent")
            .entry(id: UUID(), binding: fixture.binding)
        try author.applyReceivedPracticeSyncOperations([waiting], for: fixture.binding)
        #expect(try author.reviewSessionNoteConflict(for: fixture.visit.id, binding: fixture.binding).status ==
            .unavailable(.missingPredecessors([missing])))
        #expect(try fixture.connectedPending(in: author).isEmpty)

        let variant = fixture.alias(fixture.edited, id: fixture.cleared.operation.id)
        try author.applyReceivedPracticeSyncOperations([variant], for: fixture.binding)
        #expect(try author.reviewSessionNoteConflict(for: fixture.visit.id, binding: fixture.binding).status == .unavailable(.quarantined))
        #expect(try fixture.connectedPending(in: author).isEmpty)
    }

    @Test(arguments: [false, true])
    func aNewAlternativeHoldsAnUnsentChoiceAndItsDependentEdit(withFollowUp: Bool) throws {
        let fixture = try MixedNoteFixture()
        let author = try fixture.noteAuthor()
        try author.saveSessionNote("Already queued alternative", for: fixture.visit.id, expectedRevisionID: fixture.original.operation.id,
                                   inBoundPractice: fixture.binding)
        let edit = try #require(try fixture.connectedPending(in: author).first)
        try author.applyReceivedPracticeSyncOperations([fixture.cleared], for: fixture.binding)
        let chosen = try author.resolveSessionNoteConflict(for: fixture.visit.id, keeping: edit.operation.id,
            expectedHeads: [edit.operation.id, fixture.cleared.operation.id], binding: fixture.binding)
        let pending = try fixture.connectedPending(in: author)
        let choice = try #require(pending.last)
        #expect(choice.operation.id == chosen.revisionID)
        if withFollowUp {
            try author.saveSessionNote("Follow-up requiring the exact choice", for: fixture.visit.id, expectedRevisionID: chosen.revisionID,
                                       inBoundPractice: fixture.binding)
            let queued = try fixture.connectedPending(in: author)
            #expect(queued.count == 3 && queued.prefix(2).elementsEqual(pending))
        }
        try author.applyReceivedPracticeSyncOperations([fixture.edited], for: fixture.binding)
        #expect(try fixture.connectedPending(in: author).isEmpty)

        // If an earlier batch published the choice, its late exact receipt makes it an available parent.
        if withFollowUp {
            try author.acknowledgeVerifiedPracticeSyncOperations(pending, for: fixture.binding, includesSessionNotes: true)
            let followUp = try #require(try fixture.connectedPending(in: author).first)
            #expect(try PracticeSessionNoteSyncWire.decode(followUp).predecessorID == chosen.revisionID)
            #expect(try fixture.connectedPending(in: author) == [followUp])
        }
    }

    @Test func aMalformedStagedSettlementRollsBackTheMixedBatchAndKeepsItsCheckpoint() throws {
        let fixture = try MixedNoteFixture()
        let receiver = try fixture.peer()
        let malformed = fixture.withWrongBody()
        try receiver.applyReceivedPracticeSyncOperations([malformed], for: fixture.binding)
        try receiver.saveBookingSyncCheckpoint(Data([42]), for: fixture.binding)
        let finish = fixture.entries.filter { $0 != fixture.choice }
        #expect(throws: PracticeSyncImportError.unsupportedPayload) {
            try receiver.applyReceivedPracticeSyncOperations(finish, for: fixture.binding)
        }
        for entry in finish {
            #expect(try fixture.variants(for: entry, in: receiver).isEmpty)
        }
        #expect(try receiver.clients().isEmpty)
        #expect(try receiver.appointments().isEmpty)
        #expect(try receiver.clientAbsences(for: fixture.visit.client.id).isEmpty)
        #expect(try fixture.note(in: receiver) == nil)
        #expect(try fixture.variants(for: malformed, in: receiver) == [malformed])
        #expect(try receiver.bookingSyncCheckpoint(for: fixture.binding) == Data([42]))

        let fresh = try PracticeStore(inMemoryWith: .gmt, now: MixedNoteFixture.clock)
        #expect(throws: PracticeSyncImportError.unsupportedPayload) {
            try fresh.importInitialSyncBaseline(fixture.contents(tail: finish + [malformed]), for: fixture.binding)
        }
        #expect(try fresh.clients().isEmpty)
        #expect(try fresh.appointments().isEmpty)
        #expect(try fixture.variants(for: malformed, in: fresh).isEmpty)
        try fresh.importInitialSyncBaseline(fixture.contents(tail: fixture.entries), for: fixture.binding)
        try fixture.checkProjected(in: fresh)
    }

    @Test func connectedNoteSaveRechecksBindingAndBookedStateBeforeConsumingTheDraft() throws {
        let fixture = try MixedNoteFixture()
        let store = try fixture.peer(tail: [fixture.profile, fixture.booking, fixture.original])
        let draft = LocalPracticeDraft(id: UUID(), kind: .sessionNote, payload: Data("Fake note draft".utf8))
        try store.saveLocalDraft(draft)
        #expect(throws: PracticeSyncError.headChanged) {
            try store.saveSessionNote("Fake note draft", for: fixture.visit.id, expectedRevisionID: fixture.original.operation.id,
                completingDraft: draft.id, inBoundPractice: fixture.nextBinding(for: fixture.baseline))
        }
        try store.cancel(appointmentID: fixture.visit.id, reason: "Fake cancellation")
        #expect(throws: BookingError.appointmentChanged) {
            try store.saveSessionNote("Fake note draft", for: fixture.visit.id, expectedRevisionID: fixture.original.operation.id,
                completingDraft: draft.id, inBoundPractice: fixture.binding)
        }
        #expect(try store.localDraft() == draft)
        #expect(try fixture.note(in: store)?.revisionID == fixture.original.operation.id)
        #expect(try store.pendingSessionNoteSyncOperationsIncludingResolutions(for: fixture.binding).isEmpty)
    }
}

private struct MixedNoteFixture {
    let baseline: PracticeSyncBaseline
    let binding: PracticeSyncBinding
    let visit: Appointment
    let profile: PracticeSyncStoredOperation
    let booking: PracticeSyncStoredOperation
    let absence: PracticeSyncStoredOperation
    let original: PracticeSyncStoredOperation
    let edited: PracticeSyncStoredOperation
    let cleared: PracticeSyncStoredOperation
    let choice: PracticeSyncStoredOperation

    var entries: [PracticeSyncStoredOperation] { [profile, booking, absence, original, edited, cleared, choice] }

    static func clock() -> Date { Date(timeIntervalSince1970: 1_796_202_000) }

    init() throws {
        let empty = try PracticeStore(inMemoryWith: .gmt, now: Self.clock)
        let source = try empty.captureInitialSyncSource()
        let baseline = source.baseline
        self.baseline = baseline
        let account = PracticeSyncAccount(containerIdentifier: "iCloud.dev.slotit.Fake", environment: .development, userRecordName: "FakeOwner")
        let binding = PracticeSyncBinding(account: account, practiceID: source.practiceID,
            generation: .init(number: 1, zone: .init(ownerName: account.userRecordName), baseline: baseline))
        self.binding = binding
        let author = try PracticeStore(inMemoryWith: .gmt, now: Self.clock)
        let records = baseline.operations.map { PracticeSyncStoredOperation(operation: $0, address: binding.address(for: $0.id), isBaseline: true) }
        try author.importInitialSyncBaseline(PracticeSyncZoneContents(manifest: .init(binding: binding), operations: records), for: binding)
        let client = try author.addClient(name: "Taylor Example")
        profile = try #require(try author.pendingProfileSyncOperations(for: binding).first)
        try author.acknowledgeProfileSyncOperations([profile.address], for: binding)
        let time = try AppointmentTime(civilDate: "2026-12-05", minuteOfDay: 625, zone: .gmt, duration: 60)
        visit = try author.book(clientID: client.id, at: time)
        booking = try #require(try author.pendingBookingSyncOperations(for: binding).first)
        _ = try author.saveClientAbsence(clientID: client.id, firstDate: time.civilDate, lastDate: time.civilDate)
        absence = try #require(try author.pendingClientAbsenceSyncOperations(for: binding).first)
        original = try PracticeSessionNoteSyncWire(visitID: visit.id, predecessorID: nil, body: "Original fake note")
            .entry(id: UUID(), binding: binding)
        edited = try PracticeSessionNoteSyncWire(visitID: visit.id, predecessorID: original.operation.id, body: "Edited fake note")
            .entry(id: UUID(), binding: binding)
        cleared = try PracticeSessionNoteSyncWire(visitID: visit.id, predecessorID: original.operation.id, body: nil)
            .entry(id: UUID(), binding: binding)
        try author.applyReceivedSessionNoteSyncOperations([original, edited, cleared], for: binding)
        _ = try author.resolveSessionNoteConflict(for: visit.id, keeping: cleared.operation.id,
            expectedHeads: [edited.operation.id, cleared.operation.id], binding: binding)
        let canonical = try #require(try author.pendingSessionNoteConflictResolutions(for: binding).first)
        let payload = String(canonical.operation.payloadJSON.dropLast()) + #", "futureOptional":1.00000000000000000003}"#
        let operation = PracticeSyncOperation(id: canonical.operation.id, recordType: canonical.operation.recordType, payloadJSON: payload)
        choice = PracticeSyncStoredOperation(operation: operation, address: canonical.address, isBaseline: false)
    }

    func contents(tail: [PracticeSyncStoredOperation]) -> PracticeSyncZoneContents {
        PracticeSyncZoneContents(manifest: .init(binding: binding), operations: baseline.operations.map {
            PracticeSyncStoredOperation(operation: $0, address: binding.address(for: $0.id), isBaseline: true)
        } + tail)
    }

    func peer(tail: [PracticeSyncStoredOperation] = []) throws -> PracticeStore {
        let store = try PracticeStore(inMemoryWith: .gmt, now: Self.clock)
        try store.importInitialSyncBaseline(contents(tail: tail), for: binding)
        return store
    }

    func noteAuthor() throws -> PracticeStore {
        try peer(tail: [profile, booking, original])
    }

    func connectedPending(in store: PracticeStore) throws -> [PracticeSyncStoredOperation] {
        try store.pendingPracticeSyncOperations(for: binding, includesClientProfiles: true, includesSessionNotes: true)
    }

    // The foreground engine applies the complete fetch before asking the Store for sends.
    func sync(_ peer: PracticeStore, published: inout [PracticeSyncStoredOperation]) throws -> [PracticeSyncStoredOperation] {
        try peer.applyReceivedPracticeSyncOperations(published, for: binding)
        let sending = try connectedPending(in: peer)
        published.append(contentsOf: sending)
        try peer.acknowledgeVerifiedPracticeSyncOperations(sending, for: binding, includesSessionNotes: true)
        return sending
    }

    func peer(baseline: PracticeSyncBaseline, binding: PracticeSyncBinding) throws -> PracticeStore {
        let store = try PracticeStore(inMemoryWith: .gmt, now: Self.clock)
        let records = baseline.operations.map { PracticeSyncStoredOperation(operation: $0, address: binding.address(for: $0.id), isBaseline: true) }
        try store.importInitialSyncBaseline(PracticeSyncZoneContents(manifest: .init(binding: binding), operations: records), for: binding)
        return store
    }

    func nextBinding(for baseline: PracticeSyncBaseline) -> PracticeSyncBinding {
        PracticeSyncBinding(account: binding.account, practiceID: binding.practiceID, generation:
            .init(number: 2, zone: .init(ownerName: binding.account.userRecordName), baseline: baseline))
    }

    func alias(_ entry: PracticeSyncStoredOperation, id: UUID, binding alternate: PracticeSyncBinding? = nil) -> PracticeSyncStoredOperation {
        let operation = PracticeSyncOperation(id: id, recordType: entry.operation.recordType, payloadJSON: entry.operation.payloadJSON)
        return PracticeSyncStoredOperation(operation: operation, address: (alternate ?? binding).address(for: id), isBaseline: false)
    }

    func withWrongBody() -> PracticeSyncStoredOperation {
        let payload = choice.operation.payloadJSON.replacingOccurrences(of: #""body":null"#, with: #""body":"Incorrect fake version""#)
        let operation = PracticeSyncOperation(id: choice.operation.id, recordType: choice.operation.recordType, payloadJSON: payload)
        return PracticeSyncStoredOperation(operation: operation, address: choice.address, isBaseline: false)
    }

    func variants(for entry: PracticeSyncStoredOperation, in store: PracticeStore) throws -> [PracticeSyncStoredOperation] {
        try store.db.read { try PracticeBookingSync.variants(for: entry.operation.id, in: $0) }
    }

    func note(in store: PracticeStore) throws -> SessionNote? {
        try store.calendarSessionNotes(for: [visit], proposals: []).current[visit.id]
    }

    func checkProjected(in store: PracticeStore) throws {
        #expect(try store.appointments() == [visit])
        #expect(try store.clientAbsences(for: visit.client.id).count == 1)
        #expect(try note(in: store)?.revisionID == choice.operation.id)
        #expect(try note(in: store)?.text == nil)
        #expect(try store.reviewSessionNoteConflict(for: visit.id, binding: binding).status == .noConflict)
    }
}
