#if (DEBUG && SLOTIT_DEVELOPMENT_SYNC) || SLOTIT_CUSTOMER_SYNC
import AppKit
import SlotItDomain
import SlotItStore
import SlotItSync
import SwiftUI

struct MacDevelopmentTrial: View {
    let profileDraftGuard: ProfileDraftGuard
    @Binding var checkedStartupSettings: Bool
    @Binding var practice: CalendarPractice?
    @Binding var openAttempt: Int
    @State private var sync = DevelopmentSyncHost()
    @State private var initialized = false
    @State private var resetFailed = false
    @State private var usesLegacyWorkspace = false
    @State private var hasSeparateWorkspace = false
    @State private var choosing = false
    @State private var cloudChoice: PracticeSyncBinding?
    @State private var canCreatePractice = false
    @State private var publishOnOpen = false
    @State private var askingToPublish = false
    @State private var openedWorkspace: MacDevelopmentPracticeAdoption.Opened?
    @State private var attemptedReplacement: PracticeSyncBinding?
    @State private var showingReplacementBackup = false
    @State private var confirmingStartOver: PracticeSyncBinding?
    @State private var showingRecurringEndDates = false
    @State private var restoreReview: RestoreReview?
    @State private var pricingReview: PricingReview?
    @State private var reverifiedThisActivation = false
    @State private var pendingActivationSync: PracticeSyncBinding?
    @Environment(\.scenePhase) private var scenePhase
    private let ownerPractice = DevelopmentSyncHost.usesSharedPracticeSetup

    private var requestsTrialPublication: Bool {
        DevelopmentSyncHost.deployment.environment == .development
            && ProcessInfo.processInfo.arguments.contains("--publish-development-practice")
    }

    private static let localReset = Result<Void, any Error> {
        guard DevelopmentSyncHost.opensOwnerPractice,
              ProcessInfo.processInfo.arguments.contains("--reset-owner-practice") else { return }
        do { try FileManager.default.removeItem(at: DevelopmentSyncHost.directory) }
        catch let error as CocoaError where error.code == .fileNoSuchFile { }
    }

    private enum RestoreAction: Equatable {
        case resume, abort

        var title: String {
            switch self {
            case .resume: "Continue Replacement"
            case .abort: "Cancel Replacement"
            }
        }
    }

    private struct RestoreReview: Equatable {
        let action: RestoreAction
        let source: PracticeSyncBinding
        let attemptID: UUID
    }

    private struct PricingReview: Identifiable {
        let review: SessionPricingConflictReview
        let binding: PracticeSyncBinding
        var id: PracticeSyncZoneID { binding.generation.zone }
    }

