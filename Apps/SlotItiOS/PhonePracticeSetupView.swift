import SlotItStore
import SwiftUI

struct PhonePracticeSetupView: View {
    struct Actions {
        let createLocal: @MainActor () async throws -> Void
        var checkCloud: (@MainActor () async throws -> PhonePracticeSetupCloud)?
        /// Recheck this account and generation before opening. A local practice can be parked in its own workspace.
        var openCloud: (@MainActor (PhonePracticeSetupOpenRequest) async throws -> Void)?
        var publishLocal: (@MainActor (PracticeSyncAccount) async throws -> Void)?
        var keepLocal: @MainActor () -> Void = {}
        let didRestore: @MainActor () -> Void
    }

    let practice: PhonePractice
    let context: PhonePracticeSetupContext
    let actions: Actions

    @Environment(\.dismiss) private var dismiss
    @State private var decision = PhonePracticeSetupDecision.choose
    @State private var active: Activity?
    @State private var worker: Task<Void, Never>?
    @State private var error: String?
    @State private var showingRestore = false
    @AccessibilityFocusState private var focus: Focus?

    private enum Focus: Hashable { case heading, error }

    private enum Activity: Sendable {
        case creating, checking, opening, publishing

        var progress: String {
            switch self {
            case .creating: "Creating practice…"
            case .checking: "Checking iCloud…"
            case .opening: "Opening the iCloud practice…"
            case .publishing: "Publishing this practice…"
            }
        }

        var failure: String {
            switch self {
            case .creating: "Couldn’t create a practice on this iPhone. Try again."
            case .checking: "Couldn’t check iCloud. Try again."
            case .opening: "Couldn’t open the iCloud practice. Try again."
            case .publishing: "Couldn’t publish this practice. Check iCloud and try again."
            }
        }
    }

    var body: some View {
        NavigationStack {
            List {
                choices
                    .disabled(active != nil)
                if let active {
                    ProgressView(active.progress)
                        .accessibilityIdentifier("practiceSetup.progress")
                }
                if let error {
                    Text(error)
                        .accessibilityIdentifier("practiceSetup.error")
                        .accessibilityFocused($focus, equals: .error)
                        .onAppear { focus = .error }
                }
            }
            .navigationTitle(context == .fresh ? "Set Up SlotIt" : "Connect to iCloud")
            .navigationBarTitleDisplayMode(.inline)
        }
        .onChange(of: context) {
            stop()
            decision = .choose
            error = nil
        }
        .onDisappear(perform: stop)
        .interactiveDismissDisabled(active != nil)
        .sheet(isPresented: $showingRestore) {
            PhoneBackupView(practice: practice, allowsLocalRestore: true, onRestored: actions.didRestore)
        }
    }

    @ViewBuilder
    private var choices: some View {
        switch decision {
        case .choose:
            initialChoices
        case .noCloudPractice:
            Section {
                heading("No practice in iCloud", id: "practiceSetup.noCloud")
                Text(context == .fresh && actions.publishLocal != nil
                     ? "Create a practice on this iPhone, then connect it to iCloud in Settings."
                     : "Open a practice on your Mac and connect it to iCloud to use it here.")
                    .foregroundStyle(.secondary)
                Button("Check Again", systemImage: "arrow.clockwise", action: checkCloud)
                    .accessibilityIdentifier("practiceSetup.retryCloud")
            }
            if context == .fresh { offlineChoices }
            else { keepLocal }
        case .confirmPublication(let account):
            Section {
                heading("Connect this practice to iCloud", id: "practiceSetup.publishReview")
                Text("A Mac using the same iCloud account can open this practice after it’s published.")
                    .foregroundStyle(.secondary)
                if let publish = actions.publishLocal {
                    Button("Publish This Practice", systemImage: "icloud.and.arrow.up") {
                        run(.publishing) { try await publish(account) }
                    }
                    .accessibilityIdentifier("practiceSetup.publish")
                }
            }
            keepLocal
        case .review(let request):
            Section {
                if request.destination == .preserveLocalPractice {
                    heading("There’s already a practice in iCloud", id: "practiceSetup.separate")
                    Text("Open it on this iPhone and keep this iPhone’s practice as a separate copy.")
                        .foregroundStyle(.secondary)
                } else {
                    heading("A practice is ready in iCloud", id: "practiceSetup.available")
                }
                Button("Open iCloud Practice", systemImage: "icloud.and.arrow.down") { openCloud(request) }
                    .accessibilityIdentifier("practiceSetup.open")
            }
            if context == .local {
                keepLocal
            } else {
                Button("Back", systemImage: "chevron.left", action: resetReview)
                    .accessibilityIdentifier("practiceSetup.back")
            }
        }
    }

