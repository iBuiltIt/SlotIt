#if DEBUG
import Foundation
import SlotItDomain

/// Builds a local fake practice for the isolated prepaid session review. Verification uses no transport.
public enum PracticePrepaidReviewVerification {
    public static func account(for workspaceID: UUID) -> PracticeSyncAccount {
        .init(containerIdentifier: "iCloud.dev.slotit.Verification", environment: .development,
              userRecordName: "FakePrepaidReview-\(workspaceID.uuidString)")
    }

    public static func storeURL(for workspaceID: UUID, in support: URL) throws -> URL {
        func requireType(_ url: URL, _ expected: FileAttributeType) throws {
            guard url.resolvingSymlinksInPath().standardizedFileURL.path == url.standardizedFileURL.path
            else { throw PracticeSyncError.invalidHead }
            do {
                let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
                guard attributes[.type] as? FileAttributeType == expected else { throw PracticeSyncError.invalidHead }
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
                return
            }
        }

        var directory = support.resolvingSymlinksInPath().standardizedFileURL
        for component in ["SlotIt", "Verification", "PrepaidReview", workspaceID.uuidString] {
            directory.append(path: component, directoryHint: .isDirectory)
            try requireType(directory, .typeDirectory)
        }
        let database = directory.appending(path: "Practice.sqlite", directoryHint: .notDirectory)
        for suffix in ["", "-wal", "-shm", "-journal"] {
            try requireType(URL(fileURLWithPath: database.path + suffix), .typeRegular)
        }
        return database
    }

    public static func open(at url: URL, workspaceID: UUID, now: @escaping @Sendable () -> Date = Date.init,
                            beforeOpen: () throws -> Void = {}) throws -> PracticeStore {
        let account = account(for: workspaceID)
        let existing = FileManager.default.fileExists(atPath: url.path)
        if existing {
            let reader = try PracticeStore(reading: url, now: now)
            let state = try reader.syncInitializationStore.initializationState(for: account)
            guard state.acceptedBinding != nil, state.journal == nil else { throw PracticeSyncError.headChanged }
        }
        try beforeOpen()
        let store = try PracticeStore(url: url, initialTimeZone: .gmt, now: now)
        if !existing { try prepare(store, account: account, now: now()) }
        return store
    }

    private static func prepare(_ store: PracticeStore, account: PracticeSyncAccount, now: Date) throws {
        let zone = TimeZone.gmt
        let seed = try PracticeStore(inMemoryWith: zone, now: { now })
        let source = try seed.addClient(name: "Taylor Example")
        let morgan = try seed.addClient(name: "Morgan Example")
        let robin = try seed.addClient(name: "Robin Example")
        let package = GroupPackage(duration: 60, people: 1)
        let plan = SessionPricing.Plan(name: "Example Rates", prices: [.init(duration: 60, people: 1, cents: 8_800)])
        try seed.saveSessionPricing(.init(durations: [60], plans: [plan]), expectedRevisionID: nil)

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        guard let previousDay = calendar.date(byAdding: .day, value: -1, to: now) else { throw ScheduleError.invalidTime }
        let date = AppointmentTime.dayKey(previousDay, in: calendar)
        let offer = try seed.packagePurchaseOffer(for: .personal(source.id))
        guard let receipt = offer.quote(package, sessions: 1, date: date, planID: plan.id) else { throw AttendanceError.invalidEntry }
        try seed.recordPackagePurchase(receipt, for: .personal(source.id))

        // Build the two independent claims, then merge them in memory before installing the verified sample.
        let shared = try seed.captureInitialSyncSource()
        let sharedBinding = binding(for: shared, account: account)
        let first = try PracticeStore(inMemoryWith: zone, now: { now })
        let second = try PracticeStore(inMemoryWith: zone, now: { now.addingTimeInterval(1) })
        for copy in [first, second] {
            try copy.importInitialSyncDownload(.init(binding: sharedBinding, baseline: shared.baseline, laterOperations: []))
        }
        for (copy, client, minute) in [(first, morgan, 540), (second, robin, 660)] {
            try copy.movePackageCredit(from: .personal(source.id), to: client.id, package: package, sessions: 1, expectedBalance: 1)
            let time = try AppointmentTime(civilDate: date, minuteOfDay: minute, zone: zone, duration: 60)
            let visit = try copy.book(clientID: client.id, at: time)
            let actual = client.id == robin.id
                ? try AppointmentTime(civilDate: date, minuteOfDay: minute + 15, zone: zone, duration: 50) : nil
            _ = try copy.recordAttendance(.init(.attended, actual: actual), for: visit)
        }
        let rival = try second.appointments()
        for visit in rival { try first.replayBookingOperations(second.bookingHistory(appointmentID: visit.id)) }
        try first.replayLedgerEntries(second.ledgerHistory())
        let sample = try first.captureInitialSyncSource()
        try store.importInitialSyncDownload(.init(binding: binding(for: sample, account: account), baseline: sample.baseline, laterOperations: []))
    }

    private static func binding(for source: PracticeSyncSource, account: PracticeSyncAccount) -> PracticeSyncBinding {
        .init(account: account, practiceID: source.practiceID,
              generation: .init(number: 1, zone: .init(ownerName: account.userRecordName), baseline: source.baseline))
    }
}
#endif
