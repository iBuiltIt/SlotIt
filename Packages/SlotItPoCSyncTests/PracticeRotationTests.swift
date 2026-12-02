import Foundation
import CloudKit
import SlotItPoCDomain
import SlotItPoCStore
@testable import SlotItPoCHarness
@testable import SlotItPoCSync
import Testing

private actor RotationCloud: PracticeRotationTransport {
    enum Stop: Equatable {
        case headRead, beforeClaim, partialStage, beforeManifest, beforeRetire, afterRetire
        case afterPublish(PracticeHead.Phase)
        case purgeAfterClaim, purgeReadingZone, loseHeadAfterClaim, lostOrdinaryAcknowledgement
    }
    enum Interrupted: Error { case request }
    nonisolated let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    deinit { try? FileManager.default.removeItem(at: directory) }
    private var holdBeforeReservation = false
    private var holdOrdinary = false
    private var ordinaryRequest: CheckedContinuation<Void, Never>?
    private var ordinaryStarted: CheckedContinuation<Void, Never>?

    func holdNextOrdinaryRequest(beforeReservation: Bool = false) {
        holdBeforeReservation = beforeReservation
        holdOrdinary = true
    }
    func waitForOrdinaryRequest() async {
        if ordinaryRequest == nil { await withCheckedContinuation { ordinaryStarted = $0 } }
    }
    func releaseOrdinaryRequest() {
        ordinaryRequest?.resume()
        ordinaryRequest = nil
    }

    private var claimRace = false
    private var firstClaim: CheckedContinuation<Void, Never>?
    private var fault: Stop?
    private var revision: PracticeHeadRevision?
    private var zones: [String: PracticeZoneContents] = [:]
    private(set) var retired: [String] = []

    func raceTheNextTwoClaims() { claimRace = true }
    func stop(_ point: Stop) { fault = point }
    func removeHead() { revision = nil }
    func removeManifest(_ binding: PracticeZoneBinding) { zones[binding.zone]?.manifest = nil }
    func damageActiveHead() {
        guard var head = revision?.head else { return }
        head.target = nil
        revision = PracticeHeadRevision(head: head, tag: Data(UUID().uuidString.utf8))
    }
    func removeZone(_ binding: PracticeZoneBinding) { zones[binding.zone] = nil }
    private func check(_ point: Stop) throws {
        if fault == point { fault = nil; throw Interrupted.request }
    }

    func head() throws -> PracticeHeadRevision? { try check(.headRead); return revision }

    func publish(_ head: PracticeHead, replacing previous: PracticeHeadRevision?) async throws {
        if claimRace, head.phase == .staging {
            if let firstClaim {
                claimRace = false
                self.firstClaim = nil
                firstClaim.resume()
            } else {
                await withCheckedContinuation { firstClaim = $0 }
            }
        }
        if head.phase == .staging { try check(.beforeClaim) }
        guard previous == revision else { throw RotationFailure.changed }
        revision = PracticeHeadRevision(head: head, tag: Data(UUID().uuidString.utf8))
        if head.phase == .staging, fault == .purgeAfterClaim { fault = nil; throw CKError(.userDeletedZone) }
        if head.phase == .staging, fault == .loseHeadAfterClaim {
            fault = nil
            revision = nil
        }
        try check(.afterPublish(head.phase))
    }

    func createZone(_ binding: PracticeZoneBinding) throws {
        guard revision?.head.phase == .staging, revision?.head.target == binding, !retired.contains(binding.zone)
        else { throw RotationFailure.changed }
        if zones[binding.zone] == nil { zones[binding.zone] = PracticeZoneContents() }
    }

    func contents(_ binding: PracticeZoneBinding) throws -> PracticeZoneContents? {
        if fault == .purgeReadingZone { fault = nil; throw CKError(.userDeletedZone) }
        return zones[binding.zone]
    }

    func stage(_ snapshot: SnapshotEnvelope, in binding: PracticeZoneBinding) throws {
        guard revision?.head.phase == .staging, revision?.head.target == binding else { throw RotationFailure.changed }
        for op in snapshot.appointmentOps.map(SyncRecord.appointment) + snapshot.ledgerOps.map(SyncRecord.ledger) {
            guard let id = op.opId else { throw RotationFailure.damagedTarget }
            if zones[binding.zone]?.baseline.contains(op) == false { zones[binding.zone]?.baseline.append(op) }
            zones[binding.zone]?.raw[id] = snapshot.rawPayloads[id]
            try check(.partialStage)
        }
    }

    func writeManifest(_ binding: PracticeZoneBinding) throws {
        try check(.beforeManifest)
        guard revision?.head.phase == .staging, revision?.head.target == binding else { throw RotationFailure.changed }
        zones[binding.zone]?.manifest = .generation(generation: binding.generation, contentHash: binding.digest,
                                                   opCount: binding.count)
    }

    func retireZone(_ binding: PracticeZoneBinding) throws {
        try check(.beforeRetire)
        guard revision?.head.phase == .cutover, revision?.head.prior == binding else { throw RotationFailure.unavailable }
        zones[binding.zone] = nil
        if !retired.contains(binding.zone) { retired.append(binding.zone) }
        try check(.afterRetire)
    }

    private func waitIfHeld(beforeReservation: Bool) async {
        guard holdOrdinary, holdBeforeReservation == beforeReservation else { return }
        holdOrdinary = false
        await withCheckedContinuation { continuation in
            ordinaryRequest = continuation
            ordinaryStarted?.resume()
            ordinaryStarted = nil
        }
    }

    func sendOrdinary(_ records: [SyncRecord], raw: [UUID: String], in binding: PracticeZoneBinding,
                      reserve: @escaping ReserveOrdinaryUpload) async throws -> [UUID] {
        var saved: [UUID] = []
        let limit = CloudKitRotationTransport.recordsPerRequest
        for start in stride(from: 0, to: records.count, by: limit) {
            let batch = records[start..<min(start + limit, records.count)]
            await waitIfHeld(beforeReservation: true)
            try CloudKitRotationTransport.require(.active, binding: binding, observed: revision)
            guard zones[binding.zone] != nil else { throw RotationFailure.damagedTarget }
            let pending = try reserve(batch.compactMap(\.opId))
            await waitIfHeld(beforeReservation: false)
            for op in batch {
                guard let id = op.opId, pending.contains(id) else { continue }
                if zones[binding.zone]?.later.contains(op) == false { zones[binding.zone]?.later.append(op) }
                zones[binding.zone]?.raw[id] = raw[id]
                saved.append(id)
            }
            try check(.lostOrdinaryAcknowledgement)
        }
        return saved
    }
}

