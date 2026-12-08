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
    let sync: DevelopmentSyncHost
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
    @State private var startingOver = false
    @State private var settingsAfterStartOver: PracticeSyncBinding?
    @State private var showingRecurringEndDates = false
    @State private var restoreReview: RestoreReview?
    @State private var syncIssues = PracticeSyncIssues()
    @State private var showingSyncIssues = false
    @State private var pricingReview: PricingReview?
    @State private var selectedProfile: Client?
    @State private var selectedBooking: PracticeSyncIssues.Booking?
    @State private var reverifiedThisActivation = false
    @State private var pendingActivationSync: PracticeSyncBinding?
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openSettings) private var openSettings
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
                forgetWorkspace()
                if scenePhase == .active { checkCloudOnActivation() }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            reverifiedThisActivation = false
            checkCloudOnActivation()
        }
        .onChange(of: sync.cachedBinding) { clearSyncReviews() }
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
        .confirmationDialog(ownerPractice ? "Connect to iCloud?" : "Publish the sample data to iCloud?",
                            isPresented: $askingToPublish, titleVisibility: .visible) {
            Button(ownerPractice ? "Connect to iCloud" : "Publish Sample Data") { Task { await connectOrPublish(allowPublish: true) } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(ownerPractice ? "Open SlotIt on your iPhone with the same Apple Account to use your data."
                 : "The signed iPhone build can open the sample data using the same Apple Account.")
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
        .task(id: syncIssueRequest) { await refreshSyncIssues() }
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
                    .environment(\.macSyncReview, needsSyncReview ? { showingSyncIssues = true } : nil)
                    .environment(\.macSyncEditsPaused, sync.editsPaused)
                    .id(sync.cachedBinding?.generation.zone.zoneName)
            } else {
                ContentUnavailableView {
                    Label(ownerPractice ? "Set Up SlotIt" : "Development Workspace", systemImage: "icloud")
                } description: {
                    if ownerPractice {
                        if cloudChoice != nil {
                            Text("You already have SlotIt data in iCloud. Starting over erases that data on all your devices.")
                        } else if canCreatePractice {
                            Text("Use the same Apple Account on your iPhone to open your SlotIt data.")
                        } else if choosing {
                            Text("Checking iCloud for your SlotIt data…")
                        }
                    } else if cloudChoice != nil && hasSeparateWorkspace {
                        Text("Opening the iCloud sample keeps this Mac’s sample in its own local copy.")
                    } else {
                        Text("Open sample data to check iCloud sync.")
                    }
                    if let failure = sync.failure { Text(failure) }
                } actions: {
                    if sync.access == nil {
                        Button("Verify iCloud Account") { Task { await verify() } }
                    } else {
                        if let cloudChoice {
                            Button(ownerPractice ? "Sync Existing SlotIt Data" : "Open iCloud Sample") { Task { await adopt(cloudChoice) } }
                            if ownerPractice {
                                Button("Restore Backup…") { showingReplacementBackup = true }
                                Button("Start Over…", role: .destructive) { confirmingStartOver = cloudChoice }
                            }
                        } else if ownerPractice, canCreatePractice {
                            Button(hasSeparateWorkspace ? "Connect to iCloud" : "Set Up SlotIt") {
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

    private var needsSyncReview: Bool {
        sync.cachedBinding != nil && (syncIssues.hasReview || needsRestoreReview || sync.needsSyncAttention)
    }

    private var needsRestoreReview: Bool {
        if let target = sync.session.replacementRequired {
            return attemptedReplacement == target && !choosing
        }
        return sync.editsPaused && !choosing && !sync.session.isBusy
    }

    private struct SyncIssueRequest: Equatable {
        let practice: ObjectIdentifier?
        let binding: PracticeSyncBinding?
        let revision: Int
        let profileRevisions: [UUID: UUID]?
        let available: Bool
    }

    private var reviewRevision: Int {
        sync.revision + (practice?.visitPlanningRevision ?? 0) + (practice?.ledgerRevision ?? 0)
            + (practice?.pricingSettingsRevision ?? 0)
    }

    private var syncIssueRequest: SyncIssueRequest {
        SyncIssueRequest(practice: practice.map(ObjectIdentifier.init), binding: sync.cachedBinding,
                         revision: reviewRevision, profileRevisions: practice?.clientProfileRevisions,
                         available: scenePhase == .active && !sync.editsPaused)
    }

    private func refreshSyncIssues() async {
        guard let practice, let binding = sync.cachedBinding, let access = sync.access, syncIssueRequest.available,
              sync.session.canPresentLocalReview(in: practice.store, binding: binding, access: access) else { return }
        if let issues = try? await practice.reader.read({ try PracticeSyncIssues.read(in: $0, binding: binding) }),
           !Task.isCancelled, self.practice === practice, sync.cachedBinding == binding,
           sync.session.canPresentLocalReview(in: practice.store, binding: binding, access: access) {
            syncIssues = issues
        }
    }

    private func clearSyncReviews() {
        syncIssues = PracticeSyncIssues()
        showingSyncIssues = false
        showingRecurringEndDates = false
        pricingReview = nil
        selectedProfile = nil
        selectedBooking = nil
        restoreReview = nil
    }

    private func syncIssueReview(_ practice: CalendarPractice, binding: PracticeSyncBinding) -> some View {
        let canReview = {
            scenePhase == .active && !choosing && !sync.session.isBusy && sync.cachedBinding == binding
                && sync.access.map { sync.session.canPresentLocalReview(in: practice.store, binding: binding, access: $0) } == true
        }
        let verify: () throws -> Void = {
            guard let access = sync.access, canReview() else { throw PracticeSyncError.headChanged }
            try sync.session.verifyLocalAccess(access)
        }
        let didSave = {
            practice.refreshAfterSessionBookingEdit(refreshingBlackouts: true)
            practice.refreshPackageBalances()
            practice.visitPlanningChanged()
            Task {
                await practice.refreshDevelopmentClientProfiles()
                await practice.refreshDevelopmentSchedulesAndGroups()
            }
            sync.localEditCommitted()
        }
        return VStack(alignment: .leading, spacing: 0) {
            Text("Review Sync Issues").font(.headline).padding()
            List {
                if needsRestoreReview || sync.needsSyncAttention {
                    Text(sync.statusMessage)
                    if let target = sync.session.replacementRequired {
                        Button("Open Restored Data") { Task { await installReplacement(target) } }
                            .disabled(choosing || sync.session.isBusy)
                    } else if sync.editsPaused {
                        Button("Continue Replacement…") { Task { await reviewRestoreAction(.resume) } }
                            .disabled(choosing || sync.session.isBusy)
                        Button("Cancel Replacement…") { Task { await reviewRestoreAction(.abort) } }
                            .disabled(choosing || sync.session.isBusy)
                    } else {
                        Button("Open Settings") {
                            showingSyncIssues = false
                            openSettings()
                        }
                    }
                }
                ForEach(syncIssues.profiles) { client in
                    Button("Review Profile Changes for \(client.name)…") { selectedProfile = client }
                        .disabled(!canReview())
                }
                ForEach(syncIssues.bookings) { booking in
                    let date = booking.time.start.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened,
                                                                            timeZone: booking.time.zone))
                    Button("Review Booking for \(booking.name), \(date)…") { selectedBooking = booking }
                        .disabled(!canReview())
                }
                if let review = syncIssues.pricing {
                    Button("Review Pricing Conflict…") { pricingReview = PricingReview(review: review, binding: binding) }
                        .disabled(!canReview())
                }
                if syncIssues.hasEndDates {
                    Button("Review End Dates…") { showingRecurringEndDates = true }
                        .disabled(!canReview())
                }
                ScheduleConflictButton(store: practice.store, reader: practice.reader, revision: reviewRevision,
                    isAvailable: canReview, verify: verify, didSave: didSave)
                BillingPolicyConflictButton(store: practice.store, reader: practice.reader, revision: reviewRevision,
                    isAvailable: canReview, verify: verify, didSave: didSave)
                GroupCreditAssignmentReviewButton(store: practice.store, reader: practice.reader, revision: reviewRevision,
                    isAvailable: canReview, verify: verify, didSave: didSave)
                GroupOwnerEligibilityReviewButton(store: practice.store, reader: practice.reader, revision: reviewRevision,
                    isAvailable: canReview, verify: verify, didSave: didSave)
                if !needsSyncReview { Text("No sync issues to review.").foregroundStyle(.secondary) }
            }
            HStack {
                Spacer()
                Button("Done") { showingSyncIssues = false }.keyboardShortcut(.cancelAction)
            }
            .padding()
        }
        .frame(minWidth: 430, idealWidth: 500, minHeight: 240, idealHeight: 320)
        .environment(sync)
        .sheet(item: $selectedProfile) { client in
            ClientProfileConflictReview(store: practice.store, reader: practice.reader, clientID: client.id,
                                        didSaveChoice: didSave)
        }
        .sheet(item: $selectedBooking) { booking in
            BookingConflictReview(store: practice.store, reader: practice.reader, bookingID: booking.id,
                                  writesEnabled: canReview, onResolved: didSave)
        }
        .sheet(item: $pricingReview) { selection in
            SessionPricingConflictComparison(review: selection.review, store: practice.store, binding: selection.binding,
                                             isAvailable: canReview) {
                practice.refreshDevelopmentPricingSettings()
            }
        }
        .sheet(isPresented: $showingRecurringEndDates) {
            if let recurringEndDateAccess {
                RecurringAttendeeStopInventorySheet(access: recurringEndDateAccess, revision: reviewRevision)
            }
        }
        .confirmationDialog(restoreReview?.action.title ?? "Replace SlotIt Data", isPresented: Binding(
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

    private var connectPracticeToICloud: (() -> Void)? {
        guard sync.access?.canSync == true, practice != nil, sync.cachedBinding == nil,
              !sync.session.isBusy, !choosing else { return nil }
        return { askingToPublish = true }
    }

    private var sharedRestoreAction: SharedPracticeRestore? {
        guard openedWorkspace != nil || (ownerPractice && cloudChoice != nil) else { return nil }
        let canRestore = sync.access?.canSync == true && !choosing && !startingOver && !sync.session.isBusy && !sync.editsPaused
        let startOver: (() -> Void)?
        if ownerPractice, canRestore, let binding = openedWorkspace?.binding, sync.session.binding == binding {
            startOver = { confirmingStartOver = binding }
        } else {
            startOver = nil
        }
        return SharedPracticeRestore(present: canRestore ? { showingReplacementBackup = true } : nil, startOver: startOver)
    }

    private var restoreViews: some View {
        workspace
            .sheet(isPresented: $showingSyncIssues) {
                if let practice, let binding = sync.cachedBinding {
                    syncIssueReview(practice, binding: binding)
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
            .sheet(isPresented: $startingOver, onDismiss: showStartOverSettings) {
                VStack(spacing: 12) {
                    ProgressView().progressViewStyle(.circular)
                    Text("Starting over…").font(.headline)
                    Text("SlotIt is clearing your data from iCloud.")
                        .foregroundStyle(.secondary)
                }
                .padding(24)
                .accessibilityElement(children: .combine)
                .interactiveDismissDisabled()
            }
            .focusedSceneValue(\.sharedPracticeRestore, sharedRestoreAction)
            .focusedSceneValue(\.connectPracticeToICloud, connectPracticeToICloud)
            .confirmationDialog("Erase your SlotIt data on all devices?", isPresented: Binding(
                get: { confirmingStartOver != nil }, set: { if !$0 { confirmingStartOver = nil } }
            ), titleVisibility: .visible, presenting: confirmingStartOver) { binding in
                Button("Erase SlotIt Data on All Devices", role: .destructive) {
                    startingOver = true
                    Task { await eraseSharedPractice(binding) }
                }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text("This removes your current clients, appointments, payments, and unsent changes. Your other devices start with an empty calendar the next time they sync.")
            }
    }

    private func forgetWorkspace() {
        practice = nil
        openedWorkspace = nil
        attemptedReplacement = nil
        showingReplacementBackup = false
        confirmingStartOver = nil
        startingOver = false
        settingsAfterStartOver = nil
        clearSyncReviews()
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
            try await sync.session.replacePractice(in: store, preparation: prepared, discardUnsent: discardUnsent, access: access)
        }
    }

    private func eraseSharedPractice(_ binding: PracticeSyncBinding) async {
        do {
            try await replaceSharedPractice(binding, discardUnsent: true) {
                try $0.prepareEmptyPracticeReplacement(replacing: binding)
            }
            // Keep the sheet open through the automatic adoption of the empty copy.
            if sync.session.replacementRequired == nil { startingOver = false }
        } catch {
            startingOver = false
            sync.display(error)
        }
    }

    private func showStartOverSettings() {
        guard let binding = settingsAfterStartOver else { return }
        settingsAfterStartOver = nil
        guard openedWorkspace?.binding == binding, sync.cachedBinding == binding,
              sync.access?.account == binding.account else { return }
        openSettings()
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
            let review = try await sync.session.reviewReplacementAttempt(in: workspace.store, access: access)
            if action == .abort, !review.canCancel { throw PracticeSyncRestoreError.actionUnavailable }
            restoreReview = RestoreReview(action: action, source: workspace.binding, attemptID: review.attemptID)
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
                    try await sync.session.replacePractice(in: store, preparation: nil,
                                                          expectedAttemptID: review.attemptID, access: access)
                case .abort:
                    try await sync.session.abortPracticeReplacement(in: store, attemptID: review.attemptID, access: access)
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
        defer {
            choosing = false
            startingOver = false
        }
        let opensSettings = sync.session.startedOverLocally(from: previous.binding, to: target)
        do {
            let accepted = try previous.store.syncInitializationStore.initializationState(for: access.account).acceptedBinding
            let replacement: PracticeSyncBinding
            if accepted == target { replacement = target }
            else { replacement = try await sync.adoptRequiredReplacement(in: previous.store) }
            let adoption = MacDevelopmentPracticeAdoption(session: sync.session)
            let opened = try await adoption.reopenAfterReplacement(previous, to: replacement, access: access)
            if opensSettings { checkedStartupSettings = true }
            try await connect(opened)
            if opensSettings {
                settingsAfterStartOver = replacement
                if !startingOver { showStartOverSettings() }
            }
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

struct MacSyncSettings: View {
    let sync: DevelopmentSyncHost
    let practice: CalendarPractice?

    private var canSync: Bool {
        sync.access?.canSync == true && sync.cachedBinding != nil && sync.cachedBinding == sync.session.binding
            && !sync.session.isBusy && !sync.editsPaused
    }

    var body: some View {
        GroupBox("iCloud") {
            HStack {
                Text(sync.statusMessage)
                Spacer()
                if let store = practice?.store, let reviewed = sync.reviewPendingSessionPricing(in: store) {
                    Button("Share Pricing Settings") { Task { await sync.shareSessionPricing(reviewed, in: store) } }
                        .disabled(!canSync)
                }
                Button("Sync Now") { Task { await sync.syncNow() } }
                    .disabled(!canSync)
            }
            .padding(4)
        }
    }
}
#endif
