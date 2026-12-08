#if (DEBUG && SLOTIT_DEVELOPMENT_SYNC) || SLOTIT_CUSTOMER_SYNC
import SlotItDomain
import SlotItStore
import SlotItSync
import SwiftUI
import UIKit

struct PhoneDevelopmentTrial: View {
    private let setupWorkspace: PhoneSetupDevelopmentWorkspace?
    private let onOpenLocal: (() -> Void)?
    @State private var sync: DevelopmentSyncHost
    @State private var practice: PhonePractice?
    @State private var localSample: PhoneDevelopmentFirstConnection.Sample?
    @State private var cloudChoice: PracticeSyncBinding?
    @State private var showingPublish = false
    @State private var showingLocalHours = false
    @State private var sampleNeedsRetry = false
    @State private var localWorkspaceRevision = 0
    @State private var navigation = PhoneWorkspaceNavigation()
    @State private var checked = false
    @State private var loading = false
    @State private var replacementProgress: ReplacementProgress?
    @State private var foregroundRequest: UUID?
    @State private var verifyingForeground = false
    @State private var foregroundVerificationFailed = false
    @State private var attemptedReplacement: PracticeSyncBinding?
    @State private var offersPaymentSetup = true
    @State private var preservedWork: PracticePreservedWorkSummary?
    @State private var showingPreservedWork = false
    @State private var showingRecurringEndDates = false
    @State private var eraseReview: EraseReview?
    @State private var eraseFailure: String?
    @State private var hasParkedSetupPractice = false
    @State private var canCreatePractice = false
    @State private var syncIssues = PracticeSyncIssues()
    @State private var selectedProfile: Client?
    @State private var selectedBooking: PracticeSyncIssues.Booking?
    @State private var showingPricingIssue = false
    @Environment(\.scenePhase) private var scenePhase

    @State private var scheduleHistory = PhoneScheduleHistory()
    private let ownerPractice = DevelopmentSyncHost.usesSharedPracticeSetup

    private struct EraseReview {
        let binding: PracticeSyncBinding
        var interrupted: DevelopmentPracticeReplacementReview?
    }

    private enum ReplacementProgress {
        case startingOver, updatingFromICloud
    }

    init(setupWorkspace: PhoneSetupDevelopmentWorkspace? = nil, sync: DevelopmentSyncHost? = nil,
         onOpenLocal: (() -> Void)? = nil) {
        self.setupWorkspace = setupWorkspace
        self.onOpenLocal = onOpenLocal
        _sync = State(initialValue: sync ?? DevelopmentSyncHost())
    }

    static let isSelected: Bool = {
        let defaults = UserDefaults.standard
        let args = ProcessInfo.processInfo.arguments
        if args.contains("--development-sync") { defaults.set(true, forKey: "opensDevelopmentSync") }
        if args.contains("--fake-practice") { defaults.set(false, forKey: "opensDevelopmentSync") }
        return defaults.bool(forKey: "opensDevelopmentSync")
    }()

