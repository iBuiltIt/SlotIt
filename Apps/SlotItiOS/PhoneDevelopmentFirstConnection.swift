#if (DEBUG && SLOTIT_DEVELOPMENT_SYNC) || SLOTIT_CUSTOMER_SYNC
import SlotItStore
import SlotItSync

/// Used only by the development trial's first-connection actions.
@MainActor
struct PhoneDevelopmentFirstConnection {
    typealias Sample = DevelopmentPracticeSyncSession.PhoneFirstPracticeSource

    let session: DevelopmentPracticeSyncSession
    let setupWorkspace: PhoneSetupDevelopmentWorkspace?

    init(session: DevelopmentPracticeSyncSession, setupWorkspace: PhoneSetupDevelopmentWorkspace? = nil) {
        self.session = session
        self.setupWorkspace = setupWorkspace
    }

    func checkSetupCloud(local: PhonePractice, access: DevelopmentPracticeSyncAccess,
                        previouslySelected: PracticeSyncBinding?) async throws -> PhonePracticeSetupCloud {
        guard let setupWorkspace, local.developmentLocation == .setupLocal(setupWorkspace.id)
        else { throw PracticeSyncError.initializationUnavailable }
        let cloud = try await checkCloud(access: access)
        let practiceID = try local.store.localPracticeID()
        let canPublish = try local.store.wasCreatedForPhoneDevelopmentSetup()
        switch cloud {
        case .absent:
            guard previouslySelected == nil else { throw PracticeSyncError.missingHead }
            return canPublish ? .firstPublication(access.account) : .noPractice
        case .uninitialized(let id):
            guard previouslySelected == nil else { throw PracticeSyncError.headChanged }
            guard id == practiceID else { throw PhonePracticeSetupFailure.practiceChanging }
            return canPublish ? .firstPublication(access.account) : .noPractice
        case .active(let binding): return .available(binding)
        case .staging, .cutover: throw PhonePracticeSetupFailure.practiceChanging
        }
    }

    func selectSetupCloud(_ request: PhonePracticeSetupOpenRequest, workspace: PhoneSetupDevelopmentWorkspace,
                          local: PhonePractice, access: DevelopmentPracticeSyncAccess) async throws {
        guard access.canSync, access.account == request.binding.account else { throw PracticeSyncError.wrongAccount }
        guard local.developmentLocation == .setupLocal(workspace.id), let selection = local.workspaceSelection else {
            throw PracticeSyncError.initializationUnavailable
        }
        let download = try await session.downloadPractice(access: access, expectedPracticeID: request.binding.practiceID)
        guard download.binding == request.binding else { throw PracticeSyncError.headChanged }
        try await session.verifyDownloadForAdoption(download, access: access)
        try Task.checkCancellation()
        try session.verifyLocalAccess(access)
        let cloud = try PhonePractice.openDevelopmentCopy(binding: request.binding, download: download, setupWorkspace: workspace)
        try session.verifyLocalAccess(access)
        try selection.openCloud(request, verifiedAccount: access.account, adopted: cloud.store, local: local.store)
    }

    func checkCloud(access: DevelopmentPracticeSyncAccess) async throws -> DevelopmentPracticeCloudHead {
        try await session.inspectHead(access: access)
    }

    /// Finds the account's unpublished or published Phone-first sample.
    func existingSample(access: DevelopmentPracticeSyncAccess) throws -> Sample? {
        try session.openPhoneFirstSample(access: access)
    }

    /// The SQLite binding may be newer than settings after an interrupted adoption.
    /// Older settings identify the original downloaded directory by its initial zone.
    func reopenSelected(binding: PracticeSyncBinding, location: PhonePractice.DevelopmentLocation?,
                        access: DevelopmentPracticeSyncAccess) throws -> (practice: PhonePractice, binding: PracticeSyncBinding)? {
        guard binding.account == access.account else { throw PracticeSyncError.wrongAccount }
        try session.verifyLocalAccess(access)
        let reopened = try readSelected(binding: binding, location: location, access: access)
        try session.verifyLocalAccess(access)
        return reopened
    }

    private func readSelected(binding: PracticeSyncBinding, location: PhonePractice.DevelopmentLocation?,
                              access: DevelopmentPracticeSyncAccess) throws -> (practice: PhonePractice, binding: PracticeSyncBinding)? {
        switch location {
        case .downloaded(let original):
            guard setupWorkspace == nil else { throw PracticeSyncError.headChanged }
            return try PhonePractice.reopenDownloadedDevelopmentCopy(original: original, selected: binding)
        case .phoneFirst:
            guard setupWorkspace == nil else { throw PracticeSyncError.headChanged }
            guard let sample = try existingSample(access: access) else { return nil }
            return try reopen(sample, selected: binding)
        case .setupLocal(let id):
            guard let setupWorkspace, setupWorkspace.id == id else { throw PracticeSyncError.headChanged }
            let source = try session.openPhoneSetupDevelopmentWorkspace(setupWorkspace, access: access)
            return try reopen(source, selected: binding, location: .setupLocal(id))
        case .setupDownloaded(let id, let original):
            guard let setupWorkspace, setupWorkspace.id == id else { throw PracticeSyncError.headChanged }
            return try PhonePractice.reopenDownloadedDevelopmentCopy(original: original, selected: binding,
                                                                      setupWorkspace: setupWorkspace)
        case nil:
            guard setupWorkspace == nil else { throw PracticeSyncError.headChanged }
            let sample = try existingSample(access: access)
            let sampleBinding = try sample?.initializationState().acceptedBinding
            if let sample, sampleBinding == binding { return try reopen(sample, selected: binding) }
            if let downloaded = try PhonePractice.reopenDownloadedDevelopmentCopy(original: binding, selected: binding) {
                return downloaded
            }
            guard let sample, sampleBinding?.practiceID == binding.practiceID else { return nil }
            return try reopen(sample, selected: binding)
        }
    }

    private func reopen(_ sample: Sample, selected: PracticeSyncBinding, location: PhonePractice.DevelopmentLocation = .phoneFirst) throws
        -> (practice: PhonePractice, binding: PracticeSyncBinding) {
        let accepted = try PhonePractice.acceptedDevelopmentBinding(in: sample.store, selected: selected)
        return (PhonePractice.openDevelopmentSample(sample, location: location), accepted)
    }

    /// This action prepares a local-only fixture. It can be edited before an
    /// explicit decision to publish it to the development container.
    func createSample(access: DevelopmentPracticeSyncAccess, seedExample: Bool = true) throws -> Sample {
        guard let sample = try session.openPhoneFirstSample(access: access, createIfMissing: true) else {
            throw PracticeSyncError.initializationUnavailable
        }
        let state = try sample.initializationState()
        if seedExample, state.acceptedBinding == nil, state.journal == nil, try sample.store.clients().isEmpty {
            try sample.store.addClient(name: "Avery Example")
        }
        return sample
    }

    /// Call only from the confirmed Publish or Retry action. Creating,
    /// inspecting or reopening a sample never sends it to iCloud.
    func publishConfirmedSample(_ sample: Sample, access: DevelopmentPracticeSyncAccess) async throws -> PracticeSyncBinding {
        try await session.publishFirstPractice(sample, access: access)
    }
}
#endif
