#if DEBUG
import Foundation
import SlotItDomain

/// Builds a local fake practice for the isolated prepaid session review. Verification uses no transport.
public enum PracticePrepaidReviewVerification {
    public enum Scenario: Equatable, Sendable {
        case transfer
        case direct

        public static let transferFlag = "--review-development-prepaid-session"
        public static let directFlag = "--review-development-direct-prepaid-session"

        public static func isRequested(in arguments: [String]) -> Bool {
            arguments.contains(transferFlag) || arguments.contains(directFlag)
        }

        public static func selection(in arguments: [String]) -> (workspaceID: UUID, scenario: Self)? {
            let flags = arguments.indices.filter { arguments[$0] == transferFlag || arguments[$0] == directFlag }
            guard flags.count == 1, let index = flags.first, arguments.indices.contains(index + 1),
                  let id = UUID(uuidString: arguments[index + 1]) else { return nil }
            return (id, arguments[index] == directFlag ? .direct : .transfer)
        }
    }

    public enum Review: Equatable, Sendable {
        case transfer(BoundPersonalTransferConflictReview)
        case direct(BoundDirectPrepaidConflictReview)
        case reuse(BoundGroupAssignmentReuseConflictReview)

        public var claims: [(visitID: UUID, clientID: UUID, decision: AttendanceDecision)] {
            switch self {
            case .transfer(let review):
                review.review.claims.map { ($0.evidence.visitID, $0.clientID, $0.decision) }
            case .direct(let review):
                review.claims.map { ($0.visitID, review.clientID, $0.decision) }
            case .reuse(let review):
                review.claims.map { ($0.visitID, review.clientID, $0.decision) }
            }
        }
    }

    public static func account(for workspaceID: UUID, scenario: Scenario = .transfer) -> PracticeSyncAccount {
        let prefix = scenario == .direct ? "FakeDirectPrepaidReview-" : "FakePrepaidReview-"
        return .init(containerIdentifier: "iCloud.dev.slotit.Verification", environment: .development,
                     userRecordName: prefix + workspaceID.uuidString)
    }

    public static func review(for visitID: UUID, expectedBookingHeads: Set<UUID>, workspaceID: UUID,
                              scenario: Scenario, binding: PracticeSyncBinding, in store: PracticeStore) throws -> Review? {
        guard binding.account == account(for: workspaceID, scenario: scenario) else { throw PracticeSyncError.wrongAccount }
        switch scenario {
        case .transfer:
            return try store.reviewPersonalTransferConflict(for: visitID, expectedBookingHeads: expectedBookingHeads,
                                                           binding: binding).map(Review.transfer)
        case .direct:
            return try store.reviewDirectPrepaidConflict(for: visitID, expectedBookingHeads: expectedBookingHeads,
                                                         binding: binding).map(Review.direct)
        }
    }

