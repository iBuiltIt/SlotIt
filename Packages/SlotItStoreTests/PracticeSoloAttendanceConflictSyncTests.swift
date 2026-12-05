import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
import Testing

@Suite struct PracticeSoloAttendanceConflictSyncTests {
    @Test(arguments: [false, true])
    func oneExactNoShowAndAnUnawareMoveConvergeAcrossReopen(acknowledgeBeforeMove: Bool) throws {
        let fixture = try Fixture()
        let visit = fixture.visit.id, binding = fixture.binding
        let mac = try fixture.reopenMac(), phone = try fixture.reopenPhone()
        let balance = try mac.sessionBalance(for: fixture.client.id)
        try mac.recordAttendance(.init(.noShow), appointmentID: visit,
                                 expectedBookingHeads: [fixture.booking.operation.id], soloAttendanceTrialBinding: binding)
        let noShow = try #require(try mac.pendingTypedSoloAttendanceSyncOperations(for: binding).first)
        let raw = try PracticeSoloAttendanceSyncWire.decode(noShow).ledger.payload
        let moved = try phone.move(appointmentID: visit, to: .init(civilDate: "2026-12-03", minuteOfDay: 720,
                                                                   zone: .gmt, duration: 60))
        let move = try #require(try phone.pendingBookingSyncOperations(for: binding).first)
        #expect(try PracticeBookingSyncWire.booking(move).observedOutcomeHeads == [])

        if acknowledgeBeforeMove {
            try mac.acknowledgeExactTypedSoloAttendanceSyncOperations([noShow], for: binding)
        }
        try mac.applyReceivedBookingSyncOperations([move], for: binding)
        let coldMac = try fixture.reopenMac()
        #expect(try coldMac.pendingTypedSoloAttendanceSyncOperations(for: binding).isEmpty)
        if !acknowledgeBeforeMove {
            try coldMac.acknowledgeExactTypedSoloAttendanceSyncOperations([noShow], for: binding)
            #expect(try coldMac.previewPendingLedgerSyncOperations(for: binding).map(\.operation.id) == [noShow.operation.id])
            #expect(try coldMac.db.read {
                try PracticeSoloAttendanceTypedOutbox.pending(for: binding,
                    allowsNoShowOnConcurrentStandaloneMove: true, in: coldMac, db: $0)
            } == [noShow])