    var body: some View {
        workspaceWithSyncObservers
        .onChange(of: sync.access?.account) {
            if sync.access == nil {
                showingRecurringEndDates = false
                forgetWorkspace()
                if scenePhase == .active { checkCloudOnActivation() }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            reverifiedThisActivation = false
            checkCloudOnActivation()
        }
        .onChange(of: sync.session.replacementRequired) { considerReplacement() }
        .onChange(of: sync.session.isBusy) {
            considerReplacement()
            syncAfterActivationIfReady()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            pendingActivationSync = nil
        }
        .onChange(of: choosing) { considerReplacement() }
        .onChange(of: showingReplacementBackup) { considerReplacement() }
        .onChange(of: restoreReview) { considerReplacement() }
    }

    private var workspaceWithSyncObservers: some View {
        restoreViews
        .confirmationDialog(ownerPractice ? "Connect this practice to iCloud?" : "Publish the sample practice to iCloud?",
                            isPresented: $askingToPublish, titleVisibility: .visible) {
            Button(ownerPractice ? "Connect to iCloud" : "Publish Sample Practice") { Task { await connectOrPublish(allowPublish: true) } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(ownerPractice ? "Open SlotIt on your iPhone with the same Apple Account to use this practice."
                 : "The signed iPhone build can open this practice using the same iCloud account.")
        }
        .task {
            guard !initialized else { return }
            initialized = true
            if case .failure = Self.localReset {
                resetFailed = true
                return
            }
            await verify()
        }
        .task(id: practice.map(ObjectIdentifier.init)) {
            if usesLegacyWorkspace, practice != nil {
                await connectOrPublish(allowPublish: publishOnOpen || requestsTrialPublication)
            }
        }
        .onChange(of: practice?.appointments) { sync.localEditCommitted() }
        .onChange(of: practice?.groups) { sync.localEditCommitted() }
        .onChange(of: practice?.ledgerRevision) { sync.localEditCommitted() }
        .onChange(of: practice?.clientProfileRevisions) {
            if DevelopmentSyncHost.includesClientProfiles { sync.localEditCommitted() }
        }
        .onChange(of: practice?.visitPlanningRevision) {
            if DevelopmentSyncHost.includesDatedBlackouts || DevelopmentSyncHost.includesSessionAttention {
                sync.localEditCommitted()
            }
        }
        .onChange(of: practice?.pricingSettingsRevision) {
            if DevelopmentSyncHost.includesSessionPricing { sync.localEditCommitted() }
        }
        .onChange(of: sync.revision) {
            practice?.refreshAfterSessionBookingEdit(refreshingBlackouts: true)
            practice?.refreshPackageBalances()
            if DevelopmentSyncHost.includesSessionPricing { practice?.refreshDevelopmentPricingSettings() }
            if DevelopmentSyncHost.includesClientProfiles {
                Task {
                    await practice?.refreshDevelopmentClientProfiles()
                    await practice?.refreshDevelopmentSchedulesAndGroups()
                }
            }
        }
    }

    @ViewBuilder
    private var workspace: some View {
        Group {
            if resetFailed {
                ContentUnavailableView("Couldn’t clear this Mac’s copy", systemImage: "exclamationmark.triangle",
                                       description: Text("Quit SlotIt and try the clean launch again."))
            } else if sync.access != nil, usesLegacyWorkspace || practice != nil {
                CalendarWindow(profileDraftGuard: profileDraftGuard, checkedStartupSettings: $checkedStartupSettings,
                               practice: $practice, openAttempt: $openAttempt)
                    .environment(sync)
                    .environment(\.attendanceMoveTrialAccess, attendanceMoveTrialAccess)
                    .environment(\.soloAttendanceTrial, soloAttendanceTrial)
                    .environment(\.sessionNoteComparisonAccess, noteComparisonAccess)
                    .environment(\.requiresVerifiedSessionNoteEditing, DevelopmentSyncHost.includesSessionNotes)
                    .id(sync.cachedBinding?.generation.zone.zoneName)
                    .disabled(sync.editsPaused)
            } else {
                ContentUnavailableView {
                    Label(ownerPractice ? "Set Up SlotIt" : "Development Practice", systemImage: "icloud")
                } description: {
                    if ownerPractice {
                        if cloudChoice != nil {
                            Text("You already have a practice in iCloud. Starting over erases your current practice and replaces it with an empty one on all your devices.")
                        } else if canCreatePractice {
                            Text("Use the same Apple Account on your iPhone to open this practice.")
                        } else if choosing {
                            Text("Checking for your practice in iCloud…")
                        }
                    } else if cloudChoice != nil && hasSeparateWorkspace {
                        Text("Opening the iCloud sample keeps this Mac’s sample in its own local copy.")
                    } else {
                        Text("Open a sample practice to check iCloud sync.")
                    }
                } actions: {
                    if sync.access == nil {
                        Button("Verify iCloud Account") { Task { await verify() } }
                    } else {
                        if let cloudChoice {
                            Button(ownerPractice ? "Sync Existing Practice" : "Open iCloud Sample") { Task { await adopt(cloudChoice) } }
                            if ownerPractice {
                                Button("Restore Backup…") { showingReplacementBackup = true }
                                Button("Start Over…", role: .destructive) { confirmingStartOver = cloudChoice }
                            }
                        } else if ownerPractice, canCreatePractice {
                            Button(hasSeparateWorkspace ? "Connect This Practice" : "Create Practice") {
                                publishOnOpen = true
                                openLegacy()
                            }
                        } else {
                            Button("Check iCloud Again") { Task { await verify() } }
                        }
                        if !ownerPractice {
                            Button(hasSeparateWorkspace ? "Keep This Mac Sample" : "Create Mac Sample", action: openLegacy)
                        }
                    }
                }
                .disabled(choosing)
            }
        }
    }

    private var attendanceMoveTrialAccess: AttendanceMoveTrialAccess? {
        guard let practice else { return nil }
        return sync.attendanceMoveTrialAccess(in: practice.store) {
            scenePhase == .active && !choosing && !showingReplacementBackup && restoreReview == nil
        }
    }

    private var soloAttendanceTrial: SoloAttendanceTrial {
        guard DevelopmentSyncHost.includesSoloAttendanceChoices else { return .ordinary }
        guard let practice else { return .scoped(nil) }
        return sync.soloAttendanceTrial(in: practice.store) {
            scenePhase == .active && !choosing && !showingReplacementBackup && restoreReview == nil
        }
    }

    private var noteComparisonAccess: SessionNoteComparisonAccess? {
        guard let practice else { return nil }
        return sync.noteComparisonAccess(in: practice.store, reader: practice.reader) {
            scenePhase == .active && !choosing && !showingReplacementBackup && restoreReview == nil
        }
    }

    private var recurringEndDateAccess: RecurringAttendeeStopInventoryAccess? {
        guard DevelopmentSyncHost.includesRecurringEndDateReview, let practice else { return nil }
        return sync.recurringAttendeeStopInventoryAccess(in: practice.store) {
            scenePhase == .active && !choosing && !showingReplacementBackup && restoreReview == nil
        }
    }

    private var syncBar: some View {
        HStack {
            Text(sync.statusMessage).font(.callout)
            Spacer()
            if sync.access != nil, practice != nil {
                if sync.cachedBinding == nil {
                    Button(ownerPractice ? "Connect to iCloud…" : "Publish Sample Practice…") { askingToPublish = true }
                        .disabled(sync.session.isBusy || choosing)
                } else if let target = sync.session.replacementRequired {
                    Button("Open Restored Practice") { Task { await installReplacement(target) } }
                        .disabled(sync.session.isBusy || choosing)
                } else if sync.editsPaused {
                    Button("Continue Replacement…") { Task { await reviewRestoreAction(.resume) } }
                        .disabled(sync.session.isBusy || choosing)
                    Button("Cancel Replacement…") { Task { await reviewRestoreAction(.abort) } }
                        .disabled(sync.session.isBusy || choosing)
                } else {
                    if let conflict = pendingPricingReview {
                        Button("Review Pricing Conflict…") { pricingReview = conflict }
                            .disabled(sync.session.isBusy || choosing)
                    }
                    if let store = practice?.store, let reviewed = sync.reviewPendingSessionPricing(in: store) {
                        Button("Share Pricing Settings") { Task { await sync.shareSessionPricing(reviewed, in: store) } }
                            .disabled(sync.session.isBusy || choosing)
                    }
                    if let practice, let binding = sync.cachedBinding, let access = sync.access {
                        let canReview = {
                            scenePhase == .active && !choosing && !sync.session.isBusy
                                && sync.session.canPresentLocalReview(in: practice.store, binding: binding, access: access)
                        }
                        let verify = { try sync.session.verifyLocalAccess(access) }
                        let revision = sync.revision + practice.visitPlanningRevision
                        ScheduleConflictButton(store: practice.store, reader: practice.reader,
                            revision: revision, isAvailable: canReview, verify: verify, didSave: {
                                practice.visitPlanningChanged()
                                Task { await practice.refreshDevelopmentSchedulesAndGroups() }
                                sync.localEditCommitted()
                            })
                        BillingPolicyConflictButton(store: practice.store, reader: practice.reader,
                            revision: revision, isAvailable: canReview, verify: verify, didSave: {
                                practice.refreshPackageBalances()
                                practice.visitPlanningChanged()
                                sync.localEditCommitted()
                            })
                        GroupCreditAssignmentReviewButton(store: practice.store, reader: practice.reader,
                            revision: revision, isAvailable: canReview, verify: verify, didSave: {
                                practice.refreshPackageBalances()
                                practice.visitPlanningChanged()
                                sync.localEditCommitted()
                            })
                        GroupOwnerEligibilityReviewButton(store: practice.store, reader: practice.reader,
                            revision: revision, isAvailable: canReview, verify: verify, didSave: {
                                practice.visitPlanningChanged()
                                Task {
                                    await practice.refreshDevelopmentClientProfiles()
                                    await practice.refreshDevelopmentSchedulesAndGroups()
                                }
                                sync.localEditCommitted()
                            })
                    }
                    if recurringEndDateAccess != nil {
                        Button("Review End Dates…") { showingRecurringEndDates = true }
                            .disabled(sync.session.isBusy)
                    }
                    Button(ownerPractice ? "Restore on All Devices…" : "Review Restore Backup…") { showingReplacementBackup = true }
                        .disabled(openedWorkspace == nil || sync.editsPaused || choosing)
                    Button("Sync Now") { Task { await sync.syncNow() } }.disabled(sync.session.isBusy)
                }
            }
        }
        .padding()
        .background(.regularMaterial)
    }

    private var pendingPricingReview: PricingReview? {
        guard DevelopmentSyncHost.includesSessionPricing, let practice,
              let binding = try? practice.pricingSyncBinding?(),
              let review = try? practice.store.reviewSessionPricingConflict()
        else { return nil }
        return PricingReview(review: review, binding: binding)
    }

    private var sharedRestoreAction: SharedPracticeRestore? {
        guard ownerPractice, openedWorkspace != nil || cloudChoice != nil else { return nil }
        let canRestore = sync.access?.canSync == true && !choosing && !sync.session.isBusy && !sync.editsPaused
        return SharedPracticeRestore(present: canRestore ? { showingReplacementBackup = true } : nil)
    }

    private var restoreViews: some View {
        workspace
            .safeAreaInset(edge: .bottom) { syncBar }
            .sheet(item: $pricingReview) { selection in
                if let practice {
                    SessionPricingConflictComparison(review: selection.review, store: practice.store, binding: selection.binding, isAvailable: {
                        (try? practice.pricingSyncBinding?()) == selection.binding
                    }) {
                        practice.refreshDevelopmentPricingSettings()
                    }
                }
            }
            .sheet(isPresented: $showingRecurringEndDates) {
                if let recurringEndDateAccess {
                    RecurringAttendeeStopInventorySheet(access: recurringEndDateAccess, revision: sync.revision)
                }
            }
            .sheet(isPresented: $showingReplacementBackup) {
                if let binding = openedWorkspace?.binding ?? cloudChoice, let access = sync.access {
                    MacPracticeReplacementPreview(store: openedWorkspace?.store, binding: binding, verifyAccess: {
                        try sync.session.verifyLocalAccess(access)
                    }, onReplace: { preparation, discardUnsent in
                        try await replaceSharedPractice(binding, discardUnsent: discardUnsent) { _ in preparation }
                    })
                }
            }
            .focusedSceneValue(\.sharedPracticeRestore, sharedRestoreAction)
            .confirmationDialog("Erase your practice on all devices?", isPresented: Binding(
                get: { confirmingStartOver != nil }, set: { if !$0 { confirmingStartOver = nil } }
            ), titleVisibility: .visible, presenting: confirmingStartOver) { binding in
                Button("Erase Practice on All Devices", role: .destructive) {
                    Task {
                        do {
                            try await replaceSharedPractice(binding, discardUnsent: true) {
                                try $0.prepareEmptyPracticeReplacement(replacing: binding)
                            }
                        } catch { sync.display(error) }
                    }
                }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text("This removes your current clients, appointments, payments, and unsent changes. Your other devices open the empty practice the next time they sync.")
            }
            .confirmationDialog(restoreReview?.action.title ?? "Replace Practice", isPresented: Binding(
                get: { restoreReview != nil }, set: { if !$0 { restoreReview = nil } }
            ), titleVisibility: .visible, presenting: restoreReview) { review in
                Button(review.action.title, role: .destructive) { Task { await runRestoreAction(review) } }
                Button("Back", role: .cancel) {}
            } message: { review in
                switch review.action {
                case .resume: Text("The verified backup becomes the iCloud copy after the previous copy is retired.")
                case .abort: Text("Before cutover, cancelling lets your devices keep editing the previous copy.")
                }
            }
    }

    private func forgetWorkspace() {
        practice = nil
        openedWorkspace = nil
        attemptedReplacement = nil
        showingReplacementBackup = false
        confirmingStartOver = nil
        restoreReview = nil
        pricingReview = nil
        usesLegacyWorkspace = false
        cloudChoice = nil
    }

    private func checkCloudOnActivation() {
        guard !resetFailed, confirmingStartOver == nil, !showingReplacementBackup else { return }
        if sync.access == nil {
            guard initialized, !reverifiedThisActivation else { return }
            reverifiedThisActivation = true
            Task { await verify() }
        } else if let binding = sync.cachedBinding {
            pendingActivationSync = binding
            syncAfterActivationIfReady()
        } else if initialized, !usesLegacyWorkspace, practice == nil {
            Task { await verify() }
        }
    }

    private func syncAfterActivationIfReady() {
        guard pendingActivationSync != nil, !sync.session.isBusy else { return }
        Task { @MainActor in
            guard let requested = pendingActivationSync, !sync.session.isBusy else { return }
            pendingActivationSync = nil
            guard NSApplication.shared.isActive, sync.cachedBinding == requested else { return }
            await sync.syncNow()
        }
    }

    private func verify() async {
        guard !choosing, !resetFailed else { return }
        choosing = true
        defer { choosing = false }
        do {
            try await sync.verifyAccount()
            guard let access = sync.access else { return }
            let adoption = MacDevelopmentPracticeAdoption(session: sync.session)
            hasSeparateWorkspace = try adoption.hasSeparateMacWorkspace()
            if let binding = sync.cachedBinding {
                let location = try sync.cachedLocation.map { try JSONDecoder().decode(MacDevelopmentPracticeAdoption.Location.self, from: $0) }
                guard let opened = try await adoption.reopen(selected: binding, access: access, location: location)
                else { throw PracticeSyncError.headChanged }
                try await connect(opened)
                return
            }
            if requestsTrialPublication {
                openLegacy()
                return
            }
            cloudChoice = nil
            canCreatePractice = false
            guard access.canSync else { return }
            switch try await sync.session.inspectHead(access: access) {
            case .active(let binding):
                cloudChoice = binding
            case .absent, .uninitialized:
                canCreatePractice = true
            case .staging, .cutover:
                if ownerPractice, hasSeparateWorkspace {
                    publishOnOpen = true
                    openLegacy()
                }
            }
        } catch { sync.display(error) }
    }

    private func openLegacy() {
        usesLegacyWorkspace = true
        cloudChoice = nil
    }

    private func adopt(_ binding: PracticeSyncBinding) async {
        do { try await openSharedPractice(binding) }
        catch { sync.display(error) }
    }

    private func openSharedPractice(_ binding: PracticeSyncBinding) async throws {
        if let openedWorkspace {
            guard openedWorkspace.binding == binding else { throw PracticeSyncError.headChanged }
            return
        }
        guard !choosing, let access = sync.access else { throw DevelopmentPracticeSyncSessionError.busy }
        choosing = true
        defer { choosing = false }
        let opened = try await MacDevelopmentPracticeAdoption(session: sync.session).adopt(selected: binding, access: access,
            intoRegularPractice: ownerPractice && !hasSeparateWorkspace)
        try await connect(opened)
    }

    private func replaceSharedPractice(_ binding: PracticeSyncBinding, discardUnsent: Bool,
                                       preparation: @MainActor (PracticeStore) throws -> PracticeReplacementPreparation) async throws {
        try await openSharedPractice(binding)
        try await runRestoreCommand { store, access in
            let prepared = try preparation(store)
            try await sync.session.replacePracticeFromMac(in: store, preparation: prepared,
                                                         discardUnsent: discardUnsent, access: access)
        }
    }

    private func connect(_ opened: MacDevelopmentPracticeAdoption.Opened) async throws {
        let loaded = try await CalendarPractice.openDevelopmentAdoption(opened)
        let location = try JSONEncoder().encode(opened.location)
        try await sync.connect(loaded.store, binding: opened.binding, location: location)
        if DevelopmentSyncHost.includesSessionPricing {
            loaded.pricingSyncBinding = { [weak sync = sync, weak loaded] in
                guard let sync, let loaded, let access = sync.access, let binding = sync.cachedBinding,
                      sync.session.canPresentLocalReview(in: loaded.store, binding: binding, access: access)
                else { throw PracticeSyncError.headChanged }
                return binding
            }
        }
        openedWorkspace = opened
        usesLegacyWorkspace = false
        practice = loaded
        cloudChoice = nil
        if sync.access?.canSync == true { await sync.syncNow() }
    }

    private func considerReplacement() {
        guard scenePhase == .active, !choosing, !showingReplacementBackup, restoreReview == nil,
              !sync.session.isBusy, sync.access?.canSync == true,
              openedWorkspace != nil, let target = sync.session.replacementRequired, target != attemptedReplacement else { return }
        Task { await installReplacement(target) }
    }

    private func reviewRestoreAction(_ action: RestoreAction) async {
        guard !choosing, !sync.session.isBusy, let access = sync.access, let workspace = openedWorkspace else { return }
        choosing = true
        defer { choosing = false }
        do {
            let attempt = try await sync.session.reviewMacReplacementAttempt(in: workspace.store, access: access)
            restoreReview = RestoreReview(action: action, source: workspace.binding, attemptID: attempt)
        } catch { sync.display(error) }
    }

    private func runRestoreAction(_ review: RestoreReview) async {
        guard openedWorkspace?.binding == review.source else {
            sync.display(PracticeSyncError.headChanged)
            return
        }
        do {
            try await runRestoreCommand { store, access in
                switch review.action {
                case .resume:
                    try await sync.session.replacePracticeFromMac(in: store, preparation: nil,
                                                                 expectedAttemptID: review.attemptID, access: access)
                case .abort:
                    try await sync.session.abortPracticeReplacementFromMac(in: store, attemptID: review.attemptID, access: access)
                }
            }
        } catch { sync.display(error) }
    }

    private func runRestoreCommand(_ perform: @MainActor (PracticeStore, DevelopmentPracticeSyncAccess) async throws -> Void) async throws {
        guard !choosing, !sync.session.isBusy, let access = sync.access, let workspace = openedWorkspace
        else { throw DevelopmentPracticeSyncSessionError.busy }
        choosing = true
        defer { choosing = false }
        do {
            try await perform(workspace.store, access)
        } catch {
            if sync.access?.account == access.account, sync.session.binding == nil { try? await connect(workspace) }
            throw error
        }
        try await connect(workspace)
    }

    private func installReplacement(_ target: PracticeSyncBinding) async {
        guard !choosing, !sync.session.isBusy, let access = sync.access, let previous = openedWorkspace,
              sync.session.replacementRequired == target else { return }
        attemptedReplacement = target
        choosing = true
        defer { choosing = false }
        do {
            let accepted = try previous.store.syncInitializationStore.initializationState(for: access.account).acceptedBinding
            let replacement: PracticeSyncBinding
            if accepted == target { replacement = target }
            else { replacement = try await sync.adoptRequiredReplacement(in: previous.store) }
            let adoption = MacDevelopmentPracticeAdoption(session: sync.session)
            let opened = try await adoption.reopenAfterReplacement(previous, to: replacement, access: access)
            try await connect(opened)
        } catch { sync.display(error) }
    }

    private func connectOrPublish(allowPublish: Bool) async {
        guard let access = sync.access, let store = practice?.store else { return }
        do {
            let saved = try store.syncInitializationStore.initializationState(for: access.account)
            let binding: PracticeSyncBinding
            if let accepted = saved.acceptedBinding {
                binding = accepted
            } else {
                guard allowPublish else { return }
                binding = try await sync.session.publishFirstPractice(store, access: access)
            }
            let adoption = MacDevelopmentPracticeAdoption(session: sync.session)
            guard let opened = try await adoption.reopen(selected: binding, access: access, location: .legacy)
            else { throw PracticeSyncError.headChanged }
            try await connect(opened)
        } catch {
            sync.display(error)
        }
    }

    nonisolated static func prepareSample(_ store: PracticeStore) throws {
        let marker = DevelopmentSyncHost.directory.appending(path: "SampleReady")
        guard !FileManager.default.fileExists(atPath: marker.path) else { return }
        let existing = try store.clients()
        let client: Client
        if let sample = existing.first(where: { $0.name == "Avery Example" }) {
            client = sample
        } else {
            client = try store.addClient(name: "Avery Example")
        }
        if !existing.contains(where: { $0.name == "Robin Example" }) {
            _ = try store.addClient(name: "Robin Example")
        }
        if try store.appointments().isEmpty {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = store.timeZone
            guard let next = calendar.date(byAdding: .day, value: 1, to: .now) else {
                throw ScheduleError.invalidTime
            }
            let first = try AppointmentTime(day: next, minuteOfDay: 540, zone: store.timeZone, duration: 60)
            let slot: StandingSlot
            if let existing = try store.standingSlots().first {
                slot = existing
            } else {
                slot = try store.addStandingSlot(clientID: client.id, startingAt: first)
            }
            _ = try store.bookStandingVisit(slotID: slot.id, on: slot.firstTime.start)
        }
        try Data().write(to: marker, options: .atomic)
    }
}
#endif
