import CloudKit
import Foundation
import SlotItDomain
@testable import SlotItStore
@testable import SlotItSync
import Testing

@MainActor
struct DevelopmentPracticeSyncIdentityTests {
    typealias Identity = DevelopmentPracticeSyncIdentity

    private let account = PracticeSyncAccount(containerIdentifier: PracticeSyncDeployment.development.containerIdentifier,
                                              environment: .development, userRecordName: "Example owner")
    private let offline = CKError(.networkUnavailable)

    @Test func aDriveTokenMustStillMatchAndCannotBeDowngraded() async throws {
        let token = NSUUID()
        let data = try #require(Identity.cache(account, identity: token))
        for identity in [token, NSUUID(), nil] {
            let result = try await Identity.offlineAccount(after: offline, from: data, matching: identity) {
                Issue.record("Unexpected CloudKit lookup")
                return account
            }
            #expect(result == (identity == token ? account : nil))
        }
    }

    @Test func withoutDriveOnlyTheSameCurrentCloudKitUserCanReopen() async throws {
        let data = try #require(Identity.cache(account, identity: nil))
        let result = try await Identity.offlineAccount(after: offline, from: data, matching: nil) { account }
        #expect(result == account)
        let other = PracticeSyncAccount(containerIdentifier: account.containerIdentifier, environment: .development,
                                        userRecordName: "Another owner")
        for mismatch in [other, PracticeSyncAccount(containerIdentifier: account.containerIdentifier,
            environment: .development, userRecordName: account.userRecordName, developmentScope: UUID())] {
            await #expect(throws: PracticeSyncError.wrongAccount) {
                try await Identity.offlineAccount(after: offline, from: data, matching: nil) { mismatch }
            }
        }
        await #expect(throws: CKError.self) {
            try await Identity.offlineAccount(after: offline, from: data, matching: nil) { throw offline }
        }
        for missing in [nil, Data(), Data("invalid".utf8)] {
            let denied = try await Identity.offlineAccount(after: offline, from: missing, matching: nil) { account }
            #expect(denied == nil)
        }
        let changed = try await Identity.offlineAccount(after: offline, from: data, matching: NSUUID()) { account }
        #expect(changed == nil)
    }

    @Test func accountAndRecoveryFailuresDoNotUnlockTheCache() async throws {
        let errors: [any Error] = [CKError(.notAuthenticated), CKError(.permissionFailure),
            CloudKitPracticeSyncError.accountUnavailable(.noAccount), CloudKitPracticeSyncError.accountUnavailable(.restricted),
            CKError(.networkUnavailable, userInfo: [CKErrorUserDidResetEncryptedDataKey: true]),
            PracticeSyncError.wrongAccount, CancellationError()]
        for identity in [NSUUID(), nil] {
            let data = try #require(Identity.cache(account, identity: identity))
            for error in errors {
                let denied = try await Identity.offlineAccount(after: error, from: data, matching: identity) { account }
                #expect(denied == nil)
            }
        }
    }

    @Test func offlineBookingAndChargeSurviveReopeningAndAnAcknowledgementRetry() async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "Practice.sqlite")
        let binding = fixture.binding
        let client = fixture.clientID
        let visitID: UUID
        let chargeID = UUID()
        let pending: [PracticeSyncStoredOperation]
        do {
            let sender = try await fixture.anotherPeer(url: url)
            let copy = sender.store
            let time = try AppointmentTime(civilDate: "2026-12-03", minuteOfDay: 540, zone: .gmt, duration: 60)
            visitID = try copy.book(clientID: client, at: time).id
            try copy.recordAttendance(.init(.attended), appointmentID: visitID, id: chargeID)
            #expect(try copy.soloPackages(clientID: client).balances[DevelopmentProfileCloudFixture.package] == 1)
            pending = try await fixture.pending(sender)
            // The booking must be acknowledged before its charge is eligible to send.
            #expect(pending.count == 1)
        }
        #expect(try fixture.first.store.bookingStates().isEmpty)
        let reopened = try PracticeStore(url: url)
        let sender = DevelopmentProfileCloudFixture.Peer(store: reopened, binding: binding)
        #expect(try reopened.syncInitializationStore.initializationState(for: binding.account).acceptedBinding == binding)
        #expect(try reopened.attendanceReview(appointmentID: visitID).headIDs == [chargeID])
        #expect(try await fixture.pending(sender) == pending)
        #expect(try reopened.localPracticeSyncPendingCount(for: binding) == 2)
        #expect(try await fixture.upload(sender, acknowledge: false) == pending)
        #expect(try await fixture.upload(sender) == pending)
        let charge = try await fixture.upload(sender, acknowledge: false)
        #expect(charge.map(\.operation.id) == [chargeID])
        // Receiving the charge on the peer cannot clear the sender's outbox.
        try await fixture.fetch((pending + charge).map(\.operation.id), on: fixture.first)
        #expect(try fixture.first.store.attendanceReview(appointmentID: visitID).headIDs == [chargeID])
        #expect(try reopened.localPracticeSyncPendingCount(for: binding) == 1)
        #expect(try await fixture.upload(sender) == charge)
        #expect(try await fixture.pending(sender).isEmpty)
        #expect(try reopened.localPracticeSyncPendingCount(for: binding) == 0)
        try await fixture.fetch((pending + charge).map(\.operation.id), on: fixture.first)
        for copy in [reopened, fixture.first.store] {
            #expect(try copy.bookingStates().map(\.id) == [visitID])
            #expect(try copy.attendanceReview(appointmentID: visitID).headIDs == [chargeID])
            #expect(try copy.soloPackages(clientID: client).balances[DevelopmentProfileCloudFixture.package] == 1)
        }
    }
}
