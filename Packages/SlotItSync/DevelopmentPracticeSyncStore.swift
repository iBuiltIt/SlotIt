import Foundation
import SlotItStore

@MainActor
final class DevelopmentPracticeSyncStore: PracticeSyncEngineStore {
    private var store: PracticeStore?
    private let binding: PracticeSyncBinding
    private let includesClientProfiles: Bool
    private let includesDatedAbsences: Bool
    private let includesDatedBlackouts: Bool
    private let includesSessionNotes: Bool
    private let includesSessionAttention: Bool
    private let includesRecurringStopChoices: Bool
    private let includesSoloAttendanceChoices: Bool
    private let includesFirstSoloPrepaidAttendance: Bool
    private let includesMovedVisitComparisons: Bool
    private let includesSequentialNoShowClear: Bool
    private let includesScopedRecurringPlanRoots: Bool
    private let includesSessionPricing: Bool
    private let hasAccess: @MainActor () -> Bool
    private let observedWriteAccess: @MainActor (PracticeSyncWriteFence.Observation) -> Void
    private let projectedAfterAcknowledgment: @MainActor (Int) -> Void

    convenience init(store: PracticeStore, binding: PracticeSyncBinding,
                     observedWriteAccess: @escaping @MainActor (PracticeSyncWriteFence.Observation) -> Void,
                     projectedAfterAcknowledgment: @escaping @MainActor (Int) -> Void = { _ in },
                     hasAccess: @escaping @MainActor () -> Bool) {
        self.init(store: store, binding: binding, includesClientProfiles: true, includesDatedAbsences: true,
                  includesDatedBlackouts: true, includesSessionNotes: true, includesSessionAttention: true,
                  includesRecurringStopChoices: true, includesSoloAttendanceChoices: true,
                  includesFirstSoloPrepaidAttendance: true, includesMovedVisitComparisons: true,
                  includesSequentialNoShowClear: true, includesScopedRecurringPlanRoots: true,
                  includesSessionPricing: true, observedWriteAccess: observedWriteAccess,
                  projectedAfterAcknowledgment: projectedAfterAcknowledgment, hasAccess: hasAccess)
    }

    // Existing focused replay tests exercise receipt compatibility with the original stream subsets.
    init(store: PracticeStore, binding: PracticeSyncBinding, includesClientProfiles: Bool,
         includesDatedAbsences: Bool = false, includesDatedBlackouts: Bool = false, includesSessionNotes: Bool = false,
         includesSessionAttention: Bool = false, includesRecurringStopChoices: Bool = false,
         includesSoloAttendanceChoices: Bool = false, includesFirstSoloPrepaidAttendance: Bool = false,
         includesMovedVisitComparisons: Bool = false,
         includesSequentialNoShowClear: Bool = false,
         includesScopedRecurringPlanRoots: Bool = false,
         includesSessionPricing: Bool = false,
         observedWriteAccess: @escaping @MainActor (PracticeSyncWriteFence.Observation) -> Void,
         projectedAfterAcknowledgment: @escaping @MainActor (Int) -> Void = { _ in },
         hasAccess: @escaping @MainActor () -> Bool) {
        self.store = store
        self.binding = binding
        self.includesClientProfiles = includesClientProfiles
        self.includesDatedAbsences = includesDatedAbsences
        self.includesDatedBlackouts = includesDatedBlackouts
        self.includesSessionNotes = includesSessionNotes
        self.includesSessionAttention = includesSessionAttention
        self.includesRecurringStopChoices = includesRecurringStopChoices
        self.includesSoloAttendanceChoices = includesSoloAttendanceChoices
        self.includesFirstSoloPrepaidAttendance = includesFirstSoloPrepaidAttendance
        self.includesMovedVisitComparisons = includesMovedVisitComparisons
        self.includesSequentialNoShowClear = includesSequentialNoShowClear
        self.includesScopedRecurringPlanRoots = includesScopedRecurringPlanRoots
        self.includesSessionPricing = includesSessionPricing
        self.observedWriteAccess = observedWriteAccess
        self.projectedAfterAcknowledgment = projectedAfterAcknowledgment
        self.hasAccess = hasAccess
    }

    func retire() { store = nil }

    func owns(_ store: PracticeStore, binding: PracticeSyncBinding) -> Bool {
        self.store === store && self.binding == binding
    }

    func engineCheckpoint(for binding: PracticeSyncBinding) async throws -> Data? {
        try currentStore(for: binding).bookingSyncCheckpoint(for: binding)
    }

    func saveEngineCheckpoint(_ checkpoint: Data?, for binding: PracticeSyncBinding) async throws {
        try currentStore(for: binding).saveBookingSyncCheckpoint(checkpoint, for: binding)
    }

    func replayBlockReason(for binding: PracticeSyncBinding) async throws -> PracticeSyncReplayBlockReason? {
        try currentStore(for: binding).practiceSyncReplayBlockReason(for: binding)
    }

    func writeFence(for binding: PracticeSyncBinding) async throws -> PracticeSyncWriteFence? {
        try currentStore(for: binding).bookingSyncWriteFence(for: binding)
    }

