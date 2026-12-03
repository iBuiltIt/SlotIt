import Foundation
import SlotItStore

/// Implementations fence each call against the exact locally accepted binding.
/// Persist engine data beside the owning practice and exclude it from portable backups.
public protocol PracticeSyncEngineStore: Sendable {
    func engineCheckpoint(for binding: PracticeSyncBinding) async throws -> Data?
    func saveEngineCheckpoint(_ checkpoint: Data?, for binding: PracticeSyncBinding) async throws
    func writeFence(for binding: PracticeSyncBinding) async throws -> PracticeSyncWriteFence?
    func saveWriteFence(_ fence: PracticeSyncWriteFence, for binding: PracticeSyncBinding) async throws

    /// Return durable outbox entries. Leave quarantined entries out of subsequent sends.
    func pendingOperations(for binding: PracticeSyncBinding) async throws -> [PracticeSyncStoredOperation]
    /// Apply all received records transactionally. Repeated delivery is permitted.
    func applyReceivedOperations(_ operations: [PracticeSyncStoredOperation], for binding: PracticeSyncBinding) async throws
    /// Acknowledge only exact, still-pending addresses in this account and generation.
    func acknowledgeOperations(_ addresses: [PracticeSyncRecordAddress], for binding: PracticeSyncBinding) async throws
    func quarantineCollision(local: PracticeSyncStoredOperation, remote: PracticeSyncStoredOperation,
                             for binding: PracticeSyncBinding) async throws
}

public enum PracticeSyncEngineStatus: Equatable, Sendable {
    case idle, pending(Int), syncing, caughtUp(Date)
    case offline, accountUnavailable, accountChanged, storageFull, restoring
    case recoveryRequired(PracticeSyncError)
    case operationCollision
    case failed(code: Int?)
}

public enum PracticeSyncEngineEvent: Equatable, Sendable {
    case status(PracticeSyncEngineStatus)
    case received(Int)
}