// These tests perform the preview and confirmation consecutively unless they exercise a stale review.
private extension PracticeRotation {
    func abort() async throws {
        try await abort(reviewed: reviewTarget())
    }
}

private struct RotationDevice {
    let home: URL
    let store: LocalStore
    let sync: PracticeRotation
    init(_ cloud: RotationCloud, home: URL? = nil) throws {
        self.home = home ?? cloud.directory.appending(path: UUID().uuidString)
        store = try LocalStore(verifiedAccount: "fixture-account", directory: self.home)
        sync = PracticeRotation(store: store, account: "fixture-account", cloud: cloud)
    }

    func book(_ minute: Int) throws -> AppointmentOp {
        let op = AppointmentOp.manualCreate(date: CivilDate(year: 2026, month: 11, day: 18),
                                            minutes: minute, zone: "Europe/Amsterdam", duration: 20)
        try store.commit(op)
        return op
    }
}

private func fails(_ operation: () async throws -> Void) async -> Bool {
    do { try await operation(); return false } catch { return true }
}

@Test func rotationAbortRetainsThePriorGenerationAcrossRelaunch() async throws {
    let cloud = RotationCloud()
    let mac = try RotationDevice(cloud)
    _ = try mac.book(500)
    try await mac.sync.begin(mac.store.exportSnapshot())
    let old = try #require(try await cloud.head()?.head.target)
    let phone = try RotationDevice(cloud)
    _ = try await phone.sync.synchronize()
    let pending = try phone.book(600)
    _ = try mac.book(700)
    await cloud.stop(.partialStage)
    let source = try mac.store.exportSnapshot()
    #expect(await fails { try await mac.sync.begin(source) })
    let attempt = try #require(try await cloud.head())
    #expect(attempt.head.prior == old && attempt.head.phase == .staging)
    #expect(await fails { try await phone.sync.sendPending() })
    let reopened = try RotationDevice(cloud, home: phone.home)
    #expect(try reopened.store.rotationState().paused)
    #expect(throws: RotationWriteError.self) { try reopened.book(800) }
    let replacement = try RotationDevice(cloud)
    #expect(await fails { try await replacement.sync.resume() })
    try await replacement.sync.abort()
    let active = try #require(try await cloud.head())
    #expect(active.head.target == old && active.head.disposition == .aborted)
    var lateCutover = attempt.head
    lateCutover.phase = .cutover
    #expect(await fails { try await cloud.publish(lateCutover, replacing: attempt) })
    #expect(await cloud.retired.isEmpty)
    try await reopened.sync.sendPending()
    try await reopened.sync.sendPending()
    #expect(try reopened.store.outboxIds().isEmpty)
    #expect(try await cloud.contents(old)?.later.compactMap(\.opId) == [pending.opId])
}