    private var initialChoices: some View {
        Group {
            if context == .fresh {
                Section {
                    Button("Create Practice", systemImage: "plus.circle", action: createLocal)
                        .accessibilityIdentifier("practiceSetup.create")
                    if actions.checkCloud != nil && actions.openCloud != nil {
                        Button("Open From Mac or iCloud", systemImage: "icloud.and.arrow.down", action: checkCloud)
                            .accessibilityIdentifier("practiceSetup.checkCloud")
                    }
                    restoreButton
                }
            } else {
                Section {
                    Button("Check for a Practice in iCloud", systemImage: "icloud", action: checkCloud)
                        .accessibilityIdentifier("practiceSetup.checkCloud")
                }
                keepLocal
            }
        }
    }

    private var offlineChoices: some View {
        Section {
            Button("Create Practice", systemImage: "plus.circle", action: createLocal)
                .accessibilityIdentifier("practiceSetup.create")
            restoreButton
        }
    }

    private var restoreButton: some View {
        Button("Restore Backup", systemImage: "arrow.down.doc") {
            error = nil
            showingRestore = true
        }
        .accessibilityIdentifier("practiceSetup.restore")
    }

    private var keepLocal: some View {
        Section {
            Button("Keep This iPhone Practice", systemImage: "iphone") {
                actions.keepLocal()
                dismiss()
            }
            .accessibilityIdentifier("practiceSetup.keepLocal")
        } footer: {
            Text("Keep working on this iPhone with iCloud sync off.")
        }
    }

    private func heading(_ text: String, id: String) -> some View {
        Text(text).font(.headline)
            .accessibilityAddTraits(.isHeader)
            .accessibilityIdentifier(id)
            .accessibilityFocused($focus, equals: .heading)
            .onAppear { focus = .heading }
    }

    private func createLocal() {
        guard context == .fresh else { return }
        run(.creating, actions.createLocal)
    }

    private func checkCloud() {
        guard let check = actions.checkCloud else { return }
        run(.checking) {
            let cloud = try await check()
            try Task.checkCancellation()
            decision = PhonePracticeSetupDecision(cloud: cloud, context: context)
            focus = .heading
        }
    }

    private func openCloud(_ request: PhonePracticeSetupOpenRequest) {
        guard decision == .review(request), let open = actions.openCloud else { return }
        run(.opening) { try await open(request) }
    }

    private func resetReview() {
        decision = .choose
        error = nil
    }

    private func stop() {
        worker?.cancel()
        worker = nil
        active = nil
    }

    private func run(_ activity: Activity, _ action: @escaping @MainActor () async throws -> Void) {
        guard active == nil else { return }
        active = activity
        error = nil
        worker = Task { @MainActor in
            defer {
                if !Task.isCancelled {
                    worker = nil
                    active = nil
                }
            }
            do {
                try Task.checkCancellation()
                try await action()
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                self.error = message(for: error, activity: activity)
                focus = .error
            }
        }
    }

    private func message(for error: any Error, activity: Activity) -> String {
        if let failure = error as? PhonePracticeSetupFailure {
            if failure == .practiceChanging { decision = .choose }
            return failure.message
        }
        switch error {
        case PracticeSyncError.headChanged, PracticeSyncError.wrongPractice, PracticeSyncError.wrongAccount, PracticeSyncError.missingHead:
            decision = .choose
            return "The iCloud account or practice changed. Check iCloud again."
        case PracticeSyncError.initializationInProgress:
            decision = .choose
            return PhonePracticeSetupFailure.practiceChanging.message
        case PracticeSyncImportError.unsupportedStream, PracticeSyncImportError.unsupportedPayload:
            return PhonePracticeSetupFailure.updateRequired.message
        default:
            return activity.failure
        }
    }
}
