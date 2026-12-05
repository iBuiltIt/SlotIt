import Foundation
import SlotItDomain
@testable import SlotItStore
@testable import SlotItSync
import Testing

@Suite @MainActor
struct DevelopmentPracticeHeldMoveTests {
    @Test func countsSavedMovesSeparatelyFromTheirDescendantsAndEligibleChanges() async throws {
        let fixture = try Fixture()
        let store = try fixture.peer()
        let adapter = fixture.adapter(for: store)
        #expect(try adapter.localHeldAttendanceMoveCount(for: fixture.binding) == 0)

        let first = try fixture.saveWitnessedMove(for: fixture.first, in: store, to: "2026-12-10")
        try store.confirm(appointmentID: fixture.first.id)
        let second = try fixture.saveWitnessedMove(for: fixture.second, in: store, to: "2026-12-11")
        let unaffected = try store.move(appointmentID: fixture.unrelated.id, to: Fixture.time("2026-12-12"))
        let unaffectedHistory = try store.bookingHistory(appointmentID: unaffected.id)
        let ordinaryMove = try #require(unaffectedHistory.first { $0.kind == .move })

        #expect(try adapter.localHeldAttendanceMoveCount(for: fixture.binding) == 2)
        let eligible = try await adapter.pendingOperations(for: fixture.binding)
        let eligibleBookings = eligible.filter { PracticeBookingSyncWire.recordTypes.contains($0.operation.recordType) }
        let eligibleLedger = eligible.filter { PracticeLedgerSyncWire.ordinaryRecordTypes.contains($0.operation.recordType) }
        #expect(eligible.count == 3)
        #expect(eligibleBookings.map(\.operation.id) == [ordinaryMove.id])
        let eligibleVisits = try eligibleLedger.map { receipt -> UUID in
            let entry = try PracticeLedgerSyncWire.decode(receipt).entry
            guard case .outcome(let outcome) = entry.fact, outcome.decision?.kind == .noShow else {
                throw PracticeSyncImportError.unsupportedPayload
            }
            return outcome.appointmentID
        }
        #expect(Set(eligibleVisits) == [fixture.first.id, fixture.second.id])
        #expect(!eligible.contains(first) && !eligible.contains(second))

        let peer = try fixture.peer()
        let peerAdapter = fixture.adapter(for: peer)
        try await peerAdapter.applyReceivedOperations([first, second], for: fixture.binding)
        #expect(try await peer.db.read { try PracticeBookingSync.variants(for: first.operation.id, in: $0) } == [first])
        #expect(try await peer.db.read { try PracticeBookingSync.variants(for: second.operation.id, in: $0) } == [second])
        #expect(try peerAdapter.localHeldAttendanceMoveCount(for: fixture.binding) == 0)
        #expect(try await peerAdapter.pendingOperations(for: fixture.binding).isEmpty)
        try await peerAdapter.applyReceivedOperations(eligible, for: fixture.binding)
        let moved = try peer.bookingStates()
        #expect(moved.first { $0.id == fixture.first.id }?.time?.civilDate == "2026-12-10")
        #expect(moved.first { $0.id == fixture.second.id }?.time?.civilDate == "2026-12-11")
        #expect(moved.first { $0.id == fixture.unrelated.id }?.time?.civilDate == "2026-12-12")
    }