@Test(arguments: [RotationCloud.Stop.beforeRetire, .afterRetire])
private func rotationLostInitiatorRecoversForwardAndFencesOldWork(_ stop: RotationCloud.Stop) async throws {
    let cloud = RotationCloud()
    let mac = try RotationDevice(cloud)
    let booked = try mac.book(500)
    try mac.store.commit(LedgerOp.attendance(appointmentId: booked.appointmentId, reason: .attended))
    let source = try mac.store.exportSnapshot()
    try await mac.sync.begin(source)
    let phone = try RotationDevice(cloud)
    let old = try #require(try await phone.sync.synchronize())
    let originalExport = try mac.store.exportSnapshot()
    #expect(originalExport.zoneName == old.zone && originalExport.generation == old.generation)
    let obsolete = try phone.book(600)
    let oldAddress = try #require(try phone.store.rotationState().binding)
    let oldRecords = try phone.store.unsentRecords(boundTo: oldAddress)
    #expect(oldRecords.compactMap(\.opId) == [obsolete.opId])
    let otherAddress = Data("different-zone".utf8)
    #expect(try phone.store.unsentRecords(boundTo: otherAddress).isEmpty)
    try phone.store.acknowledge([obsolete.opId], boundTo: otherAddress)
    #expect(try phone.store.outboxIds() == [obsolete.opId])
    await cloud.stop(stop)
    #expect(await fails { try await mac.sync.begin(source) })
    let frozen = try #require(try await cloud.head())
    #expect(frozen.head.phase == .cutover)
    let recovery = try RotationDevice(cloud)
    #expect(await fails { try await recovery.sync.abort() })
    try await recovery.sync.resume()
    let restored = try #require(try await cloud.head()?.head.target)
    #expect(restored.zone != old.zone && restored.generation > old.generation)
    #expect(await cloud.retired == [old.zone])
    #expect(await fails { _ = try await cloud.sendOrdinary(oldRecords, raw: [:], in: old, reserve: { Set($0) }) })
    try await phone.sync.sendPending()
    #expect(try phone.store.quarantinedIds() == [obsolete.opId])
    #expect(try phone.store.outboxIds().isEmpty)
    #expect(try phone.store.appointmentOps().map(\.opId) == [booked.opId])
    #expect(try phone.store.materializedBalance() == recovery.store.materializedBalance())
    let restoredExport = try phone.store.exportSnapshot()
    #expect(restoredExport.zoneName == restored.zone && restoredExport.generation == restored.generation)
    let later = try phone.book(800)
    try await phone.sync.sendPending()
    let fresh = try RotationDevice(cloud)
    _ = try await fresh.sync.synchronize()
    #expect(Set(try fresh.store.appointmentOps().map(\.opId)) == [booked.opId, later.opId])
    #expect(try await cloud.contents(restored)?.baseline.count == 2)
    #expect(try await cloud.contents(restored)?.later.count == 1)
}

