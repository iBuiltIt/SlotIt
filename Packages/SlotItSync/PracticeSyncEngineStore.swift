import Foundation
import SlotItStore

/// Implementations fence each call against the exact locally accepted binding.
/// Persist engine data beside the owning practice and exclude it from portable backups.
public protocol PracticeSyncEngineStore: Sendable {
    func engineCheckpoint(for binding: PracticeSyncBinding) async throws -> Data?
    func saveEngineCheckpoint(_ checkpoint: Data?, for binding: PracticeSyncBinding) async throws
    func replayBlockReason(for binding: PracticeSyncBinding) async throws -> PracticeSyncReplayBlockReason?
    func writeFence(for binding: PracticeSyncBinding) async throws -> PracticeSyncWriteFence?
    func observeHead(_ revision: PracticeSyncHeadRevision?, for binding: PracticeSyncBinding,
                     verifiedAccount: PracticeSyncAccount) async throws -> PracticeSyncWriteFence.Observation

    /// Return durable outbox entries. Leave quarantined entries out of subsequent sends.
    func pendingOperations(for binding: PracticeSyncBinding) async throws -> [PracticeSyncStoredOperation]
    /// Apply all received records transactionally. Repeated delivery is permitted.
    func applyReceivedOperations(_ operations: [PracticeSyncStoredOperation], for binding: PracticeSyncBinding) async throws
    /// Acknowledge submitted envelopes whose exact immutable contents were verified on the server.
    func acknowledgeOperations(_ confirmed: [PracticeSyncStoredOperation], for binding: PracticeSyncBinding) async throws
    func quarantineCollision(local: PracticeSyncStoredOperation, remote: PracticeSyncStoredOperation,
                             for binding: PracticeSyncBinding) async throws
}

public enum PracticeSyncEngineStatus: Equatable, Sendable {
    case idle, pending(Int), syncing, caughtUp(Date)
    case offline, accountUnavailable, accountChanged, storageFull, restoring
    case recoveryRequired(PracticeSyncError)
    case updateRequired, unreadableChange
    case operationCollision
    case failed(code: Int?)
}

public enum PracticeSyncEngineEvent: Equatable, Sendable {
    case status(PracticeSyncEngineStatus)
    case received(Int)
    case failureDiagnostic(String)
}
