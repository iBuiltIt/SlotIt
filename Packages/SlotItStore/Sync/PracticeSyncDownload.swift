import Foundation

public struct PracticeSyncDownload: Sendable {
    public let binding: PracticeSyncBinding
    public let baseline: PracticeSyncBaseline
    public let laterOperations: [PracticeSyncStoredOperation]
    public let activeHead: PracticeSyncHeadRevision?

    init(binding: PracticeSyncBinding, baseline: PracticeSyncBaseline, laterOperations: [PracticeSyncStoredOperation]) {
        self.init(binding: binding, baseline: baseline, laterOperations: laterOperations, activeHead: nil)
    }

    /// A head-bearing download comes from the downloader’s verified manifest and head checks.
    fileprivate init(binding: PracticeSyncBinding, baseline: PracticeSyncBaseline, laterOperations: [PracticeSyncStoredOperation],
                     activeHead: PracticeSyncHeadRevision?) {
        self.binding = binding
        self.baseline = baseline
        self.laterOperations = laterOperations
        self.activeHead = activeHead
    }
}

public struct PracticeSyncDownloader: Sendable {
    private let transport: any PracticeSyncInitializationTransport

    public init(transport: any PracticeSyncInitializationTransport) {
        self.transport = transport
    }

    /// The caller installs this verified result in one local transaction after confirming
    /// that the local destination and account are still the ones chosen for the download.
    public func download(account: PracticeSyncAccount, expectedPracticeID: UUID? = nil) async throws -> PracticeSyncDownload {
        guard try await transport.verifiedAccount() == account else { throw PracticeSyncError.wrongAccount }
        guard let revision = try await transport.head(for: account) else { throw PracticeSyncError.missingHead }
        try revision.verify(for: account)
        let head = revision.head
        if let expectedPracticeID, head.practiceID != expectedPracticeID { throw PracticeSyncError.wrongPractice }
        let generation: PracticeSyncGeneration
        switch head.phase {
        case .uninitialized: throw PracticeSyncError.initializationUnavailable
        case .staging, .cutover: throw PracticeSyncError.initializationInProgress
        case .active(let active): generation = active
        }
        let binding = PracticeSyncBinding(account: account, practiceID: head.practiceID, generation: generation)
        guard let contents = try await transport.contents(of: binding) else { throw PracticeSyncError.missingZone }
        let baseline = try contents.verifiedBaseline(for: binding)
        guard try await transport.head(for: account) == revision else { throw PracticeSyncError.headChanged }
        return PracticeSyncDownload(binding: binding, baseline: baseline,
                                    laterOperations: contents.operations.filter { !$0.isBaseline }, activeHead: revision)
    }
}