    var body: some View {
        workspace
        .accessibilityHidden(replacementProgress != nil)
        .disabled(replacementProgress != nil)
        .overlay {
            if let replacementProgress {
                VStack(spacing: 12) {
                    ProgressView().progressViewStyle(.circular)
                    Text(replacementProgress == .startingOver ? "Starting over…" : "Updating SlotIt from iCloud…")
                        .font(.headline)
                    if replacementProgress == .startingOver {
                        Text("SlotIt is clearing your data from iCloud.")
                            .foregroundStyle(.secondary)
                    }
                }
                .multilineTextAlignment(.center)
                .padding(24)
                .accessibilityElement(children: .combine)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background {
                    Color(uiColor: .systemBackground).ignoresSafeArea()
                }
            }
        }
        .background {
            PhoneTrialPrivacyCover(suspended: privacyCoverNeeded, onDeactivate: suspendForeground)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .onChange(of: sync.cachedBinding) {
            syncIssues = PracticeSyncIssues()
            preservedWork = nil
            selectedProfile = nil
            selectedBooking = nil
            showingPricingIssue = false
            showingPreservedWork = false
            showingRecurringEndDates = false
            eraseReview = nil
            scheduleHistory = PhoneScheduleHistory()
            navigation.removeSyncIssues()
        }
        .modifier(eraseConfirmation)
        .confirmationDialog(setupWorkspace == nil && !ownerPractice ? "Publish this sample to iCloud?" : "Continue uploading your SlotIt data?",
                            isPresented: $showingPublish, titleVisibility: .visible) {
            Button(setupWorkspace == nil && !ownerPractice ? "Publish Sample Data" : "Connect to iCloud") { Task { await publishSample() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(setupWorkspace == nil && !ownerPractice ? "An empty Mac can open this sample using the same Apple Account."
                 : "Open SlotIt on your Mac with the same Apple Account to use your data.")
        }
        .confirmationDialog("Open the existing iCloud sample?", isPresented: Binding(get: { cloudChoice != nil }, set: {
            if !$0 { cloudChoice = nil }
        }), titleVisibility: .visible, presenting: cloudChoice) { binding in
            Button("Open iCloud Sample") { Task { await download(binding) } }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("Any sample created on this iPhone stays in its own local copy.")
        }
        .task {
            guard !checked else { return }
            checked = true
            let download = DevelopmentSyncHost.deployment.environment == .development
                && ProcessInfo.processInfo.arguments.contains("--open-development-practice")
            await open(download: download)
        }

        .onChange(of: scenePhase) { _, phase in
            if phase == .active { resumeForeground() }
            else if foregroundRequest == nil { suspendForeground() }
        }
        .onChange(of: sync.session.isBusy) {
            if !sync.session.isBusy { resumeForeground() }
            considerReplacement()
        }
        .onChange(of: loading) {
            if !loading { resumeForeground() }
            considerReplacement()
        }
        .onChange(of: sync.session.replacementRequired) { considerReplacement() }
        .onChange(of: sync.access?.account) {
            if sync.access == nil {
                clearWorkspace()
                foregroundRequest = nil
                attemptedReplacement = nil
            }
        }
    }

    private var workspace: some View {
        Group {
            if sync.access != nil, let practice {
                trialWorkspace(practice)
                .id(ObjectIdentifier(practice))
                .environment(\.calendar, practice.calendar)
                .environment(\.timeZone, practice.calendar.timeZone)
            } else {
                ContentUnavailableView {
                    Label(ownerPractice ? "Set Up SlotIt" : setupWorkspace == nil ? "Development Workspace" : "Open Your SlotIt Data", systemImage: "icloud")
                } description: {
                    if ownerPractice {
                        if canCreatePractice {
                            Text("Use the same Apple Account on your Mac to open your SlotIt data.")
                        } else if loading {
                            Text("Checking iCloud for your SlotIt data…")
                        } else if let failure = sync.failure {
                            Text(failure)
                        }
                    } else if let failure = sync.failure {
                        Text(failure)
                    } else if setupWorkspace != nil {
                        Text("Verify the Apple Account you used to sync your SlotIt data.")
                    } else {
                        Text("Open sample data to check iCloud sync.")
                    }
                } actions: {
                    if ownerPractice {
                        if canCreatePractice {
                            Button("Set Up SlotIt") {
                                createSample()
                                Task { await publishSample() }
                            }
                        } else {
                            Button("Check iCloud Again") { Task { await open(download: false) } }
                        }
                    } else if setupWorkspace != nil || sync.access == nil || foregroundVerificationFailed {
                        Button("Verify iCloud Account") { Task { await open(download: false) } }
                    } else {
                        Button("Open iCloud Sample") { Task { await inspectCloud() } }
                        Button("Create Sample on This iPhone", action: createSample)
                    }
                }
                .disabled(loading)
            }
        }
    }

    private var privacyCoverNeeded: Bool {
        scenePhase != .active || (practice != nil && (foregroundRequest != nil || sync.access == nil))
    }

    private var canEditWorkspace: Bool {
        scenePhase == .active && sync.access != nil && foregroundRequest == nil && !loading
            && !sampleNeedsRetry && !sync.editsPaused
    }

    private var eraseBinding: PracticeSyncBinding? {
        guard ownerPractice, scenePhase == .active, foregroundRequest == nil, !loading,
              !sync.session.isBusy, sync.access?.canSync == true, sync.session.replacementRequired == nil,
              let binding = sync.cachedBinding, sync.session.binding == binding else { return nil }
        return binding
    }

    private var canStartOver: Bool { canEditWorkspace && eraseBinding != nil }

    private var eraseConfirmation: some ViewModifier {
        PhoneEraseConfirmation(review: $eraseReview, failure: $eraseFailure, onConfirm: { review, cancel in
            Task { await runErase(review, cancel: cancel) }
        })
    }

    private func suspendForeground() {
        if sync.access != nil, practice != nil { foregroundRequest = UUID() }
    }

    private func resumeForeground() {
        guard scenePhase == .active, let request = foregroundRequest, sync.access != nil,
              !loading, !verifyingForeground, !sync.session.isBusy else { return }
        verifyingForeground = true
        Task {
            defer {
                verifyingForeground = false
                resumeForeground()
            }
            do {
                try await sync.verifyAccount()
                guard foregroundRequest == request, scenePhase == .active, sync.access != nil else { return }
                foregroundRequest = nil
                if sync.cachedBinding != nil, practice != nil { await sync.syncNow() }
                considerReplacement()
            } catch DevelopmentPracticeSyncSessionError.busy {
                // The in-flight command will trigger another check when it finishes.
            } catch {
                guard foregroundRequest == request else { return }
                clearWorkspace()
                foregroundVerificationFailed = true
                foregroundRequest = nil
                sync.display(error)
            }
        }
    }

    private func clearWorkspace() {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            practice = nil
            localSample = nil
            cloudChoice = nil
            eraseReview = nil
            eraseFailure = nil
            replacementProgress = nil
            offersPaymentSetup = true
            hasParkedSetupPractice = false
            showingPublish = false
            preservedWork = nil
            showingPreservedWork = false
            showingRecurringEndDates = false
            selectedProfile = nil
            selectedBooking = nil
            showingPricingIssue = false
            syncIssues = PracticeSyncIssues()
            navigation = PhoneWorkspaceNavigation()
        }
    }

    private func trialWorkspace(_ practice: PhonePractice) -> some View {
        let revision = sync.revision + localWorkspaceRevision
        return PhoneWorkspacePages(practice: practice, revision: revision, navigation: navigation,
                                   hasSyncIssues: needsSyncAttention,
                                   canChangePaymentTracking: { offersPaymentSetup && canEditWorkspace },
                                   paymentTrackingDidChange: localEdit) { page in
            switch page {
            case .calendar:
                calendar(practice)
            case .clients:
                PhoneClientsView(practice: practice, dataRevision: revision,
                    history: scheduleHistory, personalPurchaseAccess: personalPurchaseAccess(for: practice),
                    didChangeWorkspace: localEdit) { id, date in
                        navigation.openCalendar(PhoneCalendarJump(visitID: id, date: date), in: practice.calendar)
                    }
                    .environment(sync)
                    .environment(\.phoneClientSyncNow, syncNow)
                    .environment(\.phoneConnectedHistoryCanWrite, { canEditWorkspace })
                    .environment(\.sessionNoteComparisonAccess,
                                 sync.noteComparisonAccess(in: practice.store, reader: practice.reader) { canEditWorkspace })
                    .disabled(!canEditWorkspace)
            case .overview:
                PhoneOverviewView(practice: practice, isVisible: navigation.page == .overview, dataRevision: revision)
            case .syncIssues:
                if let binding = sync.cachedBinding {
                    syncIssueReview(practice, binding: binding)
                        .environment(sync)
                }
            case .settings:
                if sync.cachedBinding != nil {
                    PhoneDevelopmentPricingSettings(practice: practice, syncAccess: pricingAccess(for: practice),
                        history: scheduleHistory, syncRevision: revision, didSave: localEdit,
                        syncStatus: sync.statusMessage, canSync: canSyncNow, syncNow: syncNow,
                        showsStartOver: ownerPractice, canStartOver: canStartOver,
                        startOver: {
                            if canStartOver, let binding = eraseBinding { eraseReview = EraseReview(binding: binding) }
                        },
                        showsInterruptedErase: ownerPractice && sync.session.initiatingReplacement && sync.session.replacementRequired == nil,
                        canReviewInterruptedErase: eraseBinding != nil,
                        reviewInterruptedErase: { Task { await reviewInterruptedErase() } },
                        openParkedPractice: hasParkedSetupPractice ? { Task { await openParkedSetupPractice() } } : nil)
                } else {
                    NavigationStack {
                        List {
                            Section("Account") {
                                PaymentTrackingToggle(enabled: (try? practice.store.tracksPayments()) ?? true,
                                                      canWrite: canEditWorkspace) { enabled in
                                    try practice.store.setTracksPayments(enabled)
                                    localEdit()
                                }
                                Button("Practice Hours", systemImage: "clock") { showingLocalHours = true }
                                    .disabled(!canEditWorkspace)
                            }
                            Section("iCloud") {
                                if let failure = sync.failure { Text(failure).foregroundStyle(.secondary) }
                                Button(ownerPractice ? "Connect to iCloud…" : sampleNeedsRetry ? "Retry Publication…" : "Publish Sample Data…") {
                                    showingPublish = true
                                }
                                if setupWorkspace == nil, !ownerPractice {
                                    Button("Open iCloud Sample") { Task { await inspectCloud() } }
                                }
                            }
                            .disabled(loading)
                        }
                        .navigationTitle("Settings")
                        .phoneWorkspaceMenu()
                        .sheet(isPresented: $showingLocalHours) {
                            PracticeHoursSettings(store: practice.store, reader: practice.reader, revision: revision,
                                                  canWrite: { canEditWorkspace }, didSave: { localEdit() })
                        }
                    }
                }
            }
        }
        .modifier(PhoneConnectedProfileDraftRecovery(practice: practice, canEdit: canEditWorkspace) { receipt in
            if let receipt { scheduleHistory.record(receipt) }
            localEdit()
            navigation.open(.clients)
        })
        .task(id: SyncIssueRequest(binding: sync.cachedBinding, revision: revision,
                                   canReview: canEditWorkspace)) {
            await refreshSyncIssues(practice)
        }
    }

    private func localEdit() {
        localWorkspaceRevision += 1
        sync.localEditCommitted()
    }

    private func personalPurchaseAccess(for practice: PhonePractice) -> PhonePersonalPurchaseAccess? {
        guard let access = sync.soloAttendanceTrial(in: practice.store, foreground: { canEditWorkspace }).access,
              access.includesFirstSoloPrepaidAttendance else { return nil }
        return PhonePersonalPurchaseAccess(binding: access.binding, isAvailable: access.isAvailable, verify: access.verify)
    }

    private func pricingAccess(for practice: PhonePractice) -> PhonePricingSyncAccess {
        let selected = sync.cachedBinding
        return PhonePricingSyncAccess {
            guard canEditWorkspace, let access = sync.access, let binding = selected, binding == sync.cachedBinding,
                  sync.session.canPresentLocalReview(in: practice.store, binding: binding, access: access)
            else { return nil }
            return binding
        }
    }

    private func calendar(_ practice: PhonePractice) -> some View {
        let revision = sync.revision + localWorkspaceRevision
        return PhoneCalendarView(practice: practice, dataRevision: revision) { day in
            DayView(practice: practice, date: day.date, selectedVisit: day.visitID,
                    dataRevision: revision, scheduleHistory: scheduleHistory, developmentSync: true,
                    includesScopedRecurringPlanRoots: DevelopmentSyncHost.includesScopedRecurringPlanRoots && sync.cachedBinding != nil,
                    writesEnabled: { canEditWorkspace },
                    onLocalEdit: localEdit, onOpenClient: { id in
                        navigation.openClient(id)
                    })
                .environment(\.attendanceMoveTrialAccess,
                             sync.attendanceMoveTrialAccess(in: practice.store) { canEditWorkspace })
                .environment(\.soloAttendanceTrial,
                             sync.soloAttendanceTrial(in: practice.store) { canEditWorkspace })
                .environment(\.sessionNoteComparisonAccess,
                             sync.noteComparisonAccess(in: practice.store, reader: practice.reader) { canEditWorkspace })
        }
    }

    private var connection: PhoneDevelopmentFirstConnection {
        PhoneDevelopmentFirstConnection(session: sync.session, setupWorkspace: setupWorkspace)
    }

    private var canSyncNow: Bool {
        scenePhase == .active && foregroundRequest == nil && !loading && !sync.session.isBusy
            && sync.access?.canSync == true && sync.session.replacementRequired == nil
    }

    private func syncNow() async {
        guard canSyncNow else { return }
        await sync.syncNow()
    }

    private var needsSyncAttention: Bool {
        sync.cachedBinding != nil && (syncIssues.hasReview || (preservedWork?.total ?? 0) > 0 || syncNeedsAction)
    }

    private var syncNeedsAction: Bool {
        if let target = sync.session.replacementRequired {
            return attemptedReplacement == target && !loading
        }
        return sync.session.initiatingReplacement || sync.needsSyncAttention
    }

    private struct SyncIssueRequest: Equatable {
        let binding: PracticeSyncBinding?
        let revision: Int
        let canReview: Bool
    }

    private func refreshSyncIssues(_ practice: PhonePractice) async {
        guard let binding = sync.cachedBinding, let access = sync.access, canEditWorkspace,
              sync.session.canPresentLocalReview(in: practice.store, binding: binding, access: access) else { return }
        if let current = try? await practice.reader.read({ store in
            try PracticeSyncIssues.read(in: store, binding: binding)
        }), !Task.isCancelled, self.practice === practice, sync.cachedBinding == binding {
            syncIssues = current
        }
        if !Task.isCancelled { await refreshPreservedWork() }
    }

    private func syncIssueReview(_ practice: PhonePractice, binding: PracticeSyncBinding) -> some View {
        let revision = sync.revision + localWorkspaceRevision
        let canReview = {
            canEditWorkspace && !sync.session.isBusy && sync.cachedBinding == binding
                && sync.access.map { sync.session.canPresentLocalReview(in: practice.store, binding: binding, access: $0) } == true
        }
        let verify: () throws -> Void = {
            guard let access = sync.access, canReview() else { throw PracticeSyncError.headChanged }
            try sync.session.verifyLocalAccess(access)
        }
        return NavigationStack {
            List {
                if syncNeedsAction {
                    Text(sync.statusMessage)
                    if let target = sync.session.replacementRequired {
                        Button("Open Restored Data") { Task { await installReplacement(target) } }
                            .disabled(loading || sync.session.isBusy)
                    } else if sync.session.initiatingReplacement || canSyncNow {
                        Button("Open Sync Settings") { navigation.open(.settings) }
                    }
                }
                if (preservedWork?.total ?? 0) > 0 {
                    Button("Preserved Work…") { Task { await refreshPreservedWork(show: true) } }
                        .disabled(loading || foregroundRequest != nil)
                }
                ForEach(syncIssues.profiles) { client in
                    Button {
                        selectedProfile = client
                    } label: {
                        VStack(alignment: .leading) {
                            Text(client.name)
                            Text("Profile changes").font(.subheadline).foregroundStyle(.secondary)
                        }
                    }
                    .disabled(!canReview())
                }
                ForEach(syncIssues.bookings) { booking in
                    Button {
                        selectedBooking = booking
                    } label: {
                        VStack(alignment: .leading) {
                            Text(booking.name)
                            Text(booking.time.start.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened,
                                                                                timeZone: booking.time.zone)))
                                .font(.subheadline).foregroundStyle(.secondary)
                        }
                    }
                    .disabled(!canReview())
                }
                if syncIssues.pricing != nil {
                    Button("Review Pricing Conflict…") { showingPricingIssue = true }
                        .disabled(!canReview())
                }
                if syncIssues.hasEndDates {
                    Button("Review End Dates…") { showingRecurringEndDates = true }
                        .disabled(!canReview())
                }
                ScheduleConflictButton(store: practice.store, reader: practice.reader,
                    revision: revision, isAvailable: canReview, verify: verify, didSave: localEdit)
                BillingPolicyConflictButton(store: practice.store, reader: practice.reader,
                    revision: revision, isAvailable: canReview, verify: verify, didSave: localEdit)
                GroupCreditAssignmentReviewButton(store: practice.store, reader: practice.reader,
                    revision: revision, isAvailable: canReview, verify: verify, didSave: localEdit)
                GroupOwnerEligibilityReviewButton(store: practice.store, reader: practice.reader,
                    revision: revision, isAvailable: canReview, verify: verify, didSave: localEdit)
                if !needsSyncAttention { Text("No sync issues to review.").foregroundStyle(.secondary) }
            }
            .navigationTitle("Review Sync Issues")
            .phoneWorkspaceMenu()
            .navigationBarTitleDisplayMode(.inline)
            .sheet(item: $selectedProfile) { client in
                ClientProfileConflictReview(store: practice.store, reader: practice.reader, clientID: client.id,
                                            didSaveChoice: localEdit)
            }
            .sheet(item: $selectedBooking) { booking in
                BookingConflictReview(store: practice.store, reader: practice.reader, bookingID: booking.id,
                                      writesEnabled: canReview, onResolved: localEdit)
            }
            .sheet(isPresented: $showingPricingIssue) {
                if let pricing = syncIssues.pricing {
                    SessionPricingConflictComparison(review: pricing, store: practice.store, binding: binding,
                                                     isAvailable: canReview) {
                        scheduleHistory.invalidate(pricing: true)
                        localEdit()
                    }
                }
            }
            .sheet(isPresented: $showingPreservedWork) {
                if let preservedWork { PhonePreservedWorkView(summary: preservedWork) }
            }
            .sheet(isPresented: $showingRecurringEndDates) {
                if let recurringEndDateAccess {
                    RecurringAttendeeStopInventorySheet(access: recurringEndDateAccess, revision: revision)
                }
            }
        }
    }

