#if DEBUG && SLOTIT_DEVELOPMENT_SYNC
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
    @State private var usesLegacyWorkspace = false
    @State private var hasSeparateWorkspace = false
    @State private var choosing = false
    @State private var cloudChoice: PracticeSyncBinding?
    @State private var askingToPublish = false
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        Group {
            if sync.access != nil, usesLegacyWorkspace || practice != nil {
                CalendarWindow(profileDraftGuard: profileDraftGuard, checkedStartupSettings: $checkedStartupSettings,
                               practice: $practice, openAttempt: $openAttempt)
                    .disabled(sync.editsPaused)
            } else {
                ContentUnavailableView {
                    Label("Development Practice", systemImage: "icloud")
                } description: {
                    if cloudChoice != nil && hasSeparateWorkspace {
                        Text("Opening the iCloud sample keeps this Mac’s sample in its own local copy.")
                    } else {
                        Text(DevelopmentSyncHost.includesClientProfiles
                             ? "The sample practice syncs client profiles and dated solo visits."
                             : "The sample practice syncs dated solo visits.")
                    }
                } actions: {
                    if sync.access == nil {
                        Button("Verify iCloud Account") { Task { await verify() } }
                    } else {
                        if let cloudChoice {
                            Button("Open iCloud Sample") { Task { await adopt(cloudChoice) } }
                        }
                        Button(hasSeparateWorkspace ? "Keep This Mac Sample" : "Create Mac Sample", action: openLegacy)
                    }
                }
                .disabled(choosing)
            }
        }
        .safeAreaInset(edge: .bottom) {
            HStack {
                Text(sync.statusMessage).font(.callout)
                Spacer()
                if sync.access != nil, practice != nil {
                    if sync.cachedBinding == nil {
                        Button("Publish Sample Practice…") { askingToPublish = true }
                            .disabled(sync.session.isBusy || choosing)
                    } else {
                        Button("Sync Now") { Task { await sync.syncNow() } }.disabled(sync.session.isBusy)
                    }
                }
            }
            .padding()
            .background(.regularMaterial)
        }
        .confirmationDialog("Publish the sample practice to iCloud?", isPresented: $askingToPublish, titleVisibility: .visible) {
            Button("Publish Sample Practice") { Task { await connectOrPublish(allowPublish: true) } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The signed iPhone build can open this practice using the same iCloud account.")
        }
        .task {
            guard !initialized else { return }
            initialized = true
            await verify()
        }
        .task(id: practice.map(ObjectIdentifier.init)) {
            if usesLegacyWorkspace, practice != nil {
                await connectOrPublish(allowPublish: ProcessInfo.processInfo.arguments.contains("--publish-development-practice"))
            }
        }
        .onChange(of: practice?.appointments) { sync.localEditCommitted() }
        .onChange(of: practice?.clientProfileRevisions) {
            if DevelopmentSyncHost.includesClientProfiles { sync.localEditCommitted() }
        }
        .onChange(of: sync.revision) {
            practice?.refreshAfterSessionBookingEdit()
            if DevelopmentSyncHost.includesClientProfiles {
                Task { await practice?.refreshDevelopmentClientProfiles() }
            }
        }
        .onChange(of: sync.access?.account) {
            if sync.access == nil {
                practice = nil
                usesLegacyWorkspace = false
                cloudChoice = nil
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active, sync.access != nil, sync.cachedBinding != nil {
                Task { await sync.syncNow() }
            }
        }
    }

    private func verify() async {
        guard !choosing else { return }
        choosing = true
        defer { choosing = false }
        do {
            try await sync.verifyAccount()
            guard let access = sync.access else { return }
            let adoption = MacDevelopmentPracticeAdoption(session: sync.session)
            hasSeparateWorkspace = try adoption.hasSeparateMacWorkspace()
            if let binding = sync.cachedBinding {
                if let opened = try adoption.reopen(selected: binding, access: access) {
                    try await connect(opened)
                } else {
                    let database = DevelopmentSyncHost.directory.appending(path: "Practice.sqlite")
                    let attributes = try database.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                    guard attributes.isRegularFile == true, attributes.isSymbolicLink != true else { throw PracticeSyncError.headChanged }
                    let loaded = try await CalendarPractice.open()
                    guard try loaded.store.syncInitializationStore.initializationState(for: access.account).acceptedBinding == binding
                    else { throw PracticeSyncError.headChanged }
                    try await sync.connect(loaded.store, binding: binding)
                    practice = loaded
                    if access.canSync { await sync.syncNow() }
                }
                return
            }
            if ProcessInfo.processInfo.arguments.contains("--publish-development-practice") {
                openLegacy()
                return
            }
            if access.canSync, case .active(let binding) = try await sync.session.inspectHead(access: access) {
                cloudChoice = binding
            }
        } catch { sync.display(error) }
    }

    private func openLegacy() {
        usesLegacyWorkspace = true
        cloudChoice = nil
    }

    private func adopt(_ binding: PracticeSyncBinding) async {
        guard !choosing, let access = sync.access else { return }
        choosing = true
        defer { choosing = false }
        do {
            let opened = try await MacDevelopmentPracticeAdoption(session: sync.session).adopt(selected: binding, access: access)
            try await connect(opened)
        } catch { sync.display(error) }
    }

    private func connect(_ opened: MacDevelopmentPracticeAdoption.Opened) async throws {
        let loaded = try await CalendarPractice.openDevelopmentAdoption(opened)
        try await sync.connect(loaded.store, binding: opened.binding)
        practice = loaded
        cloudChoice = nil
        if sync.access?.canSync == true { await sync.syncNow() }
    }

    private func connectOrPublish(allowPublish: Bool) async {
        guard let access = sync.access, let store = practice?.store else { return }
        do {
            let saved = try store.syncInitializationStore.initializationState(for: access.account)
            if let accepted = saved.acceptedBinding {
                try await sync.connect(store, binding: accepted)
            } else if allowPublish {
                let binding = try await sync.session.publishFirstPractice(store, access: access)
                try await sync.connect(store, binding: binding)
            }
            if sync.cachedBinding != nil, access.canSync { await sync.syncNow() }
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