    @Test func hidesTheCountUnderRestoreReplayAndAccountFencesAndRefreshesOnReconnect() async throws {
        let fixture = try Fixture()
        let store = try fixture.peer()
        _ = try fixture.saveWitnessedMove(for: fixture.first, in: store, to: "2026-12-10")
        let access = Access()
        let adapter = fixture.adapter(for: store, access: { access.allowed })
        let accepted = fixture.binding
        let target = PracticeSyncGeneration(number: 2, zone: .init(ownerName: accepted.account.userRecordName),
                                            baseline: fixture.baseline)
        let replacement = PracticeSyncBinding(account: accepted.account, practiceID: accepted.practiceID, generation: target)
        let attempt = PracticeSyncHead.Attempt(id: UUID(), target: target, prior: accepted.generation)
        let staging = PracticeSyncHead(account: accepted.account, practiceID: accepted.practiceID,
                                       phase: .staging(attempt), highestAllocatedGeneration: 2)
        #expect(try adapter.localHeldAttendanceMoveCount(for: accepted) == 1)
        #expect(throws: PracticeSyncError.headChanged) { try adapter.localHeldAttendanceMoveCount(for: replacement) }

        #expect(try await adapter.observeHead(.init(head: staging, changeTag: "Fake restore"), for: accepted,
                                               verifiedAccount: accepted.account) == .restoring)
        #expect(try adapter.localHeldAttendanceMoveCount(for: accepted) == 0)
        let active = staging.replacingPhase(.active(accepted.generation), disposition: .aborted(attempt.id))
        #expect(try await adapter.observeHead(.init(head: active, changeTag: "Fake abort"), for: accepted,
                                               verifiedAccount: accepted.account) == .active)
        #expect(try adapter.localHeldAttendanceMoveCount(for: accepted) == 1)

        access.allowed = false
        #expect(throws: PracticeSyncError.wrongAccount) { try adapter.localHeldAttendanceMoveCount(for: accepted) }
        access.allowed = true
        adapter.retire()
        #expect(throws: PracticeSyncError.wrongAccount) { try adapter.localHeldAttendanceMoveCount(for: accepted) }
        let reconnected = fixture.adapter(for: store)
        #expect(try reconnected.localHeldAttendanceMoveCount(for: accepted) == 1)

        let otherKind = PracticeSyncOperation(id: UUID(), recordType: "fake-new-practice-stream", payloadJSON: "{}")
        let other = PracticeSyncStoredOperation(operation: otherKind, address: accepted.address(for: otherKind.id), isBaseline: false)
        await #expect(throws: PracticeSyncImportError.unsupportedStream(otherKind.recordType)) {
            try await reconnected.applyReceivedOperations([other], for: accepted)
        }
        #expect(try reconnected.localHeldAttendanceMoveCount(for: accepted) == 0)
    }

    private final class Access {
        var allowed = true
    }

    private struct Fixture {
        let first: Appointment
        let second: Appointment
        let unrelated: Appointment
        let binding: PracticeSyncBinding
        let baseline: PracticeSyncBaseline

        init() throws {
            let seed = try PracticeStore(inMemoryWith: .gmt, now: Self.now)
            let client = try seed.addClient(name: "Taylor Example")
            first = try seed.book(clientID: client.id, at: Self.time("2026-12-03", minute: 540))
            second = try seed.book(clientID: client.id, at: Self.time("2026-12-04", minute: 540))
            unrelated = try seed.book(clientID: client.id, at: Self.time("2026-12-05", minute: 540))
            let source = try seed.captureInitialSyncSource()
            baseline = source.baseline
            let account = PracticeSyncAccount(containerIdentifier: "iCloud.dev.slotit.Fake", environment: .development,
                                              userRecordName: "FakeHeldMoveOwner")
            binding = .init(account: account, practiceID: source.practiceID,
                            generation: .init(number: 1, zone: .init(ownerName: account.userRecordName), baseline: source.baseline))
        }

        static func now() -> Date { Date(timeIntervalSince1970: 1_798_560_000) }

        static func time(_ date: String, minute: Int = 660) throws -> AppointmentTime {
            try AppointmentTime(civilDate: date, minuteOfDay: minute, zone: .gmt, duration: 60)
        }

        func peer() throws -> PracticeStore {
            let store = try PracticeStore(inMemoryWith: .gmt, now: Self.now)
            try store.importInitialSyncDownload(.init(binding: binding, baseline: baseline, laterOperations: []))
            return store
        }

        @MainActor
        func adapter(for store: PracticeStore, access: @escaping @MainActor () -> Bool = { true }) -> DevelopmentPracticeSyncStore {
            DevelopmentPracticeSyncStore(store: store, binding: binding, observedWriteAccess: { _ in }, hasAccess: access)
        }

        func saveWitnessedMove(for visit: Appointment, in store: PracticeStore, to day: String) throws -> PracticeSyncStoredOperation {
            try store.recordAttendance(.init(.noShow), appointmentID: visit.id)
            _ = try store.move(appointmentID: visit.id, to: Self.time(day))
            let move = try #require(try store.bookingHistory(appointmentID: visit.id).first { $0.kind == .move })
            return try #require(try store.db.read { try PracticeBookingSync.pendingEntry(move.id, in: $0) })
        }
    }
}