@Test func rotationSetupAbortMissingPriorAndLostAcknowledgements() async throws {
    let cloud = RotationCloud()
    let first = try RotationDevice(cloud)
    let empty = try first.store.exportSnapshot()
    await cloud.stop(.beforeManifest)
    #expect(await fails { try await first.sync.begin(empty) })
    let abandoned = try #require(try await cloud.head()?.head.target)
    let newcomer = try RotationDevice(cloud)
    #expect(await fails { _ = try await newcomer.sync.synchronize() })
    try await newcomer.sync.abort()
    #expect(try await cloud.head()?.head.phase == .uninitialized)
    #expect(try await newcomer.sync.mayInitialize())
    // A complete empty target has an explicit manifest, and publication acknowledgements may be lost.
    await cloud.stop(.afterPublish(.active))
    try await newcomer.sync.begin(empty)
    let active = try #require(try await cloud.head()?.head.target)
    #expect(active.generation > abandoned.generation && abandoned.zone != active.zone)
    #expect(try await cloud.contents(active)?.manifest != nil)
    await cloud.stop(.headRead)
    #expect(await fails { try await newcomer.sync.sendPending() })
    _ = try newcomer.book(550)
    try await newcomer.sync.sendPending()
    await cloud.stop(.beforeManifest)
    #expect(await fails { try await newcomer.sync.begin(empty) })
    await cloud.removeZone(active)
    #expect(await fails { try await first.sync.abort() })
    let staged = try #require(try await cloud.head())
    #expect(staged.head.phase == .staging)
    // No source or journal is necessary to supply a missing manifest over a complete staged baseline.
    await cloud.stop(.afterPublish(.cutover))
    try await first.sync.resume()
    #expect(try await cloud.head()?.head.phase == .active)
    let final = try #require(try await cloud.head()?.head.target)
    #expect(final == staged.head.target)
    await cloud.removeHead()
    #expect(await fails { try await first.sync.sendPending() })
    #expect(try first.store.rotationState().paused)
}

@Test func rotationDamagedCutoverNeedsANewConfirmedTarget() async throws {
    let cloud = RotationCloud()
    let mac = try RotationDevice(cloud)
    let original = try mac.store.exportSnapshot()
    try await mac.sync.begin(original)
    let old = try #require(try await cloud.head()?.head.target)
    _ = try mac.book(520)
    let nonempty = try mac.store.exportSnapshot()
    await cloud.stop(.afterRetire)
    #expect(await fails { try await mac.sync.begin(nonempty) })
    let damaged = try #require(try await cloud.head()?.head.target)
    let recovery = try RotationDevice(cloud)
    #expect(await fails { try await recovery.sync.begin(original, recovering: true) })
    await cloud.removeZone(damaged)
    #expect(await fails { try await recovery.sync.resume() })
    #expect(await fails { try await recovery.sync.abort() })
    await cloud.stop(.beforeManifest)
    #expect(await fails { try await recovery.sync.begin(original, recovering: true) })
    let newer = try #require(try await cloud.head()?.head.target)
    #expect(newer.generation > damaged.generation && newer.zone != damaged.zone)
    #expect(await fails { try await mac.sync.abort() })
    try await mac.sync.resume()
    #expect(try await cloud.head()?.head.target == newer)
    #expect(try await cloud.head()?.head.phase == .active)
    #expect(try await cloud.contents(old) == nil)
}

@Test func rotationTwoConcurrentClaimsCanOnlyPublishOneBinding() async throws {
    let cloud = RotationCloud()
    let first = try RotationDevice(cloud)
    let second = try RotationDevice(cloud)
    _ = try first.book(510)
    _ = try second.book(630)
    let left = try first.store.exportSnapshot(), right = try second.store.exportSnapshot()
    await cloud.raceTheNextTwoClaims()
    async let failedLeft = fails { try await first.sync.begin(left) }
    async let failedRight = fails { try await second.sync.begin(right) }
    let results = await [failedLeft, failedRight]
    #expect(results.filter { $0 }.count == 1)
    let binding = try #require(try await cloud.head()?.head.target)
    #expect(binding.generation == 1 && [left.contentHash, right.contentHash].contains(binding.digest))
    let loser = results[0] ? first : second
    _ = try await loser.sync.synchronize()
    #expect(try loser.store.quarantinedIds().count == 1)
    #expect(try loser.store.outboxIds().isEmpty)
}

@Test(arguments: [true, false])
func rotationPositiveDamagePausesAnAcceptedPracticeAcrossRelaunch(damageHead: Bool) async throws {
    let cloud = RotationCloud()
    let device = try RotationDevice(cloud)
    try await device.sync.begin(device.store.exportSnapshot())
    let target = try #require(try await cloud.head()?.head.target)
    let pending = try device.book(540)
    if damageHead { await cloud.damageActiveHead() }
    else { await cloud.removeManifest(target) }
    #expect(await fails { try await device.sync.sendPending() })
    let relaunched = try RotationDevice(cloud, home: device.home)
    #expect(try relaunched.store.rotationState().paused)
    #expect(throws: RotationWriteError.self) { try relaunched.book(750) }
    #expect(try relaunched.store.outboxIds() == [pending.opId])
}