    private var recurringEndDateAccess: RecurringAttendeeStopInventoryAccess? {
        guard DevelopmentSyncHost.includesRecurringEndDateReview, let practice else { return nil }
        return sync.recurringAttendeeStopInventoryAccess(in: practice.store) { canEditWorkspace }
    }

    private func refreshPreservedWork(show: Bool = false) async {
        guard let practice, let access = sync.access, let binding = sync.cachedBinding else { return }
        do {
            try sync.session.verifyLocalAccess(access)
            let summary = try await practice.reader.read { try $0.preservedWorkSummary(for: binding) }
            guard !Task.isCancelled, self.practice === practice, sync.cachedBinding == binding else { return }
            try sync.session.verifyLocalAccess(access)
            preservedWork = summary
            if show, summary.total > 0, foregroundRequest == nil { showingPreservedWork = true }
        } catch {
            if show { sync.display(error) }
        }
    }

    private func open(download shouldDownload: Bool) async {
        guard !loading else { return }
        loading = true
        canCreatePractice = false
        defer { loading = false }
        do {
            if setupWorkspace != nil || sync.access == nil || foregroundVerificationFailed { try await sync.verifyAccount() }
            guard let access = sync.access else { return }
            foregroundVerificationFailed = false
            if let setupWorkspace {
                try await openSetupWorkspace(setupWorkspace, access: access)
            } else if let binding = sync.cachedBinding {
                let location = try sync.cachedLocation.map { try JSONDecoder().decode(PhonePractice.DevelopmentLocation.self, from: $0) }
                guard let opened = try connection.reopenSelected(binding: binding, location: location, access: access)
                else { throw PracticeSyncError.headChanged }
                try await connect(opened.practice, binding: opened.binding)
            } else if let sample = try connection.existingSample(access: access) {
                let state = try sample.initializationState()
                if let sampleBinding = state.acceptedBinding {
                    if access.canSync, try await connection.checkCloud(access: access) != .active(sampleBinding) {
                        throw PracticeSyncError.headChanged
                    }
                    try await connect(PhonePractice.openDevelopmentSample(sample), binding: sampleBinding)
                } else {
                    localSample = sample
                    sampleNeedsRetry = state.journal != nil
                    practice = PhonePractice.openDevelopmentSample(sample)
                }
            } else if ownerPractice, access.canSync {
                switch try await connection.checkCloud(access: access) {
                case .active(let binding):
                    let download = try await sync.session.downloadPractice(access: access, expectedPracticeID: binding.practiceID)
                    try await adopt(download, access: access)
                case .absent, .uninitialized:
                    canCreatePractice = true
                case .staging, .cutover:
                    sync.display(PracticeSyncError.initializationInProgress)
                }
            } else if shouldDownload {
                let download = try await sync.session.downloadPractice(access: access)
                try await adopt(download, access: access)
            }
            if sync.cachedBinding != nil, practice != nil, access.canSync { await sync.syncNow() }
        } catch {
            sync.display(error)
        }
    }

