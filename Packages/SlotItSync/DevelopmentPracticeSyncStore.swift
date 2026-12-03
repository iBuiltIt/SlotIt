import Foundation
import SlotItStore

@MainActor
final class DevelopmentPracticeSyncStore: PracticeSyncEngineStore {
    private var store: PracticeStore?
    private let binding: PracticeSyncBinding
    private let includesClientProfiles: Bool
    private let hasAccess: @MainActor () -> Bool

    init(store: PracticeStore, binding: PracticeSyncBinding, includesClientProfiles: Bool = false,
         hasAccess: @escaping @MainActor () -> Bool) {
        self.store = store
        self.binding = binding
        self.includesClientProfiles = includesClientProfiles
        self.hasAccess = hasAccess
    }

    func retire() { store = nil }

    func engineCheckpoint(for binding: PracticeSyncBinding) async throws -> Data? {
        try currentStore(for: binding).bookingSyncCheckpoint(for: binding)
    }

    func saveEngineCheckpoint(_ checkpoint: Data?, for binding: PracticeSyncBinding) async throws {
        try currentStore(for: binding).saveBookingSyncCheckpoint(checkpoint, for: binding)
    }

    func writeFence(for binding: PracticeSyncBinding) async throws -> PracticeSyncWriteFence? {
        try currentStore(for: binding).bookingSyncWriteFence(for: binding)
    }

    func saveWriteFence(_ fence: PracticeSyncWriteFence, for binding: PracticeSyncBinding) async throws {
        try currentStore(for: binding).saveBookingSyncWriteFence(fence, for: binding)
    }

    func pendingOperations(for binding: PracticeSyncBinding) async throws -> [PracticeSyncStoredOperation] {
        try currentStore(for: binding).pendingPracticeSyncOperations(for: binding, includesClientProfiles: includesClientProfiles)
    }

    func applyReceivedOperations(_ operations: [PracticeSyncStoredOperation], for binding: PracticeSyncBinding) async throws {
        try currentStore(for: binding).applyReceivedPracticeSyncOperations(operations, for: binding)
    }

    func acknowledgeOperations(_ addresses: [PracticeSyncRecordAddress], for binding: PracticeSyncBinding) async throws {
        try currentStore(for: binding).acknowledgePracticeSyncOperations(addresses, for: binding)
    }

    func quarantineCollision(local: PracticeSyncStoredOperation, remote: PracticeSyncStoredOperation,
                             for binding: PracticeSyncBinding) async throws {
        try currentStore(for: binding).quarantineBookingSyncCollision(local: local, remote: remote, for: binding)
    }

    private func currentStore(for binding: PracticeSyncBinding) throws -> PracticeStore {
        guard hasAccess(), let store else { throw PracticeSyncError.wrongAccount }
        guard self.binding == binding else { throw PracticeSyncError.headChanged }
        return store
    }
}