@Test func rotationPreservesPurgeEvidenceDuringPublicationAndAbort() async throws {
    let cloud = RotationCloud()
    let mac = try RotationDevice(cloud)
    try await mac.sync.begin(mac.store.exportSnapshot())
    let source = try mac.store.exportSnapshot()
    await cloud.stop(.purgeAfterClaim)
    do {
        try await mac.sync.begin(source)
        Issue.record("A user purge must interrupt the staging worker even when the head was saved.")
    } catch {
        #expect(CloudKitAdapter.cloudDataLoss(error) == .userPurge)
    }
    let head = try #require(try await cloud.head())
    #expect(head.head.phase == .staging)
    await cloud.stop(.purgeReadingZone)
    do {
        try await mac.sync.abort()
        Issue.record("Abort must preserve an explicit purge reported by the prior zone.")
    } catch {
        #expect(CloudKitAdapter.cloudDataLoss(error) == .userPurge)
    }
    #expect(try await cloud.head() == head)
    #expect(await cloud.retired.isEmpty)
}

@Test(arguments: [false, true])
func aStagedRestoreCannotRecreateAMissingHead(replacementMac: Bool) async throws {
    let cloud = RotationCloud()
    let initiator = try RotationDevice(cloud)
    _ = try initiator.book(540)
    let snapshot = try initiator.store.exportSnapshot()
    let absent = try await initiator.sync.reviewTarget()
    await cloud.stop(.beforeManifest)
    #expect(await fails { try await initiator.sync.begin(snapshot) })

    let device = try replacementMac ? RotationDevice(cloud) : initiator
    if replacementMac {
        await cloud.stop(.beforeManifest)
        #expect(await fails { try await device.sync.resume(source: snapshot) })
    }
    await cloud.removeHead()
    let reopened = try RotationDevice(cloud, home: device.home)
    let journal = try #require(try reopened.store.rotationState().journal)
    #expect(await fails { _ = try await reopened.sync.reviewTarget() })
    #expect(await fails { try await reopened.sync.begin(snapshot, reviewed: absent) })
    #expect(await fails { try await reopened.sync.begin(snapshot) })
    #expect(await fails { _ = try await reopened.sync.synchronize() })
    #expect(await fails { try await reopened.sync.resume() })
    #expect(try await cloud.head() == nil)
    #expect(try reopened.store.rotationState().paused)
    #expect(try reopened.store.rotationState().journal == journal)
}

@Test func anAcknowledgedInitialClaimCannotRetryAfterTheHeadVanishesBeforeVerification() async throws {
    let cloud = RotationCloud()
    let device = try RotationDevice(cloud)
    let pending = try device.book(540)
    await cloud.stop(.loseHeadAfterClaim)
    #expect(await fails { try await device.sync.begin(device.store.exportSnapshot()) })
    let reopened = try RotationDevice(cloud, home: device.home)
    #expect(await fails { try await reopened.sync.resume() })
    #expect(try await cloud.head() == nil)
    #expect(try reopened.store.rotationState().paused)
    #expect(try reopened.store.outboxIds() == [pending.opId])
}

@Test func seeingAnotherInitialClaimEndsAnUnconfirmedClaimsRightToRetry() async throws {
    let cloud = RotationCloud()
    let first = try RotationDevice(cloud)
    await cloud.stop(.beforeClaim)
    #expect(await fails { try await first.sync.begin(first.store.exportSnapshot()) })
    let second = try RotationDevice(cloud)
    await cloud.stop(.beforeManifest)
    #expect(await fails { try await second.sync.begin(second.store.exportSnapshot()) })
    #expect(try await first.sync.reviewTarget().isStaging)
    await cloud.removeHead()
    let reopened = try RotationDevice(cloud, home: first.home)
    #expect(await fails { try await reopened.sync.resume() })
    #expect(try await cloud.head() == nil)
    #expect(try reopened.store.rotationState().paused)
}

@Test func initialClaimCanRetryIfItNeverReachedTheCloud() async throws {
    let cloud = RotationCloud()
    let device = try RotationDevice(cloud)
    let booked = try device.book(540)
    await cloud.stop(.beforeClaim)
    #expect(await fails { try await device.sync.begin(device.store.exportSnapshot()) })
    #expect(try await cloud.head() == nil)
    let reopened = try RotationDevice(cloud, home: device.home)
    let journal = try #require(try reopened.store.rotationState().journal)
    #expect(await fails { _ = try await reopened.sync.reviewTarget() })
    #expect(await fails { try await reopened.sync.begin(device.store.exportSnapshot()) })
    #expect(try reopened.store.rotationState().journal == journal)
    try await reopened.sync.resume()
    #expect(try await cloud.head()?.head.phase == .active)
    #expect(try reopened.store.appointmentOps().map(\.opId) == [booked.opId])
    #expect(try reopened.store.rotationState().journal == nil)
}