    private func openSetupWorkspace(_ workspace: PhoneSetupDevelopmentWorkspace, access: DevelopmentPracticeSyncAccess) async throws {
        try sync.session.verifyLocalAccess(access)
        let local = try PhonePractice.openDevelopmentSetupLocal(workspace)
        guard let selection = local.workspaceSelection else { throw PracticeSyncError.initializationUnavailable }
        switch try selection.route(local: local.store, verifiedCloudAccount: access.account) {
        case .cloud(let selected, let parked):
            let location = PhonePractice.DevelopmentLocation.setupDownloaded(workspace.id, originalBinding: selected)
            guard let opened = try connection.reopenSelected(binding: selected, location: location, access: access)
            else { throw PracticeSyncError.headChanged }
            try await connect(opened.practice, binding: opened.binding)
            hasParkedSetupPractice = parked
        case .verifyCloudAccount:
            throw PracticeSyncError.wrongAccount
        case .setup, .local:
            let source = try sync.session.openPhoneSetupDevelopmentWorkspace(workspace, access: access)
            let state = try source.initializationState()
            let loaded = PhonePractice.openDevelopmentSample(source, location: .setupLocal(workspace.id))
            if let binding = state.acceptedBinding {
                try await connect(loaded, binding: binding)
            } else if state.journal != nil {
                localSample = source
                sampleNeedsRetry = true
                practice = loaded
            } else {
                throw PracticeSyncError.initializationUnavailable
            }
        }
    }

