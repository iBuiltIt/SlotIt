import Foundation
@testable import SlotItStore
import SlotItSync
import Testing

@Suite struct DevelopmentPracticeAccountSettingsTests {
    @Test func anotherAccountCannotStartSetupOrReplaceTheOriginalSelection() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let settings = DevelopmentPracticeAccountSettings(directory: directory)
        let original = try makeBinding(owner: "First Example")
        let second = try makeBinding(owner: "Second Example")
        #expect(try settings.selection(for: original.account) == nil)
        try settings.save(verifiedAccount: original.account, identity: nil, binding: nil)
        #expect(throws: PracticeSyncError.wrongAccount) {
            try settings.selection(for: second.account)
        }
        let token = Data([1, 2])
        let location = Data([5])
        try settings.save(verifiedAccount: original.account, identity: token, binding: original, location: location)
        let reopened = DevelopmentPracticeAccountSettings(directory: directory)
        #expect(throws: PracticeSyncError.wrongAccount) {
            try reopened.selection(for: second.account)
        }
        for binding in [nil, second] {
            #expect(throws: PracticeSyncError.wrongAccount) {
                try reopened.save(verifiedAccount: second.account, identity: Data([3]), binding: binding)
            }
        }
        #expect(try reopened.cachedIdentity() == token)
        #expect(try reopened.binding(for: original.account) == original)
        #expect(try reopened.selection(for: original.account)?.location == location)
    }

    @Test func buildSixSelectionWithoutDriveTokenSurvivesUpgradeAndReplacement() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let accounts = directory.appending(path: "Accounts")
        try FileManager.default.createDirectory(at: accounts, withIntermediateDirectories: true)
        let original = try makeBinding(owner: "First Example")
        let other = try makeBinding(owner: "Second Example")
        let location = Data([5])
        let previous = DevelopmentPracticeAccountSettings.Selection(binding: original, location: location)
        try JSONEncoder().encode(previous).write(to: accounts.appending(path: "first.json"))
        let settings = DevelopmentPracticeAccountSettings(directory: directory)
        #expect(throws: PracticeSyncError.wrongAccount) {
            try settings.save(verifiedAccount: other.account, identity: nil, binding: nil)
        }
        #expect(try settings.binding(for: original.account) == original)
        let next = PracticeSyncBinding(account: original.account, practiceID: original.practiceID,
            generation: .init(number: 2, zone: .init(ownerName: original.account.userRecordName),
                              baseline: try PracticeSyncBaseline(operations: [])))
        try settings.save(verifiedAccount: original.account, identity: nil, binding: next)
        let reopened = DevelopmentPracticeAccountSettings(directory: directory)
        #expect(try reopened.binding(for: original.account) == next)
        #expect(try reopened.selection(for: original.account)?.location == location)
    }

    @Test func ambiguousOrUnreadableOldSelectionsNeverOfferSetup() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let accounts = directory.appending(path: "Accounts")
        try FileManager.default.createDirectory(at: accounts, withIntermediateDirectories: true)
        let settings = DevelopmentPracticeAccountSettings(directory: directory)
        let first = try makeBinding(owner: "First Example")
        let second = try makeBinding(owner: "Second Example")
        let url = accounts.appending(path: "first.json")
        try Data().write(to: url)
        #expect(throws: DecodingError.self) { try settings.selection(for: first.account) }
        for binding in [first, second] {
            let selection = DevelopmentPracticeAccountSettings.Selection(binding: binding)
            try JSONEncoder().encode(selection).write(to: binding == first ? url : accounts.appending(path: "second.json"))
        }
        for binding in [first, second] {
            #expect(throws: PracticeSyncError.wrongAccount) { try settings.selection(for: binding.account) }
        }
    }

    @Test func buildSixMacKeepsItsPracticeLocationWhenRecordingTheOwner() throws {
        struct Legacy: Encodable {
            let identity: Data
            let binding: PracticeSyncBinding
            let location: Data
        }
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let original = try makeBinding(owner: "First Example")
        let second = try makeBinding(owner: "Second Example")
        let settings = DevelopmentPracticeAccountSettings(directory: directory)
        let location = Data(#"{"adopted":{"_0":"example-zone"}}"#.utf8)
        let bytes = try JSONEncoder().encode(Legacy(identity: Data([1]), binding: original, location: location))
        let file = directory.appending(path: "SyncSettings.json")
        try bytes.write(to: file)
        #expect(throws: PracticeSyncError.wrongAccount) {
            try settings.save(verifiedAccount: second.account, identity: nil, binding: nil)
        }
        #expect(try Data(contentsOf: file) == bytes)
        let selection = try #require(try settings.selection(for: original.account))
        #expect(selection.binding == original)
        #expect(selection.location == location)
        try settings.save(verifiedAccount: original.account, identity: nil, binding: original)
        let reopened = DevelopmentPracticeAccountSettings(directory: directory)
        #expect(try reopened.selection(for: original.account)?.location == location)
        #expect(throws: PracticeSyncError.wrongAccount) { try reopened.selection(for: second.account) }
    }

    @Test func interruptedSetupWithoutAnIdentityOrPracticeKeepsItsOwnerAcrossRelaunch() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let original = try makeBinding(owner: "First Example")
        let other = try makeBinding(owner: "Second Example")
        try DevelopmentPracticeAccountSettings(directory: directory)
            .save(verifiedAccount: original.account, identity: nil, binding: nil)
        let file = directory.appending(path: "SyncSettings.json")
        let before = try Data(contentsOf: file)
        let reopened = DevelopmentPracticeAccountSettings(directory: directory)
        #expect(throws: PracticeSyncError.wrongAccount) { try reopened.selection(for: other.account) }
        #expect(throws: PracticeSyncError.wrongAccount) {
            try reopened.save(verifiedAccount: other.account, identity: nil, binding: nil)
        }
        #expect(try Data(contentsOf: file) == before)
        #expect(try reopened.selection(for: original.account) == nil)
        try reopened.save(verifiedAccount: original.account, identity: nil, binding: original)
        #expect(try DevelopmentPracticeAccountSettings(directory: directory).binding(for: original.account) == original)
    }

    @Test func interruptedSetupWithOnlyAnOlderIdentityRequiresThatAccount() throws {
        struct Cache: Encodable {
            let account: PracticeSyncAccount
            let token: Data
        }
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let original = try makeBinding(owner: "First Example")
        let other = try makeBinding(owner: "Second Example")
        let identity = try JSONEncoder().encode(Cache(account: original.account, token: Data([1])))
        try JSONEncoder().encode(["identity": identity]).write(to: directory.appending(path: "SyncSettings.json"))
        let settings = DevelopmentPracticeAccountSettings(directory: directory)
        #expect(throws: PracticeSyncError.wrongAccount) { try settings.selection(for: other.account) }
        #expect(try settings.cachedIdentity() == identity)
        #expect(try settings.selection(for: original.account) == nil)
        try settings.save(verifiedAccount: original.account, identity: nil, binding: original)
        #expect(try settings.binding(for: original.account) == original)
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
