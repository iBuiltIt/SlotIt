import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
import Testing

@Suite struct PracticeSessionPricingChoiceSyncTests {
    @Test(arguments: [true, false]) func choosingOneRevisionKeepsItsOrderAndWaitsForExactParents(keepLeft: Bool) throws {
        let fixture = try Fixture()
        let binding = fixture.binding
        let author = fixture.author
        try fixture.exchangeOriginals()
        let kept = keepLeft ? fixture.left : fixture.right
        let settings = keepLeft ? fixture.leftSettings : fixture.rightSettings
        let id = UUID()
        #expect(throws: AttendanceError.billingTermsNeedReview) {
            try author.resolveSessionPricingConflict(keeping: kept.operation.id, expectedHeads: fixture.heads, for: binding, id: id)
        }
        try fixture.acknowledgeOriginals()
        let choice = try author.resolveSessionPricingConflict(keeping: kept.operation.id, expectedHeads: fixture.heads, for: binding, id: id)
        #expect(choice.settings == settings && choice.revisionID == id)
        let queued = try author.pendingSessionPricingChoiceSyncOperations(for: binding)
        let receipt = try #require(queued.first)
        #expect(queued.count == 1)
        #expect(try author.resolveSessionPricingConflict(keeping: kept.operation.id, expectedHeads: fixture.heads,
                                                         for: binding, id: id) == choice)
        #expect(throws: SessionPricingError.settingsChanged) {
            try author.resolveSessionPricingConflict(keeping: kept.operation.id, expectedHeads: fixture.heads, for: binding)
        }
        let target = try fixture.newCopy()
        #expect(try target.applyReceivedSessionPricingChoiceSyncOperations([receipt, receipt], for: binding) == 0)
        #expect(try target.db.read { try PracticeSessionPricingChoiceSync.hasHeldReceipts(for: binding, in: $0) })
        try target.applyReceivedSessionPricingSyncOperations([fixture.right], for: binding)
        #expect(try target.applyReceivedSessionPricingChoiceSyncOperations([], for: binding) == 0)
        try target.applyReceivedSessionPricingSyncOperations([fixture.left], for: binding)
        #expect(try target.applyReceivedSessionPricingChoiceSyncOperations([], for: binding) == 1)
        #expect(try target.applyReceivedSessionPricingChoiceSyncOperations([receipt], for: binding) == 0)
        #expect(try target.sessionPricing().settings == settings)
        #expect(try target.sessionPricing().settings.plans.map(\.id) == settings.plans.map(\.id))
        #expect(try target.sessionPricing().revisionID == id)

        let record = try PracticeSessionPricingChoiceSync.decode(receipt)
        try target.db.read { db in
            let originalVariants = try PracticeBookingSync.variants(for: kept.operation.id, in: db)
            let choiceVariants = try PracticeBookingSync.variants(for: id, in: db)
            let installed = try PracticeLedgerSyncWire.stored(id, in: db)
            let hasJournalEvidence = try PracticeSessionPricingChoiceSync.hasJournalEvidence(in: db)
            #expect(originalVariants == [kept])
            #expect(choiceVariants == [receipt])
            #expect(installed?.payload == record.payload)
            #expect(hasJournalEvidence)
        }
        try author.acknowledgeSessionPricingChoiceSyncOperations([receipt, receipt], for: binding)
        #expect(try author.pendingSessionPricingChoiceSyncOperations(for: binding).isEmpty)
    }

    @Test func bothAlreadySavedChoicesStayVisibleAfterTheOppositeChoiceArrives() throws {
        let fixture = try Fixture()
        let binding = fixture.binding
        try fixture.exchangeOriginals()
        try fixture.acknowledgeOriginals()
        let authorID = UUID()
        let peerID = UUID()
        try fixture.author.resolveSessionPricingConflict(keeping: fixture.left.operation.id, expectedHeads: fixture.heads,
                                                        for: binding, id: authorID)
        try fixture.peer.resolveSessionPricingConflict(keeping: fixture.right.operation.id, expectedHeads: fixture.heads,
                                                      for: binding, id: peerID)
        let left = try #require(try fixture.author.pendingSessionPricingChoiceSyncOperations(for: binding).first)
        let right = try #require(try fixture.peer.pendingSessionPricingChoiceSyncOperations(for: binding).first)
        #expect(try fixture.author.applyReceivedSessionPricingChoiceSyncOperations([right], for: binding) == 1)
        #expect(try fixture.peer.applyReceivedSessionPricingChoiceSyncOperations([left], for: binding) == 1)
        #expect(try fixture.author.pendingSessionPricingChoiceSyncOperations(for: binding) == [left])
        #expect(try fixture.peer.pendingSessionPricingChoiceSyncOperations(for: binding) == [right])
        for copy in [fixture.author, fixture.peer] {
            #expect(throws: AttendanceError.billingTermsNeedReview) { try copy.sessionPricing() }
            let heads = try copy.db.read { try copy.ledgerSnapshot($0).billingHeads(for: .sessionPricing).map(\.id) }
            #expect(Set(heads) == [authorID, peerID])
        }
    }

    @Test func exactChoiceCollisionKeepsBothEnvelopesAndRejectsTheChangedAcknowledgement() throws {
        let fixture = try Fixture()
        let binding = fixture.binding
        try fixture.exchangeOriginals()
        try fixture.acknowledgeOriginals()
        let id = UUID()
        try fixture.author.resolveSessionPricingConflict(keeping: fixture.left.operation.id, expectedHeads: fixture.heads,
                                                        for: binding, id: id)
        let original = try #require(try fixture.author.pendingSessionPricingChoiceSyncOperations(for: binding).first)
        let changed = PracticeSyncStoredOperation(operation: .init(id: id, recordType: original.operation.recordType,
            payloadJSON: String(original.operation.payloadJSON.dropLast()) + ",\"future\":1.125}"),
            address: original.address, isBaseline: false)
        #expect(throws: PracticeSyncError.operationIdentityCollision) {
            try fixture.author.acknowledgeSessionPricingChoiceSyncOperations([original, changed], for: binding)
        }
        #expect(try fixture.author.pendingSessionPricingChoiceSyncOperations(for: binding) == [original])
        #expect(try fixture.peer.applyReceivedSessionPricingChoiceSyncOperations([original, changed], for: binding) == 0)
        try fixture.peer.db.read { db in
            #expect(try PracticeBookingSync.isQuarantined(id, in: db))
            let variants = try PracticeBookingSync.variants(for: id, in: db)
            #expect(variants.count == 2 && variants.contains(original) && variants.contains(changed))
            #expect(try PracticeLedgerSyncWire.stored(id, in: db) == nil)
            #expect(try PracticeSessionPricingChoiceSync.hasJournalEvidence(in: db))
        }
        #expect(throws: AttendanceError.billingTermsNeedReview) { try fixture.peer.sessionPricing() }
    }

    @Test(arguments: [true, false]) func portableChoiceRetainsExactReceiptsAndLatestLinearSettings(keepLeft: Bool) throws {
        let fixture = try Fixture()
        let binding = fixture.binding
        let author = try fixture.newCopy()
        let left = Self.withUnknownField(fixture.left)
        let right = fixture.right
        try author.applyReceivedSessionPricingSyncOperations([right, left], for: binding)
        let chosen = keepLeft ? left : right
        let expected = keepLeft ? fixture.leftSettings : fixture.rightSettings
        let saved = try author.resolveSessionPricingConflict(keeping: chosen.operation.id, expectedHeads: fixture.heads, for: binding)
        let receipt = try #require(try author.pendingSessionPricingChoiceSyncOperations(for: binding).first)
        #expect(saved.settings == expected)
        let pendingFile = FileManager.default.temporaryDirectory.appending(path: "\(UUID()).slotitbackup")
        defer { try? FileManager.default.removeItem(at: pendingFile) }
        #expect(try author.exportBackup(to: pendingFile).pending == 1)
        #expect(try author.captureInitialSyncSource().baseline.operations.contains { $0.id == saved.revisionID })
        let pendingRestore = try PracticeStore(inMemoryWith: .gmt, now: Date.init)
        try pendingRestore.restoreBackup(pendingRestore.previewRestore(from: pendingFile))
        #expect(try pendingRestore.sessionPricing().revisionID == saved.revisionID)
        #expect(try pendingRestore.sessionPricing().settings == expected)
        #expect(try pendingRestore.prepareBackupExport().summary.pending == 1)
        try author.acknowledgeSessionPricingChoiceSyncOperations([receipt], for: binding)
        _ = try author.prepareBackupExport()

        let copy = try fixture.newCopy()
        let choice = Self.withUnknownField(receipt)
        try copy.applyReceivedPracticeSyncOperations([choice], for: binding, includesSessionPricing: true)
        #expect(throws: PracticeBackupError.pricingChangesHeld) { try copy.prepareBackupExport() }
        try copy.applyReceivedPracticeSyncOperations([right, left], for: binding, includesSessionPricing: true)
        #expect(try copy.sessionPricing().settings == expected)
        #expect(try copy.sessionPricing().revisionID == saved.revisionID)

        let next = keepLeft ? fixture.rightSettings : fixture.leftSettings
        let (_, latest) = try copy.editSessionPricing(next, expectedRevisionID: saved.revisionID)
        let linearReceipt = try #require(try copy.pendingSessionPricingSyncOperations(for: binding).first)
        try copy.acknowledgeSessionPricingSyncOperations([linearReceipt], for: binding)
        let source = try copy.captureInitialSyncSource()
        let baseline = source.baseline
        let baselineChoice = try #require(baseline.operations.first { $0.id == choice.operation.id })
        #expect(baselineChoice.recordType == PracticeSessionPricingChoiceWireEvidence.baselineRecordType)

        let backupURL = FileManager.default.temporaryDirectory.appending(path: "\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: backupURL) }
        let backup = try copy.prepareBackupExport().data
        try backup.write(to: backupURL)
        let header = try Self.json(backup)
        #expect(header["appSchemaVersion"] as? Int == 9)
        let contents = String(decoding: backup, as: UTF8.self)
        #expect(!contents.contains(binding.account.userRecordName))
        #expect(!contents.contains(binding.generation.zone.zoneName))

        let unbound = try PracticeStore(inMemoryWith: .gmt, now: Date.init)
        try unbound.restoreBackup(unbound.previewRestore(from: backupURL))
        let replacement = fixture.replacementBinding(for: baseline)
        let head = PracticeSyncHeadRevision(head: .init(account: replacement.account, practiceID: replacement.practiceID,
            phase: .active(replacement.generation), highestAllocatedGeneration: replacement.generation.number,
            latestDisposition: .published(UUID())), changeTag: "fake pricing replacement")
        try copy.adoptVerifiedReplacement(.init(binding: replacement, baseline: baseline, laterOperations: []),
                                          from: binding, authenticatedHead: head)
        for destination in [unbound, copy] {
            #expect(try destination.sessionPricing().revisionID == latest.revisionID)
            #expect(try destination.sessionPricing().settings == next)
            #expect(try destination.captureInitialSyncSource().baseline == baseline)
            try destination.db.read { db in
                let stored = try #require(try String.fetchOne(db, sql: """
                    SELECT payload_json FROM \(PracticeSessionPricingChoiceWireEvidence.table) WHERE ledger_op_id = ?
                    """, arguments: [choice.operation.id]))
                #expect(stored.utf8.elementsEqual(choice.operation.payloadJSON.utf8))
                for original in [left, right] {
                    #expect(try PracticeLedgerSyncWire.stored(original.operation.id, in: db)?.payload ==
                        Data(original.operation.payloadJSON.utf8))
                }
                #expect(try PracticeBookingSync.variants(for: choice.operation.id, in: db).isEmpty)
            }
        }
    }

    @Test func absentAndChangedChoiceProofRejectBaselineBeforeInstallation() throws {
        let fixture = try Fixture()
        let copy = try fixture.newCopy()
        try copy.applyReceivedSessionPricingSyncOperations([fixture.left, fixture.right], for: fixture.binding)
        let saved = try copy.resolveSessionPricingConflict(keeping: fixture.left.operation.id,
                                                            expectedHeads: fixture.heads, for: fixture.binding)
        let choice = try #require(try copy.pendingSessionPricingChoiceSyncOperations(for: fixture.binding).first)
        try copy.acknowledgeSessionPricingChoiceSyncOperations([choice], for: fixture.binding)
        let baseline = try copy.captureInitialSyncSource().baseline
        let choiceID = try #require(saved.revisionID)
        let table = PracticeSessionPricingChoiceWireEvidence.table
        let missing = try Self.change(baseline, at: choiceID) { payload in
            var relations = try #require(payload["relations"] as? [String: Any])
            relations.removeValue(forKey: table)
            payload["relations"] = relations
        }
        let wrongChoice = try Self.change(baseline, at: choiceID) { payload in
            var relations = try #require(payload["relations"] as? [String: Any])
            var evidence = try #require(relations[table] as? [[String: Any]])
            let exact = try #require(evidence[0]["payload_json"] as? String)
            var wrapper = try Self.json(Data(exact.utf8))
            wrapper["keeping"] = fixture.right.operation.id.uuidString
            evidence[0]["payload_json"] = try Self.jsonText(wrapper)
            relations[table] = evidence
            payload["relations"] = relations
        }
        let changedOriginal = try Self.change(baseline, at: fixture.left.operation.id) { payload in
            var original = try #require(payload["record"] as? [String: Any])
            let bytes = try #require(original["payload"] as? String)
            original["payload"] = bytes + " "
            payload["record"] = original
        }
        for damaged in [missing, wrongChoice, changedOriginal] {
            let destination = try PracticeStore(inMemoryWith: .gmt, now: Date.init)
            #expect(throws: (any Error).self) {
                try destination.importInitialSyncDownload(.init(binding: fixture.replacementBinding(for: damaged),
                                                                  baseline: damaged, laterOperations: []))
            }
            #expect(try destination.ledgerHistory().isEmpty)
            #expect(try destination.syncInitializationStore.initializationState(for: fixture.binding.account).acceptedBinding == nil)
        }
    }

    @Test func portableFrontierKeepsBothChoiceFormatsAndRequiresTheExactTypedParent() throws {
        let fixture = try Fixture()
        let binding = fixture.binding
        let author = try fixture.newCopy()
        try author.applyReceivedSessionPricingSyncOperations([fixture.right, fixture.left], for: binding)
        let first = try author.resolveSessionPricingConflict(keeping: fixture.left.operation.id,
                                                             expectedHeads: fixture.heads, for: binding)
        let v1 = try #require(try author.pendingSessionPricingChoiceSyncOperations(for: binding).first)
        #expect(v1.operation.recordType == PracticeSessionPricingChoiceSync.recordType)
        try author.acknowledgeSessionPricingChoiceSyncOperations([v1], for: binding)
        let v9 = try author.prepareBackupExport().data
        #expect(try Self.json(v9)["appSchemaVersion"] as? Int == 9)

        let branches = try [250, 750].map { tax in
            let peer = try fixture.newCopy()
            let base = try peer.sessionPricing().revisionID
            let price = SessionPricing(durations: [60], plans: fixture.leftSettings.plans,
                                       defaultPlanID: fixture.leftSettings.defaultPlanID, taxBasisPoints: tax)
            _ = try peer.editSessionPricing(price, expectedRevisionID: base)
            return try #require(try peer.pendingSessionPricingSyncOperations(for: binding).first)
        }
        try author.applyReceivedSessionPricingSyncOperations(branches, for: binding)
        let heads = Set(branches.map(\.operation.id)).union([v1.operation.id])
        #expect(try author.reviewSessionPricingConflict()?.versions.count == 3)
        let finalChoice = try author.resolveSessionPricingConflict(keeping: v1.operation.id, expectedHeads: heads, for: binding)
        let v2 = try #require(try author.pendingSessionPricingChoiceSyncOperations(for: binding).first)
        #expect(v2.operation.recordType == PracticeSessionPricingChoiceSync.frontierRecordType)
        #expect(finalChoice.settings == first.settings)
        #expect(try author.prepareBackupExport().summary.pending == 1)
        try author.acknowledgeSessionPricingChoiceSyncOperations([v2], for: binding)

        let copy = try fixture.newCopy()
        let exactFrontier = Self.withUnknownField(v2)
        try copy.applyReceivedPracticeSyncOperations([exactFrontier] + branches + [v1, fixture.right, fixture.left],
                                                     for: binding, includesSessionPricing: true)
        #expect(try copy.sessionPricing().revisionID == v2.operation.id)
        #expect(try copy.sessionPricing().settings == first.settings)
        let (_, latest) = try copy.editSessionPricing(fixture.rightSettings, expectedRevisionID: finalChoice.revisionID)
        let successor = try #require(try copy.pendingSessionPricingSyncOperations(for: binding).first)
        try copy.acknowledgeSessionPricingSyncOperations([successor], for: binding)
        let baseline = try copy.captureInitialSyncSource().baseline
        let priorChoice = try #require(baseline.operations.first { $0.id == v1.operation.id })
        #expect(priorChoice.recordType == PracticeSessionPricingChoiceWireEvidence.baselineRecordType)
        let newerChoice = try #require(baseline.operations.first { $0.id == v2.operation.id })
        #expect(newerChoice.recordType == PracticeSessionPricingChoiceWireEvidence.frontierBaselineRecordType)
        let v10 = try copy.prepareBackupExport().data
        #expect(try Self.json(v10)["appSchemaVersion"] as? Int == 10)

        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        for (data, pricingID) in [(v9, first.revisionID), (v10, latest.revisionID)] {
            let url = directory.appending(path: "\(UUID()).json")
            try data.write(to: url)
            let restored = try PracticeStore(inMemoryWith: .gmt, now: Date.init)
            try restored.restoreBackup(restored.previewRestore(from: url))
            #expect(try restored.sessionPricing().revisionID == pricingID)
            if pricingID == latest.revisionID {
                #expect(try restored.sessionPricing().settings == latest.settings)
                #expect(try restored.captureInitialSyncSource().baseline == baseline)
                try restored.db.read { db in
                    let payload = try #require(try String.fetchOne(db, sql: """
                        SELECT payload_json FROM \(PracticeSessionPricingChoiceWireEvidence.frontierTable) WHERE ledger_op_id = ?
                        """, arguments: [v2.operation.id]))
                    #expect(payload.utf8.elementsEqual(exactFrontier.operation.payloadJSON.utf8))
                    #expect(try PracticeBookingSync.variants(for: v2.operation.id, in: db).isEmpty)
                }
            }
        }

        let connected = try PracticeStore(inMemoryWith: .gmt, now: Date.init)
        try connected.importInitialSyncDownload(.init(binding: fixture.replacementBinding(for: baseline),
                                                     baseline: baseline, laterOperations: []))
        #expect(try connected.sessionPricing().revisionID == latest.revisionID)
        #expect(try connected.sessionPricing().settings == latest.settings)
        #expect(try connected.captureInitialSyncSource().baseline == baseline)

        let changedParent = try Self.change(baseline, at: v1.operation.id) { payload in
            let table = PracticeSessionPricingChoiceWireEvidence.table
            var relations = try #require(payload["relations"] as? [String: Any])
            var rows = try #require(relations[table] as? [[String: Any]])
            let exact = try #require(rows[0]["payload_json"] as? String)
            rows[0]["payload_json"] = exact + " "
            relations[table] = rows
            payload["relations"] = relations
        }
        let missingParent = try PracticeSyncBaseline(operations: baseline.operations.map { operation in
            guard operation.id == v1.operation.id else { return operation }
            var payload = try Self.json(Data(operation.payloadJSON.utf8))
            var relations = try #require(payload["relations"] as? [String: Any])
            relations.removeValue(forKey: PracticeSessionPricingChoiceWireEvidence.table)
            payload["relations"] = relations
            return .init(id: operation.id, recordType: "ledger-v1", payloadJSON: try Self.jsonText(payload))
        })
        let missingFrontier = try Self.change(baseline, at: v2.operation.id) { payload in
            var relations = try #require(payload["relations"] as? [String: Any])
            relations.removeValue(forKey: PracticeSessionPricingChoiceWireEvidence.frontierTable)
            payload["relations"] = relations
        }
        for damaged in [changedParent, missingParent, missingFrontier] {
            let destination = try PracticeStore(inMemoryWith: .gmt, now: Date.init)
            #expect(throws: (any Error).self) {
                try destination.importInitialSyncDownload(.init(binding: fixture.replacementBinding(for: damaged),
                                                                  baseline: damaged, laterOperations: []))
            }
            #expect(try destination.ledgerHistory().isEmpty)
            #expect(try destination.syncInitializationStore.initializationState(for: binding.account).acceptedBinding == nil)
        }
    }

    private static func withUnknownField(_ receipt: PracticeSyncStoredOperation) -> PracticeSyncStoredOperation {
        let operation = receipt.operation
        let extended = String(operation.payloadJSON.dropLast()) + ",\"future\":1.125}"
        return .init(operation: .init(id: operation.id, recordType: operation.recordType, payloadJSON: extended),
                     address: receipt.address, isBaseline: receipt.isBaseline)
    }

    private static func json(_ bytes: Data) throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: bytes) as? [String: Any])
    }

    private static func jsonText(_ payload: [String: Any]) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys, .withoutEscapingSlashes]), as: UTF8.self)
    }

    private static func change(_ baseline: PracticeSyncBaseline, at id: UUID,
                               change: (inout [String: Any]) throws -> Void) throws -> PracticeSyncBaseline {
        try PracticeSyncBaseline(operations: baseline.operations.map { operation in
            guard operation.id == id else { return operation }
            var payload = try json(Data(operation.payloadJSON.utf8))
            try change(&payload)
            return .init(id: id, recordType: operation.recordType, payloadJSON: try jsonText(payload))
        })
    }

    private struct Fixture {
        let author: PracticeStore
        let peer: PracticeStore
        let binding: PracticeSyncBinding
        let baseline: PracticeSyncBaseline
        let left: PracticeSyncStoredOperation
        let right: PracticeSyncStoredOperation
        let leftSettings: SessionPricing
        let rightSettings: SessionPricing

        init() throws {
            let source = try PracticeStore(inMemoryWith: .gmt, now: { Date(timeIntervalSince1970: 1_796_320_000) })
            let first = SessionPricing.Plan(name: "Example Standard", prices: [.init(duration: 60, people: 1, cents: 8_000)])
            let second = SessionPricing.Plan(name: "Example Early", prices: [.init(duration: 60, people: 1, cents: 6_000)])
            let root = try source.saveSessionPricing(.init(durations: [60], plans: [first]), expectedRevisionID: nil)
            leftSettings = .init(durations: [60], plans: [second, first], defaultPlanID: first.id, taxBasisPoints: 500)
            rightSettings = .init(durations: [60], plans: [first, second], defaultPlanID: second.id,
                                  taxBasisPoints: 1000, taxIncludedInPrice: false)
            let captured = try source.captureInitialSyncSource()
            baseline = captured.baseline
            let account = PracticeSyncAccount(containerIdentifier: "iCloud.dev.slotit.Test", environment: .development,
                                              userRecordName: "FakeOwner")
            let generation = PracticeSyncGeneration(number: 1, zone: .init(ownerName: account.userRecordName),
                                                    baseline: baseline)
            binding = PracticeSyncBinding(account: account, practiceID: captured.practiceID, generation: generation)
            let download = PracticeSyncDownload(binding: binding, baseline: baseline, laterOperations: [])
            author = try PracticeStore(inMemoryWith: .gmt, now: { Date(timeIntervalSince1970: 1_796_320_000) })
            peer = try PracticeStore(inMemoryWith: .gmt, now: { Date(timeIntervalSince1970: 1_796_320_000) })
            try author.importInitialSyncDownload(download)
            try peer.importInitialSyncDownload(download)
            _ = try author.editSessionPricing(leftSettings, expectedRevisionID: root)
            _ = try peer.editSessionPricing(rightSettings, expectedRevisionID: root)
            left = try #require(try author.pendingSessionPricingSyncOperations(for: binding).first)
            right = try #require(try peer.pendingSessionPricingSyncOperations(for: binding).first)
        }

        var heads: Set<UUID> { [left.operation.id, right.operation.id] }

        func exchangeOriginals() throws {
            try author.applyReceivedSessionPricingSyncOperations([right], for: binding)
            try peer.applyReceivedSessionPricingSyncOperations([left], for: binding)
        }

        func acknowledgeOriginals() throws {
            try author.acknowledgeSessionPricingSyncOperations([left], for: binding)
            try peer.acknowledgeSessionPricingSyncOperations([right], for: binding)
        }

        func replacementBinding(for baseline: PracticeSyncBaseline) -> PracticeSyncBinding {
            .init(account: binding.account, practiceID: binding.practiceID,
                  generation: .init(number: binding.generation.number + 1,
                                    zone: .init(ownerName: binding.account.userRecordName), baseline: baseline))
        }

        func newCopy() throws -> PracticeStore {
            let store = try PracticeStore(inMemoryWith: .gmt, now: { Date(timeIntervalSince1970: 1_796_320_000) })
            try store.importInitialSyncDownload(.init(binding: binding, baseline: baseline, laterOperations: []))
            return store
        }
    }
}