    private func openParkedSetupPractice() async {
        guard !loading, !sync.session.isBusy, hasParkedSetupPractice, let setupWorkspace, let onOpenLocal,
              let access = sync.access else { return }
        loading = true
        defer { loading = false }
        do {
            try sync.session.verifyLocalAccess(access)
            let local = try PhonePractice.openDevelopmentSetupLocal(setupWorkspace)
            guard let selection = local.workspaceSelection else { throw PracticeSyncError.initializationUnavailable }
            try selection.openLocal(local.store)
            clearWorkspace()
            await sync.session.stop()
            onOpenLocal()
        } catch { sync.display(error) }
    }

    private func considerReplacement() {
        guard scenePhase == .active, foregroundRequest == nil, !loading, !sync.session.isBusy,
              practice != nil, sync.access?.canSync == true,
              let target = sync.session.replacementRequired, target != attemptedReplacement else { return }
        Task { await installReplacement(target) }
    }

    private func reviewInterruptedErase() async {
        guard let binding = eraseBinding, sync.session.initiatingReplacement,
              let current = practice, let access = sync.access else { return }
        do {
            let review = try await sync.session.reviewReplacementAttempt(in: current.store, access: access)
            guard eraseBinding == binding, sync.session.initiatingReplacement else { return }
            eraseReview = EraseReview(binding: binding, interrupted: review)
        } catch { showEraseFailure(error) }
    }

