import Foundation
import SlotItStore

@MainActor
struct PhonePracticeWorkspaceSelection {
    enum Route: Equatable {
        case setup
        case local
        case verifyCloudAccount(hasParkedLocalPractice: Bool)
        case cloud(PracticeSyncBinding, hasParkedLocalPractice: Bool)
    }

    enum SelectionError: Error, Equatable {
        case selectionChanged
        case localPracticeMissing
        case downloadNotAdopted
    }

    let file: URL
    var allowedDevelopmentContainer: String? = nil

    private enum SavedSelection: Codable {
        case local
        case downloaded(PracticeSyncBinding)

        var cloud: PracticeSyncBinding? {
            if case .downloaded(let binding) = self { return binding }
            return nil
        }
    }

    /// The host supplies an account from current verified access, including an authorized offline cache.
    func route(local: PracticeStore, verifiedCloudAccount: PracticeSyncAccount? = nil) throws -> Route {
        let hasLocal = try local.hasStartedLocalPractice()
        guard let selected = try read().cloud else { return hasLocal ? .local : .setup }
        guard allows(selected.account), selected.account == verifiedCloudAccount else {
            return .verifyCloudAccount(hasParkedLocalPractice: hasLocal)
        }
        return .cloud(selected, hasParkedLocalPractice: hasLocal)
    }

    func createLocal(in store: PracticeStore, forDevelopmentSetup: Bool = false) throws {
        guard try read().cloud == nil else { throw SelectionError.selectionChanged }
        if forDevelopmentSetup { try store.startPhoneDevelopmentSetupPractice() }
        else { try store.startLocalPractice() }
    }

    /// Select an already-started local workspace. The separate cloud copy stays on disk.
    func openLocal(_ store: PracticeStore) throws {
        guard try store.hasStartedLocalPractice() else { throw SelectionError.localPracticeMissing }
        guard try !store.syncInitializationStore.requiresVerifiedAccount() else { throw SelectionError.selectionChanged }
        if try read().cloud != nil { try write(.local) }
    }

    /// Record an explicit choice only after the host has re-verified the live selection and imported it.
    /// Both destination policies use a separate local store for the cloud copy.
    func openCloud(_ request: PhonePracticeSetupOpenRequest, verifiedAccount: PracticeSyncAccount,
                   adopted: PracticeStore, local: PracticeStore) throws {
        let binding = request.binding
        guard allows(verifiedAccount), verifiedAccount == binding.account else { throw PracticeSyncError.wrongAccount }
        let current = try read().cloud
        guard current == nil || current == binding else { throw SelectionError.selectionChanged }
        let keepsLocal = request.destination == .preserveLocalPractice
        guard try local.hasStartedLocalPractice() == keepsLocal else { throw SelectionError.selectionChanged }
        let localNeedsAccount = try local.syncInitializationStore.requiresVerifiedAccount()
        let adoptedBinding = try adopted.syncInitializationStore.initializationState(for: verifiedAccount).acceptedBinding
        guard local !== adopted, !localNeedsAccount, adoptedBinding == binding else { throw SelectionError.downloadNotAdopted }
        if current != binding { try write(.downloaded(binding)) }
    }

    private func allows(_ account: PracticeSyncAccount) -> Bool {
        account.environment == .development && account.containerIdentifier == allowedDevelopmentContainer
    }

    private func read() throws -> SavedSelection {
        let data: Data
        do { data = try Data(contentsOf: file) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return .local
        }
        return try JSONDecoder().decode(SavedSelection.self, from: data)
    }

    private func write(_ selection: SavedSelection) throws {
        let directory = file.deletingLastPathComponent()
        #if os(iOS)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        let options: Data.WritingOptions = [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
        #else
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let options: Data.WritingOptions = [.atomic]
        #endif
        try JSONEncoder().encode(selection).write(to: file, options: options)
    }
}
