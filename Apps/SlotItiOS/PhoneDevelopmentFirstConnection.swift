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

    /// Reopen this before the downloaded-copy route when its accepted binding
    /// matches the host's cached binding. This also finds an interrupted publish.
    func existingSample(access: DevelopmentPracticeSyncAccess) throws -> Sample? {
        try session.openPhoneFirstSample(access: access)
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
