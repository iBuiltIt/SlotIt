import Foundation
@testable import SlotItStore
import SlotItSync
import Testing

@Suite struct DevelopmentPracticeAccountSettingsTests {
    @Test func switchingAccountsPreservesTheLegacyAndNewChoices() throws {
        struct Legacy: Encodable {
            let identity: Data
            let binding: PracticeSyncBinding
        }
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let original = try makeBinding(owner: "First Example")
        let second = try makeBinding(owner: "Second Example")
        let originalToken = Data([1, 2])
        let settings = DevelopmentPracticeAccountSettings(directory: directory)
        try JSONEncoder().encode(Legacy(identity: originalToken, binding: original))
            .write(to: directory.appending(path: "SyncSettings.json"))

        #expect(try settings.binding(for: original.account) == original)
        #expect(try settings.binding(for: second.account) == nil)
        #expect(try settings.cachedIdentity() == originalToken)
        try settings.save(verifiedAccount: second.account, identity: Data([3]), binding: nil)
        #expect(try settings.binding(for: second.account) == nil)
        #expect(try settings.binding(for: original.account) == original)
        let originalLocation = Data([5])
        try settings.save(verifiedAccount: second.account, identity: Data([3, 4]), binding: second, location: originalLocation)

        let reopened = DevelopmentPracticeAccountSettings(directory: directory)
        #expect(try reopened.cachedIdentity() == Data([3, 4]))
        #expect(try reopened.binding(for: original.account) == original)
        #expect(try reopened.binding(for: second.account) == second)
        #expect(try reopened.selection(for: second.account)?.location == originalLocation)
        try reopened.save(verifiedAccount: original.account, identity: originalToken, binding: original)
        #expect(try reopened.binding(for: second.account) == second)

        let next = PracticeSyncBinding(account: second.account, practiceID: second.practiceID,
            generation: .init(number: 2, zone: .init(ownerName: second.account.userRecordName),
                              baseline: try PracticeSyncBaseline(operations: [])))
        try reopened.save(verifiedAccount: second.account, identity: Data([3, 4]), binding: next)
        #expect(try reopened.binding(for: second.account) == next)
        #expect(try reopened.selection(for: second.account)?.location == originalLocation)
    }

    @Test func neverWritesAnotherAccountsBindingUnderTheVerifiedAccount() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let original = try makeBinding(owner: "First Example")
        let second = try makeBinding(owner: "Second Example")
        let settings = DevelopmentPracticeAccountSettings(directory: directory)
        #expect(throws: PracticeSyncError.wrongAccount) {
            try settings.save(verifiedAccount: second.account, identity: Data([3]), binding: original)
        }
        #expect(try settings.cachedIdentity() == nil)
        #expect(try settings.binding(for: second.account) == nil)
    }

    private func makeBinding(owner: String) throws -> PracticeSyncBinding {
        let account = PracticeSyncAccount(containerIdentifier: "iCloud.dev.slotit.Test", environment: .development,
                                          userRecordName: owner)
        let generation = PracticeSyncGeneration(number: 1, zone: PracticeSyncZoneID(ownerName: owner),
                                                baseline: try PracticeSyncBaseline(operations: []))
        return PracticeSyncBinding(account: account, practiceID: UUID(), generation: generation)
    }
}
