import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
import Testing

@Suite struct PracticePersonalPackageSyncTests {
    @Test func connectedEnrollmentRollsBackWithThePurchaseAndRetriesOnce() throws {
        let fixture = try Fixture()
        let id = UUID()
        let quote = try fixture.quote(for: fixture.client.id)
        try fixture.source.db.write { db in
            try db.execute(sql: """
                CREATE TRIGGER interrupt_package_enrollment BEFORE INSERT ON practice_sync_ledger_outbox
                BEGIN SELECT RAISE(ABORT, 'test interruption'); END
                """)
        }
        #expect(throws: DatabaseError.self) {
            try fixture.source.recordConnectedPersonalPackagePurchase(quote, for: fixture.client.id, binding: fixture.binding, id: id)
        }
        #expect(try fixture.source.soloPackages(clientID: fixture.client.id).history.isEmpty)
        #expect(try fixture.source.previewPendingLedgerSyncOperations(for: fixture.binding).allSatisfy { $0.operation.id != id })
        #expect(try fixture.variants(id, in: fixture.source).isEmpty)
        try fixture.source.db.write { db in
            try db.execute(sql: "DROP TRIGGER interrupt_package_enrollment")
            try db.execute(sql: """
                CREATE TRIGGER skip_package_enrollment BEFORE INSERT ON practice_sync_ledger_outbox
                BEGIN SELECT RAISE(IGNORE); END
                """)
        }
        #expect(throws: PracticeSyncError.operationIdentityCollision) {
            try fixture.source.recordConnectedPersonalPackagePurchase(quote, for: fixture.client.id, binding: fixture.binding, id: id)
        }
        #expect(try fixture.source.soloPackages(clientID: fixture.client.id).history.isEmpty)
        #expect(try fixture.variants(id, in: fixture.source).isEmpty)
        try fixture.source.db.write { try $0.execute(sql: "DROP TRIGGER skip_package_enrollment") }

        for _ in 0..<2 {
            #expect(try fixture.source.recordConnectedPersonalPackagePurchase(quote, for: fixture.client.id,
                                                                             binding: fixture.binding, id: id) == .recorded)
        }
        let receipt = try fixture.pending(id)
        let stored = try #require(try fixture.source.db.read { try PracticeLedgerSyncWire.stored(id, in: $0) })
        #expect(receipt.operation.recordType == PracticeLedgerSyncWire.personalPurchaseRecordType)
        #expect(receipt.address == fixture.binding.address(for: id))
        #expect(stored.payload == Data(receipt.operation.payloadJSON.utf8))
        #expect(try fixture.variants(id, in: fixture.source) == [receipt])
        #expect(try fixture.source.soloPackages(clientID: fixture.client.id).balances == [quote.package: 4])

        try fixture.peer.applyReceivedPracticeSyncOperations([receipt, receipt], for: fixture.binding,
                                                             includesFirstSoloPrepaidAttendance: true)
        let peerAccount = try fixture.peer.soloPackages(clientID: fixture.client.id)
        #expect(peerAccount.history.map(\.purchase) == [quote])
        #expect(peerAccount.balances == [quote.package: 4])
        try fixture.source.acknowledgeVerifiedPracticeSyncOperations([receipt], for: fixture.binding,
            includesSessionNotes: false, includesFirstSoloPrepaidAttendance: true)
        #expect(try fixture.source.recordConnectedPersonalPackagePurchase(quote, for: fixture.client.id,
                                                                         binding: fixture.binding, id: id) == .recorded)
        #expect(try fixture.source.pendingLedgerSyncOperations(for: fixture.binding).isEmpty)
    }

    @Test func connectedPurchaseRechecksQuoteBuyerAndExactBindingBeforeWriting() throws {
        let fixture = try Fixture()
        let id = UUID()
        let clientID = fixture.client.id
        let offer = try fixture.peer.packagePurchaseOffer(for: .personal(clientID))
        let stale = try #require(offer.quote(fixture.package, sessions: 4, date: fixture.date, planID: fixture.plan.id))
        let current = try fixture.source.packagePurchaseOffer(for: .personal(clientID))
        #expect(try fixture.source.recordConnectedPersonalPackagePurchase(stale, for: clientID,
            binding: fixture.binding, id: id) == .review(current))
        let quote = try fixture.quote(for: clientID)
        let otherAccount = PracticeSyncAccount(containerIdentifier: fixture.binding.account.containerIdentifier,
                                               environment: .development, userRecordName: "OtherFakeOwner")
        let otherBinding = PracticeSyncBinding(account: otherAccount, practiceID: fixture.binding.practiceID,
                                               generation: fixture.binding.generation)
        #expect(throws: PracticeSyncError.wrongAccount) {
            try fixture.source.recordConnectedPersonalPackagePurchase(quote, for: clientID, binding: otherBinding, id: id)
        }
        let capture = try fixture.source.captureInitialSyncSource()
        let newer = PracticeSyncBinding(account: fixture.binding.account, practiceID: fixture.binding.practiceID,
            generation: .init(number: 2, zone: .init(ownerName: fixture.binding.account.userRecordName), baseline: capture.baseline))
        #expect(throws: PracticeSyncError.headChanged) {
            try fixture.source.recordConnectedPersonalPackagePurchase(quote, for: clientID, binding: newer, id: id)
        }
        let doubles = try fixture.quote(for: clientID, package: .init(duration: 90, people: 2))
        #expect(throws: AttendanceError.invalidEntry) {
            try fixture.source.recordConnectedPersonalPackagePurchase(doubles, for: clientID, binding: fixture.binding, id: id)
        }

        let incoming = try fixture.envelope(clientID: clientID, fact: .groupPurchase(quote), recordType: "unknown-test-stream")
        try fixture.source.db.write { db in
            try PracticeBookingSyncEngineState.recordRejectedReplay([incoming], stream: incoming.operation.recordType,
                                                                    for: fixture.binding, in: db)
        }
        #expect(throws: PracticeSyncError.headChanged) {
            try fixture.source.recordConnectedPersonalPackagePurchase(quote, for: clientID, binding: fixture.binding, id: id)
        }
        try fixture.source.db.write { db in
            try PracticeBookingSyncEngineState.recordProcessedReplay([incoming], for: fixture.binding, in: db)
            try db.execute(sql: "UPDATE practice_sync_engine SET restore_pending = 1")
        }
        #expect(throws: PracticeSyncError.headChanged) {
            try fixture.source.recordConnectedPersonalPackagePurchase(quote, for: clientID, binding: fixture.binding, id: id)
        }
        try fixture.source.db.write { db in
            try db.execute(sql: "UPDATE practice_sync_engine SET restore_pending = 0")
        }

        let buyer = try fixture.source.clientProfile(id: clientID)
        var details = buyer.details
        details.nickname = "Updated Example"
        let pendingProfile = try fixture.source.updateClientProfile(clientID: clientID, expectedRevisionID: buyer.revisionID,
                                                                    name: buyer.client.name, details: details)
        #expect(throws: ScheduleError.clientProfileChanged) {
            try fixture.source.recordConnectedPersonalPackagePurchase(quote, for: clientID, binding: fixture.binding, id: id)
        }
        try fixture.source.acknowledgeProfileSyncOperations([fixture.binding.address(for: pendingProfile.revisionID)],
                                                            for: fixture.binding)
        details.inactiveFrom = fixture.date
        _ = try fixture.source.updateClientProfile(clientID: clientID, expectedRevisionID: pendingProfile.revisionID,
                                                    name: buyer.client.name, details: details)
        #expect(throws: ScheduleError.clientUnavailable) {
            try fixture.source.recordConnectedPersonalPackagePurchase(quote, for: clientID, binding: fixture.binding, id: id)
        }
        #expect(try fixture.source.soloPackages(clientID: clientID).history.isEmpty)
        #expect(try fixture.variants(id, in: fixture.source).isEmpty)
    }

    @Test func aPurchaseBeforeItsBuyerSurvivesReopenAndPreservesOriginalTerms() throws {
        let fixture = try Fixture()
        let buyer = try fixture.source.addClient(name: "Morgan Example")
        let quote = try fixture.quote(for: buyer.id, package: .init(duration: 90, people: 2))
        let id = UUID()
        #expect(try fixture.source.recordPackagePurchase(quote, for: .personal(buyer.id), id: id) == .recorded)
        #expect(try fixture.source.pendingLedgerSyncOperations(for: fixture.binding).isEmpty)
        let profile = try #require(try fixture.source.pendingProfileSyncOperations(for: fixture.binding).first)
        try fixture.source.acknowledgeProfileSyncOperations([profile.address], for: fixture.binding)
        #expect(try fixture.source.pendingProfileSyncOperations(for: fixture.binding).isEmpty)
        let receipt = try fixture.pending(id)

        let extended = fixture.withPayload(String(receipt.operation.payloadJSON.dropLast()) +
            ",\"future\":123456789012345678901234567890.12345}", on: receipt)
        try fixture.peer.applyReceivedLegacyLedgerSyncOperations([extended, extended], for: fixture.binding)
        #expect(try fixture.peer.ledgerHistory().map(\.id) == [fixture.priorPricing])
        #expect(try fixture.variants(id, in: fixture.peer) == [extended])

        let reopened = try fixture.openPeer()
        #expect(try reopened.ledgerHistory().map(\.id) == [fixture.priorPricing])
        try reopened.applyReceivedProfileSyncOperations([profile], for: fixture.binding)
        try reopened.applyReceivedLegacyLedgerSyncOperations([], for: fixture.binding)
        try reopened.applyReceivedLegacyLedgerSyncOperations([extended, extended], for: fixture.binding)
        let account = try reopened.soloPackages(clientID: buyer.id)
        #expect(account.history.map(\.purchase) == [quote])
        #expect(account.balances == [quote.package: 4])
        let paid = try #require(account.history.first?.purchase)
        #expect(paid.groupID == buyer.id && paid.sharedGroupID == nil)
        #expect(paid.planID == fixture.plan.id && paid.planName == fixture.plan.name)
        #expect(paid.currency.code == "BHD" && paid.currency.fractionDigits == 3)
        #expect(paid.sessionPrice == 8_233 && paid.discount == 1_277)
        #expect(paid.taxBasisPoints == 1_250 && !paid.taxIncludedInPrice)
        #expect(paid.beforeTax == 31_655 && paid.includedTax == 3_957 && paid.charge == 35_612)
        let saved = try #require(try reopened.db.read { try PracticeLedgerSyncWire.stored(id, in: $0) })
        #expect(saved.entry.clientID == buyer.id)
        #expect(saved.payload == Data(extended.operation.payloadJSON.utf8))
        #expect(try reopened.previewPendingLedgerSyncOperations(for: fixture.binding).isEmpty)
        #expect(try fixture.variants(id, in: reopened) == [extended])

        #expect(throws: PracticeSyncError.operationIdentityCollision) {
            try fixture.source.acknowledgeLedgerSyncReceipts([extended], for: fixture.binding)
        }
        #expect(try fixture.pending(id) == receipt)
    }

    @Test func exactEchoClearsOnlyItsIntentAndDivergentVariantsHoldCredit() throws {
        let fixture = try Fixture()
        let first = try fixture.purchase()
        let second = try fixture.purchase()
        let original = try fixture.pending(first)
        let competed = try fixture.pending(second)
        let divergent = fixture.withPayload(competed.operation.payloadJSON + "\n", on: competed)
        try fixture.peer.applyReceivedLegacyLedgerSyncOperations([original, original, competed, divergent], for: fixture.binding)
        try fixture.source.applyReceivedLegacyLedgerSyncOperations([divergent], for: fixture.binding)
        #expect(try Set(fixture.peer.ledgerHistory().map(\.id)) == [fixture.priorPricing, first])
        #expect(try fixture.peer.soloPackages(clientID: fixture.client.id).balances == [fixture.package: 4])
        #expect(try fixture.variants(second, in: fixture.peer).count == 2)
        let echo = try #require(try fixture.variants(first, in: fixture.peer).first)
        try fixture.source.acknowledgeLedgerSyncReceipts([echo, echo, competed], for: fixture.binding)
        try fixture.source.acknowledgeLedgerSyncReceipts([echo], for: fixture.binding)
        #expect(try fixture.source.pendingLedgerSyncOperations(for: fixture.binding).isEmpty)
        #expect(try fixture.source.previewPendingLedgerSyncOperations(for: fixture.binding).contains { $0.operation.id == second })
        #expect(try fixture.source.soloPackages(clientID: fixture.client.id).balances == [fixture.package: 8])
    }

    @Test func aReorderedSoloAttendanceSpendsTheModernReceiptOnce() throws {
        let fixture = try Fixture()
        let purchase = try fixture.pending(fixture.purchase())
        let time = try AppointmentTime(civilDate: fixture.date, minuteOfDay: 540, zone: .gmt, duration: 90)
        let visit = try fixture.source.book(clientID: fixture.client.id, at: time)
        let attendanceID = UUID()
        try fixture.source.recordAttendance(.init(.attended), appointmentID: visit.id, id: attendanceID)
        let decision = try fixture.source.attendanceReview(appointmentID: visit.id).decision
        #expect(decision?.packagePayment?.purchaseID == purchase.operation.id)
        let attendance = try #require(try fixture.source.previewPendingLedgerSyncOperations(for: fixture.binding)
            .first { $0.operation.id == attendanceID })

        try fixture.peer.applyReceivedLegacyLedgerSyncOperations([attendance, attendance], for: fixture.binding)
        try fixture.peer.applyReceivedPracticeSyncOperations(fixture.source.pendingBookingSyncOperations(for: fixture.binding),
                                                            for: fixture.binding)
        try fixture.peer.applyReceivedLegacyLedgerSyncOperations([], for: fixture.binding)
        #expect(try fixture.peer.attendanceReview(appointmentID: visit.id).decision == nil)
        try fixture.peer.applyReceivedLegacyLedgerSyncOperations([purchase, attendance, purchase], for: fixture.binding)
        #expect(try fixture.peer.attendanceReview(appointmentID: visit.id).decision == decision)
        #expect(try fixture.peer.soloPackages(clientID: fixture.client.id).balances == [fixture.package: 3])
        #expect(try fixture.variants(attendanceID, in: fixture.peer) == [attendance])
    }

    @Test func invalidMarkerAndScopeRollBackAnOtherwiseReadyReceipt() throws {
        let fixture = try Fixture()
        let good = try fixture.pending(fixture.purchase())
        let wrongBuyer = try fixture.source.addClient(name: "Other Example")
        let quote = try fixture.quote(for: fixture.client.id)
        let marker = PracticeLedgerSyncWire.personalPurchaseRecordType
        let invalid = [
            try fixture.envelope(clientID: wrongBuyer.id, fact: .groupPurchase(quote), recordType: marker),
            try fixture.envelope(clientID: nil, fact: .groupPurchase(quote), recordType: marker),
            try fixture.envelope(clientID: fixture.client.id, fact: .purchase(.init(date: fixture.date, sessions: 4, amount: 30_000)),
                                 recordType: marker),
            fixture.withPayload(good.operation.payloadJSON.replacingOccurrences(of: "\"charge\":\(quote.charge)", with: "\"charge\":1"), on: good)
        ]
        for bad in invalid {
            #expect(throws: PracticeSyncImportError.unsupportedPayload) {
                try fixture.peer.applyReceivedLegacyLedgerSyncOperations([good, bad], for: fixture.binding)
            }
            #expect(try fixture.variants(good.operation.id, in: fixture.peer).isEmpty)
        }

        let scoped = PracticeSyncStoredOperation(operation: good.operation, address: good.address, isBaseline: true)
        #expect(throws: PracticeSyncError.headChanged) {
            try fixture.peer.applyReceivedLegacyLedgerSyncOperations([good, scoped], for: fixture.binding)
        }
        let otherStream = fixture.withPayload(good.operation.payloadJSON, on: good, recordType: PracticeProfileSyncWire.recordType)
        #expect(throws: PracticeSyncImportError.unsupportedStream(PracticeProfileSyncWire.recordType)) {
            try fixture.peer.applyReceivedLegacyLedgerSyncOperations([good, otherStream], for: fixture.binding)
        }
        #expect(try fixture.peer.ledgerHistory().map(\.id) == [fixture.priorPricing])
        #expect(try fixture.variants(good.operation.id, in: fixture.peer).isEmpty)
    }

    @Test func aCompoundPaymentRequiresItsApplicationEvenWithAPersonalReceiptShape() throws {
        let fixture = try Fixture()
        let owner = try fixture.source.addClient(name: "Avery Example")
        let member = try fixture.source.addClient(name: "Robin Example")
        let group = try fixture.source.createClientGroup(memberIDs: [owner.id, member.id],
                                                         defaults: .init(planID: fixture.plan.id, duration: 90))
        let time = try AppointmentTime(civilDate: fixture.date, minuteOfDay: 540, zone: .gmt, duration: 90)
        let visit = try fixture.source.book(groupID: group.id, expectedRevisionID: group.revisionID, at: time)
        let attendance = try fixture.source.groupAttendanceSession(for: visit)
        let proposed = try fixture.source.previewGroupAttendance([owner.id, member.id], guestCount: 1, in: attendance)
        _ = try fixture.source.saveGroupAttendance(proposed, in: attendance)
        let payment = try #require(try fixture.source.reviewVisitPayment(for: visit).first?.dropInPayment)
        let quote = try #require(payment.offer.quote(payment.required, sessions: 4, date: fixture.date))
        let request = UUID()
        try fixture.source.saveDropInPayment(.purchase(quote), from: payment, id: request)

        let purchaseID = ScheduleIdentity.version5(namespace: request, name: "visit-payment-purchase")
        let compound = try #require(try fixture.source.ledgerHistory().first { $0.id == purchaseID })
        #expect(compound.clientID == owner.id && quote.groupID == owner.id && quote.sharedGroupID == nil)
        #expect(PracticeLedgerSyncWire.isPersonalPurchase(compound))
        #expect(try fixture.source.soloPackages(clientID: owner.id).balances == [quote.package: 3])
        let profile = try #require(try fixture.source.pendingProfileSyncOperations(for: fixture.binding).first {
            try PracticeProfileSyncWire.projectedRevision($0, zone: .gmt).wire.clientID == owner.id
        })
        try fixture.source.acknowledgeProfileSyncOperations([profile.address], for: fixture.binding)
        #expect(try fixture.source.pendingLedgerSyncOperations(for: fixture.binding).isEmpty)
        let receipt = try #require(try fixture.variants(purchaseID, in: fixture.source).first)
        #expect(receipt.operation.recordType == PracticeLedgerSyncWire.ordinaryRecordType)
        #expect(compound.paymentApplicationID == request)
        let mislabeled = fixture.withPayload(receipt.operation.payloadJSON, on: receipt,
                                              recordType: PracticeLedgerSyncWire.personalPurchaseRecordType)
        #expect(throws: PracticeSyncImportError.unsupportedPayload) { try PracticeLedgerSyncWire.decode(mislabeled) }
        try fixture.peer.applyReceivedProfileSyncOperations([profile], for: fixture.binding)
        try fixture.peer.applyReceivedLegacyLedgerSyncOperations([receipt], for: fixture.binding)
        #expect(try fixture.variants(purchaseID, in: fixture.peer) == [receipt])
        #expect(try fixture.peer.soloPackages(clientID: owner.id).balances.isEmpty)
    }

    @Test func receiptCorrectionsAndCreditMovesWaitForTheirPrerequisites() throws {
        let fixture = try Fixture()
        let priorPending = try fixture.source.previewPendingLedgerSyncOperations(for: fixture.binding)
        let first = try fixture.purchase()
        let second = try fixture.purchase()
        let standalone = try fixture.source.pendingLedgerSyncOperations(for: fixture.binding)
        #expect(Set(standalone.map(\.operation.id)) == [first, second])
        let recipient = try fixture.source.addClient(name: "Taylor Example")
        let correction = UUID()
        let transfer = UUID()
        let original = try fixture.source.packagePurchaseVersion(id: first)
        _ = try fixture.source.revisePackagePurchase(id: first, to: nil, ifCurrent: original, operationID: correction)
        try fixture.source.movePackageCredit(from: .personal(fixture.client.id), to: recipient.id, package: fixture.package,
                                             sessions: 1, expectedBalance: 4, id: transfer)
        #expect(Set(try fixture.source.pendingLedgerSyncOperations(for: fixture.binding).map(\.operation.id)) == [first, second, correction])
        try fixture.source.acknowledgeLedgerSyncReceipts(standalone, for: fixture.binding)
        let profiles = try fixture.source.pendingProfileSyncOperations(for: fixture.binding)
        try fixture.peer.applyReceivedProfileSyncOperations(profiles, for: fixture.binding)
        try fixture.source.acknowledgeProfileSyncOperations(profiles.map(\.address), for: fixture.binding)
        let held = try fixture.source.pendingLedgerSyncOperations(for: fixture.binding)
        #expect(Set(held.map(\.operation.id)) == [correction, transfer])
        try fixture.peer.applyReceivedLegacyLedgerSyncOperations(held, for: fixture.binding)
        #expect(try fixture.peer.soloPackages(clientID: fixture.client.id).balances.isEmpty)
        #expect(try fixture.peer.soloPackages(clientID: recipient.id).balances.isEmpty)
        for raw in held {
            #expect(try fixture.variants(raw.operation.id, in: fixture.peer) == [raw])
        }
        try fixture.peer.applyReceivedLegacyLedgerSyncOperations(standalone, for: fixture.binding)
        #expect(try fixture.peer.soloPackages(clientID: fixture.client.id).balances == [fixture.package: 3])
        #expect(try fixture.peer.soloPackages(clientID: recipient.id).balances == [fixture.package: 1])
        try fixture.source.acknowledgeLedgerSyncReceipts(held, for: fixture.binding)
        #expect(try fixture.source.previewPendingLedgerSyncOperations(for: fixture.binding) == priorPending)
    }

    @Test func groupAllocationWaitsForTheBookingBeforeDelivery() throws {
        let fixture = try Fixture()
        let priorPendingIDs = Set(try fixture.source.previewPendingLedgerSyncOperations(for: fixture.binding).map(\.operation.id))
        let owner = try fixture.source.addClient(name: "Avery Example")
        let member = try fixture.source.addClient(name: "Robin Example")
        let group = try fixture.source.createClientGroup(memberIDs: [owner.id, member.id],
                                                         defaults: .init(planID: fixture.plan.id, duration: 90))
        let profile = try #require(try fixture.source.pendingProfileSyncOperations(for: fixture.binding).first {
            try PracticeProfileSyncWire.projectedRevision($0, zone: .gmt).wire.clientID == owner.id
        })
        try fixture.source.acknowledgeProfileSyncOperations([profile.address], for: fixture.binding)
        let quote = try fixture.quote(for: owner.id, package: .init(duration: 90, people: 3))
        let purchaseID = UUID()
        #expect(try fixture.source.recordPackagePurchase(quote, for: .personal(owner.id), id: purchaseID) == .recorded)
        let receipt = try fixture.pending(purchaseID)

        let time = try AppointmentTime(civilDate: fixture.date, minuteOfDay: 540, zone: .gmt, duration: 90)
        let visit = try fixture.source.book(groupID: group.id, expectedRevisionID: group.revisionID, at: time)
        let attendance = try fixture.source.groupAttendanceSession(for: visit)
        let proposed = try fixture.source.previewGroupAttendance([owner.id, member.id], guestCount: 1, in: attendance)
        let attendanceID = UUID()
        _ = try fixture.source.saveGroupAttendance(proposed, in: attendance, id: attendanceID)
        #expect(try fixture.source.groupAttendanceReviews()[visit.id]?.decision?.purchaseID == purchaseID)
        #expect(try fixture.source.soloPackages(clientID: owner.id).balances == [quote.package: 3])
        #expect(try fixture.source.pendingLedgerSyncOperations(for: fixture.binding) == [receipt])
        try fixture.source.acknowledgeLedgerSyncReceipts([receipt], for: fixture.binding)
        #expect(Set(try fixture.source.previewPendingLedgerSyncOperations(for: fixture.binding).map(\.operation.id)) ==
                priorPendingIDs.union([attendanceID]))
    }

    @Test func groupAndGroupBuyerReceiptsCannotUseTheStandaloneMarker() throws {
        let fixture = try Fixture()
        let owner = try fixture.source.addClient(name: "Avery Example")
        let member = try fixture.source.addClient(name: "Robin Example")
        let group = try fixture.source.createClientGroup(memberIDs: [owner.id, member.id],
                                                         defaults: .init(planID: fixture.plan.id, duration: 90))
        let profiles = try fixture.source.pendingProfileSyncOperations(for: fixture.binding)
        try fixture.source.acknowledgeProfileSyncOperations(profiles.map(\.address), for: fixture.binding)
        try fixture.peer.applyReceivedProfileSyncOperations(profiles, for: fixture.binding)
        for account in [PackagePurchaseAccount.group(group.id), .groupBuyer(groupID: group.id, clientID: owner.id)] {
            let offer = try fixture.source.packagePurchaseOffer(for: account)
            let quote = try #require(offer.quote(.init(duration: 90, people: 2), sessions: 4, date: fixture.date))
            let id = UUID()
            #expect(try fixture.source.recordPackagePurchase(quote, for: account, id: id) == .recorded)
            let ordinary = try fixture.pending(id)
            #expect(ordinary.operation.recordType == PracticeLedgerSyncWire.ordinaryRecordType)
            let mislabeled = fixture.withPayload(ordinary.operation.payloadJSON, on: ordinary, recordType: PracticeLedgerSyncWire.personalPurchaseRecordType)
            #expect(throws: PracticeSyncImportError.unsupportedPayload) {
                try fixture.peer.applyReceivedLegacyLedgerSyncOperations([mislabeled], for: fixture.binding)
            }
            try fixture.peer.applyReceivedLegacyLedgerSyncOperations([ordinary], for: fixture.binding)
            #expect(try fixture.variants(id, in: fixture.peer) == [ordinary])
        }
        #expect(try fixture.source.pendingLedgerSyncOperations(for: fixture.binding).count == 2)
        #expect(try fixture.peer.ledgerHistory().map(\.id) == [fixture.priorPricing])
    }

    private final class Fixture {
        let date = "2026-11-25"
        let package = GroupPackage(duration: 90, people: 1)
        let plan = SessionPricing.Plan(name: "Original Example", prices: (1...3).map {
            .init(duration: 90, people: $0, cents: 9_000)
        })
        let client: Client
        let priorPricing: UUID
        let binding: PracticeSyncBinding
        let source: PracticeStore
        let peer: PracticeStore
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)

        init() throws {
            let seed = try PracticeStore(inMemoryWith: .gmt, now: Self.now)
            client = try seed.addClient(name: "Jamie Example")
            let oldPlan = SessionPricing.Plan(id: plan.id, name: "Earlier Example", prices: [.init(duration: 90, people: 1, cents: 2_000)])
            priorPricing = try seed.saveSessionPricing(.init(durations: [90], plans: [oldPlan]), expectedRevisionID: nil)
            let capture = try seed.captureInitialSyncSource()
            let account = PracticeSyncAccount(containerIdentifier: "iCloud.dev.slotit.Test", environment: .development,
                                              userRecordName: "FakePackageOwner")
            binding = .init(account: account, practiceID: capture.practiceID,
                            generation: .init(number: 1, zone: .init(ownerName: account.userRecordName), baseline: capture.baseline))
            source = try PracticeStore(inMemoryWith: .gmt, now: Self.now)
            peer = try PracticeStore(url: directory.appending(path: "Practice.sqlite"), initialTimeZone: .gmt, now: Self.now)
            for store in [source, peer] {
                try store.importInitialSyncDownload(.init(binding: binding, baseline: capture.baseline, laterOperations: []))
            }
            try source.saveSessionPricing(.init(durations: [90], maximumPeople: 3, plans: [plan],
                taxBasisPoints: 1_250, taxIncludedInPrice: false, currency: #require(BillingCurrency(code: "BHD"))),
                expectedRevisionID: priorPricing)
        }

        deinit { try? FileManager.default.removeItem(at: directory) }

        private static func now() -> Date { Date(timeIntervalSince1970: 1_796_300_000) }

        func openPeer() throws -> PracticeStore {
            try PracticeStore(url: directory.appending(path: "Practice.sqlite"), initialTimeZone: .gmt, now: Self.now)
        }

        func quote(for buyer: UUID, package: GroupPackage? = nil) throws -> GroupPackagePurchase {
            let offer = try source.packagePurchaseOffer(for: .personal(buyer))
            return try #require(offer.quote(package ?? self.package, sessions: 4, date: date, planID: plan.id,
                overrides: .init(sessionPrice: 8_233, discount: .amount(minorUnits: 1_277))))
        }

        func purchase() throws -> UUID {
            let id = UUID()
            #expect(try source.recordPackagePurchase(quote(for: client.id), for: .personal(client.id), id: id) == .recorded)
            return id
        }

        func pending(_ id: UUID) throws -> PracticeSyncStoredOperation {
            try #require(try source.pendingLedgerSyncOperations(for: binding).first { $0.operation.id == id })
        }

        func variants(_ id: UUID, in store: PracticeStore) throws -> [PracticeSyncStoredOperation] {
            try store.db.read { try PracticeBookingSync.variants(for: id, in: $0) }
        }

        func envelope(clientID: UUID?, fact: LedgerEntry.Fact, recordType: String) throws -> PracticeSyncStoredOperation {
            let entry = LedgerEntry(clientID: clientID, recordedAt: Self.now(), fact: fact)
            return PracticeLedgerSyncWire.envelope(.init(entry: entry, payload: try JSONEncoder().encode(entry), recordType: recordType),
                                                   for: binding)
        }

        func withPayload(_ payload: String, on receipt: PracticeSyncStoredOperation, recordType: String? = nil) -> PracticeSyncStoredOperation {
            let operation = PracticeSyncOperation(id: receipt.operation.id, recordType: recordType ?? receipt.operation.recordType, payloadJSON: payload)
            return .init(operation: operation, address: receipt.address, isBaseline: false)
        }
    }
}