    private func runErase(_ review: EraseReview, cancel: Bool) async {
        guard eraseBinding == review.binding, let current = practice, let access = sync.access else { return }
        guard review.interrupted == nil ? canStartOver : sync.session.initiatingReplacement else { return }
        loading = true
        if !cancel { replacementProgress = .startingOver }
        defer { loading = false }
        do {
            if let interrupted = review.interrupted {
                if cancel {
                    try await sync.session.abortPracticeReplacement(in: current.store, attemptID: interrupted.attemptID, access: access)
                } else {
                    try await sync.session.replacePractice(in: current.store, preparation: nil,
                        expectedAttemptID: interrupted.attemptID, access: access)
                }
            } else {
                let prepared = try current.store.prepareEmptyPracticeReplacement(replacing: review.binding)
                try await sync.session.replacePractice(in: current.store, preparation: prepared, discardUnsent: true, access: access)
            }
            try await connect(current, binding: review.binding)
            await sync.syncNow()
            // Keep the erase message until this iPhone opens the empty copy.
            if sync.session.replacementRequired == nil { replacementProgress = nil }
        } catch {
            replacementProgress = nil
            if sync.access?.account == access.account, sync.session.binding == nil {
                try? await connect(current, binding: review.binding)
            }
            showEraseFailure(error)
        }
    }

    private func showEraseFailure(_ error: any Error) {
        sync.display(error)
        eraseFailure = sync.failure ?? "Open Settings and check that SlotIt can reach iCloud, then try again."
    }

    private func installReplacement(_ target: PracticeSyncBinding) async {
        guard !loading, !sync.session.isBusy, foregroundRequest == nil, let access = sync.access,
              let source = sync.cachedBinding, let current = practice, let location = current.developmentLocation,
              sync.session.replacementRequired == target else { return }
        attemptedReplacement = target
        loading = true
        if replacementProgress == nil { replacementProgress = .updatingFromICloud }
        defer {
            loading = false
            replacementProgress = nil
        }
        let startedHere = sync.session.startedOverLocally(from: source, to: target)
        do {
            let accepted = try current.store.syncInitializationStore.initializationState(for: access.account).acceptedBinding
            let replacement: PracticeSyncBinding
            if accepted == target { replacement = target }
            else { replacement = try await sync.adoptRequiredReplacement(in: current.store) }
            guard let opened = try connection.reopenSelected(binding: source, location: location, access: access),
                  opened.binding == replacement else { throw PracticeSyncError.headChanged }
            offersPaymentSetup = startedHere
            try await connect(opened.practice, binding: replacement)
            await sync.syncNow()
        } catch { sync.display(error) }
    }

    private func createSample() {
        guard !loading, practice == nil, let access = sync.access else { return }
        do {
            let sample = try connection.createSample(access: access, seedExample: !ownerPractice)
            localSample = sample
            sampleNeedsRetry = false
            practice = PhonePractice.openDevelopmentSample(sample)
        } catch { sync.display(error) }
    }

    private func inspectCloud() async {
        guard !loading, let access = sync.access else { return }
        loading = true
        defer { loading = false }
        do {
            switch try await connection.checkCloud(access: access) {
            case .active(let binding): cloudChoice = binding
            case .absent, .uninitialized: sync.display(PracticeSyncError.missingHead)
            case .staging, .cutover: sync.display(PracticeSyncError.initializationInProgress)
            }
        } catch { sync.display(error) }
    }

    private func publishSample() async {
        guard !loading, let access = sync.access, let localSample else { return }
        loading = true
        defer { loading = false }
        do {
            let binding = try await connection.publishConfirmedSample(localSample, access: access)
            let location = setupWorkspace.map { PhonePractice.DevelopmentLocation.setupLocal($0.id) } ?? .phoneFirst
            try await connect(PhonePractice.openDevelopmentSample(localSample, location: location), binding: binding)
            await sync.syncNow()
        } catch {
            sampleNeedsRetry = (try? localSample.initializationState().journal) != nil
            sync.display(error)
        }
    }