    func observeHead(_ revision: PracticeSyncHeadRevision?, for binding: PracticeSyncBinding,
                     verifiedAccount: PracticeSyncAccount) async throws -> PracticeSyncWriteFence.Observation {
        let current = try currentStore(for: binding)
        let observation = try current.observeBookingSyncHead(revision, for: binding, verifiedAccount: verifiedAccount)
        let effective: PracticeSyncWriteFence.Observation
        if observation == .active, try current.initiatingReplacementHold(for: binding) != nil { effective = .restoring }
        else { effective = observation }
        observedWriteAccess(effective)
        return effective
    }

    #if os(macOS)
    func prepareRestoreClaim(_ claim: PracticeSyncRestoreChange, for binding: PracticeSyncBinding) throws {
        let current = try currentStore(for: binding)
        try current.beginInitiatingReplacementHold(for: binding, claim: claim)
        observedWriteAccess(.restoring)
    }

    func authorizeRestoreClaim(_ claim: PracticeSyncRestoreChange, for binding: PracticeSyncBinding) throws {
        try currentStore(for: binding).authorizeInitiatingReplacementClaim(for: binding, claim: claim)
    }

    func releaseUnsubmittedRestoreClaim(_ claim: PracticeSyncRestoreChange, for binding: PracticeSyncBinding) throws {
        let current = try currentStore(for: binding)
        guard let hold = try current.initiatingReplacementHold(for: binding) else { return }
        guard hold.claim == claim, !hold.claimMayHaveBeenSubmitted else { throw PracticeSyncError.headChanged }
        try current.releaseInitiatingReplacementHold(for: binding, claim: claim, authenticatedHead: claim.expected)
        observedWriteAccess(.active)
    }
    #endif

    func localHeldAttendanceMoveCount(for binding: PracticeSyncBinding) throws -> Int {
        try currentStore(for: binding).localHeldAttendanceMoveCount(for: binding)
    }

    func hasProfilesAwaitingPricing(for binding: PracticeSyncBinding) throws -> Bool {
        try currentStore(for: binding).pendingProfilePricingDependencyCount(for: binding) > 0
    }

    func localPendingCount(for binding: PracticeSyncBinding) throws -> Int {
        try currentStore(for: binding).localPracticeSyncPendingCount(for: binding)
    }

    func pendingOperations(for binding: PracticeSyncBinding) async throws -> [PracticeSyncStoredOperation] {
        try currentStore(for: binding).pendingPracticeSyncOperations(for: binding, includesClientProfiles: includesClientProfiles,
                                                                     includesDatedAbsences: includesDatedAbsences,
                                                                     includesDatedBlackouts: includesDatedBlackouts,
                                                                     includesSessionNotes: includesSessionNotes,
                                                                     includesSessionAttention: includesSessionAttention,
                                                                     includesRecurringStopChoices: includesRecurringStopChoices,
                                                                     includesSoloAttendanceChoices: includesSoloAttendanceChoices,
                                                                     includesFirstSoloPrepaidAttendance: includesFirstSoloPrepaidAttendance,
                                                                     allowsNoShowOnConcurrentStandaloneMove: includesMovedVisitComparisons,
                                                                     includesSequentialNoShowClear: includesSequentialNoShowClear,
                                                                     includesScopedRecurringPlanRoots: includesScopedRecurringPlanRoots,
                                                                     includesSessionPricing: includesSessionPricing)
    }

    func applyReceivedOperations(_ operations: [PracticeSyncStoredOperation], for binding: PracticeSyncBinding) async throws {
        // A normal reopen can receive records already published by the opt-in trial.
        try currentStore(for: binding).applyReceivedPracticeSyncOperations(operations, for: binding,
            includesSoloAttendanceChoices: true, includesFirstSoloPrepaidAttendance: includesFirstSoloPrepaidAttendance,
            allowsNoShowOnConcurrentStandaloneMove: includesMovedVisitComparisons,
            includesSequentialNoShowClear: includesSequentialNoShowClear,
            includesScopedRecurringPlanRoots: includesScopedRecurringPlanRoots,
            includesSessionPricing: includesSessionPricing)
    }

    func acknowledgeOperations(_ confirmed: [PracticeSyncStoredOperation], for binding: PracticeSyncBinding) async throws {
        let projected = try currentStore(for: binding).acknowledgeVerifiedPracticeSyncOperations(confirmed, for: binding,
            includesDatedAbsences: includesDatedAbsences, includesDatedBlackouts: includesDatedBlackouts,
            includesSessionNotes: includesSessionNotes, includesSessionAttention: includesSessionAttention,
            includesRecurringStopChoices: includesRecurringStopChoices, includesSoloAttendanceChoices: includesSoloAttendanceChoices,
            replaysStagedSoloAttendance: true, includesFirstSoloPrepaidAttendance: includesFirstSoloPrepaidAttendance,
            allowsNoShowOnConcurrentStandaloneMove: includesMovedVisitComparisons,
            includesSequentialNoShowClear: includesSequentialNoShowClear,
            includesScopedRecurringPlanRoots: includesScopedRecurringPlanRoots,
            includesSessionPricing: includesSessionPricing)
        if projected > 0 { projectedAfterAcknowledgment(projected) }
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
