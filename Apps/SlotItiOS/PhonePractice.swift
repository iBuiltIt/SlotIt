import Foundation
import SlotItDomain
import SlotItStore
#if DEBUG && SLOTIT_DEVELOPMENT_SYNC
import SlotItSync
#endif

enum PhoneVerificationLoadTiming {
    enum Screen: String {
        case opening, day, clients, history, overview, yearOverview
    }

    private static let isEnabled: Bool = {
        #if DEBUG
        let arguments = ProcessInfo.processInfo.arguments
        return arguments.contains("--local-verification-workspace") && arguments.contains("--measure-verification-loads")
        #else
        return false
        #endif
    }()

    static func begin() -> ContinuousClock.Instant? { isEnabled ? .now : nil }

    static func record(_ screen: Screen, since start: ContinuousClock.Instant?) {
        guard let start else { return }
        let elapsed = start.duration(to: .now).components
        let milliseconds = Double(elapsed.seconds) * 1_000 + Double(elapsed.attoseconds) / 1e15
        let line = "SlotIt verification load \(screen.rawValue) \(milliseconds) ms\n"
        try? FileHandle.standardError.write(contentsOf: Data(line.utf8))
    }
}

@MainActor
final class PhonePractice {
    enum DevelopmentLocation: Codable, Equatable, Sendable {
        case downloaded(originalBinding: PracticeSyncBinding)
        case phoneFirst
        case setupLocal(UUID)
        case setupDownloaded(UUID, originalBinding: PracticeSyncBinding)
    }

    let store: PracticeStore
    let reader: PracticeReader
    let isFake: Bool
    let workspaceSelection: PhonePracticeWorkspaceSelection?
    let developmentLocation: DevelopmentLocation?
    private let clock: @Sendable () -> Date

    var now: Date { clock() }

