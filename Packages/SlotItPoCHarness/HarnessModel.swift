import CloudKit
import Foundation
import SlotItPoCDomain
import SlotItPoCStore
import SlotItPoCSync

public enum HarnessModuleMarker {
    public static let name = "SlotItPoCHarness"
}

public enum HarnessCopy {
    public static let patternLine = "pattern not modified"
    public static let containerLine = "Development container \(PoCConstants.containerIdentifier)."
}

public struct HarnessRow: Identifiable, Equatable, Sendable {
    public var id: UUID
    public var title: String
}

enum PoCTrace {
    static func write(_ line: String) {
        guard let url = try? PoCPaths.supportDirectory().appendingPathComponent("boot-log.txt") else { return }
        let text = line + "\n"
        guard let data = text.data(using: .utf8) else { return }
        if FileManager.default.fileExists(atPath: url.path), let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        } else {
            try? data.write(to: url)
        }
    }
}

public enum PoCPaths {
    public static func supportDirectory() throws -> URL {
        let base = try FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        let directory = base.appendingPathComponent("SlotItPoC", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

}

/// Only a device identity that remained the same throughout a successful CloudKit lookup
/// can unlock this account locally on an offline launch. Neither a cached record name nor
/// an unavailable Documents identity establishes who is using the device.
package struct OfflineAccountBinding: Codable {
    let account: String
    let archivedToken: Data

    package static func identityUnchanged(from before: NSObject?, to after: NSObject?) -> Bool {
        guard let before else { return after == nil }
        return after.map { before.isEqual($0) } ?? false
    }

    package init?(account: String, before: NSObject?, after: NSObject?) {
        guard let before, let after, before.isEqual(after), before is NSSecureCoding,
              let data = try? NSKeyedArchiver.archivedData(withRootObject: before, requiringSecureCoding: true)
        else { return nil }
        self.account = account
        archivedToken = data
    }

    package func matches(_ token: NSObject?) -> Bool {
        guard let token, token is NSSecureCoding,
              let decoded = try? NSKeyedUnarchiver.unarchivedObject(ofClasses: [type(of: token)], from: archivedToken)
        else { return false }
        return token.isEqual(decoded)
    }
}

struct RestoreConfirmation {
    let session: SyncSession
    let target: RestoreTarget

    func isCurrent(in session: SyncSession) -> Bool {
        self.session === session && session.store.canAccessPractice
    }
}

@MainActor
@Observable
public final class HarnessModel {
    public private(set) var session: SyncSession
    public private(set) var rows: [HarnessRow] = []
    public private(set) var conflictLines: [String] = []
    public private(set) var quarantineLines: [String] = []
    public private(set) var balance: Int = 0
    public private(set) var lastError: String?
    public var selected: UUID?
    public private(set) var phaseText: String = SyncPhase.pending.text
    public private(set) var lastEvent: String = SyncPhase.pending.text
    public private(set) var restoreReadOnly = false
    public var restorePreview: SnapshotEnvelope?
    private(set) var previewConfirmation: RestoreConfirmation?
    private var adapter: CloudKitAdapter?
    private let wantsSync: Bool
    private var started = false
    private var accountLookup = UUID()
    private let bindingKey = "offline-cloud-account"

    private var deviceIdentity: NSObject? { FileManager.default.ubiquityIdentityToken as? NSObject }

    public init(store: LocalStore, startSync: Bool = false) {
        session = SyncSession(store: store)
        wantsSync = startSync
        if startSync { session.lockAccount() }
        reload()
    }

    public convenience init() {
        self.init(store: try! LocalStore(), startSync: true)
    }

    public func startIfNeeded() {
        guard wantsSync, !started else { return }
        started = true
        refreshAccount()
    }

    public func accountChanged() {
        guard wantsSync else { return }
        UserDefaults.standard.removeObject(forKey: bindingKey)
        refreshAccount()
    }

    public func retryAccountIfNeeded() {
        guard wantsSync, started else { return }
        if let adapter { Task { await adapter.enqueueUnsent() } }
        else { refreshAccount() }
    }

    private func refreshAccount() {
        adapter?.retire()
        session.lockAccount()
        adapter = nil
        reload()
        let lookup = UUID()
        accountLookup = lookup
        guard CloudKitEntitlement.containerIsEntitled() else {
            phaseText = SyncPhase.unavailable.text
            return
        }
        let before = deviceIdentity
        Task {
            do {
                let result = try await CloudKitAdapter.verifiedAccountName()
                guard lookup == accountLookup else { return }
                guard let account = result else {
                    UserDefaults.standard.removeObject(forKey: bindingKey)
                    session.noteNoAccount()
                    reload()
                    return
                }
                let after = deviceIdentity
                UserDefaults.standard.removeObject(forKey: bindingKey)
                guard OfflineAccountBinding.identityUnchanged(from: before, to: after) else {
                    session.noteAccountUnavailable("the account changed during verification")
                    reload()
                    return
                }
                let binding = OfflineAccountBinding(account: account, before: before, after: after)
                try openPractice(verifiedAccount: account, directory: PoCPaths.supportDirectory())
                if let binding, let data = try? JSONEncoder().encode(binding) {
                    UserDefaults.standard.set(data, forKey: bindingKey)
                }
                startAdapter()
            } catch {
                guard lookup == accountLookup else { return }
                if CloudKitAdapter.mayOpenOffline(after: error),
                   let data = UserDefaults.standard.data(forKey: bindingKey),
                   let binding = try? JSONDecoder().decode(OfflineAccountBinding.self, from: data),
                   binding.matches(deviceIdentity), let directory = try? PoCPaths.supportDirectory() {
                    do {
                        try openPractice(verifiedAccount: binding.account, directory: directory, allowCloudSends: false)
                        session.noteOffline()
                        reload()
                        return
                    } catch { /* An inaccessible account file stays closed. */ }
                }
                session.noteAccountUnavailable("the account could not be verified")
                reload()
            }
        }
    }

    package func openPractice(verifiedAccount: String, directory: URL, allowCloudSends: Bool = true) throws {
        session.lockAccount()
        reload()
        let store = try LocalStore(verifiedAccount: verifiedAccount, directory: directory)
        session = SyncSession(store: store, allowCloudSends: allowCloudSends)
        reload()
    }

    private func startAdapter() {
        let adapter = CloudKitAdapter(session: session)
        adapter.onChange = { [weak self] in
            Task { @MainActor in self?.reload() }
        }
        adapter.onAccountChange = { [weak self, weak adapter] in
            Task { @MainActor in
                guard let self, self.adapter === adapter else { return }
                self.accountChanged()
            }
        }
        self.adapter = adapter
        Task {
            await adapter.start()
            guard self.adapter === adapter, session.store.canAccessPractice else { return }
            if CommandLine.arguments.contains("--create-stefan") {
                createStefan()
                PoCTrace.write("create-stefan requested")
            }
            if CommandLine.arguments.contains("--start-restore") {
                startRestoreOfCurrentPractice()
                PoCTrace.write("start-restore requested")
            }
        }
    }

    public func createStefan() {
        commit(AppointmentOp.manualCreate(
            date: CivilDate(year: 2026, month: 11, day: 18),
            minutes: 15 * 60,
            zone: "Europe/Amsterdam",
            duration: 90
        ))
    }

    public func moveSelected(to minutes: Int) {
        guard let appointmentId = chosenAppointment() else { return }
        guard let ops = try? session.store.appointmentOps() else { return }
        let predecessors = ops.filter { $0.appointmentId == appointmentId }.map(\.opId)
        commit(AppointmentOp(
            opId: UUID(),
            appointmentId: appointmentId,
            kind: .move,
            idempotencyKey: "move:\(UUID().uuidString)",
            predecessorOpIds: predecessors,
            civilDate: CivilDate(year: 2026, month: 11, day: 18),
            minutesFromMidnight: minutes,
            timeZoneIdentifier: "Europe/Amsterdam",
            durationMinutes: 90,
            clientLabel: PoCConstants.fixtureClientLabel
        ))
    }

    public func cancelSelected() {
        guard let appointmentId = chosenAppointment() else { return }
        guard let ops = try? session.store.appointmentOps() else { return }
        let predecessors = ops.filter { $0.appointmentId == appointmentId }.map(\.opId)
        commit(AppointmentOp(
            opId: UUID(),
            appointmentId: appointmentId,
            kind: .cancel,
            idempotencyKey: "cancel:\(UUID().uuidString)",
            predecessorOpIds: predecessors
        ))
    }

    public func markAttendance(_ reason: LedgerReason) {
        guard let appointmentId = chosenAppointment() else { return }
        do {
            try session.store.commit(LedgerOp.attendance(appointmentId: appointmentId, reason: reason))
            reload()
            send()
        } catch {
            lastError = String(describing: error)
        }
    }

    public func resolveScheduleToLatestMove() {
        guard let appointmentId = chosenAppointment() else { return }
        guard let projection = try? session.store.projection(),
              let row = projection.schedule.appointments.first(where: { $0.appointmentId == appointmentId }),
              let ops = try? session.store.appointmentOps()
        else { return }
        let maximals = ops.filter { row.maximalOpIds.contains($0.opId) }
        guard let chosen = maximals
            .filter({ $0.kind == .move || $0.kind == .create })
            .max(by: { ($0.minutesFromMidnight ?? -1) < ($1.minutesFromMidnight ?? -1) })
        else {
            lastError = "No move to choose."
            return
        }
        commit(AppointmentOp(
            opId: UUID(),
            appointmentId: appointmentId,
            kind: .resolve,
            idempotencyKey: "resolve:\(UUID().uuidString)",
            predecessorOpIds: row.maximalOpIds,
            resolvesOpIds: [chosen.opId]
        ))
    }

    public func resolveLedgerToAttended() {
        guard let appointmentId = chosenAppointment(),
              let projection = try? session.store.projection(),
              let conflict = projection.ledger.conflicts.first(where: { $0.appointmentId == appointmentId }),
              let ops = try? session.store.ledgerOps()
        else { return }
        guard let attended = ops.first(where: { conflict.opIds.contains($0.opId) && $0.reason == .attended }) else {
            lastError = "No attended record to choose."
            return
        }
        do {
            try session.store.commit(LedgerOp(
                opId: UUID(),
                idempotencyKey: "resolve-ledger:\(UUID().uuidString)",
                appointmentId: appointmentId,
                reason: .resolve,
                units: 0,
                resolvesOpIds: conflict.opIds,
                chosenOpId: attended.opId
            ))
            reload()
            send()
        } catch {
            lastError = String(describing: error)
        }
    }

    public func signOut() {
        if wantsSync { UserDefaults.standard.removeObject(forKey: bindingKey) }
        accountLookup = UUID()
        defer {
            adapter?.retire()
            adapter = nil
            reload()
        }
        do {
            try session.signOut()
        } catch {
            lastError = String(describing: error)
        }
    }

    public func discardUnsent() {
        do {
            try session.discardUnsent()
            reload()
        } catch {
            lastError = String(describing: error)
        }
    }

    public func exportSnapshot() {
        do {
            let snapshot = try session.store.exportSnapshot()
            let data = try JSONEncoder().encode(snapshot)
            guard let path = session.store.filePath else { throw AccountStoreError.verificationRequired }
            let url = URL(fileURLWithPath: path).deletingLastPathComponent().appendingPathComponent("export-\(UUID().uuidString).json")
            try data.write(to: url, options: .atomic)
            lastEvent = "Exported \(url.path)"
            phaseText = session.phase.text
        } catch {
            lastError = String(describing: error)
        }
    }

    public func startRestoreOfCurrentPractice() {
        do {
            guard let adapter else {
                lastError = "Connect the verified development iCloud account before restoring."
                return
            }
            let snapshot = try session.store.exportSnapshot()
            Task {
                guard let review = await reviewRestore() else { return }
                await adapter.beginRestore(snapshot: snapshot, reviewed: review.target)
            }
            reload()
        } catch {
            lastError = String(describing: error)
        }
    }

    func reviewRestore() async -> RestoreConfirmation? {
        guard let adapter else { return nil }
        let origin = session
        do {
            let target = try await adapter.reviewRestoreTarget()
            guard self.adapter === adapter, origin === session, origin.store.canAccessPractice else { return nil }
            return RestoreConfirmation(session: origin, target: target)
        } catch {
            if origin === session { lastError = error.localizedDescription }
            return nil
        }
    }

    func previewRestore(_ url: URL, from origin: SyncSession) async {
        restorePreview = nil
        previewConfirmation = nil
        do {
            guard origin === session, session.store.canAccessPractice, adapter != nil
            else { throw AccountStoreError.verificationRequired }
            let secured = url.startAccessingSecurityScopedResource()
            defer { if secured { url.stopAccessingSecurityScopedResource() } }
            let snapshot = try JSONDecoder().decode(SnapshotEnvelope.self, from: Data(contentsOf: url))
            try snapshot.verified()
            guard let review = await reviewRestore(), origin === session else { return }
            previewConfirmation = review
            restorePreview = snapshot
        } catch { lastError = error.localizedDescription }
    }

    public func restoreFromPreview(resume: Bool = false, recovering: Bool = false) {
        defer { restorePreview = nil; previewConfirmation = nil }
        guard let source = restorePreview, let adapter, let review = previewConfirmation, review.isCurrent(in: session) else { return }
        Task {
            if resume { await adapter.resumeRestore(snapshot: source, reviewed: review.target) }
            else { await adapter.beginRestore(snapshot: source, reviewed: review.target, recovering: recovering) }
        }
    }

    public func resumeRestore() {
        guard let adapter else { return }
        Task { await adapter.resumeRestore() }
    }

    func reviewAbort() async -> RestoreConfirmation? {
        guard let review = await reviewRestore() else { return nil }
        guard review.target.allowsAbort else {
            lastError = "This restore can no longer be aborted."
            retryAccountIfNeeded()
            return nil
        }
        return review
    }

    func abortRestore(_ review: RestoreConfirmation) {
        guard review.isCurrent(in: session), let adapter else { return }
        Task { await adapter.abortRestore(reviewed: review.target) }
    }

    public func confirmCloudUpload() {
        session.confirmCloudUpload()
        reload()
        send()
    }

    public func reload() {
        guard session.store.canAccessPractice else {
            rows = []
            selected = nil
            restorePreview = nil
            previewConfirmation = nil
            restoreReadOnly = true
            balance = 0
            conflictLines = []
            quarantineLines = []
            lastError = nil
            phaseText = session.phase.text
            lastEvent = session.lastEvent
            return
        }
        do {
            restoreReadOnly = try session.store.rotationState().paused
            let projection = try session.store.projection()
            rows = projection.schedule.appointments.map { row in
                HarnessRow(id: row.appointmentId, title: title(for: row))
            }
            balance = projection.ledger.balanceContribution
            conflictLines = conflictText(projection)
            let reasons = try session.store.quarantinedIds().sorted { $0.uuidString < $1.uuidString }.map { id in
                let reason = (try? session.store.quarantineReason(opId: id)) ?? "quarantine"
                return "\(id.uuidString) \(reason)"
            }
            quarantineLines = reasons
            phaseText = session.phase.text
            lastEvent = session.lastEvent
            if selected == nil { selected = rows.first?.id }
        } catch {
            lastError = String(describing: error)
        }
    }

    private func chosenAppointment() -> UUID? {
        selected ?? rows.first?.id
    }

    private func commit(_ op: AppointmentOp) {
        do {
            try session.store.commit(op)
            selected = op.appointmentId
            reload()
            send()
        } catch {
            lastError = String(describing: error)
        }
    }

    private func send() {
        let adapter = adapter
        Task { await adapter?.enqueueUnsent() }
    }

    private func title(for row: AppointmentProjection) -> String {
        let when: String
        switch row.phase {
        case .confirmed(let slot):
            when = "\(clock(slot.minutesFromMidnight)) confirmed"
        case .cancelled:
            when = "cancelled"
        case .conflictHold(let holds):
            when = "conflict " + holds.map { clock($0.minutesFromMidnight) }.joined(separator: " and ")
        }
        let overlap = row.overlap ? " overlap" : ""
        return "\(row.clientLabel ?? PoCConstants.fixtureClientLabel) \(when)\(overlap)"
    }

    private func conflictText(_ projection: PracticeProjection) -> [String] {
        var lines: [String] = []
        for row in projection.schedule.appointments where row.isConflict {
            lines.append("Appointment \(row.appointmentId.uuidString) needs a choice")
        }
        for conflict in projection.ledger.conflicts {
            lines.append("Ledger \(conflict.appointmentId.uuidString) needs a choice")
        }
        return lines
    }

    private func clock(_ minutes: Int) -> String {
        String(format: "%02d:%02d", minutes / 60, minutes % 60)
    }
}