@Test(arguments: [PracticeHead.Phase.staging, .cutover, .active])
func reviewingRestoreEvidencePausesEditsUntilTheObservedBindingIsVerified(_ phase: PracticeHead.Phase) async throws {
    let cloud = RotationCloud()
    let mac = try RotationDevice(cloud)
    let source = try mac.store.exportSnapshot()
    try await mac.sync.begin(source)
    let peer = try RotationDevice(cloud)
    _ = try await peer.sync.synchronize()
    let pending = try peer.book(600)

    switch phase {
    case .staging: await cloud.stop(.beforeManifest)
    case .cutover: await cloud.stop(.beforeRetire)
    case .active: break
    case .uninitialized: return
    }
    let interrupted = await fails { try await mac.sync.begin(source) }
    #expect(interrupted == (phase != .active))
    #expect(try await cloud.head()?.head.phase == phase)
    _ = try await peer.sync.reviewTarget()

    let reopened = try RotationDevice(cloud, home: peer.home)
    #expect(try reopened.store.rotationState().paused)
    #expect(throws: RotationWriteError.self) { try reopened.book(660) }
    #expect(try reopened.store.outboxIds() == [pending.opId])
    if phase == .staging { try await mac.sync.abort() }
    if phase == .cutover { try await mac.sync.resume() }
    _ = try await reopened.sync.synchronize()
    #expect(try !reopened.store.rotationState().paused)
    #expect(try reopened.store.outboxIds() == (phase == .staging ? [pending.opId] : []))
}

@Test func observingAnInitialRestorePreventsNewSetupWhenTheHeadDisappears() async throws {
    let cloud = RotationCloud()
    let mac = try RotationDevice(cloud)
    await cloud.stop(.beforeManifest)
    #expect(await fails { try await mac.sync.begin(mac.store.exportSnapshot()) })
    let peer = try RotationDevice(cloud)
    let pending = try peer.book(600)
    #expect(try await peer.sync.reviewTarget().isStaging)
    await cloud.removeHead()
    let reopened = try RotationDevice(cloud, home: peer.home)
    #expect(await fails { _ = try await reopened.sync.reviewTarget() })
    #expect(await fails { _ = try await reopened.sync.mayInitialize() })
    #expect(throws: RotationWriteError.self) { try reopened.book(660) }
    #expect(try reopened.store.outboxIds() == [pending.opId])
}

@Test func aVerifiedInitialAbortDoesNotAuthorizeRecreatingAMissingControlRecord() async throws {
    let cloud = RotationCloud()
    let device = try RotationDevice(cloud)
    let pending = try device.book(600)
    let source = try device.store.exportSnapshot()
    await cloud.stop(.beforeManifest)
    #expect(await fails { try await device.sync.begin(source) })
    try await device.sync.abort()
    #expect(try await device.sync.mayInitialize())
    #expect(try !device.store.rotationState().paused)

    await cloud.removeHead()
    let reopened = try RotationDevice(cloud, home: device.home)
    #expect(await fails { _ = try await reopened.sync.reviewTarget() })
    #expect(await fails { _ = try await reopened.sync.mayInitialize() })
    #expect(await fails { try await reopened.sync.begin(source) })
    #expect(try await cloud.head() == nil)
    #expect(try reopened.store.rotationState().paused)
    #expect(try reopened.store.outboxIds() == [pending.opId])
}