    public static func save(_ review: Review, keeping visitID: UUID, id: UUID, workspaceID: UUID,
                            scenario: Scenario, in store: PracticeStore) throws {
        let account = account(for: workspaceID, scenario: scenario)
        switch (scenario, review) {
        case (.transfer, .transfer(let bound)):
            guard bound.binding.account == account else { throw PracticeSyncError.wrongAccount }
            _ = try store.settlePersonalTransferConflict(bound, keeping: visitID, id: id)
        case (.direct, .direct(let bound)):
            guard bound.binding.account == account else { throw PracticeSyncError.wrongAccount }
            _ = try store.settleDirectPrepaidConflict(bound, keeping: visitID, id: id)
        default:
            throw PracticeSyncError.wrongAccount
        }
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

    public static func open(at url: URL, workspaceID: UUID, scenario: Scenario = .transfer,
                            now: @escaping @Sendable () -> Date = Date.init, beforeOpen: () throws -> Void = {}) throws -> PracticeStore {
        let account = account(for: workspaceID, scenario: scenario)
        let existing = FileManager.default.fileExists(atPath: url.path)
        if existing {
            let reader = try PracticeStore(reading: url, now: now)
            let state = try reader.syncInitializationStore.initializationState(for: account)
            guard state.acceptedBinding != nil, state.journal == nil else { throw PracticeSyncError.headChanged }
        }
        try beforeOpen()
        let store = try PracticeStore(url: url, initialTimeZone: .gmt, now: now)
        if !existing { try prepare(store, account: account, scenario: scenario, now: now()) }
        return store
    }

    private static func prepare(_ store: PracticeStore, account: PracticeSyncAccount, scenario: Scenario, now: Date) throws {
        let zone = TimeZone.gmt
        let seed = try PracticeStore(inMemoryWith: zone, now: { now })
        let source = try seed.addClient(name: "Taylor Example")
        let package = GroupPackage(duration: 60, people: 1)
        let plan = SessionPricing.Plan(name: "Example Rates", prices: [.init(duration: 60, people: 1, cents: 8_800)])
        try seed.saveSessionPricing(.init(durations: [60], plans: [plan]), expectedRevisionID: nil)

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        guard let previousDay = calendar.date(byAdding: .day, value: -1, to: now) else { throw ScheduleError.invalidTime }
        let date = AppointmentTime.dayKey(previousDay, in: calendar)
        let offer = try seed.packagePurchaseOffer(for: .personal(source.id))
        guard let receipt = offer.quote(package, sessions: 1, date: date, planID: plan.id) else { throw AttendanceError.invalidEntry }
        let purchaseID = UUID()
        try seed.recordPackagePurchase(receipt, for: .personal(source.id), id: purchaseID)
        if scenario == .direct {
            try prepareDirectClaims(store, baseline: seed.captureInitialSyncSource(), account: account, clientID: source.id,
                                    purchaseID: purchaseID, date: date, now: now)
            return
        }

        let morgan = try seed.addClient(name: "Morgan Example")
        let robin = try seed.addClient(name: "Robin Example")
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

    private static func prepareDirectClaims(_ store: PracticeStore, baseline: PracticeSyncSource, account: PracticeSyncAccount,
                                            clientID: UUID, purchaseID: UUID, date: String, now: Date) throws {
        let binding = binding(for: baseline, account: account)
        let download = PracticeSyncDownload(binding: binding, baseline: baseline.baseline, laterOperations: [])
        let first = try PracticeStore(inMemoryWith: .gmt, now: { now })
        let second = try PracticeStore(inMemoryWith: .gmt, now: { now })
        for copy in [first, second] { try copy.importInitialSyncDownload(download) }
        let visits = try [540, 660].map { minute in
            try first.book(clientID: clientID, at: AppointmentTime(civilDate: date, minuteOfDay: minute, zone: .gmt, duration: 60))
        }
        let creates = try first.pendingBookingSyncOperations(for: binding)
        let byVisit = Dictionary(uniqueKeysWithValues: try creates.map { (try PracticeBookingSyncWire.booking($0).appointmentID, $0) })
        let receipts = try zip([first, second], visits).map { author, visit in
            try author.applyReceivedPracticeSyncOperations(creates, for: binding)
            let id = UUID()
            try author.recordAttendance(.init(.attended), appointmentID: visit.id, id: id)
            return try author.db.read { db in
                guard let booking = byVisit[visit.id], let paid = try PracticeLedgerSyncWire.stored(id, in: db),
                      let purchase = try PracticeLedgerSyncWire.stored(purchaseID, in: db)
                else { throw PracticeSyncError.sourceChanged }
                return try PracticeSoloPrepaidAttendanceSyncWire.envelope(id: id, ledgerPayload: paid.payload,
                    bookingCreate: booking, purchase: purchase, for: binding)
            }
        }
        try store.importInitialSyncDownload(download)
        try store.applyReceivedPracticeSyncOperations(creates, for: binding)
        guard try store.applyReceivedFirstSoloPrepaidAttendanceSyncOperations(receipts, for: binding) == 2
        else { throw PracticeSyncError.sourceChanged }
    }

    private static func binding(for source: PracticeSyncSource, account: PracticeSyncAccount) -> PracticeSyncBinding {
        .init(account: account, practiceID: source.practiceID,
              generation: .init(number: 1, zone: .init(ownerName: account.userRecordName), baseline: source.baseline))
    }
}
#endif