    var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = store.timeZone
        return calendar
    }

    private init(store: PracticeStore, reader: PracticeReader, isFake: Bool, clock: @escaping @Sendable () -> Date,
                 workspaceSelection: PhonePracticeWorkspaceSelection?, developmentLocation: DevelopmentLocation?) {
        self.store = store
        self.reader = reader
        self.isFake = isFake
        self.clock = clock
        self.workspaceSelection = workspaceSelection
        self.developmentLocation = developmentLocation
    }

    static func open() throws -> PhonePractice {
        #if DEBUG
        guard !PhonePrepaidReviewLaunch.isRequested else { throw PracticeSyncError.invalidHead }
        #endif
        #if DEBUG && SLOTIT_DEVELOPMENT_SYNC
        if let workspace = try selectedDevelopmentSetupWorkspace() { return try openDevelopmentSetupLocal(workspace) }
        #endif
        let support = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                  appropriateFor: nil, create: true)
        let root = support.appending(path: "SlotIt", directoryHint: .isDirectory)
        #if DEBUG
        if let index = ProcessInfo.processInfo.arguments.firstIndex(of: "--local-verification-workspace") {
            let arguments = ProcessInfo.processInfo.arguments
            let next = index + 1
            guard arguments.indices.contains(next), let id = UUID(uuidString: arguments[next]) else {
                throw ScheduleError.invalidReference
            }
            let directory = root.appending(path: "Verification", directoryHint: .isDirectory)
                .appending(path: id.uuidString, directoryHint: .isDirectory)
            return try openLocal(in: directory)
        }
        if let fixture = try PhoneVerificationPractice.selected() {
            let directory = root.appending(path: "Verification", directoryHint: .isDirectory)
                .appending(path: fixture.workspace, directoryHint: .isDirectory)
            let practice = try open(in: directory, zone: fixture.zone, isFake: true, clock: fixture.clock)
            try fixture.prepare(practice.store, in: directory)
            return practice
        }
        #endif
        return try openLocal(in: root.appending(path: "Practice", directoryHint: .isDirectory))
    }

    #if DEBUG
    static func openPrepaidReview(_ launch: PhonePrepaidReviewLaunch,
                                  clock: @escaping @Sendable () -> Date = Date.init) throws
        -> (PhonePractice, PhonePrepaidReviewScope) {
        let url = try launch.storeURL()
        let store = try PracticePrepaidReviewVerification.open(at: url, workspaceID: launch.workspaceID, scenario: launch.scenario, now: clock) {
            let files = FileManager.default
            let directory = url.deletingLastPathComponent()
            let protection: [FileAttributeKey: Any] = [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
            try files.createDirectory(at: directory, withIntermediateDirectories: true, attributes: protection)
            try files.setAttributes(protection, ofItemAtPath: directory.path)
            for suffix in ["", "-wal", "-shm", "-journal"] where files.fileExists(atPath: url.path + suffix) {
                try files.setAttributes(protection, ofItemAtPath: url.path + suffix)
            }
        }
        guard let binding = try store.syncInitializationStore.initializationState(for: launch.account).acceptedBinding,
              binding.account == launch.account else { throw PracticeSyncError.wrongAccount }
        let reader = try PracticeReader(url: url, now: clock)
        let practice = PhonePractice(store: store, reader: reader, isFake: true, clock: clock,
                                     workspaceSelection: nil, developmentLocation: nil)
        return (practice, PhonePrepaidReviewScope(binding: binding, workspaceID: launch.workspaceID, scenario: launch.scenario))
    }
    #endif

    func day(on date: Date, includesVisitDetails: Bool = true) async throws -> PhoneDay {
        let calendar = calendar
        return try await reader.read { store in
            try PhoneDay.read(date, calendar: calendar, from: store, includesVisitDetails: includesVisitDetails)
        }
    }

    private static func openLocal(in directory: URL) throws -> PhonePractice {
        let selection = PhonePracticeWorkspaceSelection(file: directory.appending(path: "Selection.json"))
        return try open(in: directory, zone: .current, isFake: false, clock: Date.init, workspaceSelection: selection)
    }

    private static func open(in directory: URL, zone: TimeZone, isFake: Bool,
                             clock: @escaping @Sendable () -> Date,
                             workspaceSelection: PhonePracticeWorkspaceSelection? = nil,
                             developmentLocation: DevelopmentLocation? = nil,
                             downloadedBinding: PracticeSyncBinding? = nil,
                             download: PracticeSyncDownload? = nil,
                             includesSoloAttendanceChoices: Bool = false,
                             includesFirstSoloPrepaidAttendance: Bool = false,
                             allowsNoShowOnConcurrentStandaloneMove: Bool = false,
                             includesSequentialNoShowClear: Bool = false,
                             includesScopedRecurringPlanRoots: Bool = false,
                             includesSessionPricing: Bool = false) throws -> PhonePractice {
        let files = FileManager.default
        let protection: [FileAttributeKey: Any] = [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
        try files.createDirectory(at: directory, withIntermediateDirectories: true, attributes: protection)
        try files.setAttributes(protection, ofItemAtPath: directory.path)
        let url = directory.appending(path: "practice.sqlite", directoryHint: .notDirectory)
        for suffix in ["", "-wal", "-shm", "-journal"] where files.fileExists(atPath: url.path + suffix) {
            try files.setAttributes(protection, ofItemAtPath: url.path + suffix)
        }
        let store = try PracticeStore(url: url, initialTimeZone: zone, now: clock)
        if let binding = downloadedBinding {
            let state = try store.syncInitializationStore.initializationState(for: binding.account)
            if state.acceptedBinding == nil, let download {
                try store.importInitialSyncDownload(download, includesSoloAttendanceChoices: includesSoloAttendanceChoices,
                    includesFirstSoloPrepaidAttendance: includesFirstSoloPrepaidAttendance,
                    allowsNoShowOnConcurrentStandaloneMove: allowsNoShowOnConcurrentStandaloneMove,
                    includesSequentialNoShowClear: includesSequentialNoShowClear,
                    includesScopedRecurringPlanRoots: includesScopedRecurringPlanRoots,
                    includesSessionPricing: includesSessionPricing)
            } else if state.acceptedBinding != binding {
                throw PracticeSyncError.headChanged
            }
        }
        let reader = try PracticeReader(url: url, now: clock)
        return PhonePractice(store: store, reader: reader, isFake: isFake, clock: clock,
                             workspaceSelection: workspaceSelection, developmentLocation: developmentLocation)
    }

    #if DEBUG && SLOTIT_DEVELOPMENT_SYNC
    private static let developmentSetupDefaultsKey = "opensDevelopmentSetupWorkspace"

    private static let developmentSetupSelection: Result<PhoneSetupDevelopmentWorkspace?, any Error> = Result {
        let arguments = ProcessInfo.processInfo.arguments
        if let index = arguments.firstIndex(of: "--development-setup-workspace") {
            let argument = arguments.index(after: index)
            guard arguments.indices.contains(argument), let id = UUID(uuidString: arguments[argument]) else {
                throw ScheduleError.invalidReference
            }
            return PhoneSetupDevelopmentWorkspace(id: id)
        }
        if arguments.contains("--development-sync") || arguments.contains("--fake-practice") {
            UserDefaults.standard.removeObject(forKey: developmentSetupDefaultsKey)
            return nil
        }
        guard !arguments.contains("--local-verification-workspace"),
              let saved = UserDefaults.standard.string(forKey: developmentSetupDefaultsKey), let id = UUID(uuidString: saved)
        else { return nil }
        return PhoneSetupDevelopmentWorkspace(id: id)
    }

    static var requestsDevelopmentSetup: Bool {
        switch developmentSetupSelection {
        case .success(let workspace): workspace != nil
        case .failure: true
        }
    }

    static func selectedDevelopmentSetupWorkspace() throws -> PhoneSetupDevelopmentWorkspace? {
        try developmentSetupSelection.get()
    }

    static func openDevelopmentSetupLocal(_ workspace: PhoneSetupDevelopmentWorkspace) throws -> PhonePractice {
        let directory = workspace.practiceDirectory
        try validateDevelopmentSetupDirectories(workspace, through: directory)
        _ = try developmentDatabaseExists(in: directory)
        let selection = PhonePracticeWorkspaceSelection(file: workspace.directory.appending(path: "Selection.json"),
            allowedDevelopmentContainer: DevelopmentPracticeSyncSession.containerIdentifier)
        let practice = try open(in: directory, zone: .current, isFake: true, clock: Date.init,
                                workspaceSelection: selection, developmentLocation: .setupLocal(workspace.id))
        UserDefaults.standard.set(workspace.id.uuidString, forKey: developmentSetupDefaultsKey)
        return practice
    }

    static func openDevelopmentCopy(binding: PracticeSyncBinding, download: PracticeSyncDownload? = nil,
                                    setupWorkspace: PhoneSetupDevelopmentWorkspace? = nil) throws -> PhonePractice {
        guard let download else {
            guard let reopened = try reopenDownloadedDevelopmentCopy(original: binding, selected: binding, setupWorkspace: setupWorkspace),
                  reopened.binding == binding else { throw PracticeSyncError.headChanged }
            return reopened.practice
        }
        guard download.binding == binding else { throw PracticeSyncError.headChanged }
        let directory = try downloadedDevelopmentDirectory(for: binding, setupWorkspace: setupWorkspace)
        _ = try developmentDatabaseExists(in: directory)
        return try open(in: directory, zone: .current, isFake: true, clock: Date.init,
                        developmentLocation: downloadLocation(original: binding, setupWorkspace: setupWorkspace),
                        downloadedBinding: binding, download: download, includesSoloAttendanceChoices: true,
                        includesFirstSoloPrepaidAttendance: DevelopmentSyncHost.includesFirstSoloPrepaidAttendance,
                        allowsNoShowOnConcurrentStandaloneMove: DevelopmentSyncHost.includesMovedVisitComparisons,
                        includesSequentialNoShowClear: DevelopmentSyncHost.includesSequentialNoShowClear,
                        includesScopedRecurringPlanRoots: DevelopmentSyncHost.includesScopedRecurringPlanRoots,
                        includesSessionPricing: DevelopmentSyncHost.includesSessionPricing)
    }

    static func openDevelopmentSample(_ sample: PhoneDevelopmentFirstConnection.Sample,
                                      location: DevelopmentLocation = .phoneFirst) -> PhonePractice {
        PhonePractice(store: sample.store, reader: sample.reader, isFake: true, clock: Date.init,
                      workspaceSelection: nil, developmentLocation: location)
    }

    static func reopenDownloadedDevelopmentCopy(original: PracticeSyncBinding, selected: PracticeSyncBinding,
                                                  setupWorkspace: PhoneSetupDevelopmentWorkspace? = nil) throws
        -> (practice: PhonePractice, binding: PracticeSyncBinding)? {
        try requireSuccessor(selected, of: original)
        let directory = try downloadedDevelopmentDirectory(for: original, setupWorkspace: setupWorkspace)
        guard try developmentDatabaseExists(in: directory) else { return nil }
        let practice = try open(in: directory, zone: .current, isFake: true, clock: Date.init,
                                developmentLocation: downloadLocation(original: original, setupWorkspace: setupWorkspace))
        return (practice, try acceptedDevelopmentBinding(in: practice.store, selected: selected))
    }

    private static func downloadLocation(original: PracticeSyncBinding, setupWorkspace: PhoneSetupDevelopmentWorkspace?)
        -> DevelopmentLocation {
        if let setupWorkspace { return .setupDownloaded(setupWorkspace.id, originalBinding: original) }
        return .downloaded(originalBinding: original)
    }

    static func acceptedDevelopmentBinding(in store: PracticeStore, selected: PracticeSyncBinding) throws -> PracticeSyncBinding {
        let state = try store.syncInitializationStore.initializationState(for: selected.account)
        guard let binding = state.acceptedBinding, state.journal == nil else { throw PracticeSyncError.headChanged }
        try requireSuccessor(binding, of: selected)
        return binding
    }

    private static func requireSuccessor(_ binding: PracticeSyncBinding, of selected: PracticeSyncBinding) throws {
        guard binding.account == selected.account else { throw PracticeSyncError.wrongAccount }
        guard binding.practiceID == selected.practiceID else { throw PracticeSyncError.wrongPractice }
        try validateDevelopmentBinding(selected)
        try validateDevelopmentBinding(binding)
        guard binding == selected || (binding.generation.number > selected.generation.number &&
                                     binding.generation.zone != selected.generation.zone) else { throw PracticeSyncError.headChanged }
    }

    private static func downloadedDevelopmentDirectory(for binding: PracticeSyncBinding,
                                                       setupWorkspace: PhoneSetupDevelopmentWorkspace?) throws -> URL {
        try validateDevelopmentBinding(binding)
        let root = setupWorkspace?.directory.appending(path: "CloudCopies", directoryHint: .isDirectory) ?? DevelopmentSyncHost.directory
        let directory = root.appending(path: binding.generation.zone.zoneName, directoryHint: .isDirectory)
        if let setupWorkspace { try validateDevelopmentSetupDirectories(setupWorkspace, through: directory) }
        return directory
    }

    private static func validateDevelopmentSetupDirectories(_ workspace: PhoneSetupDevelopmentWorkspace, through directory: URL) throws {
        var path = directory
        let verificationRoot = workspace.directory.deletingLastPathComponent().path
        guard path.path.hasPrefix(verificationRoot + "/") else { throw PracticeSyncError.invalidHead }
        while path.path != verificationRoot {
            if let type = try typeOfDevelopmentItem(path), type != .typeDirectory { throw PracticeSyncError.invalidHead }
            path.deleteLastPathComponent()
        }
    }

    private static func validateDevelopmentBinding(_ binding: PracticeSyncBinding) throws {
        let account = binding.account
        let generation = binding.generation
        guard account.environment == .development, account.containerIdentifier == DevelopmentPracticeSyncSession.containerIdentifier,
              !account.userRecordName.isEmpty, account.userRecordName == generation.zone.ownerName else {
            throw PracticeSyncError.wrongAccount
        }
        let name = generation.zone.zoneName
        guard generation.number > 0, let id = UUID(uuidString: String(name.suffix(36))),
              PracticeSyncZoneID(ownerName: account.userRecordName, id: id).zoneName == name else {
            throw PracticeSyncError.invalidHead
        }
    }

    private static func developmentDatabaseExists(in directory: URL) throws -> Bool {
        guard let directoryType = try typeOfDevelopmentItem(directory) else { return false }
        guard directoryType == .typeDirectory else { throw PracticeSyncError.invalidHead }
        let database = directory.appending(path: "practice.sqlite", directoryHint: .notDirectory)
        let databaseType = try typeOfDevelopmentItem(database)
        guard databaseType == nil || databaseType == .typeRegular else { throw PracticeSyncError.invalidHead }
        for suffix in ["-wal", "-shm", "-journal"] {
            let url = URL(fileURLWithPath: database.path + suffix)
            if let type = try typeOfDevelopmentItem(url), type != .typeRegular { throw PracticeSyncError.invalidHead }
        }
        return databaseType != nil
    }

    private static func typeOfDevelopmentItem(_ url: URL) throws -> FileAttributeType? {
        do { return try FileManager.default.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile { return nil }
    }
    #endif
}

#if DEBUG
private struct PhoneVerificationPractice {
    private static let enabledKey = "opensFakePractice"
    private static let zone = TimeZone(identifier: "America/New_York") ?? .gmt

    let workspace: String
    let clock: @Sendable () -> Date
    var includesPricing = false
    var zone: TimeZone { Self.zone }

    static func selected() throws -> Self? {
        let arguments = ProcessInfo.processInfo.arguments
        let preferences = UserDefaults.standard
        guard arguments.contains("--fake-practice") else {
            return preferences.bool(forKey: enabledKey) ? Self(workspace: "Tryout", clock: Date.init) : nil
        }

        let workspace: String
        if let index = arguments.firstIndex(of: "--verification-workspace") {
            let next = arguments.index(after: index)
            guard arguments.indices.contains(next), let id = UUID(uuidString: arguments[next]) else {
                throw ScheduleError.invalidReference
            }
            workspace = id.uuidString
        } else {
            workspace = "Tryout"
        }

        let clock: @Sendable () -> Date
        if let index = arguments.firstIndex(of: "--verification-date") {
            let next = arguments.index(after: index)
            guard arguments.indices.contains(next) else { throw ScheduleError.invalidTime }
            let noon = try AppointmentTime(civilDate: arguments[next], minuteOfDay: 720, zone: zone, duration: 1).start
            clock = { noon }
        } else {
            clock = Date.init
        }
        if workspace == "Tryout" {
            preferences.set(true, forKey: enabledKey)
        }
        return Self(workspace: workspace, clock: clock,
                    includesPricing: workspace != "Tryout" && arguments.contains("--verification-pricing"))
    }

    func prepare(_ store: PracticeStore, in directory: URL) throws {
        let marker = directory.appending(path: "sample-ready", directoryHint: .notDirectory)
        guard !FileManager.default.fileExists(atPath: marker.path) else { return }

        let existingNames = Set(try store.clients().map(\.name))
        for name in ["Avery Example", "Robin Example", "Sam Example"] where !existingNames.contains(name) {
            try store.addClient(name: name)
        }
        for weekday in 1...7 {
            try store.setPracticeHours(weekday: weekday, windows: [540..<1080])
        }
        if includesPricing, try store.sessionPricing().revisionID == nil {
            let plan = SessionPricing.Plan(name: "Example Rates", prices: [
                .init(duration: 60, people: 1, cents: 6_000),
                .init(duration: 60, people: 2, cents: 9_000),
                .init(duration: 60, people: 3, cents: 12_000),
            ])
            let pricing = SessionPricing(durations: [60], maximumPeople: 3, plans: [plan], defaultPlanID: plan.id)
            _ = try store.saveSessionPricing(pricing, expectedRevisionID: nil)
        }
        try Data().write(to: marker, options: .atomic)
    }
}
#endif
