import CloudKit
import Foundation
import SlotItDomain
@testable import SlotItStore
@testable import SlotItSync
import Testing

@Suite struct PracticeSyncEngineTests {
    private let account = PracticeSyncAccount(containerIdentifier: "iCloud.dev.slotit.Test", environment: .development,
                                              userRecordName: "FakeOwner")
    private let practiceID = UUID()

    @Test func ordinaryBatchCannotCarryAnOldAddressIntoTheReplacementZone() throws {
        let original = try binding(number: 1, account: account)
        let replacement = try binding(number: 2, account: account)
        let operation = PracticeSyncOperation(id: UUID(), recordType: "visit-v1", payloadJSON: "{}")
        let originalEntry = entry(operation, for: original)

        let pending = try PracticeSyncEngineRecords.pending([originalEntry], for: original)
        let expectedID = CloudKitPracticeRecordCodec.recordID(originalEntry.address)
        #expect(pending == [expectedID: originalEntry])
        #expect(throws: PracticeSyncError.invalidBaseline) {
            try PracticeSyncEngineRecords.pending([originalEntry], for: replacement)
        }
        #expect(throws: PracticeSyncError.invalidBaseline) {
            let marker = PracticeSyncStoredOperation(operation: operation, address: originalEntry.address, isBaseline: true)
            return try PracticeSyncEngineRecords.pending([marker], for: original)
        }
        #expect(throws: PracticeSyncError.operationIdentityCollision) {
            try PracticeSyncEngineRecords.pending([originalEntry, originalEntry], for: original)
        }
    }

    @Test func ordinaryBatchRequiresTheVerifiedAccountEvenWhenTheZoneNameIsIdentical() throws {
        let original = try binding(number: 1, account: account)
        let anotherAccount = PracticeSyncAccount(containerIdentifier: account.containerIdentifier, environment: .production,
                                                  userRecordName: account.userRecordName)
        let anotherBinding = PracticeSyncBinding(account: anotherAccount, practiceID: practiceID, generation: original.generation)
        let operation = PracticeSyncOperation(id: UUID(), recordType: "visit-v1", payloadJSON: "{}")
        let originalEntry = entry(operation, for: original)
        let anotherEntry = entry(operation, for: anotherBinding)
        #expect(CloudKitPracticeRecordCodec.recordID(originalEntry.address) == CloudKitPracticeRecordCodec.recordID(anotherEntry.address))
        #expect(throws: PracticeSyncError.invalidBaseline) {
            try PracticeSyncEngineRecords.pending([anotherEntry], for: original)
        }
    }

    @Test func acknowledgmentsCheckTheOriginalAddressAndExactImmutableBytes() throws {
        let original = try binding(number: 1, account: account)
        let replacement = try binding(number: 2, account: account)
        let id = UUID()
        let operation = PracticeSyncOperation(id: id, recordType: "visit-v1", payloadJSON: #"{"future":1.0}"#)
        let local = entry(operation, for: original)
        let changed = PracticeSyncOperation(id: id, recordType: "visit-v1", payloadJSON: #"{"future":1}"#)
        let inBaseline = PracticeSyncStoredOperation(operation: operation, address: local.address, isBaseline: true)
        #expect(try PracticeSyncEngineRecords.receiptMatches(local, inBaseline))
        #expect(try !PracticeSyncEngineRecords.receiptMatches(local, entry(changed, for: original)))
        #expect(throws: PracticeSyncError.invalidBaseline) {
            try PracticeSyncEngineRecords.receiptMatches(local, entry(operation, for: replacement))
        }
    }

    @Test func fetchScopeKeepsOneMatchingZoneAndHonorsAliasExclusions() throws {
        let local = try binding(number: 1, account: account)
        let replacement = try binding(number: 2, account: account)
        let data = CloudKitPracticeRecordCodec.zoneID(local.generation.zone)
        let control = CloudKitPracticeRecordCodec.headID(for: account).zoneID
        let alias = CKRecordZone.ID(zoneName: data.zoneName, ownerName: CKCurrentUserDefaultName)
        let controlAlias = CKRecordZone.ID(zoneName: control.zoneName, ownerName: CKCurrentUserDefaultName)
        let foreign = CKRecordZone.ID(zoneName: data.zoneName, ownerName: "DifferentFakeOwner")
        let otherGeneration = CloudKitPracticeRecordCodec.zoneID(replacement.generation.zone)

        #expect(PracticeSyncEngineScope.fetchZones(in: .all, allowed: [control, data]) == [controlAlias, alias])
        #expect(PracticeSyncEngineScope.fetchZones(in: .zoneIDs([alias, data, foreign, otherGeneration]),
                                                   allowed: [control, data]) == [alias])
        #expect(PracticeSyncEngineScope.fetchZones(in: .zoneIDs([data, alias]), allowed: [control, data]) == [data])
        #expect(PracticeSyncEngineScope.fetchZones(in: .zoneIDs([foreign, otherGeneration]), allowed: [control, data]).isEmpty)
        #expect(PracticeSyncEngineScope.fetchZones(in: .allExcluding([alias]), allowed: [control, data]) == [controlAlias])
    }

    @Test func aNoOpOrControlOnlyFetchCannotAdvanceTheVerifiedFetchTime() throws {
        let local = try binding(number: 1, account: account)
        let replacement = try binding(number: 2, account: account)
        let data = CloudKitPracticeRecordCodec.zoneID(local.generation.zone)
        let control = CloudKitPracticeRecordCodec.headID(for: account).zoneID
        let other = CloudKitPracticeRecordCodec.zoneID(replacement.generation.zone)
        let alias = CKRecordZone.ID(zoneName: data.zoneName, ownerName: CKCurrentUserDefaultName)
        let foreign = CKRecordZone.ID(zoneName: data.zoneName, ownerName: "DifferentFakeOwner")
        let date = Date(timeIntervalSince1970: 17)

        for incomplete in [nil, control, other, foreign] {
            #expect(PracticeSyncEngineScope.completedFetchDate(for: data, completed: incomplete, at: date) == nil)
        }
        #expect(PracticeSyncEngineScope.completedFetchDate(for: data, completed: data, at: date) == date)
        #expect(PracticeSyncEngineScope.completedFetchDate(for: data, completed: alias, at: date) == date)
    }

    @Test func failedOrdinaryApplyFencesSendsAndCheckpointsAcrossTheNextDelegateFetch() {
        var replay = PracticeSyncEngineReplayGate()
        let fetched = replay.beginOrdinaryApply()
        #expect(!replay.canSend)
        #expect(!replay.canPersistCheckpoint)

        replay.finishOrdinaryApply(fetched, failed: true)
        #expect(replay.needsReplay)
        replay.beginFetch()
        #expect(!replay.canSend)
        #expect(!replay.canPersistCheckpoint)
    }

    @Test func successOrAnOldCompletionCannotReleaseAnotherOrdinaryApplyFence() {
        var replay = PracticeSyncEngineReplayGate()
        let first = replay.beginOrdinaryApply()
        let second = replay.beginOrdinaryApply()
        replay.finishOrdinaryApply(first, failed: false)
        #expect(!replay.canSend)
        #expect(!replay.canPersistCheckpoint)

        replay = PracticeSyncEngineReplayGate()
        let current = replay.beginOrdinaryApply()
        replay.finishOrdinaryApply(second, failed: true)
        #expect(!replay.needsReplay)
        #expect(!replay.canSend)
        #expect(!replay.canPersistCheckpoint)
        replay.finishOrdinaryApply(current, failed: false)
        #expect(replay.canSend)
        #expect(replay.canPersistCheckpoint)
    }

    @Test @MainActor func developmentAdapterChecksControlWhilePendingProfilesStayPaused() async throws {
        let source = try PracticeStore(inMemoryWith: .gmt, now: Date.init)
        _ = try source.addClient(name: "Avery Example")
        let captured = try source.captureInitialSyncSource()
        let zone = PracticeSyncZoneID(ownerName: account.userRecordName)
        let generation = PracticeSyncGeneration(number: 1, zone: zone, baseline: captured.baseline)
        let accepted = PracticeSyncBinding(account: account, practiceID: captured.practiceID, generation: generation)
        let contents = PracticeSyncZoneContents(manifest: PracticeSyncManifest(binding: accepted),
            operations: captured.baseline.operations.map {
                .init(operation: $0, address: accepted.address(for: $0.id), isBaseline: true)
            })
        let store = try PracticeStore(inMemoryWith: .gmt, now: Date.init)
        try store.importInitialSyncBaseline(contents, for: accepted)
        _ = try store.addClientProfile(name: "Casey Example")

        var pauses: [Bool] = []
        let adapter = DevelopmentPracticeSyncStore(store: store, binding: accepted, includesClientProfiles: true,
            observedWriteAccess: { pauses.append($0 != .active) }, hasAccess: { true })
        let pending = try await adapter.pendingOperations(for: accepted)
        #expect(pending.count == 1)
        let target = try binding(number: 2, account: account).generation
        let attempt = PracticeSyncHead.Attempt(id: UUID(), target: target, prior: generation)
        let staged = PracticeSyncHead(account: account, practiceID: accepted.practiceID, phase: .staging(attempt),
                                      highestAllocatedGeneration: target.number)
        #expect(try await adapter.observeHead(.init(head: staged, changeTag: "stage"), for: accepted,
                                              verifiedAccount: account) == .restoring)
        #expect(try await adapter.pendingOperations(for: accepted).isEmpty)
        await #expect(throws: PracticeSyncError.missingHead) {
            try await adapter.observeHead(nil, for: accepted, verifiedAccount: account)
        }
        #expect(try await adapter.writeFence(for: accepted)?.isRestorePending == true)
        #expect(pauses == [true])

        let aborted = staged.replacingPhase(.active(generation), disposition: .aborted(attempt.id))
        #expect(try await adapter.observeHead(.init(head: aborted, changeTag: "abort"), for: accepted,
                                              verifiedAccount: account) == .active)
        #expect(try await adapter.pendingOperations(for: accepted) == pending)
        #expect(pauses == [true, false])
    }

    @Test @MainActor func developmentAdapterSendsAndAcknowledgesDatedScheduleChangesOnlyWhenEnabled() async throws {
        let source = try PracticeStore(inMemoryWith: .gmt, now: Date.init)
        let client = try source.addClient(name: "Avery Example")
        let captured = try source.captureInitialSyncSource()
        let generation = PracticeSyncGeneration(number: 1, zone: PracticeSyncZoneID(ownerName: account.userRecordName),
                                               baseline: captured.baseline)
        let accepted = PracticeSyncBinding(account: account, practiceID: captured.practiceID, generation: generation)
        let contents = PracticeSyncZoneContents(manifest: PracticeSyncManifest(binding: accepted),
            operations: captured.baseline.operations.map {
                .init(operation: $0, address: accepted.address(for: $0.id), isBaseline: true)
            })
        let store = try PracticeStore(inMemoryWith: .gmt, now: Date.init)
        try store.importInitialSyncBaseline(contents, for: accepted)
        let absence = try store.saveClientAbsence(clientID: client.id, firstDate: "2026-12-08", lastDate: "2026-12-09")
        let blackout = try store.saveTrainerBlock(civilDate: "2026-12-10", localMinutes: 750..<810)
        let disabled = DevelopmentPracticeSyncStore(store: store, binding: accepted, includesClientProfiles: false, observedWriteAccess: { _ in }, hasAccess: { true })
        let absencesOnly = DevelopmentPracticeSyncStore(store: store, binding: accepted, includesClientProfiles: false, includesDatedAbsences: true,
                                                       observedWriteAccess: { _ in }, hasAccess: { true })
        var hasAccess = true
        let enabled = DevelopmentPracticeSyncStore(store: store, binding: accepted, includesClientProfiles: false, includesDatedAbsences: true,
                                                  includesDatedBlackouts: true,
                                                  observedWriteAccess: { _ in }, hasAccess: { hasAccess })
        #expect(try await disabled.pendingOperations(for: accepted).isEmpty)
        #expect(try await absencesOnly.pendingOperations(for: accepted).map(\.operation.id) == [absence.id])
        let pending = try await enabled.pendingOperations(for: accepted)
        #expect(pending.map(\.operation.id) == [absence.id, blackout.id])
        try await disabled.acknowledgeOperations(pending, for: accepted)
        #expect(try await enabled.pendingOperations(for: accepted) == pending)

        hasAccess = false
        await #expect(throws: PracticeSyncError.wrongAccount) {
            try await enabled.acknowledgeOperations(pending, for: accepted)
        }
        hasAccess = true
        #expect(try await enabled.pendingOperations(for: accepted) == pending)
        try await enabled.acknowledgeOperations(pending, for: accepted)
        #expect(try await enabled.pendingOperations(for: accepted).isEmpty)
        #expect(try store.clientAbsences(for: client.id) == [absence])
        #expect(try store.trainerBlocks() == [blackout])
    }

    @Test(arguments: [1, 5]) @MainActor
    func developmentAdapterKeepsPrepaidDeliveryScopedToTheOptInBinding(sessions: Int) async throws {
        let clock: @Sendable () -> Date = { Date(timeIntervalSince1970: 1_796_320_000) }
        let source = try PracticeStore(inMemoryWith: .gmt, now: clock)
        let client = try source.addClient(name: "Robin Example")
        let plan = SessionPricing.Plan(name: "Example Rates", prices: [.init(duration: 60, people: 1, cents: 8_800)])
        try source.saveSessionPricing(.init(durations: [60], plans: [plan]), expectedRevisionID: nil)
        let package = GroupPackage(duration: 60, people: 1)
        let quote = try #require(try source.packagePurchaseOffer(for: .personal(client.id))
            .quote(package, sessions: sessions, date: "2026-11-29", planID: plan.id))
        let purchaseID = UUID()
        if sessions == 1 { try source.recordPackagePurchase(quote, for: .personal(client.id), id: purchaseID) }
        let captured = try source.captureInitialSyncSource()
        let generation = PracticeSyncGeneration(number: 1, zone: .init(ownerName: account.userRecordName), baseline: captured.baseline)
        let binding = PracticeSyncBinding(account: account, practiceID: captured.practiceID, generation: generation)
        let author = try PracticeStore(inMemoryWith: .gmt, now: clock)
        let peer = try PracticeStore(inMemoryWith: .gmt, now: clock)
        let download = PracticeSyncDownload(binding: binding, baseline: captured.baseline, laterOperations: [])
        try author.importInitialSyncDownload(download)
        try peer.importInitialSyncDownload(download)
        let time = try AppointmentTime(civilDate: "2026-12-03", minuteOfDay: 540, zone: .gmt, duration: 60)
        let visit = try author.book(clientID: client.id, at: time)
        var visits = [visit.id]
        if sessions == 5 {
            let next = try AppointmentTime(civilDate: "2026-12-03", minuteOfDay: 660, zone: .gmt, duration: 60)
            visits.append(try author.book(clientID: client.id, at: next).id)
        }
        let disabled = DevelopmentPracticeSyncStore(store: author, binding: binding, includesClientProfiles: false, observedWriteAccess: { _ in }, hasAccess: { true })
        let sender = DevelopmentPracticeSyncStore(store: author, binding: binding, includesClientProfiles: false, includesFirstSoloPrepaidAttendance: true,
                                               observedWriteAccess: { _ in }, hasAccess: { true })
        let receiver = DevelopmentPracticeSyncStore(store: peer, binding: binding, includesClientProfiles: false, includesFirstSoloPrepaidAttendance: true,
                                                 observedWriteAccess: { _ in }, hasAccess: { true })
        let creates = try await sender.pendingOperations(for: binding)
        #expect(creates.count == visits.count)
        try await receiver.applyReceivedOperations(creates, for: binding)
        try await sender.acknowledgeOperations(creates, for: binding)
        if sessions == 5 {
            try author.recordPackagePurchase(quote, for: .personal(client.id), id: purchaseID)
            let purchases = try await sender.pendingOperations(for: binding)
            #expect(purchases.count == 1)
            let purchase = try #require(purchases.first)
            #expect(purchase.operation.recordType == PracticeLedgerSyncWire.personalPurchaseRecordType)
            #expect(purchase.address == binding.address(for: purchaseID))
            #expect(try await disabled.pendingOperations(for: binding).isEmpty)
            try await disabled.acknowledgeOperations([purchase], for: binding)
            #expect(try await sender.pendingOperations(for: binding) == [purchase])
            #expect(throws: AttendanceError.outcomeChanged) {
                try author.previewAttendance(.init(.attended), appointmentID: visit.id, soloAttendanceTrialBinding: binding,
                                             includesFirstSoloPrepaidAttendance: true)
            }
            try await receiver.applyReceivedOperations([purchase, purchase], for: binding)
            #expect(try peer.soloPackageBalances()[client.id]?[package] == 5)
            #expect(try await peer.db.read { try PracticeBookingSync.variants(for: purchaseID, in: $0) } == [purchase])
            try await sender.acknowledgeOperations([purchase], for: binding)
            #expect(try await sender.pendingOperations(for: binding).isEmpty)
        }
        var decisions: [UUID: AttendanceDecision] = [:]
        for visitID in visits {
            let create = try #require(try creates.first { try PracticeBookingSyncWire.booking($0).appointmentID == visitID })
            let preview = try author.previewAttendance(.init(.attended), appointmentID: visitID, soloAttendanceTrialBinding: binding,
                                                       includesFirstSoloPrepaidAttendance: true)
            let decision = try #require(preview.proposed)
            #expect(decision.packagePayment == .prepaid(purchaseID))
            try author.recordAttendance(.init(.attended), appointmentID: visitID, expectedBookingHeads: [create.operation.id],
                expectedDecision: decision, soloAttendanceTrialBinding: binding, includesFirstSoloPrepaidAttendance: true)
            decisions[visitID] = decision
        }

        #expect(try await disabled.pendingOperations(for: binding).isEmpty)
        let receipts = try await sender.pendingOperations(for: binding)
        #expect(receipts.count == visits.count)
        let lastVisit = try #require(visits.last)
        let last = try #require(try receipts.first { try PracticeSoloPrepaidAttendanceSyncWire.decode($0).appointmentID == lastVisit })
        try await disabled.acknowledgeOperations(receipts, for: binding)
        #expect(try await sender.pendingOperations(for: binding) == receipts)
        let other = PracticeSyncBinding(account: account, practiceID: binding.practiceID,
            generation: .init(number: 2, zone: .init(ownerName: account.userRecordName), baseline: captured.baseline))
        await #expect(throws: PracticeSyncError.headChanged) {
            try await receiver.applyReceivedOperations(receipts, for: other)
        }
        #expect(try author.soloPackageBalances()[client.id]?[package] == sessions - visits.count)
        #expect(try peer.soloPackageBalances()[client.id]?[package] == sessions)
        try await receiver.applyReceivedOperations([last, last], for: binding)
        #expect(try peer.soloPackageBalances()[client.id]?[package] == sessions - 1)
        try await sender.acknowledgeOperations([last], for: binding)
        let remaining = receipts.filter { $0 != last }
        #expect(try await sender.pendingOperations(for: binding) == remaining)
        if !remaining.isEmpty {
            try await receiver.applyReceivedOperations(receipts, for: binding)
            try await sender.acknowledgeOperations(remaining, for: binding)
        }
        #expect(try await sender.pendingOperations(for: binding).isEmpty)
        for copy in [author, peer] {
            for receipt in receipts {
                let decoded = try PracticeSoloPrepaidAttendanceSyncWire.decode(receipt)
                let result = try copy.attendanceReview(appointmentID: decoded.appointmentID)
                #expect(result.decision == decisions[decoded.appointmentID] && result.headIDs == [receipt.operation.id] &&
                        !result.hasLedgerConflict)
            }
            #expect(try copy.soloPackageBalances()[client.id]?[package] == sessions - visits.count)
        }
        if sessions == 5 {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: url) }
            _ = try peer.exportBackup(to: url)
            let local = try PracticeStore(inMemoryWith: .gmt, now: clock)
            try local.restoreBackup(local.previewRestore(from: url))
            let baseline = try peer.captureInitialSyncSource()
            let next = PracticeSyncBinding(account: account, practiceID: binding.practiceID,
                generation: .init(number: 2, zone: .init(ownerName: account.userRecordName), baseline: baseline.baseline))
            let connected = try PracticeStore(inMemoryWith: .gmt, now: clock)
            try connected.importInitialSyncDownload(.init(binding: next, baseline: baseline.baseline, laterOperations: []))
            for copy in [local, connected] {
                #expect(try copy.soloPackageBalances()[client.id]?[package] == 3)
                for receipt in receipts {
                    let record = try PracticeSoloPrepaidAttendanceSyncWire.decode(receipt)
                    #expect(try copy.attendanceReview(appointmentID: record.appointmentID).headIDs == [record.id])
                    #expect(try await copy.db.read { try PracticeSoloPrepaidAttendanceWireEvidence.matches(receipt, in: $0) })
                }
            }
        }
    }

    @Test func outboundAliasesSelectOneCanonicalSaveAndNeverRetargetForeignWork() throws {
        let local = try binding(number: 1, account: account)
        let replacement = try binding(number: 2, account: account)
        let operationID = UUID()
        let address = local.address(for: operationID)
        let canonical = CloudKitPracticeRecordCodec.recordID(address)
        let zone = canonical.zoneID
        let alias = CKRecordZone.ID(zoneName: zone.zoneName, ownerName: CKCurrentUserDefaultName)
        let queuedAlias = CKRecord.ID(recordName: canonical.recordName, zoneID: alias)
        let unknownAlias = CKRecord.ID(recordName: UUID().uuidString, zoneID: alias)
        let retired = CloudKitPracticeRecordCodec.recordID(replacement.address(for: operationID))
        let foreign = CKRecord.ID(recordName: canonical.recordName,
                                  zoneID: CKRecordZone.ID(zoneName: zone.zoneName, ownerName: "DifferentFakeOwner"))
        let tracked: [CKSyncEngine.PendingRecordZoneChange] = [
            .saveRecord(queuedAlias), .saveRecord(canonical), .saveRecord(unknownAlias), .deleteRecord(queuedAlias),
            .saveRecord(retired), .saveRecord(foreign),
        ]
        let selected = PracticeSyncEngineScope.selectSaves(tracked, in: .zoneIDs([alias]), boundZone: zone, pending: [canonical])
        #expect(selected.ids == [canonical])
        #expect(selected.stale == [.saveRecord(unknownAlias), .deleteRecord(queuedAlias)])
        #expect(PracticeSyncEngineScope.sendZone(for: zone, tracking: tracked) == alias)
        #expect(PracticeSyncEngineScope.sendZone(for: zone, tracking: [.saveRecord(canonical)]) == zone)
        #expect(PracticeSyncEngineScope.selectSaves(tracked, in: .recordIDs([queuedAlias]),
                                                   boundZone: zone, pending: [canonical]).ids == [canonical])
        #expect(PracticeSyncEngineScope.selectSaves(tracked, in: .allExcluding([alias]),
                                                   boundZone: zone, pending: [canonical]).ids.isEmpty)
        #expect(PracticeSyncEngineScope.canonicalRecordID(foreign, in: zone) == nil)
        #expect(PracticeSyncEngineScope.canonicalRecordID(retired, in: zone) == nil)
    }

    private func binding(number: Int, account: PracticeSyncAccount) throws -> PracticeSyncBinding {
        let baseline = try PracticeSyncBaseline(operations: [])
        let generation = PracticeSyncGeneration(number: number, zone: PracticeSyncZoneID(ownerName: account.userRecordName),
                                                baseline: baseline)
        return PracticeSyncBinding(account: account, practiceID: practiceID, generation: generation)
    }

    private func entry(_ operation: PracticeSyncOperation, for binding: PracticeSyncBinding) -> PracticeSyncStoredOperation {
        PracticeSyncStoredOperation(operation: operation, address: binding.address(for: operation.id), isBaseline: false)
    }
}
