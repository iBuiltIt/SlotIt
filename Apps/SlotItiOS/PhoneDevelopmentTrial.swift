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
    @State private var showingPreservedWork = false
    @State private var showingRecurringEndDates = false
    @State private var replacementReview: ReplacementReview?
    @State private var replacementFailure: String?
    @State private var hasParkedSetupPractice = false
    @State private var canCreatePractice = false
    @State private var recovery: PracticeSyncRecoveryReview?
    @State private var syncIssues = PracticeSyncIssues()
    @State private var selectedProfile: Client?
    @State private var selectedBooking: PracticeSyncIssues.Visit?
    @State private var noteComparison: SessionNoteComparisonRequest?
    @State private var showingPricingIssue = false
    @Environment(\.scenePhase) private var scenePhase

    @State private var scheduleHistory = PhoneScheduleHistory()
    private var usesSharedSetup: Bool { setupWorkspace == nil }

    private struct ReplacementReview {
        let binding: PracticeSyncBinding
        var interrupted: DevelopmentPracticeReplacementReview?
        var isStartOver = true
    }

    private enum ReplacementProgress {
        case startingOver, restoring, updatingFromICloud
    }

    init(setupWorkspace: PhoneSetupDevelopmentWorkspace? = nil, sync: DevelopmentSyncHost? = nil,
         onOpenLocal: (() -> Void)? = nil) {
        self.setupWorkspace = setupWorkspace
        self.onOpenLocal = onOpenLocal
        _sync = State(initialValue: sync ?? DevelopmentSyncHost())
    }

    var body: some View {
        workspace
        .accessibilityHidden(replacementProgress != nil)
        .disabled(replacementProgress != nil)
        .overlay {
            if let replacementProgress {
                VStack(spacing: 12) {
                    ProgressView().progressViewStyle(.circular)
                    Text(replacementProgress == .startingOver ? "Starting over…" :
                         replacementProgress == .restoring ? "Restoring backup…" : "Updating SlotIt from iCloud…")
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
            selectedProfile = nil
            selectedBooking = nil
            noteComparison = nil
            showingPricingIssue = false
            showingPreservedWork = false
            showingRecurringEndDates = false
            replacementReview = nil
            scheduleHistory = PhoneScheduleHistory()
            navigation.removeSyncIssues()
        }
        .modifier(replacementConfirmation)
        .confirmationDialog("Continue uploading your SlotIt data?",
                            isPresented: $showingPublish, titleVisibility: .visible) {
            Button("Connect to iCloud") { Task { await publishPractice() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Open SlotIt on your Mac with the same Apple Account to use your data.")
        }
        .task {
            guard !checked else { return }
            checked = true
            await open()
        }

        .task(id: scenePhase == .active && foregroundRequest == nil ? sync.retryBinding : nil) {
            if scenePhase == .active, foregroundRequest == nil { await sync.retryWhileNeeded() }
        }
        .task(id: foregroundFetchBinding) {
            guard let binding = foregroundFetchBinding else { return }
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(60), tolerance: .seconds(3)) } catch { return }
                guard !Task.isCancelled, foregroundFetchBinding == binding else { return }
                await sync.session.checkForRemoteChanges(for: binding)
            }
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
            } else if let recovery, sync.access?.account == recovery.revision.head.account {
                PracticeRecoveryView(review: recovery, resolve: { action in
                    Task { await recover(recovery, action: action) }
                }, checkAgain: { Task { await open() } })
                .id(recovery.revision.changeTag)
                .disabled(loading)
            } else {
                ContentUnavailableView {
                    Label(usesSharedSetup ? "Set Up SlotIt" : "Open Your SlotIt Data", systemImage: "icloud")
                } description: {
                    if usesSharedSetup {
                        if canCreatePractice {
                            Text("Use the same Apple Account on your Mac to open your SlotIt data.")
                        } else if loading {
                            Text("Checking iCloud for your SlotIt data…")
                        } else if let failure = sync.failure {
                            Text(failure)
                        }
                    } else if let failure = sync.failure {
                        Text(failure)
                    } else {
                        Text("Verify the Apple Account you used to sync your SlotIt data.")
                    }
                } actions: {
                    if usesSharedSetup {
                        if canCreatePractice {
                            Button("Set Up SlotIt") {
                                createPractice()
                                Task { await publishPractice() }
                            }
                        } else {
                            Button("Check iCloud Again") { Task { await open() } }
                        }
                    } else {
                        Button("Verify iCloud Account") { Task { await open() } }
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

    private var foregroundFetchBinding: PracticeSyncBinding? {
        guard canEditWorkspace, practice != nil, sync.access?.canSync == true,
              sync.cachedBinding == sync.session.binding else { return nil }
        return sync.cachedBinding
    }

    private var replacementBinding: PracticeSyncBinding? {
        guard usesSharedSetup, scenePhase == .active, foregroundRequest == nil, !loading,
              !sync.session.isBusy, sync.access?.canSync == true, sync.session.replacementRequired == nil,
              let binding = sync.cachedBinding, sync.session.binding == binding else { return nil }
        return binding
    }

    private var canStartOver: Bool { canEditWorkspace && replacementBinding != nil }

    private var replacementConfirmation: some ViewModifier {
        PhoneReplacementConfirmation(review: $replacementReview, failure: $replacementFailure, onConfirm: { review, cancel in
            Task { await runReplacement(review, cancel: cancel) }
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
            canCreatePractice = false
            localSample = nil
            recovery = nil
            replacementReview = nil
            replacementFailure = nil
            replacementProgress = nil
            hasParkedSetupPractice = false
            showingPublish = false
            showingPreservedWork = false
            showingRecurringEndDates = false
            selectedProfile = nil
            selectedBooking = nil
            noteComparison = nil
            showingPricingIssue = false
            syncIssues = PracticeSyncIssues()
            navigation = PhoneWorkspaceNavigation()
        }
    }

    private func trialWorkspace(_ practice: PhonePractice) -> some View {
        let revision = sync.revision + localWorkspaceRevision
        let noteAccess = sync.noteComparisonAccess(in: practice.store, reader: practice.reader) { canEditWorkspace }
        return PhoneWorkspacePages(practice: practice, revision: revision, navigation: navigation,
                                   hasSyncIssues: needsSyncAttention) { page in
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
                    .environment(\.sessionNoteComparisonAccess, noteAccess)
                    .disabled(!canEditWorkspace)
            case .overview:
                PhoneOverviewView(practice: practice, isVisible: navigation.page == .overview, dataRevision: revision)
            case .syncIssues:
                if let binding = sync.cachedBinding {
                    syncIssueReview(practice, binding: binding)
                        .environment(sync)
                }
            case .settings:
                if let binding = sync.cachedBinding {
                    PhoneDevelopmentPricingSettings(practice: practice, syncAccess: pricingAccess(for: practice),
                        history: scheduleHistory, syncRevision: revision, didSave: localEdit,
                        syncStatus: sync.statusMessage, canSync: canSyncNow, syncNow: syncNow,
                        backupDestination: backupDestination(for: practice, binding: binding),
                        showsStartOver: usesSharedSetup, canStartOver: canStartOver,
                        startOver: {
                            if canStartOver, let binding = replacementBinding { replacementReview = ReplacementReview(binding: binding) }
                        },
                        showsInterruptedReplacement: usesSharedSetup && sync.session.initiatingReplacement && sync.session.replacementRequired == nil,
                        interruptedStartOver: sync.session.initiatingStartOver,
                        canReviewInterruptedReplacement: replacementBinding != nil,
                        reviewInterruptedReplacement: { Task { await reviewInterruptedReplacement() } },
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
                                Button(usesSharedSetup ? "Connect to iCloud…" : "Retry Publication…") {
                                    showingPublish = true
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
        .modifier(PhoneDraftRecovery(practice: practice, canEdit: canEditWorkspace && (sync.cachedBinding == nil || noteAccess != nil),
                                     noteAccess: noteAccess, savedNote: localEdit) { receipt in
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
        return PhoneCalendarView(practice: practice, dataRevision: revision, scheduleHistory: scheduleHistory,
                                 writesEnabled: { canEditWorkspace }, onLocalEdit: localEdit) { day in
            DayView(practice: practice, date: day.date, selectedVisit: day.visitID,
                    visibleClientIDs: day.visibleClientIDs,
                    dataRevision: revision, scheduleHistory: scheduleHistory, developmentSync: true,
                    hasSyncBinding: sync.cachedBinding != nil,
                    writesEnabled: { canEditWorkspace },
                    onLocalEdit: localEdit, onOpenClient: { id, visitID in
                        navigation.openClient(id, fromVisit: visitID)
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
        scenePhase == .active && foregroundRequest == nil && !loading && sync.canRetrySync
            && sync.session.replacementRequired == nil
    }

    private func syncNow() async {
        guard canSyncNow else { return }
        await sync.syncNow()
    }

    private var needsSyncAttention: Bool {
        sync.cachedBinding != nil && (syncIssues.hasReview || syncNeedsAction)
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
                if syncIssues.hasPreservedWork {
                    Button("Preserved Work…") { showingPreservedWork = true }
                        .disabled(!canReview())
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
                            Text(booking.dateLabel)
                                .font(.subheadline).foregroundStyle(.secondary)
                        }
                    }
                    .disabled(!canReview())
                }
                ForEach(syncIssues.notes) { note in
                    Button {
                        guard canReview(), let access = sync.noteComparisonAccess(in: practice.store, reader: practice.reader,
                                                                                  foreground: { canEditWorkspace }) else { return }
                        noteComparison = SessionNoteComparisonRequest(id: note.id, access: access)
                    } label: {
                        VStack(alignment: .leading) {
                            Text("Compare Note Versions")
                            Text("\(note.name), \(note.dateLabel)").font(.subheadline).foregroundStyle(.secondary)
                        }
                    }
                    .accessibilityIdentifier("compare-note-versions")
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
            .sheet(item: $noteComparison) { SessionNoteConflictComparison(request: $0) }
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
                PreservedWorkView(sync: sync, store: practice.store, reader: practice.reader, binding: binding) {
                    syncIssues.hasPreservedWork = false
                    if !needsSyncAttention { navigation.removeSyncIssues() }
                }
            }
            .sheet(isPresented: $showingRecurringEndDates) {
                if let recurringEndDateAccess {
                    RecurringAttendeeStopInventorySheet(access: recurringEndDateAccess, revision: revision)
                }
            }
        }
    }

    private var recurringEndDateAccess: RecurringAttendeeStopInventoryAccess? {
        guard let practice else { return nil }
        return sync.recurringAttendeeStopInventoryAccess(in: practice.store) { canEditWorkspace }
    }

    private func open() async {
        guard !loading else { return }
        loading = true
        canCreatePractice = false
        recovery = nil
        defer { loading = false }
        do {
            if setupWorkspace != nil || sync.access == nil || foregroundVerificationFailed || practice == nil {
                try await sync.verifyAccount()
            }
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
                    try await connect(PhonePractice.openPublicationSource(sample), binding: sampleBinding)
                } else {
                    localSample = sample
                    sampleNeedsRetry = state.journal != nil
                    practice = PhonePractice.openPublicationSource(sample)
                }
            } else if access.canSync {
                switch try await connection.checkCloud(access: access) {
                case .active(let binding):
                    try await downloadAndAdopt(binding, access: access)
                case .absent, .uninitialized:
                    canCreatePractice = true
                case .staging(let revision), .cutover(let revision):
                    recovery = try await sync.session.reviewRecovery(revision, access: access)
                }
            }
            if sync.cachedBinding != nil, practice != nil, access.canSync { await sync.syncNow() }
        } catch {
            sync.display(error)
        }
    }

    private func recover(_ review: PracticeSyncRecoveryReview, action: PracticeSyncRecoveryReview.Action) async {
        guard !loading, recovery == review, let access = sync.access, sync.cachedBinding == nil,
              usesSharedSetup, practice == nil, localSample == nil else { return }
        loading = true
        recovery = nil
        defer { loading = false }
        do {
            let binding = try await sync.session.resolveRecovery(review, action: action, access: access)
            try await downloadAndAdopt(binding, access: access)
            await sync.syncNow()
        } catch { sync.display(error) }
    }

    private func downloadAndAdopt(_ binding: PracticeSyncBinding, access: DevelopmentPracticeSyncAccess) async throws {
        let download = try await sync.session.downloadPractice(access: access, expectedPracticeID: binding.practiceID)
        guard download.binding == binding else { throw PracticeSyncError.headChanged }
        try await adopt(download, access: access)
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
            let loaded = PhonePractice.openPublicationSource(source, location: .setupLocal(workspace.id))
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

    private func backupDestination(for current: PhonePractice, binding: PracticeSyncBinding) -> PhoneBackupView.Destination {
        guard usesSharedSetup else { return .exportOnly }
        let verify: () throws -> Void = {
            guard let access = sync.access, access.account == binding.account else { throw PracticeSyncError.wrongAccount }
            try sync.session.verifyLocalAccess(access)
            guard practice === current, canEditWorkspace, sync.cachedBinding == binding,
                  sync.session.canPresentLocalReview(in: current.store, binding: binding, access: access)
            else { throw PracticeSyncError.headChanged }
        }
        return .shared(PhoneSharedRestore(binding: binding, canRestore: {
            canEditWorkspace && practice === current && replacementBinding == binding
        }, verify: verify, replace: { preparation, discard in
            try verify()
            guard preparation.binding == binding, !preparation.isStartOver else { throw PracticeSyncError.headChanged }
            try await performReplacement(binding, progress: .restoring) { store, access in
                try await sync.session.replacePractice(in: store, preparation: preparation, discardUnsent: discard, access: access)
            }
        }))
    }

    private func reviewInterruptedReplacement() async {
        guard let binding = replacementBinding, sync.session.initiatingReplacement,
              let current = practice, let access = sync.access else { return }
        do {
            let review = try await sync.session.reviewReplacementAttempt(in: current.store, access: access)
            guard replacementBinding == binding, sync.session.initiatingReplacement else { return }
            replacementReview = ReplacementReview(binding: binding, interrupted: review, isStartOver: sync.session.initiatingStartOver)
        } catch { showReplacementFailure(error) }
    }

    private func runReplacement(_ review: ReplacementReview, cancel: Bool) async {
        guard review.interrupted == nil ? canStartOver : sync.session.initiatingReplacement else { return }
        do {
            let progress: ReplacementProgress = review.isStartOver ? .startingOver : .restoring
            try await performReplacement(review.binding, progress: cancel ? nil : progress) { store, access in
                if let interrupted = review.interrupted {
                    if cancel {
                        try await sync.session.abortPracticeReplacement(in: store, attemptID: interrupted.attemptID, access: access)
                    } else {
                        try await sync.session.replacePractice(in: store, preparation: nil,
                            expectedAttemptID: interrupted.attemptID, access: access)
                    }
                } else {
                    let prepared = try store.prepareEmptyPracticeReplacement(replacing: review.binding)
                    try await sync.session.replacePractice(in: store, preparation: prepared, discardUnsent: true, access: access)
                }
            }
        } catch { showReplacementFailure(error) }
    }

    private func performReplacement(_ binding: PracticeSyncBinding, progress: ReplacementProgress?,
                                    command: @MainActor (PracticeStore, DevelopmentPracticeSyncAccess) async throws -> Void) async throws {
        guard replacementBinding == binding, let current = practice, let access = sync.access else {
            throw PracticeSyncError.headChanged
        }
        loading = true
        replacementProgress = progress
        defer { loading = false }
        do {
            try await command(current.store, access)
            try await connect(current, binding: binding)
            await sync.syncNow()
            // Keep the progress screen until this iPhone opens the replacement.
            if sync.session.replacementRequired == nil { replacementProgress = nil }
        } catch {
            replacementProgress = nil
            if sync.access?.account == access.account, sync.session.binding == nil {
                try? await connect(current, binding: binding)
            }
            throw error
        }
    }

    private func showReplacementFailure(_ error: any Error) {
        sync.display(error)
        replacementFailure = sync.failure ?? "Open Settings and check that SlotIt can reach iCloud, then try again."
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
        do {
            let accepted = try current.store.syncInitializationStore.initializationState(for: access.account).acceptedBinding
            let replacement: PracticeSyncBinding
            if accepted == target { replacement = target }
            else { replacement = try await sync.adoptRequiredReplacement(in: current.store) }
            guard let opened = try connection.reopenSelected(binding: source, location: location, access: access),
                  opened.binding == replacement else { throw PracticeSyncError.headChanged }
            try await connect(opened.practice, binding: replacement)
            await sync.syncNow()
        } catch { sync.display(error) }
    }

    private func createPractice() {
        guard !loading, practice == nil, let access = sync.access else { return }
        do {
            let sample = try connection.createPractice(access: access)
            localSample = sample
            sampleNeedsRetry = false
            practice = PhonePractice.openPublicationSource(sample)
        } catch { sync.display(error) }
    }

    private func publishPractice() async {
        guard !loading, let access = sync.access, let localSample else { return }
        loading = true
        defer { loading = false }
        do {
            let binding = try await connection.publishConfirmedPractice(localSample, access: access)
            let location = setupWorkspace.map { PhonePractice.DevelopmentLocation.setupLocal($0.id) } ?? .phoneFirst
            try await connect(PhonePractice.openPublicationSource(localSample, location: location), binding: binding)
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

    private func adopt(_ download: PracticeSyncDownload, access: DevelopmentPracticeSyncAccess) async throws {
        try await sync.session.verifyDownloadForAdoption(download, access: access)
        let loaded = try PhonePractice.openDevelopmentCopy(binding: download.binding, download: download)
        try await connect(loaded, binding: download.binding)
    }

    private struct PhoneReplacementConfirmation: ViewModifier {
        @Binding var review: ReplacementReview?
        @Binding var failure: String?
        let onConfirm: (ReplacementReview, Bool) -> Void

        func body(content: Content) -> some View {
            content
                .confirmationDialog(review?.interrupted == nil ? "Erase your SlotIt data on all devices?" :
                                    review?.isStartOver == true ? "Finish erasing your SlotIt data?" : "Finish restoring your backup?",
                    isPresented: Binding(get: { review != nil }, set: { if !$0 { review = nil } }),
                    titleVisibility: .visible, presenting: review) { review in
                        if let interrupted = review.interrupted {
                            Button(review.isStartOver ? "Continue Erase" : "Continue Restore", role: .destructive) { onConfirm(review, false) }
                            if interrupted.canCancel {
                                Button(review.isStartOver ? "Cancel Erase and Keep Data" : "Cancel Restore and Keep Data") { onConfirm(review, true) }
                            }
                            Button("Back", role: .cancel) {}
                        } else {
                            Button("Erase SlotIt Data on All Devices", role: .destructive) { onConfirm(review, false) }
                            Button("Cancel", role: .cancel) {}
                        }
                    } message: { review in
                        if review.interrupted == nil {
                            Text("This removes your current clients, appointments, payments, and unsent changes. Your other devices start with an empty calendar the next time they sync.")
                        } else if review.isStartOver {
                            Text("SlotIt paused the erase. Continuing will open an empty calendar on all devices the next time they sync.")
                        } else {
                            Text("Continuing will replace your SlotIt data on all devices using the backup and choices you already confirmed.")
                        }
                    }
                .alert("Couldn’t complete this action", isPresented: Binding(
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
    let backupDestination: PhoneBackupView.Destination
    let showsStartOver: Bool
    let canStartOver: Bool
    let startOver: () -> Void
    let showsInterruptedReplacement: Bool
    let interruptedStartOver: Bool
    let canReviewInterruptedReplacement: Bool
    let reviewInterruptedReplacement: () -> Void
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
                    if showsInterruptedReplacement {
                        Button(interruptedStartOver ? "Review Interrupted Erase…" : "Review Interrupted Restore…",
                               systemImage: "arrow.counterclockwise", action: reviewInterruptedReplacement)
                            .disabled(!canReviewInterruptedReplacement)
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
                PhoneBackupView(practice: practice, destination: backupDestination)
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
