import CloudKit
import Foundation
import SlotItStore

/// Classifies transport failures after an accepted practice is open.
enum DevelopmentPracticeSyncConnectivity {
    static func isOffline(_ error: any Error) -> Bool {
        if let cloud = error as? CKError, cloud.code == .partialFailure {
            guard cloud.userInfo[CKErrorUserDidResetEncryptedDataKey] == nil,
                  let errors = cloud.partialErrorsByItemID, !errors.isEmpty else { return false }
            return errors.values.allSatisfy(isDirectOfflineFailure)
        }
        return isDirectOfflineFailure(error)
    }

    private static func isDirectOfflineFailure(_ error: any Error) -> Bool {
        if let cloud = error as? CKError {
            guard cloud.userInfo[CKErrorUserDidResetEncryptedDataKey] == nil else { return false }
            if cloud.code == .internalError, let underlying = cloud.userInfo[NSUnderlyingErrorKey] as? NSError {
                return isURLConnectivityFailure(underlying)
            }
        }
        return DevelopmentPracticeSyncIdentity.permitsOfflineAccess(after: error) || isURLConnectivityFailure(error as NSError)
    }

    private static func isURLConnectivityFailure(_ error: NSError) -> Bool {
        error.domain == NSURLErrorDomain &&
            (error.code == NSURLErrorNotConnectedToInternet || error.code == NSURLErrorNetworkConnectionLost)
    }

    static func statusAfterFailure(_ current: PracticeSyncEngineStatus, engine: PracticeSyncEngineStatus? = nil)
        -> PracticeSyncEngineStatus {
        if let engine, requiresAttention(engine) { return engine }
        return requiresAttention(current) ? current : .offline
    }

    private static func requiresAttention(_ status: PracticeSyncEngineStatus) -> Bool {
        switch status {
        case .accountChanged, .accountUnavailable, .storageFull, .restoring, .recoveryRequired,
             .updateRequired, .unreadableChange, .operationCollision:
            true
        case .idle, .pending, .syncing, .caughtUp, .offline, .failed:
            false
        }
    }

    /// Log fixed domain labels and numeric codes. CloudKit keys and error descriptions can include record details.
    static func diagnosticCodes(_ error: any Error) -> String {
        func code(_ error: NSError) -> String {
            let domain: String
            switch error.domain {
            case CKErrorDomain: domain = "CloudKit"
            case NSURLErrorDomain: domain = "URL"
            case NSPOSIXErrorDomain: domain = "POSIX"
            case NSCocoaErrorDomain: domain = "Cocoa"
            case (PracticeSyncError.invalidHead as NSError).domain: domain = "PracticeSync"
            case (CloudKitPracticeSyncError.missingResult as NSError).domain: domain = "CloudTransport"
            default: domain = "Other"
            }
            return "\(domain):\(error.code)"
        }

        let outer = error as NSError
        var codes = [code(outer)]
        if let underlying = outer.userInfo[NSUnderlyingErrorKey] as? NSError { codes.append(code(underlying)) }
        if let partial = (error as? CKError)?.partialErrorsByItemID {
            let nested = Set(partial.values.map { code($0 as NSError) }).sorted()
            codes.append(contentsOf: nested.prefix(4))
        }
        return codes.joined(separator: " ")
    }
}