    private func connect(_ loaded: PhonePractice, binding: PracticeSyncBinding) async throws {
        let location = try loaded.developmentLocation.map { try JSONEncoder().encode($0) }
        try await sync.connect(loaded.store, binding: binding, location: location)
        practice = loaded
        localSample = nil
        sampleNeedsRetry = false
    }

    private func download(_ binding: PracticeSyncBinding) async {
        guard !loading, let access = sync.access else { return }
        loading = true
        defer { loading = false }
        do {
            let download = try await sync.session.downloadPractice(access: access, expectedPracticeID: binding.practiceID)
            guard download.binding == binding else { throw PracticeSyncError.headChanged }
            try await adopt(download, access: access)
            await sync.syncNow()
        } catch { sync.display(error) }
    }

    private func adopt(_ download: PracticeSyncDownload, access: DevelopmentPracticeSyncAccess) async throws {
        try await sync.session.verifyDownloadForAdoption(download, access: access)
        let loaded = try PhonePractice.openDevelopmentCopy(binding: download.binding, download: download)
        try await connect(loaded, binding: download.binding)
    }

    private struct PhoneEraseConfirmation: ViewModifier {
        @Binding var review: EraseReview?
        @Binding var failure: String?
        let onConfirm: (EraseReview, Bool) -> Void

        func body(content: Content) -> some View {
            content
                .confirmationDialog(review?.interrupted == nil ? "Erase your SlotIt data on all devices?" : "Finish erasing your SlotIt data?",
                    isPresented: Binding(get: { review != nil }, set: { if !$0 { review = nil } }),
                    titleVisibility: .visible, presenting: review) { review in
                        if let interrupted = review.interrupted {
                            Button("Continue Erase", role: .destructive) { onConfirm(review, false) }
                            if interrupted.canCancel {
                                Button("Cancel Erase and Keep Data") { onConfirm(review, true) }
                            }
                            Button("Back", role: .cancel) {}
                        } else {
                            Button("Erase SlotIt Data on All Devices", role: .destructive) { onConfirm(review, false) }
                            Button("Cancel", role: .cancel) {}
                        }
                    } message: { review in
                        if review.interrupted == nil {
                            Text("This removes your current clients, appointments, payments, and unsent changes. Your other devices start with an empty calendar the next time they sync.")
                        } else {
                            Text("SlotIt paused the erase. Continuing will open an empty calendar on all devices the next time they sync.")
                        }
                    }
                .alert("Couldn’t complete the erase action", isPresented: Binding(
                    get: { failure != nil }, set: { if !$0 { failure = nil } }
                )) {
                    Button("OK", role: .cancel) {}
                } message: {
                    Text(failure ?? "")
                }
        }
    }
}

/// Use the footer's natural height until its contents need to scroll.
private struct PhoneDevelopmentPricingSettings: View {
    let practice: PhonePractice
    let syncAccess: PhonePricingSyncAccess
    let history: PhoneScheduleHistory
    let syncRevision: Int
    let didSave: () -> Void
    let syncStatus: String
    let canSync: Bool
    let syncNow: @MainActor () async -> Void
    let showsStartOver: Bool
    let canStartOver: Bool
    let startOver: () -> Void
    let showsInterruptedErase: Bool
    let canReviewInterruptedErase: Bool
    let reviewInterruptedErase: () -> Void
    var openParkedPractice: (() -> Void)?
    @State private var editing = false
    @State private var pricingConflict: SessionPricingConflictReview?
    @State private var shownConflict: SessionPricingConflictReview?
    @State private var error: String?
    @State private var showingBackup = false
    @State private var showingHours = false
    @State private var showingHelp = false
    @State private var showingAbout = false
    @Environment(\.tracksPayments) private var tracksPayments

