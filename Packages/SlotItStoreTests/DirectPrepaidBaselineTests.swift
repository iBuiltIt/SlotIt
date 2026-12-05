import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
import Testing

@Suite struct DirectPrepaidBaselineTests {
    @Test func boundComparisonKeepsBothExactClaimsAcrossReopen() async throws {
        let location = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: location) }
        let macFile = location.appending(path: "Mac.sqlite")
        let phoneFile = location.appending(path: "Phone.sqlite")
        let upgradeFile = location.appending(path: "Upgrade.sqlite")
        let seed = try PracticeStore(inMemoryWith: .gmt, now: Self.clock)
        let client = try seed.addClient(name: "Taylor Example")
        let package = GroupPackage(duration: 60, people: 1)
        let plan = SessionPricing.Plan(name: "Example Rates", prices: [.init(duration: 60, people: 1, cents: 8_800)])
        try seed.saveSessionPricing(.init(durations: [60], plans: [plan]), expectedRevisionID: nil)
        let beforePurchase = try seed.captureInitialSyncSource()
        let receipt = try #require(try seed.packagePurchaseOffer(for: .personal(client.id))
            .quote(package, sessions: 1, date: "2026-11-29", planID: plan.id))
        let purchase = UUID()
        try seed.recordPackagePurchase(receipt, for: .personal(client.id), id: purchase)
        let source = try seed.captureInitialSyncSource()
        let account = PracticeSyncAccount(containerIdentifier: "iCloud.dev.slotit.Test", environment: .development,
                                          userRecordName: "FakeOneCreditProof")
        let binding = PracticeSyncBinding(account: account, practiceID: source.practiceID,
            generation: .init(number: 1, zone: .init(ownerName: account.userRecordName), baseline: source.baseline))
        let download = PracticeSyncDownload(binding: binding, baseline: source.baseline, laterOperations: [])
        let baselinedPurchase = try #require(source.baseline.operations.first { $0.id == purchase })
        #expect(baselinedPurchase.recordType == "ledger-v1")

        func peer(at file: URL? = nil) throws -> PracticeStore {
            let store = try file.map { try PracticeStore(url: $0, initialTimeZone: .gmt, now: Self.clock) }
                ?? PracticeStore(inMemoryWith: .gmt, now: Self.clock)
            try store.importInitialSyncDownload(download)
            return store
        }
        let unrelated = try peer()
        let oldGeneration = PracticeSyncGeneration(number: 1, zone: binding.generation.zone, baseline: beforePurchase.baseline)
        let mismatchedBinding = PracticeSyncBinding(account: account, practiceID: source.practiceID, generation: oldGeneration)
        let vacant = try PracticeStore(inMemoryWith: .gmt, now: Self.clock)
        #expect(throws: PracticeSyncError.invalidBaseline) {
            try vacant.importInitialSyncDownload(.init(binding: mismatchedBinding, baseline: source.baseline, laterOperations: []))
        }
        #expect(try vacant.syncInitializationStore.initializationState(for: account).acceptedBinding == nil)
        #expect(try vacant.ledgerHistory().isEmpty)

        let mac = try peer(at: macFile), phone = try peer(at: phoneFile)
        for store in [mac, phone] {
            let exactPurchase = try await store.db.read { try PracticeLedgerSyncWire.stored(purchase, in: $0)?.payload }
            #expect(exactPurchase == (try await seed.db.read { try PracticeLedgerSyncWire.stored(purchase, in: $0)?.payload }))
            #expect(try await store.db.read { try PracticeBookingSync.variants(for: purchase, in: $0) }.isEmpty)
            #expect(try await store.db.read { db in
                let row = try #require(try PracticeLedgerSyncWire.stored(purchase, in: db))
                return try PracticeDirectPrepaidBaselineMembership.confirms(row, for: binding, in: db)
            })
            #expect(try store.soloPackageBalances()[client.id]?[package] == 1)
        }
        let a = try mac.book(clientID: client.id, at: Self.time(540))
        let b = try mac.book(clientID: client.id, at: Self.time(660))
        let bookings = try mac.pendingBookingSyncOperations(for: binding)
        #expect(bookings.count == 2)
        for store in [mac, phone] {
            try store.applyReceivedPracticeSyncOperations(bookings, for: binding, includesSoloAttendanceChoices: true)
            #expect(try store.pendingBookingSyncOperations(for: binding).isEmpty)
        }
        let attendedA = UUID(), attendedB = UUID()
        try mac.recordAttendance(.init(.attended), appointmentID: a.id, id: attendedA)
        try phone.recordAttendance(.init(.attended, actual: Self.time(670)), appointmentID: b.id, id: attendedB)
        let claimA = try #require(try mac.pendingLedgerSyncOperations(for: binding).first)
        let claimB = try #require(try phone.pendingLedgerSyncOperations(for: binding).first)
        #expect(claimA.operation.id == attendedA && claimB.operation.id == attendedB)
        #expect(claimA.operation.recordType == PracticeLedgerSyncWire.ordinaryRecordType)
        #expect(claimB.operation.recordType == PracticeLedgerSyncWire.ordinaryRecordType)
        for (store, visit) in [(mac, a), (phone, b)] {
            #expect(try store.attendanceReview(appointmentID: visit.id).decision?.packagePayment == .prepaid(purchase))
            #expect(try store.soloPackageBalances()[client.id]?[package] == 0)
            #expect(try store.pendingPracticeSyncOperations(for: binding, includesClientProfiles: true,
                                                            includesSoloAttendanceChoices: true).isEmpty)
        }
        let ordinary = try peer()
        try ordinary.applyReceivedPracticeSyncOperations(bookings, for: binding, includesSoloAttendanceChoices: true)
        #expect(throws: PracticeSyncImportError.unsupportedStream(PracticeLedgerSyncWire.ordinaryRecordType)) {
            try ordinary.applyReceivedPracticeSyncOperations([claimA], for: binding, includesSoloAttendanceChoices: true)
        }

        // A peer with only the verified baseline stages the exact claim before its booking.
        let replay = try peer(at: upgradeFile)
        try replay.applyReceivedPracticeSyncOperations([claimB], for: binding, includesFirstSoloPrepaidAttendance: true)
        #expect(try await replay.db.read { try PracticeLedgerSyncWire.stored(attendedB, in: $0) } == nil)
        try replay.applyReceivedPracticeSyncOperations(bookings, for: binding, includesSoloAttendanceChoices: true)
        try replay.applyReceivedPracticeSyncOperations([claimA, claimB], for: binding, includesFirstSoloPrepaidAttendance: true)
        try mac.applyReceivedPracticeSyncOperations([claimB, claimB], for: binding, includesFirstSoloPrepaidAttendance: true)
        try phone.applyReceivedPracticeSyncOperations([claimA, claimA], for: binding, includesFirstSoloPrepaidAttendance: true)
        let coldMac = try PracticeStore(url: macFile, initialTimeZone: .gmt, now: Self.clock)
        let coldPhone = try PracticeStore(url: phoneFile, initialTimeZone: .gmt, now: Self.clock)
        let exactBookings = Dictionary(uniqueKeysWithValues: try bookings.map {
            (try PracticeBookingSyncWire.booking($0).appointmentID, $0)
        })
        let expected = try #require(try coldMac.reviewDirectPrepaidConflict(for: a.id, binding: binding))
        #expect(expected.binding == binding && expected.purchaseID == purchase && expected.clientID == client.id)
        #expect(expected.claims.map(\.visitID) == [a.id, b.id])
        #expect(expected.claims.map(\.attendanceReceipt) == [claimA, claimB])
        #expect(expected.claims.map(\.bookingReceipt) == [exactBookings[a.id], exactBookings[b.id]].compactMap { $0 })
        for store in [coldMac, coldPhone, replay] {
            let before = try store.ledgerHistory()
            let beforePending = try store.previewPendingLedgerSyncOperations(for: binding)
            let expectedHeads = try #require(exactBookings[b.id]).operation.id
            #expect(try store.reviewDirectPrepaidConflict(for: b.id, expectedBookingHeads: [expectedHeads], binding: binding) == expected)
            #expect(try store.reviewDirectPrepaidConflict(for: b.id, expectedBookingHeads: [UUID()], binding: binding) == nil)
            #expect(try store.ledgerHistory() == before)
            #expect(try store.previewPendingLedgerSyncOperations(for: binding) == beforePending)
            #expect(Set(try store.appointments().map(\.id)) == [a.id, b.id])
            for (visit, claim) in [(a, claimA), (b, claimB)] {
                let review = try store.attendanceReview(appointmentID: visit.id)
                #expect(review.headIDs == [claim.operation.id] && review.decision?.kind == .attended)
                #expect(review.decision?.packagePayment == .prepaid(purchase) && review.hasLedgerConflict)
                #expect(try await store.db.read { try PracticeLedgerSyncWire.stored(claim.operation.id, in: $0)?.payload }
                    == Data(claim.operation.payloadJSON.utf8))
                #expect(try store.reviewPersonalTransferConflict(for: visit.id, binding: binding) == nil)
                #expect(throws: AttendanceError.outcomeNeedsReview) { try store.reviewVisitPayment(for: visit) }
                #expect(throws: AttendanceError.invalidEntry) {
                    try store.resolveAttendance(appointmentID: visit.id, expectedHeads: [claim.operation.id], choosing: claim.operation.id)
                }
            }
            #expect(try store.soloPackageBalances()[client.id]?[package] == 0)
            #expect(try Self.claimCount(for: purchase, in: store) == 2)
            #expect(throws: PersonalTransferSettlementError.unsupportedConflict) {
                try store.reviewPersonalTransferConflict(purchaseID: purchase)
            }
        }

        let foreignAccount = PracticeSyncAccount(containerIdentifier: account.containerIdentifier,
                                                 environment: .development, userRecordName: "Other fake owner")
        let otherOwner = PracticeSyncBinding(account: foreignAccount, practiceID: binding.practiceID, generation: binding.generation)
        #expect(throws: PracticeSyncError.wrongAccount) { try coldMac.reviewDirectPrepaidConflict(for: a.id, binding: otherOwner) }
        let replacement = PracticeSyncBinding(account: account, practiceID: source.practiceID,
            generation: .init(number: 2, zone: .init(ownerName: account.userRecordName), baseline: beforePurchase.baseline))
        #expect(throws: PracticeSyncError.headChanged) { try coldMac.reviewDirectPrepaidConflict(for: a.id, binding: replacement) }

        let archive = location.appending(path: "Portable.json")
        _ = try coldMac.exportBackup(to: archive)
        let portable = try PracticeStore(inMemoryWith: .gmt, now: Self.clock)
        try portable.restoreBackup(portable.previewRestore(from: archive))
        #expect(try portable.attendanceReview(appointmentID: a.id).hasLedgerConflict)
        #expect(try portable.syncInitializationStore.initializationState(for: account).acceptedBinding == nil)
        #expect(throws: PracticeSyncError.headChanged) { try portable.reviewDirectPrepaidConflict(for: a.id, binding: binding) }
        let active = PracticeSyncHeadRevision(head: .init(account: account, practiceID: source.practiceID,
            phase: .active(binding.generation), highestAllocatedGeneration: 1, latestDisposition: .published(UUID())),
            changeTag: "Fake active baseline")
        let zone = PracticeSyncZoneContents(manifest: .init(binding: binding), operations: source.baseline.operations.map {
            .init(operation: $0, address: binding.address(for: $0.id), isBaseline: true)
        })
        let transport = DownloadTransport(binding: binding, zone: zone, active: active)
        let authenticatedDownload = try await PracticeSyncDownloader(transport: transport).download(account: account)
        #expect(throws: PracticeSyncError.headChanged) {
            try portable.refreshDirectPrepaidBaselineMembership(from: authenticatedDownload)
        }

        // Reopen an already accepted store with the previous schema.
        let beforeUpgrade = try replay.ledgerHistory()
        let pendingBeforeUpgrade = try replay.previewPendingLedgerSyncOperations(for: binding)
        try await replay.db.write { db in
            try db.execute(sql: "ALTER TABLE practice_sync_state DROP COLUMN direct_prepaid_baseline_membership")
            try db.execute(sql: "DELETE FROM grdb_migrations WHERE identifier = ?",
                           arguments: [PracticeDirectPrepaidBaselineMembership.migration])
        }
        let upgraded = try PracticeStore(url: upgradeFile, initialTimeZone: .gmt, now: Self.clock)
        #expect(try upgraded.syncInitializationStore.initializationState(for: account).acceptedBinding == binding)
        #expect(try upgraded.ledgerHistory() == beforeUpgrade)
        #expect(try upgraded.previewPendingLedgerSyncOperations(for: binding) == pendingBeforeUpgrade)
        #expect(try upgraded.reviewDirectPrepaidConflict(for: b.id, binding: binding) == nil)
        try upgraded.refreshDirectPrepaidBaselineMembership(from: authenticatedDownload)
        #expect(try upgraded.reviewDirectPrepaidConflict(for: b.id, binding: binding) == expected)

        let replacementHead = PracticeSyncHeadRevision(head: .init(account: account, practiceID: source.practiceID,
            phase: .active(replacement.generation), highestAllocatedGeneration: 2, latestDisposition: .published(UUID())),
            changeTag: "Fake newer active baseline")
        try coldPhone.adoptVerifiedReplacement(.init(binding: replacement, baseline: beforePurchase.baseline, laterOperations: []),
                                               from: binding, authenticatedHead: replacementHead)
        let replaced = try PracticeStore(url: phoneFile, initialTimeZone: .gmt, now: Self.clock)
        #expect(try replaced.syncInitializationStore.initializationState(for: account).acceptedBinding == replacement)
        #expect(try replaced.reviewDirectPrepaidConflict(for: a.id, binding: replacement) == nil)
        #expect(throws: PracticeSyncError.headChanged) { try replaced.reviewDirectPrepaidConflict(for: a.id, binding: binding) }
        #expect(try await replaced.db.read { try Data.fetchOne($0,
            sql: "SELECT direct_prepaid_baseline_membership FROM practice_sync_state WHERE id = 1") } == nil)

        // A corrected local receipt cannot acquire proof from the old baseline.
        try await unrelated.db.write { db in
            let stored = try #require(try PracticeLedgerSyncWire.stored(purchase, in: db))
            let variant = try PracticeLedgerSyncWire.record(id: purchase, payload: stored.payload + Data("\n".utf8))
            #expect(try PracticeDirectPrepaidBaselineMembership.confirms(stored, for: binding, in: db))
            #expect(try !PracticeDirectPrepaidBaselineMembership.confirms(variant, for: binding, in: db))
        }

        let saveID = UUID()
        let choiceIDs = [saveID, DirectPrepaidSettlement.releaseID(for: saveID)]
        let preChoice = try coldMac.ledgerHistory()
        let preChoicePending = try coldMac.previewPendingLedgerSyncOperations(for: binding)
        try await coldMac.db.write { db in
            try db.execute(sql: """
                CREATE TRIGGER break_prepaid_release BEFORE INSERT ON ledger_op
                WHEN json_type(CAST(NEW.payload AS TEXT), '$.fact.outcome._0.directPrepaidSettlementID') IS NOT NULL
                BEGIN SELECT RAISE(ABORT, 'Fake interrupted prepaid release'); END
                """)
        }
        #expect(throws: DatabaseError.self) {
            try coldMac.settleDirectPrepaidConflict(expected, keeping: a.id, id: saveID)
        }
        #expect(try coldMac.ledgerHistory() == preChoice)
        #expect(try coldMac.previewPendingLedgerSyncOperations(for: binding) == preChoicePending)
        try await coldMac.db.write { try $0.execute(sql: "DROP TRIGGER break_prepaid_release") }

        let choice = try coldMac.settleDirectPrepaidConflict(expected, keeping: a.id, id: saveID)
        #expect(choice.kept.attendanceID == attendedA && choice.released.attendanceID == attendedB)
        #expect(try coldMac.settleDirectPrepaidConflict(expected, keeping: a.id, id: saveID) == choice)
        #expect(throws: PracticeSyncError.operationIdentityCollision) {
            try coldMac.settleDirectPrepaidConflict(expected, keeping: b.id, id: saveID)
        }
        #expect(throws: AttendanceError.outcomeChanged) {
            try coldMac.settleDirectPrepaidConflict(expected, keeping: b.id, id: UUID())
        }
        let opposite = try upgraded.settleDirectPrepaidConflict(expected, keeping: b.id, id: UUID())
        try Self.checkSettlement(choice, in: coldMac, comparison: expected)
        try Self.checkSettlement(opposite, in: upgraded, comparison: expected)

        let fenced = try peer()
        try fenced.applyReceivedPracticeSyncOperations(bookings, for: binding, includesSoloAttendanceChoices: true)
        try fenced.applyReceivedPracticeSyncOperations([claimA, claimB], for: binding, includesFirstSoloPrepaidAttendance: true)
        #expect(try fenced.reviewDirectPrepaidConflict(for: a.id, binding: binding) == expected)
        let restoreAttempt = PracticeSyncHead.Attempt(id: UUID(), target: replacement.generation, prior: binding.generation)
        let stagedRestore = PracticeSyncHeadRevision(head: .init(account: account, practiceID: binding.practiceID,
            phase: .staging(restoreAttempt), highestAllocatedGeneration: 2), changeTag: "Fake restore paused")
        #expect(try fenced.observeBookingSyncHead(stagedRestore, for: binding, verifiedAccount: account) == .restoring)
        #expect(throws: PracticeSyncError.headChanged) {
            try fenced.settleDirectPrepaidConflict(expected, keeping: a.id, id: UUID())
        }

        let restart = try PracticeStore(url: macFile, initialTimeZone: .gmt, now: Self.clock)
        try Self.checkSettlement(choice, in: restart, comparison: expected)
        #expect(try restart.settleDirectPrepaidConflict(expected, keeping: a.id, id: saveID) == choice)
        let rawPair = try restart.previewPendingLedgerSyncOperations(for: binding).filter { choiceIDs.contains($0.operation.id) }
        #expect(Set(rawPair.map(\.operation.id)) == Set(choiceIDs))
        let eligibleLedger = try Set(restart.pendingLedgerSyncOperations(for: binding).map(\.operation.id))
        #expect(eligibleLedger.isDisjoint(with: choiceIDs))
        #expect(try restart.pendingPracticeSyncOperations(for: binding, includesClientProfiles: true,
                                                         includesSoloAttendanceChoices: true).isEmpty)
        for receipt in rawPair {
            #expect(throws: PracticeSyncImportError.unsupportedPayload) {
                try unrelated.applyReceivedLegacyLedgerSyncOperations([receipt], for: binding)
            }
            #expect(try await unrelated.db.read { try PracticeBookingSync.variants(for: receipt.operation.id, in: $0) }.isEmpty)
        }

        _ = try restart.exportBackup(to: archive)
        var exported = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: archive)) as? [String: Any])
        #expect(exported["appSchemaVersion"] as? Int == 6)
        let recovered = try PracticeStore(inMemoryWith: .gmt, now: Self.clock)
        try recovered.restoreBackup(recovered.previewRestore(from: archive))
        try Self.checkSettlement(choice, in: recovered, comparison: expected)
        #expect(throws: PracticeSyncError.headChanged) {
            try recovered.settleDirectPrepaidConflict(expected, keeping: a.id, id: saveID)
        }
        exported["appSchemaVersion"] = 5
        try JSONSerialization.data(withJSONObject: exported).write(to: archive)
        #expect(throws: PracticeBackupError.damaged) { try vacant.previewRestore(from: archive) }

        let resolvedBaseline = try restart.captureInitialSyncSource().baseline
        func reimport(_ baseline: PracticeSyncBaseline) throws -> PracticeStore {
            let copy = try PracticeStore(inMemoryWith: .gmt, now: Self.clock)
            let target = PracticeSyncBinding(account: account, practiceID: binding.practiceID,
                generation: .init(number: 2, zone: .init(ownerName: account.userRecordName), baseline: baseline))
            try copy.importInitialSyncDownload(.init(binding: target, baseline: baseline, laterOperations: []))
            return copy
        }
        let staged = try reimport(resolvedBaseline)
        try Self.checkSettlement(choice, in: staged, comparison: expected)
        for id in choiceIDs {
            let incomplete = try PracticeSyncBaseline(operations: resolvedBaseline.operations.filter { $0.id != id })
            #expect(throws: PracticeBackupError.damaged) { try reimport(incomplete) }
        }

        let move = try BookingOperation(appointmentID: b.id, clientID: client.id, kind: .move, time: Self.time(800),
            predecessors: [choice.released.bookingCreateID], recordedAt: Self.clock(), observedOutcomeHeads: [attendedB])
        let conflicting = try BookingOperation(appointmentID: b.id, clientID: client.id, kind: .move, time: Self.time(800),
            predecessors: [choice.released.bookingCreateID], recordedAt: Self.clock(), observedOutcomeHeads: [])
        try await restart.db.write { try BookingRecords.append(move, pendingUpload: false, in: $0) }
        #expect(try restart.attendanceMoveReview(appointmentID: b.id) == nil)
        try await staged.db.write { try BookingRecords.append(conflicting, pendingUpload: false, in: $0) }
        let movedReview = try #require(try staged.attendanceMoveReview(appointmentID: b.id))
        #expect(movedReview.outcomeHeads == [choice.releaseID] && movedReview.competingMoveIDs == [conflicting.id])
        #expect(movedReview.recordedAttendance.kind == .attended)
        #expect(movedReview.recordedAttendance.packagePayment == .needsPayment)

        try unrelated.applyReceivedPracticeSyncOperations(bookings, for: binding, includesSoloAttendanceChoices: true)
        try unrelated.applyReceivedLegacyLedgerSyncOperations([claimA, claimB], for: binding)
        #expect(try unrelated.reviewDirectPrepaidConflict(for: a.id, binding: binding) == expected)
        try await unrelated.db.write { try BookingRecords.append(move, pendingUpload: false, in: $0) }
        #expect(throws: AttendanceError.outcomeChanged) {
            try unrelated.settleDirectPrepaidConflict(expected, keeping: a.id, id: UUID())
        }
    }

    private static func checkSettlement(_ choice: DirectPrepaidSettlement, in store: PracticeStore,
                                        comparison: BoundDirectPrepaidConflictReview) throws {
        let kept = try #require(comparison.claims.first { $0.visitID == choice.kept.visitID })
        let released = try #require(comparison.claims.first { $0.visitID == choice.released.visitID })
        let balance = try store.soloPackageBalances()
        #expect(balance[comparison.clientID]?[GroupPackage(duration: 60, people: 1)] == 0)
        #expect(try claimCount(for: choice.purchaseID, in: store) == 1)
        let paid = try store.attendanceReview(appointmentID: kept.visitID)
        let unpaid = try store.attendanceReview(appointmentID: released.visitID)
        #expect(paid.headIDs == [kept.attendanceID] && paid.decision == kept.decision && !paid.hasLedgerConflict)
        #expect(unpaid.headIDs == [choice.releaseID] && !unpaid.hasLedgerConflict)
        let history = try store.ledgerHistory()
        let audit = try #require(history.first { $0.fact == .settleDirectPrepaid(choice) })
        let release = choice.releasedPayment(from: released.decision, settlementID: audit.id)
        #expect(history.first { $0.id == choice.releaseID }?.fact == .outcome(release))
        #expect(unpaid.decision == release.decision)
        #expect(unpaid.decision?.kind == .attended && unpaid.decision?.packagePayment == .needsPayment)
        #expect(unpaid.decision?.scheduled == released.decision.scheduled && unpaid.decision?.actual == released.decision.actual)
        let visit = try #require(try store.appointments().first { $0.id == released.visitID })
        #expect(try !store.reviewVisitPayment(for: visit).isEmpty)
        try store.db.read { db in
            for claim in comparison.claims {
                let original = try PracticeLedgerSyncWire.stored(claim.attendanceID, in: db)
                #expect(original?.payload == Data(claim.attendanceReceipt.operation.payloadJSON.utf8))
            }
        }
    }

    private struct DownloadTransport: PracticeSyncInitializationTransport {
        let binding: PracticeSyncBinding
        let zone: PracticeSyncZoneContents
        let active: PracticeSyncHeadRevision

        func verifiedAccount() async throws -> PracticeSyncAccount { binding.account }
        func head(for account: PracticeSyncAccount) async throws -> PracticeSyncHeadRevision? {
            guard account == binding.account else { throw PracticeSyncError.wrongAccount }
            return active
        }
        func contents(of binding: PracticeSyncBinding) async throws -> PracticeSyncZoneContents? {
            guard binding == self.binding else { throw PracticeSyncError.headChanged }
            return zone
        }
        func saveHead(_ head: PracticeSyncHead, replacing revision: PracticeSyncHeadRevision?) async throws { try noWrite() }
        func createStagingZone(_ binding: PracticeSyncBinding, under staging: PracticeSyncHeadRevision) async throws { try noWrite() }
        func saveBaseline(_ baseline: PracticeSyncBaseline, in binding: PracticeSyncBinding, under staging: PracticeSyncHeadRevision)
            async throws { try noWrite() }
        func saveManifest(_ manifest: PracticeSyncManifest, under staging: PracticeSyncHeadRevision) async throws { try noWrite() }

        private func noWrite() throws {
            Issue.record("Fake verified download unexpectedly attempted a write")
            throw PracticeSyncError.headChanged
        }
    }

    private static func claimCount(for purchase: UUID, in store: PracticeStore) throws -> Int? {
        try store.db.read { try store.ledgerSnapshot($0).soloPackageClaims[purchase] }
    }

    static func clock() -> Date { Date(timeIntervalSince1970: 1_798_560_000) }
    static func time(_ minute: Int) throws -> AppointmentTime {
        try .init(civilDate: "2026-12-03", minuteOfDay: minute, zone: .gmt, duration: 60)
    }
}