            let variant = PracticeSyncStoredOperation(operation: .init(id: noShow.operation.id,
                recordType: noShow.operation.recordType, payloadJSON: noShow.operation.payloadJSON + "\n"),
                address: noShow.address, isBaseline: false)
            #expect(throws: PracticeSyncError.operationIdentityCollision) {
                try coldMac.db.write {
                    try PracticeSoloAttendanceTypedOutbox.acknowledge([noShow, variant], for: binding,
                        allowsNoShowOnConcurrentStandaloneMove: true, in: coldMac, db: $0)
                }
            }
            #expect(try coldMac.previewPendingLedgerSyncOperations(for: binding).map(\.operation.id) == [noShow.operation.id])
            _ = try coldMac.db.write {
                try PracticeSoloAttendanceTypedOutbox.acknowledge([noShow, noShow], for: binding,
                    allowsNoShowOnConcurrentStandaloneMove: true, in: coldMac, db: $0)
            }
        }
        #expect(try coldMac.previewPendingLedgerSyncOperations(for: binding).isEmpty)

        try phone.applyReceivedUnchangedSoloAttendanceConflictOperations([noShow, noShow], for: binding)
        #expect(try phone.attendanceMoveReview(appointmentID: visit) == nil)
        #expect(throws: PracticeBackupError.attendanceChangesHeld) { try phone.prepareBackupExport() }
        let coldPhone = try fixture.reopenPhone()
        try coldPhone.applyReceivedBookingSyncOperations([move], for: binding)
        try coldPhone.db.write { db throws -> Void in
            let applied = try PracticeSoloAttendanceConflictSync.applyReady(for: binding, in: coldPhone, db: db,
                allowsNoShowOnConcurrentStandaloneMove: true)
            let replayed = try PracticeSoloAttendanceConflictSync.applyReady(for: binding, in: coldPhone, db: db,
                allowsNoShowOnConcurrentStandaloneMove: true)
            #expect(applied == 1)
            #expect(replayed == 0)
        }

        let review = try #require(try coldMac.attendanceMoveReview(appointmentID: visit))
        #expect(review.bookingTime == moved.time && review.recordedAttendance.scheduled == fixture.visit.time)
        #expect(review.recordedAttendance.kind == .noShow)
        for store in [coldMac, coldPhone] {
            #expect(try store.attendanceMoveReview(appointmentID: visit) == review)
            #expect(try store.appointments() == [moved])
            #expect(try store.sessionBalance(for: fixture.client.id) == balance)
            try fixture.expectOriginalEvidence([noShow], on: store)
        }

        let backup = fixture.directory.appending(path: "Fake moved visit.slotitbackup")
        _ = try coldPhone.exportBackup(to: backup)
        let restored = try PracticeStore(inMemoryWith: .gmt, now: Fixture.clock)
        try restored.restoreBackup(restored.previewRestore(from: backup))
        #expect(try restored.attendanceMoveReview(appointmentID: visit) == review)
        #expect(try restored.sessionBalance(for: fixture.client.id) == balance)
        #expect(try restored.db.read { try PracticeLedgerSyncWire.stored(noShow.operation.id, in: $0)?.payload } == raw)
        #expect(try restored.db.read { try PracticeBookingSync.variants(for: noShow.operation.id, in: $0).isEmpty })
        let baseline = try coldPhone.captureInitialSyncSource()
        let fresh = try PracticeStore(inMemoryWith: .gmt, now: Fixture.clock)
        let freshBinding = PracticeSyncBinding(account: binding.account, practiceID: binding.practiceID,
            generation: .init(number: 2, zone: .init(ownerName: binding.account.userRecordName), baseline: baseline.baseline))
        try fresh.importInitialSyncDownload(.init(binding: freshBinding, baseline: baseline.baseline, laterOperations: []))
        #expect(try fresh.attendanceMoveReview(appointmentID: visit) == review)
        #expect(try fresh.sessionBalance(for: fixture.client.id) == balance)
    }

    enum MoveComparisonRival: CaseIterable { case uninstalledPaidRoot, uninstalledClear }

    @Test(arguments: MoveComparisonRival.allCases)
    func stagedAttendanceRivalsHoldTheMovedNoShowInBothDirections(rival: MoveComparisonRival) throws {
        let fixture = try Fixture()
        let visit = fixture.visit, binding = fixture.binding
        let mac = try fixture.reopenMac(), phone = try fixture.reopenPhone()
        try mac.recordAttendance(.init(.noShow), appointmentID: visit.id, soloAttendanceTrialBinding: binding)
        let original = try #require(try mac.pendingTypedSoloAttendanceSyncOperations(for: binding).first)
        _ = try phone.move(appointmentID: visit.id, to: .init(civilDate: "2026-12-03", minuteOfDay: 720,
                                                              zone: .gmt, duration: 60))
        let move = try #require(try phone.pendingBookingSyncOperations(for: binding).first)
        try mac.applyReceivedBookingSyncOperations([move], for: binding)

        let rivalID = UUID()
        let type: String
        let payload: Data
        switch rival {
        case .uninstalledPaidRoot:
            let purchase = UUID()
            let decision = AttendanceDecision(input: .init(.attended), scheduled: visit.time, regularValue: 1_000,
                guestValue: 0, guestUsage: .none, policyRevision: nil, packagePayment: .prepaid(purchase), requiredPeople: 1)
            let raw = LedgerEntry(id: rivalID, clientID: fixture.client.id, recordedAt: Fixture.clock(),
                fact: .outcome(.init(appointmentID: visit.id, decision: decision, observedBookingHeads: [fixture.booking.operation.id])))
            type = PracticeSoloPrepaidAttendanceSyncWire.recordType
            payload = try JSONEncoder().encode(PracticeSoloPrepaidAttendanceSyncWire.Payload(
                bookingCreateID: fixture.booking.operation.id,
                bookingCreateDigest: PracticeSoloAttendanceSyncWire.bookingCreateDigest(fixture.booking),
                purchaseID: purchase, purchaseDigest: String(repeating: "0", count: 64),
                ledgerPayload: String(decoding: try JSONEncoder().encode(raw), as: UTF8.self)))
        case .uninstalledClear:
            let raw = LedgerEntry(id: rivalID, clientID: fixture.client.id, recordedAt: Fixture.clock(),
                fact: .outcome(.init(appointmentID: visit.id, decision: nil, predecessors: [original.operation.id],
                                     note: "Fake Clear")))
            type = PracticeSoloAttendanceClearSyncWire.recordType
            payload = try JSONEncoder().encode(PracticeSoloAttendanceClearSyncWire.Payload(firstOutcomeID: original.operation.id,
                firstOutcomeDigest: PracticeSoloAttendanceClearSyncWire.firstOutcomeDigest(original.operation),
                ledgerPayload: String(decoding: try JSONEncoder().encode(raw), as: UTF8.self)))
        }
        let receipt = PracticeSyncStoredOperation(operation: .init(id: rivalID, recordType: type,
            payloadJSON: String(decoding: payload, as: UTF8.self)), address: binding.address(for: rivalID), isBaseline: false)
        for store in [mac, phone] {
            try store.db.write { db in
                switch rival {
                case .uninstalledPaidRoot: try PracticeSoloPrepaidAttendanceSyncInbox.remember([receipt], for: binding, in: db)
                case .uninstalledClear: try PracticeSoloAttendanceClearSyncInbox.remember([receipt], for: binding, in: db)
                }
            }
        }
        try phone.db.write { db in
            try PracticeSoloAttendanceConflictSync.remember([original], for: binding, in: db)
            #expect(try PracticeSoloAttendanceConflictSync.applyReady(for: binding, in: phone, db: db,
                allowsNoShowOnConcurrentStandaloneMove: true) == 0)
            #expect(try PracticeBookingSync.variants(for: original.operation.id, in: db) == [original])
            #expect(try PracticeLedgerSyncWire.stored(original.operation.id, in: db) == nil)
        }
        try mac.db.write { db in
            #expect(try PracticeSoloAttendanceTypedOutbox.pending(for: binding,
                allowsNoShowOnConcurrentStandaloneMove: true, in: mac, db: db).isEmpty)
            try PracticeSoloAttendanceTypedOutbox.acknowledge([original], for: binding,
                allowsNoShowOnConcurrentStandaloneMove: true, in: mac, db: db)
        }
        #expect(try mac.previewPendingLedgerSyncOperations(for: binding).map(\.operation.id) == [original.operation.id])
    }

    @Test func aMovedNoShowKeepsUnknownOuterFieldsAndHoldsPortableCopies() throws {
        let fixture = try Fixture()
        let binding = fixture.binding
        let mac = try fixture.reopenMac(), phone = try fixture.reopenPhone()
        try mac.recordAttendance(.init(.noShow), appointmentID: fixture.visit.id, soloAttendanceTrialBinding: binding)
        let canonical = try #require(try mac.pendingTypedSoloAttendanceSyncOperations(for: binding).first)
        let optional = PracticeSyncStoredOperation(operation: .init(id: canonical.operation.id,
            recordType: canonical.operation.recordType,
            payloadJSON: canonical.operation.payloadJSON.dropLast() + ",\"optionalField\":[1.7483919834, true]}"),
            address: canonical.address, isBaseline: false)
        _ = try phone.move(appointmentID: fixture.visit.id, to: .init(civilDate: "2026-12-03", minuteOfDay: 720,
                                                                     zone: .gmt, duration: 60))
        try phone.db.write { db in
            try PracticeSoloAttendanceConflictSync.remember([optional], for: binding, in: db)
            #expect(try PracticeSoloAttendanceConflictSync.applyReady(for: binding, in: phone, db: db,
                allowsNoShowOnConcurrentStandaloneMove: true) == 1)
        }
        let coldPhone = try fixture.reopenPhone()
        #expect(try coldPhone.attendanceMoveReview(appointmentID: fixture.visit.id)?.recordedAttendance.kind == .noShow)
        try fixture.expectOriginalEvidence([optional], on: coldPhone)
        #expect(throws: PracticeBackupError.attendanceChangesHeld) { try coldPhone.prepareBackupExport() }
        #expect(throws: PracticeBackupError.attendanceChangesHeld) { try coldPhone.captureInitialSyncSource() }
    }

    @Test(arguments: [AttendanceKind.attended, .noShow], [true, false])
    func eitherPeerCanSettleTheExactTwoRootsAndItsFirstPendingReceiptSurvives(
        choosing kind: AttendanceKind, resolvingOnMac: Bool
    ) throws {
        let fixture = try Fixture()
        let visit = fixture.visit.id
        let mac = try fixture.reopenMac(), phone = try fixture.reopenPhone()
        let result = try fixture.authorConflictingOutcomes(mac: mac, phone: phone)
        let heads = Set(result.map(\.operation.id))
        let selected = try #require(try result.first { try PracticeSoloAttendanceSyncWire.decode($0).decision.kind == kind })
        let originalBalance = try mac.sessionBalance(for: fixture.client.id)

        try mac.applyReceivedUnchangedSoloAttendanceConflictOperations([result[1], result[1]], for: fixture.binding)
        try phone.applyReceivedUnchangedSoloAttendanceConflictOperations([result[0], result[0]], for: fixture.binding)
        let coldMac = try fixture.reopenMac(), coldPhone = try fixture.reopenPhone()
        for (store, local) in [(coldMac, result[0]), (coldPhone, result[1])] {
            try fixture.expectConflict(with: result, on: store)
            #expect(try store.pendingTypedSoloAttendanceSyncOperations(for: fixture.binding) == [local])
            #expect(try store.pendingSoloAttendanceSyncOperations(for: fixture.binding).isEmpty)
            #expect(try store.pendingPracticeSyncOperations(for: fixture.binding, includesClientProfiles: true).isEmpty)
            #expect(try store.sessionBalance(for: fixture.client.id) == originalBalance)
        }

        let author = resolvingOnMac ? coldMac : coldPhone
        let peer = resolvingOnMac ? coldPhone : coldMac
        let authorRoot = resolvingOnMac ? result[0] : result[1]
        let peerRoot = resolvingOnMac ? result[1] : result[0]
        #expect(throws: AttendanceError.outcomeChanged) {
            try author.resolveAttendance(appointmentID: visit, expectedHeads: [selected.operation.id], choosing: selected.operation.id)
        }
        try author.resolveAttendance(appointmentID: visit, expectedHeads: heads, choosing: selected.operation.id)
        try author.resolveAttendance(appointmentID: visit, expectedHeads: heads, choosing: selected.operation.id)
        let resolution = try fixture.resolution(from: author, selecting: selected.operation.id, with: heads)

        // An exact legacy-shaped extract of the immutable ledger row is not the typed receipt.
        let local = try PracticeSoloAttendanceSyncWire.decode(authorRoot)
        let legacy = PracticeLedgerSyncWire.envelope(local.ledger, for: fixture.binding)
        try author.acknowledgeExactSoloAttendanceSyncOperations([legacy], for: fixture.binding)
        #expect(throws: PracticeSyncImportError.unsupportedStream(PracticeLedgerSyncWire.recordType)) {
            try author.acknowledgeExactTypedSoloAttendanceSyncOperations([authorRoot, legacy], for: fixture.binding)
        }
        #expect(try author.pendingTypedSoloAttendanceSyncOperations(for: fixture.binding) == [authorRoot])

        try peer.applyReceivedUnchangedSoloAttendanceConflictOperations([resolution, resolution], for: fixture.binding)
        #expect(try peer.pendingTypedSoloAttendanceSyncOperations(for: fixture.binding) == [peerRoot])

        for (store, local) in [(author, authorRoot), (peer, peerRoot)] {
            let typed = try PracticeSoloAttendanceSyncWire.decode(local)
            try store.recordAttendance(.init(typed.decision.kind), appointmentID: visit, id: typed.id)
            try store.applyReceivedUnchangedSoloAttendanceConflictOperations(result, for: fixture.binding)
            try store.acknowledgeExactTypedSoloAttendanceSyncOperations([local, local], for: fixture.binding)
            #expect(try store.pendingTypedSoloAttendanceSyncOperations(for: fixture.binding).isEmpty)
            let after = try store.attendanceReview(appointmentID: visit)
            #expect(after.headIDs == [resolution.operation.id])
            #expect(after.decision?.kind == kind)
            #expect(!after.hasLedgerConflict && !after.hasPendingOutcome)
            try fixture.expectOriginalEvidence(result, on: store)
            #expect(try store.sessionBalance(for: fixture.client.id) == originalBalance)
            #expect(try store.appointments() == [fixture.visit])
        }
    }

    @Test(arguments: [false, true], [false, true])
    func eitherArrivalOrderProducesTheTwoRootsOnAReceivingCopy(reverse: Bool, separately: Bool) throws {
        let fixture = try Fixture()
        let result = try fixture.authorConflictingOutcomes(mac: fixture.reopenMac(), phone: fixture.reopenPhone())
        let receipts = reverse ? Array(result.reversed()) : result
        let receive = try fixture.makePeer()
        if separately {
            try receive.applyReceivedUnchangedSoloAttendanceConflictOperations([receipts[0]], for: fixture.binding)
            #expect(try receive.attendanceReview(appointmentID: fixture.visit.id).headIDs == [receipts[0].operation.id])
            try receive.applyReceivedUnchangedSoloAttendanceConflictOperations([receipts[1]], for: fixture.binding)
        } else {
            try receive.applyReceivedUnchangedSoloAttendanceConflictOperations(receipts, for: fixture.binding)
        }
        try fixture.expectConflict(with: receipts, on: receive)
        try receive.applyReceivedUnchangedSoloAttendanceConflictOperations(receipts, for: fixture.binding)
        try fixture.expectConflict(with: receipts, on: receive)
        #expect(try receive.pendingTypedSoloAttendanceSyncOperations(for: fixture.binding).isEmpty)
    }

    @Test(arguments: [false, true], [false, true])
    func anEarlySettlementWaitsAcrossReopenForBothExactParents(resolvingOnMac: Bool, oneParentFirst: Bool) throws {
        let fixture = try Fixture()
        let mac = try fixture.reopenMac(), phone = try fixture.reopenPhone()
        let receipts = try fixture.authorConflictingOutcomes(mac: mac, phone: phone)
        let sourceIndex = resolvingOnMac ? 0 : 1
        let author = resolvingOnMac ? mac : phone
        let first = receipts[sourceIndex], second = receipts[1 - sourceIndex]
        try author.applyReceivedUnchangedSoloAttendanceConflictOperations([second], for: fixture.binding)
        let heads = Set(receipts.map(\.operation.id))
        try author.resolveAttendance(appointmentID: fixture.visit.id, expectedHeads: heads, choosing: first.operation.id)
        let resolution = try fixture.resolution(from: author, selecting: first.operation.id, with: heads)
        let recipientFile = resolvingOnMac ? "Phone.sqlite" : "Mac.sqlite"
        let destination = fixture.directory.appending(path: oneParentFirst ? recipientFile : "Receiver.sqlite")
        let receiver = try oneParentFirst ? (resolvingOnMac ? fixture.reopenPhone() : fixture.reopenMac()) : fixture.makePeer(at: destination)
        let before = try receiver.sessionBalance(for: fixture.client.id)
        // The existing legacy receiver remembers the choice before its root dependencies.
        try receiver.applyReceivedLegacyLedgerSyncOperations([resolution, resolution], for: fixture.binding)
        #expect(try receiver.db.read { try PracticeBookingSync.variants(for: resolution.operation.id, in: $0) } == [resolution])
        #expect(try receiver.db.read { try PracticeLedgerSyncWire.stored(resolution.operation.id, in: $0) } == nil)
        let cold = try PracticeStore(url: destination, initialTimeZone: .gmt, now: Fixture.clock)
        try cold.applyReceivedUnchangedSoloAttendanceConflictOperations(oneParentFirst ? [first] : [second, first], for: fixture.binding)
        try cold.applyReceivedUnchangedSoloAttendanceConflictOperations(receipts, for: fixture.binding)
        let review = try cold.attendanceReview(appointmentID: fixture.visit.id)
        #expect(review.headIDs == [resolution.operation.id])
        #expect(review.decision?.kind == (resolvingOnMac ? .noShow : .attended))
        #expect(!review.hasPendingOutcome && !review.hasLedgerConflict)
        #expect(try cold.ledgerHistory().filter { $0.id == resolution.operation.id }.count == 1)
        #expect(try cold.db.read { try PracticeLedgerSyncWire.stored(resolution.operation.id, in: $0)?.payload }
                == Data(resolution.operation.payloadJSON.utf8))
        try fixture.expectOriginalEvidence(receipts, on: cold)
        #expect(try cold.sessionBalance(for: fixture.client.id) == before)
        #expect(try cold.pendingTypedSoloAttendanceSyncOperations(for: fixture.binding) == (oneParentFirst ? [second] : []))
    }

    @Test(arguments: [false, true], [false, true])
    func theScopedInboxPreservesChoiceBytesWhenSettlementArrivesFirst(reversed: Bool, inOneBatch: Bool) throws {
        let fixture = try Fixture()
        let mac = try fixture.reopenMac()
        let roots = try fixture.authorConflictingOutcomes(mac: mac, phone: fixture.reopenPhone())
        let ordered = reversed ? Array(roots.reversed()) : roots
        try mac.applyReceivedUnchangedSoloAttendanceConflictOperations([roots[1]], for: fixture.binding)
        let heads = Set(roots.map(\.operation.id))
        let selected = roots[1].operation.id
        try mac.resolveAttendance(appointmentID: fixture.visit.id, expectedHeads: heads, choosing: selected)
        let normal = try fixture.resolution(from: mac, selecting: selected, with: heads)
        let json = normal.operation.payloadJSON
        let extra = #","futureChoiceDetail":{"status":"fake test value"}}"#
        let extended = PracticeSyncStoredOperation(
            operation: .init(id: normal.operation.id, recordType: normal.operation.recordType,
                             payloadJSON: String(json.dropLast()) + extra + "\n"),
            address: normal.address, isBaseline: false)

        let receiver = try fixture.makePeer()
        if inOneBatch {
            try receiver.applyReceivedUnchangedSoloAttendanceConflictOperations([extended] + ordered, for: fixture.binding)
        } else {
            try receiver.applyReceivedUnchangedSoloAttendanceConflictOperations([extended], for: fixture.binding)
            try receiver.applyReceivedUnchangedSoloAttendanceConflictOperations([ordered[0]], for: fixture.binding)
            #expect(try receiver.db.read { try PracticeBookingSync.variants(for: extended.operation.id, in: $0) } == [extended])
            #expect(try receiver.db.read { try PracticeLedgerSyncWire.stored(extended.operation.id, in: $0) } == nil)
            try receiver.applyReceivedUnchangedSoloAttendanceConflictOperations([ordered[1]], for: fixture.binding)
        }
        try receiver.applyReceivedUnchangedSoloAttendanceConflictOperations([extended] + ordered, for: fixture.binding)
        #expect(try receiver.attendanceReview(appointmentID: fixture.visit.id).decision?.kind == .attended)
        try receiver.db.read { db throws in
            #expect(try PracticeBookingSync.variants(for: extended.operation.id, in: db) == [extended])
            #expect(try PracticeLedgerSyncWire.stored(extended.operation.id, in: db)?.payload == Data(extended.operation.payloadJSON.utf8))
        }
        try fixture.expectOriginalEvidence(ordered, on: receiver)
    }

    @Test func aStagedThirdRootPreventsSettlementThroughEitherClosedEntry() throws {
        let fixture = try Fixture()
        let mac = try fixture.reopenMac(), phone = try fixture.reopenPhone()
        let roots = try fixture.authorConflictingOutcomes(mac: mac, phone: phone)
        try phone.applyReceivedUnchangedSoloAttendanceConflictOperations([roots[0]], for: fixture.binding)
        let heads = Set(roots.map(\.operation.id))
        let selected = roots[1].operation.id
        try phone.resolveAttendance(appointmentID: fixture.visit.id, expectedHeads: heads, choosing: selected)
        let settlement = try fixture.resolution(from: phone, selecting: selected, with: heads)
        let another = try fixture.makePeer()
        try another.recordAttendance(.init(.noShow), appointmentID: fixture.visit.id, soloAttendanceTrialBinding: fixture.binding)
        let third = try #require(try another.pendingTypedSoloAttendanceSyncOperations(for: fixture.binding).first)
        let before = try mac.sessionBalance(for: fixture.client.id)

        try mac.applyReceivedUnchangedSoloAttendanceConflictOperations([roots[1]], for: fixture.binding)
        try mac.applyReceivedUnchangedSoloAttendanceConflictOperations([third, settlement], for: fixture.binding)
        try mac.applyReceivedLegacyLedgerSyncOperations([settlement], for: fixture.binding)
        try mac.applyReceivedUnchangedSoloAttendanceConflictOperations([], for: fixture.binding)
        #expect(try mac.attendanceReview(appointmentID: fixture.visit.id).headIDs == heads)
        #expect(try mac.attendanceReview(appointmentID: fixture.visit.id).hasLedgerConflict)
        try mac.db.read { db throws in
            for receipt in [third, settlement] {
                #expect(try PracticeBookingSync.variants(for: receipt.operation.id, in: db) == [receipt])
                #expect(try PracticeLedgerSyncWire.stored(receipt.operation.id, in: db) == nil)
            }
        }
        #expect(throws: AttendanceError.invalidEntry) {
            try mac.resolveAttendance(appointmentID: fixture.visit.id, expectedHeads: heads, choosing: selected)
        }
        #expect(try mac.sessionBalance(for: fixture.client.id) == before)

        let fresh = try fixture.makePeer()
        try fresh.applyReceivedUnchangedSoloAttendanceConflictOperations([settlement, roots[0]], for: fixture.binding)
        try fresh.applyReceivedUnchangedSoloAttendanceConflictOperations([third, roots[1]], for: fixture.binding)
        #expect(try fresh.attendanceReview(appointmentID: fixture.visit.id).headIDs.isEmpty)
        #expect(try fresh.db.read { try PracticeLedgerSyncWire.stored(settlement.operation.id, in: $0) } == nil)
    }

    @Test func aChoiceMustMatchItsSelectedParentBody() throws {
        let fixture = try Fixture()
        let roots = try fixture.authorConflictingOutcomes(mac: fixture.reopenMac(), phone: fixture.reopenPhone())
        let noShow = try PracticeSoloAttendanceSyncWire.decode(roots[0])
        let attended = try PracticeSoloAttendanceSyncWire.decode(roots[1])
        let id = UUID()
        let successor = OutcomeOperation(appointmentID: fixture.visit.id, decision: attended.decision,
            predecessors: [noShow.id, attended.id], chosenOperationID: noShow.id, observedBookingHeads: [noShow.proof.bookingCreateID])
        let entry = LedgerEntry(id: id, clientID: fixture.client.id, recordedAt: Fixture.clock(), fact: .outcome(successor))
        let malformed = PracticeLedgerSyncWire.envelope(.init(entry: entry, payload: try JSONEncoder().encode(entry)), for: fixture.binding)
        let peer = try fixture.makePeer()
        try peer.applyReceivedUnchangedSoloAttendanceConflictOperations(roots, for: fixture.binding)
        try peer.applyReceivedUnchangedSoloAttendanceConflictOperations([malformed], for: fixture.binding)
        #expect(try peer.attendanceReview(appointmentID: fixture.visit.id).headIDs == [noShow.id, attended.id])
        #expect(try peer.db.read { try PracticeBookingSync.variants(for: id, in: $0) } == [malformed])
        #expect(try peer.db.read { try PracticeLedgerSyncWire.stored(id, in: $0) } == nil)
    }

    @Test func otherLegacyLedgerKindsAreRejectedWithNoPartialReceive() throws {
        let fixture = try Fixture()
        let mac = try fixture.reopenMac(), phone = try fixture.reopenPhone()
        let roots = try fixture.authorConflictingOutcomes(mac: mac, phone: phone)
        try mac.recordPurchase(.init(date: "2026-12-01", sessions: 2, amount: 15_000), clientID: fixture.client.id)
        let purchases = try mac.previewPendingLedgerSyncOperations(for: fixture.binding)
        let purchase = try #require(try purchases.first { receipt in
            if case .purchase = try PracticeLedgerSyncWire.decode(receipt).entry.fact { return true }
            return false
        })
        let peer = try fixture.makePeer()
        #expect(throws: PracticeSyncImportError.unsupportedPayload) {
            try peer.applyReceivedUnchangedSoloAttendanceConflictOperations([roots[0], purchase, roots[1]], for: fixture.binding)
        }
        for receipt in roots + [purchase] {
            #expect(try peer.db.read { try PracticeBookingSync.variants(for: receipt.operation.id, in: $0) }.isEmpty)
        }
        #expect(try peer.attendanceReview(appointmentID: fixture.visit.id).headIDs.isEmpty)
    }

    @Test func exactTwoRootsWaitForTheBookingProofAndNeverFollowAMove() throws {
        let fixture = try Fixture()
        let result = try fixture.authorConflictingOutcomes(mac: fixture.reopenMac(), phone: fixture.reopenPhone())
        let clean = try fixture.makePeer(withBooking: false)
        try clean.applyReceivedUnchangedSoloAttendanceConflictOperations(result, for: fixture.binding)
        for receipt in result {
            #expect(try clean.db.read { try PracticeBookingSync.variants(for: receipt.operation.id, in: $0) } == [receipt])
            #expect(try clean.db.read { try PracticeLedgerSyncWire.stored(receipt.operation.id, in: $0) } == nil)
        }
        try clean.applyReceivedBookingSyncOperations([fixture.booking], for: fixture.binding)
        try clean.applyReceivedUnchangedSoloAttendanceConflictOperations([], for: fixture.binding)
        try fixture.expectConflict(with: result, on: clean)

        let moved = try fixture.makePeer()
        let newTime = try AppointmentTime(civilDate: "2026-12-03", minuteOfDay: 720, zone: .gmt, duration: 60)
        _ = try moved.move(appointmentID: fixture.visit.id, to: newTime)
        try moved.applyReceivedUnchangedSoloAttendanceConflictOperations(result, for: fixture.binding)
        #expect(try moved.attendanceReview(appointmentID: fixture.visit.id).headIDs.isEmpty)
        #expect(try moved.appointments().first?.time == newTime)
    }

    @Test func aNewThirdRootOrSameAddressVariantCannotBeOmittedFromReview() throws {
        let fixture = try Fixture()
        let mac = try fixture.reopenMac()
        let receipts = try fixture.authorConflictingOutcomes(mac: mac, phone: fixture.reopenPhone())
        let extra = try fixture.makePeer()
        try extra.recordAttendance(.init(.noShow), appointmentID: fixture.visit.id, soloAttendanceTrialBinding: fixture.binding)
        let third = try #require(try extra.pendingTypedSoloAttendanceSyncOperations(for: fixture.binding).first)
        let noShow = receipts[0]
        let attended = receipts[1]
        let altered = PracticeSyncStoredOperation(
            operation: .init(id: attended.operation.id, recordType: attended.operation.recordType,
                             payloadJSON: attended.operation.payloadJSON + "\n"),
            address: attended.address, isBaseline: false)
        let heads = Set(receipts.map(\.operation.id))

        try mac.applyReceivedUnchangedSoloAttendanceConflictOperations([attended], for: fixture.binding)
        try fixture.expectConflict(with: receipts, on: mac)
        try mac.applyReceivedUnchangedSoloAttendanceConflictOperations([third], for: fixture.binding)
        #expect(try mac.pendingTypedSoloAttendanceSyncOperations(for: fixture.binding).isEmpty)
        #expect(try mac.db.read { try PracticeBookingSync.variants(for: third.operation.id, in: $0) } == [third])
        #expect(try mac.db.read { try PracticeLedgerSyncWire.stored(third.operation.id, in: $0) } == nil)
        #expect(throws: AttendanceError.invalidEntry) {
            try mac.resolveAttendance(appointmentID: fixture.visit.id, expectedHeads: heads, choosing: noShow.operation.id)
        }

        let observer = try fixture.makePeer()
        try observer.applyReceivedUnchangedSoloAttendanceConflictOperations(receipts, for: fixture.binding)
        try observer.applyReceivedUnchangedSoloAttendanceConflictOperations([altered], for: fixture.binding)
        try observer.db.read {
            #expect(try PracticeBookingSync.isQuarantined(attended.operation.id, in: $0))
            let variants = try PracticeBookingSync.variants(for: attended.operation.id, in: $0)
            #expect(variants.count == 2 && variants.contains(attended) && variants.contains(altered))
        }
        #expect(throws: AttendanceError.invalidEntry) {
            try observer.resolveAttendance(appointmentID: fixture.visit.id, expectedHeads: heads, choosing: noShow.operation.id)
        }
    }

    @Test func foreignBindingAndInterruptedNoShowEnrollmentCannotPartiallySave() throws {
        let fixture = try Fixture()
        let mac = try fixture.reopenMac()
        let id = UUID()
        try mac.db.write {
            try $0.execute(sql: """
                CREATE TRIGGER fail_no_show_enrollment BEFORE INSERT ON \(PracticeSoloAttendanceTypedOutbox.table)
                BEGIN SELECT RAISE(ABORT, 'Fake interrupted No Show enrollment'); END;
                """)
        }
        #expect(throws: DatabaseError.self) {
            try mac.recordAttendance(.init(.noShow), appointmentID: fixture.visit.id, soloAttendanceTrialBinding: fixture.binding, id: id)
        }
        #expect(try mac.db.read { try PracticeLedgerSyncWire.stored(id, in: $0) } == nil)
        #expect(try mac.db.read { try PracticeBookingSync.variants(for: id, in: $0) }.isEmpty)
        #expect(try mac.previewPendingLedgerSyncOperations(for: fixture.binding).isEmpty)
        try mac.db.write { try $0.execute(sql: "DROP TRIGGER fail_no_show_enrollment") }

        let receipts = try fixture.authorConflictingOutcomes(mac: mac, phone: fixture.reopenPhone(), noShowID: id)
        let peer = try fixture.makePeer()
        let last = receipts[1]
        let foreign = PracticeSyncStoredOperation(operation: last.operation,
            address: fixture.foreignBinding.address(for: last.operation.id), isBaseline: false)
        #expect(throws: PracticeSyncError.headChanged) {
            try peer.applyReceivedUnchangedSoloAttendanceConflictOperations([receipts[0], foreign], for: fixture.binding)
        }
        #expect(try peer.db.read { try PracticeBookingSync.variants(for: id, in: $0) }.isEmpty)
        #expect(try peer.attendanceReview(appointmentID: fixture.visit.id).headIDs.isEmpty)
    }

    @Test(arguments: [false, true])
    func ordinaryFlagSendsOnlyTheExactPairAndTheChoiceAfterBothParentReceipts(resolvingOnMac: Bool) throws {
        let fixture = try Fixture()
        let mac = try fixture.reopenMac(), phone = try fixture.reopenPhone()
        let visit = fixture.visit.id
        let binding = fixture.binding
        #expect(try mac.canReviewUnchangedSoloAttendance(appointmentID: visit, for: binding))
        let roots = try fixture.authorConflictingOutcomes(mac: mac, phone: phone)
        #expect(try mac.canReviewUnchangedSoloAttendance(appointmentID: visit, for: binding) == false)
        try mac.recordPurchase(.init(date: "2026-12-01", sessions: 2, amount: 15_000), clientID: fixture.client.id)

        for (store, local, remote) in [(mac, roots[0], roots[1]), (phone, roots[1], roots[0])] {
            #expect(try store.pendingPracticeSyncOperations(for: binding, includesClientProfiles: false).isEmpty)
            #expect(try store.pendingPracticeSyncOperations(for: binding, includesClientProfiles: false,
                                                           includesSoloAttendanceChoices: true) == [local])
            try store.applyReceivedPracticeSyncOperations([remote], for: binding, includesSoloAttendanceChoices: true)
            try fixture.expectConflict(with: roots, on: store)
            #expect(try store.canReviewUnchangedSoloAttendance(appointmentID: visit, for: binding))
        }
        let author = resolvingOnMac ? mac : phone, peer = resolvingOnMac ? phone : mac
        let local = resolvingOnMac ? roots[0] : roots[1]
        let other = resolvingOnMac ? roots[1] : roots[0]
        let heads = Set(roots.map(\.operation.id))
        let balances = try [author, peer].map { try $0.sessionBalance(for: fixture.client.id) }
        try author.resolveAttendance(appointmentID: visit, expectedHeads: heads, choosing: other.operation.id,
                                     soloAttendanceTrialBinding: binding)
        try author.resolveAttendance(appointmentID: visit, expectedHeads: heads, choosing: other.operation.id,
                                     soloAttendanceTrialBinding: binding)
        let choice = try fixture.resolution(from: author, selecting: other.operation.id, with: heads)
        #expect(try author.pendingPracticeSyncOperations(for: binding, includesClientProfiles: false,
                                                        includesSoloAttendanceChoices: true) == [local])
        let variant = PracticeSyncStoredOperation(
            operation: .init(id: choice.operation.id, recordType: choice.operation.recordType,
                             payloadJSON: choice.operation.payloadJSON + "\n"),
            address: choice.address, isBaseline: false)
        #expect(throws: PracticeSyncError.operationIdentityCollision) {
            try author.acknowledgeVerifiedPracticeSyncOperations([local, variant], for: binding, includesSessionNotes: false,
                                                                 includesSoloAttendanceChoices: true)
        }
        #expect(try author.pendingPracticeSyncOperations(for: binding, includesClientProfiles: false,
                                                        includesSoloAttendanceChoices: true) == [local])
        try author.acknowledgeVerifiedPracticeSyncOperations([local], for: binding, includesSessionNotes: false)
        #expect(try author.pendingPracticeSyncOperations(for: binding, includesClientProfiles: false,
                                                        includesSoloAttendanceChoices: true) == [local])
        try author.acknowledgeVerifiedPracticeSyncOperations([local, local], for: binding, includesSessionNotes: false,
                                                             includesSoloAttendanceChoices: true)
        #expect(try author.pendingPracticeSyncOperations(for: binding, includesClientProfiles: false,
                                                        includesSoloAttendanceChoices: true) == [choice])

        try peer.applyReceivedPracticeSyncOperations([choice, local, choice], for: binding, includesSoloAttendanceChoices: true)
        try author.acknowledgeVerifiedPracticeSyncOperations([choice, choice], for: binding, includesSessionNotes: false,
                                                             includesSoloAttendanceChoices: true)
        #expect(try author.pendingPracticeSyncOperations(for: binding, includesClientProfiles: false,
                                                        includesSoloAttendanceChoices: true).isEmpty)
        #expect(try peer.pendingPracticeSyncOperations(for: binding, includesClientProfiles: false,
                                                      includesSoloAttendanceChoices: true) == [other])
        for (store, balance) in zip([author, peer], balances) {
            #expect(try store.attendanceReview(appointmentID: visit).headIDs == [choice.operation.id])
            #expect(try store.sessionBalance(for: fixture.client.id) == balance)
            #expect(try store.db.read { try PracticeSoloAttendanceConflictSync.hasHeldReceipts(for: binding, in: $0) } == false)
        }
        #expect(throws: AttendanceError.outcomeChanged) {
            try author.resolveAttendance(appointmentID: visit, expectedHeads: heads, choosing: local.operation.id,
                                         soloAttendanceTrialBinding: binding)
        }
    }

    @Test func ordinaryMixedFetchUsesTheExactBookingEchoBeforeProjectingAnEarlyChoice() throws {
        let fixture = try Fixture(acknowledgeMacCreation: false)
        let binding = fixture.binding
        let mac = try fixture.reopenMac(), phone = try fixture.reopenPhone()
        let visit = fixture.visit.id
        let roots = try fixture.authorConflictingOutcomes(mac: fixture.makePeer(), phone: phone)
        try phone.applyReceivedPracticeSyncOperations([roots[0]], for: binding, includesSoloAttendanceChoices: true)
        let heads = Set(roots.map(\.operation.id))
        try phone.resolveAttendance(appointmentID: visit, expectedHeads: heads, choosing: roots[1].operation.id,
                                     soloAttendanceTrialBinding: binding)
        let choice = try fixture.resolution(from: phone, selecting: roots[1].operation.id, with: heads)
        #expect(try mac.pendingBookingSyncOperations(for: binding) == [fixture.booking])
        try mac.applyReceivedPracticeSyncOperations([choice], for: binding, includesSoloAttendanceChoices: true)
        #expect(try mac.db.read { try PracticeSoloAttendanceConflictSync.hasHeldReceipts(in: $0) })
        let cold = try fixture.reopenMac()
        try cold.applyReceivedPracticeSyncOperations([roots[1], fixture.booking, roots[0]], for: binding,
                                                     includesSoloAttendanceChoices: true)
        #expect(try cold.pendingBookingSyncOperations(for: binding).isEmpty)
        #expect(try cold.attendanceReview(appointmentID: visit).headIDs == [choice.operation.id])
        #expect(try cold.db.read { try PracticeSoloAttendanceConflictSync.hasHeldReceipts(in: $0) } == false)
    }

    @Test func anExactBookingAcknowledgmentReplaysPreviouslyHeldAttendanceAndChoiceWithoutAnotherFetch() throws {
        let fixture = try Fixture(acknowledgeMacCreation: false)
        let binding = fixture.binding
        let remote = try fixture.reopenPhone()
        let roots = try fixture.authorConflictingOutcomes(mac: fixture.makePeer(), phone: remote)
        let selected = roots[1].operation.id
        let heads = Set(roots.map(\.operation.id))
        try remote.applyReceivedPracticeSyncOperations([roots[0]], for: binding, includesSoloAttendanceChoices: true)
        try remote.resolveAttendance(appointmentID: fixture.visit.id, expectedHeads: heads, choosing: selected,
                                     soloAttendanceTrialBinding: binding)
        let choice = try fixture.resolution(from: remote, selecting: selected, with: heads)
        let mac = try fixture.reopenMac()
        try mac.applyReceivedPracticeSyncOperations([choice] + roots, for: binding, includesSoloAttendanceChoices: true)
        #expect(try mac.attendanceReview(appointmentID: fixture.visit.id).headIDs.isEmpty)
        let cold = try fixture.reopenMac()
        let original = fixture.booking
        let variant = PracticeSyncStoredOperation(
            operation: .init(id: original.operation.id, recordType: original.operation.recordType,
                             payloadJSON: original.operation.payloadJSON + "\n"),
            address: original.address, isBaseline: false)
        #expect(throws: PracticeSyncError.operationIdentityCollision) {
            try cold.acknowledgeVerifiedPracticeSyncOperations([variant], for: binding, includesSessionNotes: false,
                                                               replaysStagedSoloAttendance: true)
        }
        #expect(try cold.pendingBookingSyncOperations(for: binding) == [original])
        #expect(try cold.acknowledgeVerifiedPracticeSyncOperations([original], for: binding, includesSessionNotes: false,
                                                                 replaysStagedSoloAttendance: true) == 3)
        #expect(try cold.pendingBookingSyncOperations(for: binding).isEmpty)
        #expect(try cold.attendanceReview(appointmentID: fixture.visit.id).headIDs == [choice.operation.id])
        #expect(try cold.acknowledgeVerifiedPracticeSyncOperations([original], for: binding, includesSessionNotes: false,
                                                                 replaysStagedSoloAttendance: true) == 0)
        try fixture.expectOriginalEvidence(roots, on: cold)
    }

    @Test(arguments: [false, true])
    func aColdOrdinaryEditorCannotCorrectExactTypedHistoryButAPortableLocalCopyCan(settled: Bool) throws {
        let fixture = try Fixture()
        let mac = try fixture.reopenMac()
        let visit = fixture.visit.id, binding = fixture.binding
        let roots = try fixture.authorConflictingOutcomes(mac: mac, phone: fixture.reopenPhone())
        if settled {
            try mac.applyReceivedPracticeSyncOperations([roots[1]], for: binding, includesSoloAttendanceChoices: true)
            try mac.resolveAttendance(appointmentID: visit, expectedHeads: Set(roots.map(\.operation.id)),
                                      choosing: roots[0].operation.id, soloAttendanceTrialBinding: binding)
        }
        let cold = try fixture.reopenMac()
        let heads = try cold.attendanceReview(appointmentID: visit).headIDs
        #expect(try cold.attendanceCorrectionMenus(for: [visit])[visit, default: []].isEmpty)
        #expect(try cold.previewAttendanceCorrections(for: fixture.visit, replacements: [nil, .init(.attended)]).isEmpty)
        #expect(throws: AttendanceError.outcomeNeedsReview) {
            try cold.previewAttendanceCorrection(appointmentID: visit, expectedHeads: heads, replacement: nil)
        }
        #expect(throws: AttendanceError.outcomeNeedsReview) {
            try cold.correctAttendance(appointmentID: visit, expectedHeads: heads, replacement: .init(.attended), note: "Fake correction")
        }
        #expect(try cold.attendanceReview(appointmentID: visit).headIDs == heads)

        let url = fixture.directory.appending(path: "Portable local copy.slotitbackup")
        _ = try cold.exportBackup(to: url)
        let local = try PracticeStore(inMemoryWith: .gmt, now: Fixture.clock)
        try local.restoreBackup(local.previewRestore(from: url))
        #expect(try local.previewAttendanceCorrection(appointmentID: visit, expectedHeads: heads, replacement: nil).proposed == nil)
        try local.correctAttendance(appointmentID: visit, expectedHeads: heads, replacement: nil, note: "Fake local correction")
        #expect(try local.attendanceReview(appointmentID: visit).decision == nil)
    }

    @Test func defaultReceiveAndMalformedBatchRetainTheOldCheckpointAndExactStagedChoice() throws {
        let fixture = try Fixture()
        let binding = fixture.binding
        let phone = try fixture.reopenPhone()
        let roots = try fixture.authorConflictingOutcomes(mac: fixture.reopenMac(), phone: phone)
        let heads = Set(roots.map(\.operation.id))
        try phone.applyReceivedPracticeSyncOperations([roots[0]], for: binding, includesSoloAttendanceChoices: true)
        try phone.resolveAttendance(appointmentID: fixture.visit.id, expectedHeads: heads, choosing: roots[1].operation.id,
                                     soloAttendanceTrialBinding: binding)
        let choice = try fixture.resolution(from: phone, selecting: roots[1].operation.id, with: heads)
        let peer = try fixture.makePeer(withBooking: false)
        let checkpoint = Data("old fixture checkpoint".utf8)
        try peer.saveBookingSyncCheckpoint(checkpoint, for: binding)
        #expect(throws: PracticeSyncImportError.unsupportedStream(PracticeLedgerSyncWire.recordType)) {
            try peer.applyReceivedPracticeSyncOperations([choice], for: binding)
        }
        #expect(try peer.bookingSyncCheckpoint(for: binding) == checkpoint)
        #expect(try peer.db.read { try PracticeSoloAttendanceConflictSync.hasHeldReceipts(in: $0) })
        try peer.applyReceivedPracticeSyncOperations([choice], for: binding, includesSoloAttendanceChoices: true)
        #expect(try peer.practiceSyncReplayBlockReason(for: binding) == nil)
        try peer.applyReceivedPracticeSyncOperations([roots[0]], for: binding, includesSoloAttendanceChoices: true)

        let badID = UUID()
        let malformed = PracticeSyncStoredOperation(
            operation: .init(id: badID, recordType: PracticeSoloAttendanceSyncWire.recordType, payloadJSON: "{}"),
            address: binding.address(for: badID), isBaseline: false)
        #expect(throws: PracticeSyncImportError.unsupportedPayload) {
            try peer.applyReceivedPracticeSyncOperations([fixture.booking, roots[1], malformed], for: binding,
                                                         includesSoloAttendanceChoices: true)
        }
        #expect(try peer.appointments().isEmpty)
        #expect(try peer.bookingSyncCheckpoint(for: binding) == checkpoint)
        #expect(try peer.practiceSyncReplayBlockReason(for: binding) == .malformedPayload)
        let evidence = try peer.db.read { try PracticeBookingSyncEngineState.readReplayBlock(for: binding, in: $0) }
        #expect(evidence.contains(choice) && evidence.contains(roots[0]) && evidence.contains(malformed))
    }

    @Test func ordinaryAliasCannotReplaceAnAlreadyMaterializedTypedRoot() throws {
        let fixture = try Fixture()
        let binding = fixture.binding
        let roots = try fixture.authorConflictingOutcomes(mac: fixture.reopenMac(), phone: fixture.reopenPhone())
        let peer = try fixture.makePeer()
        let original = roots[0]
        try peer.applyReceivedPracticeSyncOperations([original], for: binding, includesSoloAttendanceChoices: true)
        let alias = PracticeSyncStoredOperation(
            operation: .init(id: original.operation.id, recordType: fixture.booking.operation.recordType,
                             payloadJSON: fixture.booking.operation.payloadJSON),
            address: original.address, isBaseline: false)
        try peer.applyReceivedPracticeSyncOperations([alias, roots[1]], for: binding, includesSoloAttendanceChoices: true)
        #expect(try peer.bookingHistory(appointmentID: fixture.visit.id).map(\.id) == [fixture.booking.operation.id])
        #expect(try peer.attendanceReview(appointmentID: fixture.visit.id).headIDs == [original.operation.id])
        #expect(try peer.db.read { try PracticeBookingSync.isQuarantined(original.operation.id, in: $0) })
        #expect(try peer.db.read { try PracticeSoloAttendanceConflictSync.hasHeldReceipts(in: $0) })
    }

    @Test func ordinaryMixedReceiptsProjectTheNewProfileAndBookingBeforeAttendance() throws {
        let fixture = try Fixture()
        let binding = fixture.binding
        let mac = try fixture.reopenMac()
        let client = try mac.addClientProfile(name: "Jordan Example", details: .init(noCharge: true)).client
        let profile = try #require(try mac.pendingPracticeSyncOperations(for: binding, includesClientProfiles: true)
            .first { $0.operation.recordType == PracticeProfileSyncWire.recordType })
        try mac.acknowledgeVerifiedPracticeSyncOperations([profile], for: binding, includesSessionNotes: false)
        let time = try AppointmentTime(civilDate: "2026-12-03", minuteOfDay: 840, zone: .gmt, duration: 60)
        let visit = try mac.book(clientID: client.id, at: time)
        let booking = try #require(try mac.pendingBookingSyncOperations(for: binding).first)
        try mac.applyReceivedPracticeSyncOperations([booking], for: binding, includesSoloAttendanceChoices: true)
        try mac.recordAttendance(.init(.attended), appointmentID: visit.id, soloAttendanceTrialBinding: binding)
        let outcome = try #require(try mac.pendingPracticeSyncOperations(for: binding, includesClientProfiles: true,
                                                                       includesSoloAttendanceChoices: true).first)
        let peer = try fixture.makePeer()
        try peer.applyReceivedPracticeSyncOperations([outcome, booking, profile], for: binding, includesSoloAttendanceChoices: true)
        #expect(try peer.appointments().contains(visit))
        #expect(try peer.attendanceReview(appointmentID: visit.id).decision?.noCharge == true)
    }

    @Test func aMalformedQuarantinedVariantDoesNotPreventAnUnrelatedExactBooking() throws {
        let fixture = try Fixture()
        let binding = fixture.binding
        let mac = try fixture.reopenMac()
        let phone = try fixture.reopenPhone()
        let roots = try fixture.authorConflictingOutcomes(mac: mac, phone: phone)
        let local = roots[0]
        let bad = PracticeSyncStoredOperation(
            operation: .init(id: local.operation.id, recordType: local.operation.recordType, payloadJSON: "{}"),
            address: local.address, isBaseline: false)
        try mac.quarantineBookingSyncCollision(local: local, remote: bad, for: binding)
        let time = try AppointmentTime(civilDate: "2026-12-03", minuteOfDay: 840, zone: .gmt, duration: 60)
        let other = try phone.book(clientID: fixture.client.id, at: time)
        let booking = try #require(try phone.pendingBookingSyncOperations(for: binding).first)
        try mac.applyReceivedPracticeSyncOperations([roots[1], booking], for: binding, includesSoloAttendanceChoices: true)
        #expect(try mac.appointments().contains(other))
        #expect(try mac.attendanceReview(appointmentID: fixture.visit.id).headIDs == [local.operation.id])
        #expect(try mac.practiceSyncReplayBlockReason(for: binding) == nil)
        #expect(try mac.db.read { try PracticeSoloAttendanceConflictSync.hasHeldReceipts(for: binding, in: $0) })
    }

    @Test func trialSaveChecksEligibilityInItsWriteAndRetriesOnlyTheExactFirstResult() throws {
        let fixture = try Fixture(noCharge: false)
        let mac = try fixture.reopenMac()
        let visit = fixture.visit.id, binding = fixture.binding
        let firstID = UUID()
        #expect(throws: AttendanceError.outcomeChanged) {
            try mac.recordAttendance(.init(.attended), appointmentID: visit, soloAttendanceTrialBinding: binding, id: firstID)
        }
        let priced = try fixture.makePeer()
        try priced.setPracticeBilling(.init(visitRate: 8500))
        #expect(try priced.previewAttendance(.init(.noShow), appointmentID: visit).proposed?.value == 0)
        #expect(throws: AttendanceError.outcomeChanged) {
            _ = try priced.previewAttendance(.init(.noShow), appointmentID: visit, soloAttendanceTrialBinding: binding)
        }
        #expect(try mac.attendanceReview(appointmentID: visit).headIDs.isEmpty)
        let heads: Set<UUID> = [fixture.booking.operation.id]
        try mac.recordAttendance(.init(.noShow), appointmentID: visit, expectedBookingHeads: heads,
                                 soloAttendanceTrialBinding: binding, id: firstID)
        try mac.recordAttendance(.init(.noShow), appointmentID: visit, expectedBookingHeads: heads,
                                 soloAttendanceTrialBinding: binding, id: firstID)
        #expect(throws: AttendanceError.outcomeChanged) {
            try mac.recordAttendance(.init(.noShow), appointmentID: visit, expectedBookingHeads: [UUID()],
                                     soloAttendanceTrialBinding: binding, id: firstID)
        }
        #expect(try mac.attendanceReview(appointmentID: visit).headIDs == [firstID])
        let locked = try fixture.makePeer()
        try locked.confirm(appointmentID: visit)
        #expect(try !locked.canReviewUnchangedSoloAttendance(appointmentID: visit, for: binding))
        #expect(throws: AttendanceError.outcomeChanged) {
            try locked.recordAttendance(.init(.noShow), appointmentID: visit, soloAttendanceTrialBinding: binding)
        }
    }

    private final class Fixture {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let client: Client
        let visit: Appointment
        let binding: PracticeSyncBinding
        let foreignBinding: PracticeSyncBinding
        let baseline: PracticeSyncBaseline
        let booking: PracticeSyncStoredOperation

        init(acknowledgeMacCreation: Bool = true, noCharge: Bool = true) throws {
            let seed = try PracticeStore(inMemoryWith: .gmt, now: Self.clock)
            let host = try seed.addClientProfile(name: "Taylor Example", details: .init(noCharge: noCharge ? true : nil)).client
            client = host
            try seed.recordPurchase(.init(date: "2026-12-01", sessions: 2, amount: 15_000), clientID: host.id)
            let source = try seed.captureInitialSyncSource()
            baseline = source.baseline
            let account = PracticeSyncAccount(containerIdentifier: "iCloud.dev.slotit.Fake", environment: .development,
                                              userRecordName: "Fake Attendance Conflict")
            let binding = PracticeSyncBinding(account: account, practiceID: source.practiceID,
                generation: .init(number: 1, zone: .init(ownerName: account.userRecordName), baseline: source.baseline))
            self.binding = binding
            foreignBinding = PracticeSyncBinding(account: account, practiceID: source.practiceID,
                generation: .init(number: 2, zone: .init(ownerName: account.userRecordName), baseline: source.baseline))
            let mac = try PracticeStore(url: directory.appending(path: "Mac.sqlite"), initialTimeZone: .gmt, now: Self.clock)
            let phone = try PracticeStore(url: directory.appending(path: "Phone.sqlite"), initialTimeZone: .gmt, now: Self.clock)
            let initial = PracticeSyncDownload(binding: binding, baseline: source.baseline, laterOperations: [])
            for store in [mac, phone] { try store.importInitialSyncDownload(initial) }
            let time = try AppointmentTime(civilDate: "2026-12-03", minuteOfDay: 600, zone: .gmt, duration: 60)
            visit = try mac.book(clientID: host.id, at: time)
            let creation = try #require(try mac.pendingBookingSyncOperations(for: binding).first)
            booking = creation
            try phone.applyReceivedBookingSyncOperations([creation], for: binding)
            if acknowledgeMacCreation { try mac.applyReceivedBookingSyncOperations([creation], for: binding) }
        }

        deinit { try? FileManager.default.removeItem(at: directory) }

        static func clock() -> Date { Date(timeIntervalSince1970: 1_798_560_000) }

        func reopenMac() throws -> PracticeStore {
            try PracticeStore(url: directory.appending(path: "Mac.sqlite"), initialTimeZone: .gmt, now: Self.clock)
        }

        func reopenPhone() throws -> PracticeStore {
            try PracticeStore(url: directory.appending(path: "Phone.sqlite"), initialTimeZone: .gmt, now: Self.clock)
        }

        func makePeer(withBooking: Bool = true, at file: URL? = nil) throws -> PracticeStore {
            let peer = try file.map { try PracticeStore(url: $0, initialTimeZone: .gmt, now: Self.clock) }
                ?? PracticeStore(inMemoryWith: .gmt, now: Self.clock)
            try peer.importInitialSyncDownload(.init(binding: binding, baseline: baseline, laterOperations: []))
            if withBooking { try peer.applyReceivedBookingSyncOperations([booking], for: binding) }
            return peer
        }

        func authorConflictingOutcomes(mac: PracticeStore, phone: PracticeStore, noShowID: UUID = UUID())
            throws -> [PracticeSyncStoredOperation] {
            try mac.recordAttendance(.init(.noShow), appointmentID: visit.id, soloAttendanceTrialBinding: binding, id: noShowID)
            try phone.recordAttendance(.init(.attended), appointmentID: visit.id, soloAttendanceTrialBinding: binding)
            let noShow = try #require(try mac.pendingTypedSoloAttendanceSyncOperations(for: binding).first)
            let attended = try #require(try phone.pendingTypedSoloAttendanceSyncOperations(for: binding).first)
            return [noShow, attended]
        }

        func expectConflict(with receipts: [PracticeSyncStoredOperation], on store: PracticeStore) throws {
            let review = try store.attendanceReview(appointmentID: visit.id)
            #expect(review.headIDs == Set(receipts.map(\.operation.id)))
            #expect(review.decision == nil && review.hasLedgerConflict && !review.hasPendingOutcome)
            try expectOriginalEvidence(receipts, on: store)
        }

        func expectOriginalEvidence(_ receipts: [PracticeSyncStoredOperation], on store: PracticeStore) throws {
            try store.db.read { db in
                for receipt in receipts {
                    let record = try PracticeSoloAttendanceSyncWire.decode(receipt)
                    #expect(try PracticeBookingSync.variants(for: record.id, in: db) == [receipt])
                    #expect(try PracticeLedgerSyncWire.stored(record.id, in: db)?.payload == record.ledger.payload)
                    #expect(record.decision.quarterUnits == 0)
                }
            }
        }

        func resolution(from store: PracticeStore, selecting selected: UUID, with heads: Set<UUID>) throws -> PracticeSyncStoredOperation {
            let matches = try store.previewPendingLedgerSyncOperations(for: binding).filter { receipt in
                guard case .outcome(let fact) = try PracticeLedgerSyncWire.decode(receipt).entry.fact else { return false }
                return fact.predecessors == heads && fact.chosenOperationID == selected
            }
            #expect(matches.count == 1)
            return try #require(matches.first)
        }
    }
}
