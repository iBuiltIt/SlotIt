#if DEBUG && SLOTIT_DEVELOPMENT_SYNC
import SlotItStore
import SlotItSync

/// Used only by the development trial's first-connection actions.
@MainActor
struct PhoneDevelopmentFirstConnection {
    typealias Sample = DevelopmentPracticeSyncSession.PhoneFirstPracticeSource

    let session: DevelopmentPracticeSyncSession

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
            return try PhonePractice.reopenDownloadedDevelopmentCopy(original: original, selected: binding)
        case .phoneFirst:
            guard let sample = try existingSample(access: access) else { return nil }
            return try reopen(sample, selected: binding)
        case nil:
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

    private func reopen(_ sample: Sample, selected: PracticeSyncBinding) throws
        -> (practice: PhonePractice, binding: PracticeSyncBinding) {
        let accepted = try PhonePractice.acceptedDevelopmentBinding(in: sample.store, selected: selected)
        return (PhonePractice.openDevelopmentSample(sample), accepted)
    }

    /// This action prepares a local-only fixture. It can be edited before an
    /// explicit decision to publish it to the development container.
    func createSample(access: DevelopmentPracticeSyncAccess) throws -> Sample {
        guard let sample = try session.openPhoneFirstSample(access: access, createIfMissing: true) else {
            throw PracticeSyncError.initializationUnavailable
        }
        let state = try sample.initializationState()
        if state.acceptedBinding == nil, state.journal == nil, try sample.store.clients().isEmpty {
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
