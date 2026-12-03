#if DEBUG && SLOTIT_DEVELOPMENT_SYNC
import SlotItStore
import SlotItSync
import SwiftUI

struct PhoneDevelopmentTrial: View {
    @State private var sync = DevelopmentSyncHost()
    @State private var practice: PhonePractice?
    @State private var localSample: PhoneDevelopmentFirstConnection.Sample?
    @State private var cloudChoice: PracticeSyncBinding?
    @State private var showingPublish = false
    @State private var sampleNeedsRetry = false
    @State private var localProfileRevision = 0
    @State private var checked = false
    @State private var loading = false
    @Environment(\.scenePhase) private var scenePhase

    static let isSelected: Bool = {
        let defaults = UserDefaults.standard
        let args = ProcessInfo.processInfo.arguments
        if args.contains("--development-sync") { defaults.set(true, forKey: "opensDevelopmentSync") }
        if args.contains("--fake-practice") { defaults.set(false, forKey: "opensDevelopmentSync") }
        return defaults.bool(forKey: "opensDevelopmentSync")
    }()

    var body: some View {
        Group {
            if sync.access != nil, let practice {
                trialWorkspace(practice)
                .id(ObjectIdentifier(practice))
                .environment(\.calendar, practice.calendar)
                .environment(\.timeZone, practice.calendar.timeZone)
            } else {
                ContentUnavailableView {
                    Label("Development Practice", systemImage: "icloud")
                } description: {
                    Text(DevelopmentSyncHost.includesClientProfiles
                         ? "The sample practice syncs client profiles and dated solo visits."
                         : "The sample practice syncs dated solo visits.")
                } actions: {
                    if sync.access == nil {
                        Button("Verify iCloud Account") { Task { await open(download: false) } }
                    } else {
                        Button("Open iCloud Sample") { Task { await inspectCloud() } }
                        Button("Create Sample on This iPhone", action: createSample)
                    }
                }
                .disabled(loading)
            }
        }
        .safeAreaInset(edge: .bottom) {
            ViewThatFits(in: .horizontal) {
                HStack {
                    status
                    Spacer()
                    controls
                }
                VStack(alignment: .leading, spacing: 4) {
                    status
                    controls
                }
            }
            .padding(.horizontal)
            .padding(.vertical, 8)
            .background(.regularMaterial)
        }
        .confirmationDialog("Publish this sample to iCloud?", isPresented: $showingPublish, titleVisibility: .visible) {
            Button("Publish Sample Practice") { Task { await publishSample() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("An empty Mac can open this sample using the same iCloud account.")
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
            await open(download: ProcessInfo.processInfo.arguments.contains("--open-development-practice"))
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active, sync.access != nil, sync.cachedBinding != nil, practice != nil {
                Task { await sync.syncNow() }
            }
        }
        .onChange(of: sync.access?.account) {
            if sync.access == nil {
                practice = nil
                localSample = nil
                cloudChoice = nil
            }
        }
    }

    @ViewBuilder
    private func trialWorkspace(_ practice: PhonePractice) -> some View {
        if DevelopmentSyncHost.includesClientProfiles, sync.cachedBinding != nil {
            TabView {
                calendar(practice).tabItem { Label("Calendar", systemImage: "calendar") }
                PhoneClientsView(practice: practice, dataRevision: sync.revision, profilesOnly: true,
                    didChangeWorkspace: {
                        localProfileRevision += 1
                        sync.localEditCommitted()
                    }, onOpenVisit: { _, _ in })
                    .disabled(sync.editsPaused)
                    .tabItem { Label("Clients", systemImage: "person.2") }
            }
        } else {
            calendar(practice)
        }
    }

    private func calendar(_ practice: PhonePractice) -> some View {
        let revision = sync.revision + localProfileRevision
        return PhoneCalendarView(practice: practice, dataRevision: revision) { day in
            DayView(practice: practice, date: day.date, selectedVisit: day.visitID,
                    dataRevision: revision, developmentSync: true,
                    writesEnabled: !loading && !sampleNeedsRetry && !sync.editsPaused,
                    onLocalEdit: sync.localEditCommitted)
        }
    }

    private var connection: PhoneDevelopmentFirstConnection {
        PhoneDevelopmentFirstConnection(session: sync.session)
    }

    private var status: some View {
        Text(localSample != nil && sync.cachedBinding == nil && sync.failure == nil && !loading
             ? "Saved on this iPhone." : sync.statusMessage)
            .font(.footnote)
    }

    @ViewBuilder
    private var controls: some View {
        if sync.access != nil, practice != nil {
            if sync.cachedBinding != nil {
                Button("Sync Now") { Task { await sync.syncNow() } }.disabled(sync.session.isBusy)
            } else {
                Button(sampleNeedsRetry ? "Retry Publication…" : "Publish Sample Practice…") { showingPublish = true }
                    .disabled(loading)
                if sync.failure != nil { Button("Open iCloud Sample") { Task { await inspectCloud() } }.disabled(loading) }
            }
        }
    }

    private func open(download shouldDownload: Bool) async {
        guard !loading else { return }
        loading = true
        defer { loading = false }
        do {
            if sync.access == nil { try await sync.verifyAccount() }
            guard let access = sync.access else { return }
            let sample = try connection.existingSample(access: access)
            let sampleState = try sample?.initializationState()
            let sampleBinding = sampleState?.acceptedBinding
            if let binding = sync.cachedBinding {
                let loaded: PhonePractice
                if let sample, sampleBinding == binding { loaded = PhonePractice.openDevelopmentSample(sample) }
                else { loaded = try PhonePractice.openDevelopmentCopy(binding: binding) }
                practice = loaded
                try await sync.connect(loaded.store, binding: binding)
            } else if let sample, let sampleBinding {
                guard try await connection.checkCloud(access: access) == .active(sampleBinding) else {
                    throw PracticeSyncError.headChanged
                }
                try await connect(sample, binding: sampleBinding)
            } else if let sample {
                localSample = sample
                sampleNeedsRetry = sampleState?.journal != nil
                practice = PhonePractice.openDevelopmentSample(sample)
            } else if shouldDownload {
                let download = try await sync.session.downloadPractice(access: access)
                try await adopt(download, access: access)
            }
            if sync.cachedBinding != nil, practice != nil, access.canSync { await sync.syncNow() }
        } catch {
            sync.display(error)
        }
    }

    private func createSample() {
        guard !loading, practice == nil, let access = sync.access else { return }
        do {
            let sample = try connection.createSample(access: access)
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
            try await connect(localSample, binding: binding)
            await sync.syncNow()
        } catch {
            sampleNeedsRetry = (try? localSample.initializationState().journal) != nil
            sync.display(error)
        }
    }

    private func connect(_ sample: PhoneDevelopmentFirstConnection.Sample, binding: PracticeSyncBinding) async throws {
        let loaded = PhonePractice.openDevelopmentSample(sample)
        try await sync.connect(loaded.store, binding: binding)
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
        try await sync.connect(loaded.store, binding: download.binding)
        practice = loaded
        localSample = nil
        sampleNeedsRetry = false
    }
}
#endif
