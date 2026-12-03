import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
import Testing

@Test func initialSyncKeepsDatedVisitIdentityAndItsStandingSchedule() throws {
    let zone = try #require(TimeZone(identifier: "America/New_York"))
    let now = try AppointmentTime(civilDate: "2026-12-03", minuteOfDay: 540, zone: zone, duration: 60)
    let movedTime = try AppointmentTime(civilDate: "2026-12-03", minuteOfDay: 660, zone: zone, duration: 60)
    let later = try AppointmentTime(civilDate: "2026-12-10", minuteOfDay: 540, zone: zone, duration: 60)
    let source = try PracticeStore(inMemoryWith: zone, now: { now.start })
    let avery = try source.addClient(name: "Avery Example")
    let slot = try source.addStandingSlot(clientID: avery.id, startingAt: now)
    let visit = try source.bookStandingVisit(slotID: slot.id, on: now.start)
    let moved = try source.move(appointmentID: visit.id, to: movedTime)
    let snapshot = try source.captureInitialSyncSource()
    let binding = initialSyncBinding(for: snapshot)
    let destination = try PracticeStore(inMemoryWith: .gmt, now: { now.start })

    try destination.importInitialSyncBaseline(contents(for: snapshot, binding: binding), for: binding)

    #expect(destination.timeZone == zone)
    #expect(try destination.appointments() == [moved])
    #expect(try destination.projectedStandingVisits(on: later.start).map(\.time) == [later])
    #expect(try destination.bookingHistory(appointmentID: visit.id) == source.bookingHistory(appointmentID: visit.id))
    #expect(try destination.captureInitialSyncSource().baseline == snapshot.baseline)
    #expect(try destination.syncInitializationStore.initializationState(for: binding.account).acceptedBinding == binding)
    #expect(try destination.db.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM appointment_outbox") } == 0)
    #expect(try destination.db.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM practice_data_outbox") } == 0)
}

@Test func initialSyncRefusesDamagedOrIncompleteDownloadAndKeepsExistingWork() throws {
    let source = try PracticeStore(inMemoryWith: .gmt, now: Date.init)
    _ = try source.addClient(name: "Avery Example")
    let snapshot = try source.captureInitialSyncSource()
    let binding = initialSyncBinding(for: snapshot)
    let complete = contents(for: snapshot, binding: binding)
    let destination = try PracticeStore(inMemoryWith: .gmt, now: Date.init)

    #expect(throws: PracticeSyncError.invalidBaseline) {
        try destination.importInitialSyncBaseline(
            PracticeSyncZoneContents(manifest: complete.manifest, operations: Array(complete.operations.dropLast())),
            for: binding
        )
    }
    let later = PracticeSyncOperation(id: UUID(), recordType: "future-v1", payloadJSON: "{}")
    #expect(throws: PracticeSyncImportError.unsupportedStream("future-v1")) {
        try destination.importInitialSyncBaseline(
            PracticeSyncZoneContents(manifest: complete.manifest, operations: complete.operations + [
                PracticeSyncStoredOperation(operation: later, address: binding.address(for: later.id), isBaseline: false)
            ]),
            for: binding
        )
    }
    #expect(try destination.clients().isEmpty)
    let existing = try destination.addClient(name: "Robin Example")
    #expect(throws: PracticeBackupError.occupied) {
        try destination.importInitialSyncBaseline(complete, for: binding)
    }
    #expect(try destination.clients() == [existing])
}

@Test func initialSyncInstallsALaterMoveWithItsBaselineInOneTransaction() throws {
    let zone = try #require(TimeZone(identifier: "America/New_York"))
    let first = try AppointmentTime(civilDate: "2026-12-03", minuteOfDay: 540, zone: zone, duration: 60)
    let moved = try AppointmentTime(civilDate: "2026-12-03", minuteOfDay: 660, zone: zone, duration: 60)
    let source = try PracticeStore(inMemoryWith: zone, now: { first.start })
    let client = try source.addClient(name: "Avery Example")
    let slot = try source.addStandingSlot(clientID: client.id, startingAt: first)
    let booked = try source.bookStandingVisit(slotID: slot.id, on: first.start)
    let snapshot = try source.captureInitialSyncSource()
    let binding = initialSyncBinding(for: snapshot)
    let beforeMove = contents(for: snapshot, binding: binding)
    _ = try source.move(appointmentID: booked.id, to: moved)
    let operation = try #require(source.bookingHistory(appointmentID: booked.id).first { $0.kind == .move })
    let entry = try PracticeBookingSyncWire.entry(for: operation, binding: binding)
    let download = PracticeSyncZoneContents(manifest: beforeMove.manifest, operations: beforeMove.operations + [entry])
    let destination = try PracticeStore(inMemoryWith: .gmt, now: { first.start })

    try destination.importInitialSyncBaseline(download, for: binding)
    #expect(try destination.appointments().map(\.id) == [booked.id])
    #expect(try destination.appointments().map(\.time) == [moved])
    #expect(try destination.pendingBookingSyncOperations(for: binding).isEmpty)
}

private func initialSyncBinding(for source: PracticeSyncSource) -> PracticeSyncBinding {
    let account = PracticeSyncAccount(containerIdentifier: "iCloud.dev.slotit.Test",
                                      environment: .development, userRecordName: "FakeAppleID")
    let zone = PracticeSyncZoneID(ownerName: "FakeZoneOwner")
    let generation = PracticeSyncGeneration(number: 1, zone: zone, baseline: source.baseline)
    return PracticeSyncBinding(account: account, practiceID: source.practiceID, generation: generation)
}

private func contents(for source: PracticeSyncSource, binding: PracticeSyncBinding) -> PracticeSyncZoneContents {
    PracticeSyncZoneContents(manifest: PracticeSyncManifest(binding: binding), operations: source.baseline.operations.map {
        PracticeSyncStoredOperation(operation: $0, address: binding.address(for: $0.id), isBaseline: true)
    })
}