@Test(arguments: [false, true])
func aReappearingUninitializedHeadMustMatchTheObservedPracticeAndGeneration(otherPractice: Bool) async throws {
    let cloud = RotationCloud()
    let device = try RotationDevice(cloud)
    let source = try device.store.exportSnapshot()
    await cloud.stop(.beforeManifest)
    #expect(await fails { try await device.sync.begin(source) })
    try await device.sync.abort()
    let aborted = try #require(try await cloud.head())
    await cloud.stop(.beforeManifest)
    #expect(await fails { try await device.sync.begin(source) })
    try await device.sync.abort()
    let latest = try #require(try await cloud.head())
    let alternate = otherPractice
        ? PracticeHead(account: latest.head.account, practice: UUID(), phase: .uninitialized,
                       highest: latest.head.highest, target: nil, prior: nil, attempt: latest.head.attempt, disposition: .aborted)
        : aborted.head
    await cloud.removeHead()
    try await cloud.publish(alternate, replacing: nil)

    let reopened = try RotationDevice(cloud, home: device.home)
    #expect(await fails { _ = try await reopened.sync.synchronize() })
    #expect(throws: RotationWriteError.self) { try reopened.book(660) }
    await cloud.removeHead()
    try await cloud.publish(latest.head, replacing: nil)
    _ = try await reopened.sync.synchronize()
    _ = try reopened.book(660)
    #expect(try await reopened.sync.mayInitialize())
}

@Test func aLimitedUploadStartsWithTheEarlierLocalWrites() async throws {
    let device = try RotationDevice(RotationCloud())
    try await device.sync.begin(device.store.exportSnapshot())
    let created = try device.book(540)
    let attended = LedgerOp.attendance(appointmentId: created.appointmentId, reason: .attended)
    try device.store.commit(attended)
    let another = try device.book(600)
    let binding = try #require(try device.store.rotationState().binding)
    let ordered = try device.store.unsentRecords(boundTo: binding).compactMap(\.opId)
    #expect(ordered == [created.opId, attended.opId, another.opId])
}

@Test func aRestoreSeenByTheTransportBeforeSubmissionPausesThePreviousPractice() async throws {
    let cloud = RotationCloud()
    let mac = try RotationDevice(cloud)
    let source = try mac.store.exportSnapshot()
    try await mac.sync.begin(source)
    let phone = try RotationDevice(cloud)
    _ = try await phone.sync.synchronize()
    let pending = try phone.book(600)
    await cloud.holdNextOrdinaryRequest(beforeReservation: true)
    let sending = Task { [sync = phone.sync] in try await sync.sendPending() }
    await cloud.waitForOrdinaryRequest()
    await cloud.stop(.beforeManifest)
    #expect(await fails { try await mac.sync.begin(source) })
    await cloud.releaseOrdinaryRequest()
    #expect(await fails { try await sending.value })

    let reopened = try RotationDevice(cloud, home: phone.home)
    #expect(try reopened.store.rotationState().paused)
    #expect(throws: RotationWriteError.self) { try reopened.book(660) }
    #expect(try reopened.store.outboxIds() == [pending.opId])
    try await mac.sync.abort()
    try await reopened.sync.sendPending()
    #expect(try reopened.store.outboxIds().isEmpty)
}

@Test func discardDuringCloudPreflightDropsTheEntireUnsubmittedWrite() async throws {
    let cloud = RotationCloud()
    let device = try RotationDevice(cloud)
    try await device.sync.begin(device.store.exportSnapshot())
    _ = try device.book(540)
    await cloud.holdNextOrdinaryRequest(beforeReservation: true)
    let sending = Task { [sync = device.sync] in try await sync.sendPending() }
    await cloud.waitForOrdinaryRequest()
    let result = try device.store.discardUnsent()
    #expect(result.discarded == 1 && result.uploading == 0)
    await cloud.releaseOrdinaryRequest()
    try await sending.value
    let peer = try RotationDevice(cloud)
    _ = try await peer.sync.synchronize()
    #expect(try peer.store.appointmentOps().isEmpty)
}

@Test func lostFirstWriteAcknowledgementLeavesLaterRequestsDiscardable() async throws {
    let cloud = RotationCloud()
    let device = try RotationDevice(cloud)
    try await device.sync.begin(device.store.exportSnapshot())
    let limit = CloudKitRotationTransport.recordsPerRequest
    // Independent ledger receipts keep the operation order observable on a fresh peer.
    let receipts = (0..<(limit + 10)).map { _ in LedgerOp(
        opId: UUID(), idempotencyKey: UUID().uuidString, appointmentId: UUID(), reason: .purchase, units: 1) }
    for receipt in receipts { try device.store.commit(receipt) }
    await cloud.stop(.lostOrdinaryAcknowledgement)
    #expect(await fails { try await device.sync.sendPending() })
    let reopened = try RotationDevice(cloud, home: device.home)
    let result = try reopened.store.discardUnsent()
    #expect(result.uploading == limit && result.discarded == 10)
    try await reopened.sync.sendPending()
    let peer = try RotationDevice(cloud)
    _ = try await peer.sync.synchronize()
    #expect(Set(try peer.store.ledgerOps().map(\.opId)) == Set(receipts.prefix(limit).map(\.opId)))
}

