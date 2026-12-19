import CloudKit
import Foundation
import SlotItStore
@testable import SlotItSync
import Testing

@Suite struct DevelopmentPracticeSyncConnectivityTests {
    @Test func onlyQuietCopiesCheckForMissedRemoteChanges() {
        #expect(PracticeSyncEngineStatus.idle.canCheckForRemoteChanges)
        #expect(PracticeSyncEngineStatus.caughtUp(Date()).canCheckForRemoteChanges)
        let blocked: [PracticeSyncEngineStatus] = [
            .pending(1), .offline, .syncing, .failed(code: nil), .accountChanged, .accountUnavailable,
            .storageFull, .restoring, .recoveryRequired(.missingZone), .updateRequired, .unreadableChange,
            .operationCollision,
        ]
        for status in blocked { #expect(!status.canCheckForRemoteChanges) }
    }

    @Test func automaticRetryFollowsPendingSendsButLeavesReviewStatesAlone() {
        #expect(PracticeSyncEngineStatus.offline.automaticRetryDelay == .seconds(5))
        #expect(PracticeSyncEngineStatus.pending(1).automaticRetryDelay == .seconds(15))
        let stopped: [PracticeSyncEngineStatus] = [
            .idle, .syncing, .caughtUp(Date()), .pending(0), .failed(code: nil),
            .accountChanged, .accountUnavailable, .storageFull, .restoring, .recoveryRequired(.missingZone),
            .updateRequired, .unreadableChange, .operationCollision,
        ]
        for status in stopped { #expect(status.automaticRetryDelay == nil) }
    }

    @Test func directAndWrappedTransportFailuresApplyOnlyToAnAcceptedPracticeStatus() {
        let disconnected = url(.notConnectedToInternet)
        let lost = url(.networkConnectionLost)
        let wrapped = cloud(.internalError, [NSUnderlyingErrorKey: disconnected])
        for error in [disconnected, lost, wrapped] {
            #expect(DevelopmentPracticeSyncConnectivity.isOffline(error))
            #expect(!DevelopmentPracticeSyncIdentity.permitsOfflineAccess(after: error))
        }
        #expect(DevelopmentPracticeSyncConnectivity.isOffline(cloud(.networkUnavailable)))
        #expect(DevelopmentPracticeSyncConnectivity.isOffline(cloud(.serviceUnavailable)))
        #expect(DevelopmentPracticeSyncConnectivity.isOffline(cloud(.accountTemporarilyUnavailable)))
        #expect(DevelopmentPracticeSyncConnectivity.isOffline(CloudKitPracticeSyncError.accountUnavailable(.couldNotDetermine)))
        #expect(DevelopmentPracticeSyncConnectivity.isOffline(CloudKitPracticeSyncError.accountUnavailable(.temporarilyUnavailable)))
    }

    @Test func partialFailureRequiresOnlyRecognizedConnectivityErrors() {
        let disconnected = url(.notConnectedToInternet)
        let wrapped = cloud(.internalError, [NSUnderlyingErrorKey: disconnected])
        #expect(DevelopmentPracticeSyncConnectivity.isOffline(partial(["fake-record-a": wrapped, "fake-record-b": disconnected])))
        for failure in [cloud(.quotaExceeded), cloud(.notAuthenticated), cloud(.zoneNotFound), cloud(.userDeletedZone),
                        cloud(.permissionFailure), cloud(.internalError), url(.timedOut)] {
            #expect(!DevelopmentPracticeSyncConnectivity.isOffline(partial(["fake-record-a": disconnected, "fake-record-b": failure])))
        }
        #expect(!DevelopmentPracticeSyncConnectivity.isOffline(partial([:])))
    }

    @Test func authorizationRecoveryAndUnclassifiedErrorsStayDistinct() {
        let underlying = [NSUnderlyingErrorKey: url(.notConnectedToInternet)]
        for code in [CKError.Code.notAuthenticated, .permissionFailure, .quotaExceeded, .zoneNotFound, .unknownItem,
                     .userDeletedZone, .requestRateLimited, .serverRejectedRequest] {
            #expect(!DevelopmentPracticeSyncConnectivity.isOffline(cloud(code, underlying)))
        }
        #expect(!DevelopmentPracticeSyncConnectivity.isOffline(CloudKitPracticeSyncError.accountUnavailable(.noAccount)))
        #expect(!DevelopmentPracticeSyncConnectivity.isOffline(CloudKitPracticeSyncError.accountUnavailable(.restricted)))
        #expect(!DevelopmentPracticeSyncConnectivity.isOffline(PracticeSyncError.cloudEncryptionReset))
        #expect(!DevelopmentPracticeSyncConnectivity.isOffline(cloud(.networkUnavailable, [CKErrorUserDidResetEncryptedDataKey: true])))
        #expect(!DevelopmentPracticeSyncConnectivity.isOffline(cloud(.internalError)))
        #expect(!DevelopmentPracticeSyncConnectivity.isOffline(url(.timedOut)))
        #expect(!DevelopmentPracticeSyncConnectivity.isOffline(url(.cancelled)))
    }

    @Test func anAwaitedConnectivityFailureKeepsExistingReviewStates() {
        #expect(DevelopmentPracticeSyncConnectivity.statusAfterFailure(.pending(3)) == .offline)
        #expect(DevelopmentPracticeSyncConnectivity.statusAfterFailure(.syncing, engine: .offline) == .offline)
        let issues: [PracticeSyncEngineStatus] = [
            .accountChanged, .accountUnavailable, .storageFull, .restoring, .recoveryRequired(.missingZone),
            .updateRequired, .unreadableChange, .operationCollision,
        ]
        for issue in issues {
            #expect(DevelopmentPracticeSyncConnectivity.statusAfterFailure(issue, engine: .offline) == issue)
            #expect(DevelopmentPracticeSyncConnectivity.statusAfterFailure(.syncing, engine: issue) == issue)
        }
    }

    @Test func diagnosticsIncludeOnlyWhitelistedDomainsAndCodes() {
        let privateText = "fake client and record identifier"
        let internalError = NSError(domain: privateText, code: 99, userInfo: [NSLocalizedDescriptionKey: privateText])
        let unresolved = partial([privateText: internalError, "fake-key": url(.notConnectedToInternet)])
        let description = DevelopmentPracticeSyncConnectivity.diagnosticCodes(unresolved)
        #expect(!description.contains(privateText) && !description.contains("fake-key"))
        #expect(description == "CloudKit:\(CKError.Code.partialFailure.rawValue) Other:99 URL:\(NSURLErrorNotConnectedToInternet)")
    }

    private func cloud(_ code: CKError.Code, _ userInfo: [String: Any] = [:]) -> NSError {
        NSError(domain: CKErrorDomain, code: code.rawValue, userInfo: userInfo)
    }

    private func url(_ code: URLError.Code) -> NSError {
        NSError(domain: NSURLErrorDomain, code: code.rawValue)
    }

    private func partial(_ errors: [String: NSError]) -> NSError {
        cloud(.partialFailure, [CKPartialErrorsByItemIDKey: errors])
    }
}