    var body: some View {
        NavigationStack {
            List {
                Section("Account") {
                    PaymentTrackingToggle(enabled: tracksPayments, canWrite: syncAccess.binding() != nil) { enabled in
                        guard syncAccess.binding() != nil else { throw PracticeSyncError.headChanged }
                        try practice.store.setTracksPayments(enabled)
                        didSave()
                    }
                    Button("Practice Hours", systemImage: "clock") { showingHours = true }
                        .disabled(syncAccess.binding() == nil)
                    if tracksPayments, let pricingConflict {
                        Button("Review Pricing Conflict…", systemImage: "exclamationmark.circle") { shownConflict = pricingConflict }
                    } else if tracksPayments {
                        Button("Pricing", systemImage: "tag") { editing = true }
                            .disabled(syncAccess.binding() == nil)
                        if let undo = history.undoTitle {
                            Button("Undo \(undo)", systemImage: "arrow.uturn.backward") { reverse(.undo) }
                                .disabled(syncAccess.binding() == nil)
                        }
                        if let redo = history.redoTitle {
                            Button("Redo \(redo)", systemImage: "arrow.uturn.forward") { reverse(.redo) }
                                .disabled(syncAccess.binding() == nil)
                        }
                    }
                    Button("Backup & Restore", systemImage: "externaldrive") { showingBackup = true }
                        .disabled(syncAccess.binding() == nil)
                    if showsInterruptedErase {
                        Button("Review Interrupted Erase…", systemImage: "arrow.counterclockwise", action: reviewInterruptedErase)
                            .disabled(!canReviewInterruptedErase)
                    } else if showsStartOver {
                        Button("Start Over…", systemImage: "trash", role: .destructive, action: startOver)
                            .disabled(!canStartOver)
                    }
                }
                Section("iCloud") {
                    Text(syncStatus).foregroundStyle(.secondary)
                    Button("Sync Now", systemImage: "arrow.triangle.2.circlepath") {
                        Task { await syncNow() }
                    }
                    .disabled(!canSync)
                    if let openParkedPractice {
                        Button("Open This iPhone’s Data", action: openParkedPractice)
                            .disabled(syncAccess.binding() == nil)
                    }
                }
                Section("SlotIt") {
                    Button("Help", systemImage: "questionmark.circle") { showingHelp = true }
                    Button("About SlotIt", systemImage: "info.circle") { showingAbout = true }
                }
            }
            .navigationTitle("Settings")
            .phoneWorkspaceMenu()
            .sheet(isPresented: $showingBackup) {
                PhoneBackupView(practice: practice, allowsLocalRestore: false, onRestored: {})
            }
            .sheet(isPresented: $showingHours) {
                PracticeHoursSettings(store: practice.store, reader: practice.reader, revision: syncRevision,
                                      canWrite: { syncAccess.binding() != nil }, didSave: { didSave() })
            }
            .sheet(isPresented: $showingHelp) { PhoneHelpView() }
            .sheet(isPresented: $showingAbout) { PhoneAboutView() }
            .sheet(isPresented: $editing) {
                PhonePricingSettingsView(practice: practice, onEdit: history.record, didSave: didSave,
                                         syncAccess: syncAccess, syncRevision: syncRevision)
            }
            .sheet(isPresented: Binding(get: { shownConflict != nil }, set: { if !$0 { shownConflict = nil } })) {
                if let shownConflict, let binding = syncAccess.binding() {
                    SessionPricingConflictComparison(review: shownConflict, store: practice.store, binding: binding,
                                                     isAvailable: { syncAccess.binding() == binding }) {
                        history.invalidate(pricing: true)
                        pricingConflict = try? practice.store.reviewSessionPricingConflict()
                        didSave()
                    }
                }
            }
            .task(id: syncRevision) {
                let review = try? await practice.reader.read { try $0.reviewSessionPricingConflict() }
                guard !Task.isCancelled else { return }
                pricingConflict = review
            }
        }
        .alert("Couldn’t change pricing", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(error ?? "")
        }
    }

    private func reverse(_ direction: PhoneScheduleHistory.Direction) {
        guard syncAccess.binding() != nil else { return }
        do {
            if try history.perform(direction, in: practice.store) { didSave() }
        } catch SessionPricingError.settingsChanged {
            error = "Pricing changed on another device. Open Pricing to see the saved settings."
        } catch {
            self.error = "Open Pricing to review the current settings."
        }
    }
}

/// Redact the content windows that UIKit captures for the app switcher.
private struct PhoneTrialPrivacyCover: UIViewRepresentable {
    let suspended: Bool
    let onDeactivate: () -> Void

    func makeUIView(context: Context) -> Anchor { Anchor(frame: .zero) }

    func updateUIView(_ anchor: Anchor, context: Context) {
        anchor.onDeactivate = onDeactivate
        anchor.suspended = suspended
        anchor.refresh()
    }

    static func dismantleUIView(_ anchor: Anchor, coordinator: ()) { anchor.disconnect() }

    final class Anchor: UIView {
        private weak var contentWindow: UIWindow?
        private var covers: [ObjectIdentifier: UIView] = [:]
        var onDeactivate: (() -> Void)?
        var suspended = false

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard window !== contentWindow else { return }
            disconnect()
            guard let window, let scene = window.windowScene else { return }
            contentWindow = window
            NotificationCenter.default.addObserver(self, selector: #selector(deactivate(_:)),
                name: UIScene.willDeactivateNotification, object: scene)
            NotificationCenter.default.addObserver(self, selector: #selector(enterBackground(_:)),
                name: UIScene.didEnterBackgroundNotification, object: scene)
            refresh()
        }

        func refresh() {
            guard let scene = contentWindow?.windowScene else { return }
            if suspended || scene.activationState != .foregroundActive { show(in: scene) }
            else { hide() }
        }

        func disconnect() {
            NotificationCenter.default.removeObserver(self)
            hide()
            contentWindow = nil
        }

        @objc private func deactivate(_ notification: Notification) {
            enterBackground(notification)
            onDeactivate?()
        }

        @objc private func enterBackground(_ notification: Notification) {
            if let scene = contentWindow?.windowScene { show(in: scene) }
        }

        private func show(in scene: UIWindowScene) {
            for window in scene.windows where !window.isHidden {
                let id = ObjectIdentifier(window)
                if let cover = covers[id], cover.superview === window {
                    window.bringSubviewToFront(cover)
                    continue
                }
                let cover = UIView(frame: window.bounds)
                cover.autoresizingMask = [.flexibleWidth, .flexibleHeight]
                cover.backgroundColor = .systemBackground
                cover.accessibilityViewIsModal = true
                cover.isAccessibilityElement = true
                cover.accessibilityLabel = "SlotIt data hidden"
                cover.accessibilityIdentifier = "development.privacy-cover"
                window.addSubview(cover)
                covers[id] = cover
            }
            contentWindow?.endEditing(true)
        }

        private func hide() {
            for cover in covers.values { cover.removeFromSuperview() }
            covers.removeAll()
        }
    }
}
#endif