@Test func discardDuringSubmissionKeepsTheUploadAndRemovesOnlyUnsentEdits() async throws {
    let cloud = RotationCloud()
    let device = try RotationDevice(cloud)
    try await device.sync.begin(device.store.exportSnapshot())
    let submitted = try device.book(540)
    await cloud.holdNextOrdinaryRequest()
    await cloud.stop(.lostOrdinaryAcknowledgement)
    let sending = Task { [sync = device.sync] in try await sync.sendPending() }
    await cloud.waitForOrdinaryRequest()
    let unsent = try device.book(600)
    let session = SyncSession(store: device.store)
    try session.discardUnsent()
    #expect(session.lastEvent == "Unsent edits discarded. Edits that may already be in iCloud were kept.")
    #expect(try device.store.appointmentOps().map(\.opId) == [submitted.opId])
    await cloud.releaseOrdinaryRequest()
    #expect(await fails { try await sending.value })

    let reopened = try RotationDevice(cloud, home: device.home)
    let retry = SyncSession(store: reopened.store)
    try retry.discardUnsent()
    #expect(retry.lastEvent == "These edits may already be in iCloud. They were kept on this device.")
    #expect(try reopened.store.outboxIds() == [submitted.opId])
    _ = try await reopened.sync.synchronize()
    #expect(try reopened.store.outboxIds().isEmpty)
    #expect(try reopened.store.appointmentOps().map(\.opId) == [submitted.opId])
    let binding = try #require(try reopened.store.rotationState().binding)
    #expect(try reopened.store.reserveUpload([unsent.opId, submitted.opId], boundTo: binding).isEmpty)
}

@Test func discardingUnsentWorkRespectsRestoreAndAcknowledgements() async throws {
    let cloud = RotationCloud()
    let device = try RotationDevice(cloud)
    let baseline = try device.book(540)
    try await device.sync.begin(device.store.exportSnapshot())
    let acknowledged = try device.book(600)
    try await device.sync.sendPending()
    let pending = try device.book(660)
    await cloud.stop(.beforeManifest)
    #expect(await fails { try await device.sync.begin(device.store.exportSnapshot()) })
    #expect(throws: RotationWriteError.self) { try device.store.discardUnsent() }
    #expect(try device.store.outboxIds() == [pending.opId])
    try await device.sync.abort()
    try device.store.discardUnsent()
    #expect(Set(try device.store.appointmentOps().map(\.opId)) == [baseline.opId, acknowledged.opId])
    #expect(try device.store.outboxIds().isEmpty)
}

@Test func restoreConfirmationRequiresTheReviewedAccountSessionAndAttempt() async throws {
    let cloud = RotationCloud()
    let device = try RotationDevice(cloud)
    let source = try device.store.exportSnapshot()
    try await device.sync.begin(source)
    let reviewedActive = try await device.sync.reviewTarget()
    await cloud.stop(.beforeManifest)
    #expect(await fails { try await device.sync.begin(source) })
    let originalAttempt = try await device.sync.reviewTarget()
    let origin = device.home
    try await MainActor.run {
        let store = try LocalStore(verifiedAccount: "fixture-account", directory: origin)
        let model = HarnessModel(store: store)
        let approval = RestoreConfirmation(session: model.session, target: originalAttempt)
        #expect(approval.isCurrent(in: model.session))
        try model.openPractice(verifiedAccount: "second-fixture-account", directory: origin)
        #expect(!approval.isCurrent(in: model.session))
    }

    let other = try RotationDevice(cloud)
    try await other.sync.abort(reviewed: originalAttempt)
    // Even a return to the same prior Active zone has a fresh control record revision.
    #expect(await fails { try await device.sync.begin(source, reviewed: reviewedActive) })
    _ = try await other.sync.synchronize()
    await cloud.stop(.beforeManifest)
    #expect(await fails { try await other.sync.begin(source) })
    let replacement = try #require(try await cloud.head())
    #expect(replacement.head.phase == .staging)
    #expect(await fails { try await other.sync.abort(reviewed: originalAttempt) })
    #expect(await fails { try await other.sync.resume(source: source, reviewed: originalAttempt) })
    #expect(try await cloud.head() == replacement)
    try await other.sync.abort(reviewed: other.sync.reviewTarget())
}
