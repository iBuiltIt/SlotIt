import Foundation
import SlotItPoCDomain
import SlotItPoCStore
import SlotItPoCSync

public enum HarnessModuleMarker {
    public static let name = "SlotItPoCHarness"
}

public enum HarnessCopy {
    public static let patternLine = "pattern not modified"
    public static let containerLine = "Development container \(PoCConstants.containerIdentifier). Zone \(PoCConstants.zoneName)."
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

    public static func storeURL() throws -> URL {
        try supportDirectory().appendingPathComponent("practice.sqlite")
    }
}

@MainActor
@Observable
public final class HarnessModel {
    public let session: SyncSession
    public private(set) var rows: [HarnessRow] = []
    public private(set) var conflictLines: [String] = []
    public private(set) var quarantineLines: [String] = []
    public private(set) var balance: Int = 0
    public private(set) var lastError: String?
    public var selected: UUID?
    public private(set) var phaseText: String = SyncPhase.pending.text
    public private(set) var lastEvent: String = SyncPhase.pending.text
    private var adapter: CloudKitAdapter?
    private let wantsSync: Bool
    private var started = false

    public init(store: LocalStore, startSync: Bool = false) {
        session = SyncSession(store: store)
        wantsSync = startSync
        reload()
    }

    public convenience init() {
        if let url = try? PoCPaths.storeURL(), let store = try? LocalStore(path: url.path) {
            self.init(store: store, startSync: true)
        } else {
            self.init(store: try! LocalStore(), startSync: false)
        }
    }

    public func startIfNeeded() {
        guard wantsSync, !started else { return }
        started = true
        let entitled = CloudKitEntitlement.containerIsEntitled()
        PoCTrace.write("startIfNeeded entitled=\(entitled)")
        guard entitled else {
            phaseText = SyncPhase.unavailable.text
            lastEvent = "This build has no iCloud entitlement. Edits stay on this device."
            return
        }
        let adapter = CloudKitAdapter(session: session)
        adapter.onChange = { [weak self] in
            Task { @MainActor in self?.reload() }
        }
        self.adapter = adapter
        Task {
            await adapter.start()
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
        do {
            try session.signOut()
            reload()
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
            let url = try PoCPaths.supportDirectory().appendingPathComponent("export-snapshot.json")
            try data.write(to: url)
            lastEvent = "Exported \(url.path)"
            phaseText = session.phase.text
        } catch {
            lastError = String(describing: error)
        }
    }

    public func startRestoreOfCurrentPractice() {
        do {
            var snapshot = try session.store.exportSnapshot()
            snapshot.generation = (try session.store.acceptedGeneration() ?? 0) + 1
            let ids = snapshot.appointmentOps.map(\.opId) + snapshot.ledgerOps.map(\.opId)
            snapshot.contentHash = contentHash(opIds: ids)
            if let adapter {
                Task { await adapter.beginRestore(snapshot: snapshot) }
            } else {
                try session.startRestore(snapshot: snapshot)
            }
            reload()
        } catch {
            lastError = String(describing: error)
        }
    }

    public func confirmKeychainReset() {
        session.confirmKeychainReset()
        reload()
        send()
    }

    public func reload() {
        do {
            let projection = try session.store.projection()
            if try session.store.isHidden() {
                rows = []
            } else {
                rows = projection.schedule.appointments.map { row in
                    HarnessRow(id: row.appointmentId, title: title(for: row))
                }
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
