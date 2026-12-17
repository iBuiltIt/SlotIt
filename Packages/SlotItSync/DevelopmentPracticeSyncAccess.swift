import CloudKit
import Foundation
import SlotItStore
#if os(macOS)
import Security
#endif

public struct DevelopmentPracticeSyncAccess: Sendable {
    public let account: PracticeSyncAccount
    public let canSync: Bool
    /// Keep this cache privately on this device, beside the account's local settings.
    public let cachedIdentity: Data?
    let id: UUID
}

public enum DevelopmentPracticeSyncSessionError: Error, Equatable, Sendable {
    case entitlementUnavailable, verifiedAccountRequired, busy, syncOffline
}

public enum PracticeSyncDeployment: Sendable {
    case development, customer

    public var containerIdentifier: String {
        switch self {
        case .development: "iCloud.dev.slotit.SlotItDevelopment"
        case .customer: "iCloud.dev.slotit.SlotIt"
        }
    }

    public var environment: PracticeSyncAccount.Environment {
        switch self {
        case .development: .development
        case .customer: .production
        }
    }

    public func matches(_ account: PracticeSyncAccount) -> Bool {
        account.containerIdentifier == containerIdentifier && account.environment == environment
            && (environment == .development || account.developmentScope == nil)
    }
}

/// The app may reopen a bound copy offline only with the same device identity
/// seen throughout a successful CloudKit lookup for this account.
struct DevelopmentPracticeSyncIdentity: Codable {
    let account: PracticeSyncAccount
    let token: Data?

    static var current: NSObject? { FileManager.default.ubiquityIdentityToken as? NSObject }

    static func unchanged(_ before: NSObject?, _ after: NSObject?) -> Bool {
        if let before, let after { return before.isEqual(after) }
        return before == nil && after == nil
    }

    static func cache(_ account: PracticeSyncAccount, identity: NSObject?) -> Data? {
        guard let identity else {
            // CloudKit can verify an account even when iCloud Drive has no token.
            return try? JSONEncoder().encode(Self(account: account, token: nil))
        }
        guard identity is NSSecureCoding,
              let token = try? NSKeyedArchiver.archivedData(withRootObject: identity, requiringSecureCoding: true)
        else { return nil }
        return try? JSONEncoder().encode(Self(account: account, token: token))
    }

    @MainActor
    static func offlineAccount(after error: any Error, from data: Data?, matching identity: NSObject?,
                               currentUser: () async throws -> PracticeSyncAccount) async throws -> PracticeSyncAccount? {
        guard permitsOfflineAccess(after: error), let data,
              let cached = try? JSONDecoder().decode(Self.self, from: data) else { return nil }
        guard let token = cached.token else {
            // Never infer identity from two missing tokens. Only a network
            // failure permits asking CloudKit for its current user separately.
            guard identity == nil, let cloud = error as? CKError,
                  cloud.code == .networkUnavailable || cloud.code == .networkFailure else { return nil }
            guard try await currentUser() == cached.account else { throw PracticeSyncError.wrongAccount }
            return cached.account
        }
        // Foundation class clusters archive the public coding class, which
        // can differ from the private concrete class of the live token.
        guard let identity, identity is NSSecureCoding,
              let decoded = try? NSKeyedUnarchiver.unarchivedObject(ofClasses: [identity.classForCoder], from: token),
              identity.isEqual(decoded) else { return nil }
        return cached.account
    }

    static func permitsOfflineAccess(after error: any Error) -> Bool {
        if let issue = error as? CloudKitPracticeSyncError, case .accountUnavailable(let status) = issue {
            return status == .couldNotDetermine || status == .temporarilyUnavailable
        }
        guard let issue = error as? CKError, issue.userInfo[CKErrorUserDidResetEncryptedDataKey] == nil else { return false }
        return [.networkFailure, .networkUnavailable, .serviceUnavailable, .accountTemporarilyUnavailable].contains(issue.code)
    }

    static func canUseContainer(_ deployment: PracticeSyncDeployment) -> Bool {
        #if os(macOS)
        guard let task = SecTaskCreateFromSelf(nil),
              let containers = SecTaskCopyValueForEntitlement(task, "com.apple.developer.icloud-container-identifiers" as CFString, nil) as? [String],
              let environment = SecTaskCopyValueForEntitlement(task, "com.apple.developer.icloud-container-environment" as CFString, nil) as? String
        else { return false }
        return containers.contains(deployment.containerIdentifier)
            && environment == deployment.environment.rawValue.capitalized
        #else
        // iOS uses the container and environment in the signed app’s profile.
        return true
        #endif
    }
}
