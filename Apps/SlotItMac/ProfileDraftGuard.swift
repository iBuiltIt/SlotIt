import AppKit
import SwiftUI
import SlotItDomain

@MainActor
final class ProfileDraftGuard: NSObject, NSWindowDelegate {
    private weak var workspaceWindow: NSWindow?
    // AppKit accesses window delegates on the main thread, including these Objective-C forwarding hooks.
    nonisolated(unsafe) private weak var previousDelegate: (any NSWindowDelegate)?
    private var showingWarning = false
    var changedClients: () -> [Client] = { [] }
    var review: (UUID) -> Void = { _ in }
    var discard: () -> Void = {}

    func attach(to window: NSWindow) {
        guard window.delegate !== self else { return }
        workspaceWindow = window
        previousDelegate = window.delegate
        window.delegate = self
    }

    func detach(from window: NSWindow) {
        guard workspaceWindow === window else { return }
        if window.delegate === self { window.delegate = previousDelegate }
        workspaceWindow = nil
        previousDelegate = nil
        changedClients = { [] }
        review = { _ in }
        discard = {}
    }

    // SwiftUI's window delegate still handles lifecycle events other than the close check.
    nonisolated override func responds(to selector: Selector!) -> Bool {
        super.responds(to: selector) || previousDelegate?.responds(to: selector) == true
    }

    nonisolated override func forwardingTarget(for selector: Selector!) -> Any? {
        if previousDelegate?.responds(to: selector) == true { return previousDelegate }
        return super.forwardingTarget(for: selector)
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard previousDelegate?.windowShouldClose?(sender) != false else { return false }
        return canLeaveWorkspace()
    }

    func canLeaveWorkspace() -> Bool {
        guard !showingWarning else { return false }
        let clients = changedClients()
        guard let first = clients.first else {
            discard()
            return true
        }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "You have unsaved profile changes."
        alert.informativeText = clients.count == 1
            ? "Changes to \(first.name) will be discarded if you leave."
            : "Changes to \(clients.count) client profiles will be discarded if you leave."
        alert.addButton(withTitle: "Review Changes")
        let leave = alert.addButton(withTitle: "Leave Without Saving")
        leave.hasDestructiveAction = true
        leave.keyEquivalent = ""

        showingWarning = true
        let escapeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak window = alert.window] event in
            guard let window, event.window === window,
                  event.charactersIgnoringModifiers == "\u{1B}",
                  event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty else {
                return event
            }
            NSApp.stopModal(withCode: .abort)
            return nil
        }
        defer {
            if let escapeMonitor { NSEvent.removeMonitor(escapeMonitor) }
            showingWarning = false
        }
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            review(first.id)
            workspaceWindow?.makeKeyAndOrderFront(nil)
            return false
        case .alertSecondButtonReturn:
            discard()
            return true
        default:
            return false
        }
    }
}

struct ProfileDraftWindowObserver: NSViewRepresentable {
    let draftGuard: ProfileDraftGuard
    let changedClients: () -> [Client]
    let review: (UUID) -> Void
    let discard: () -> Void

    func makeNSView(context: Context) -> WorkspaceWindowView {
        WorkspaceWindowView(draftGuard: draftGuard)
    }

    func updateNSView(_ view: WorkspaceWindowView, context: Context) {
        draftGuard.changedClients = changedClients
        draftGuard.review = review
        draftGuard.discard = discard
        if let window = view.window { draftGuard.attach(to: window) }
    }

    final class WorkspaceWindowView: NSView {
        let draftGuard: ProfileDraftGuard
        private weak var attachedWindow: NSWindow?

        init(draftGuard: ProfileDraftGuard) {
            self.draftGuard = draftGuard
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("Use init(draftGuard:)") }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let attachedWindow, attachedWindow !== window { draftGuard.detach(from: attachedWindow) }
            attachedWindow = window
            if let window { draftGuard.attach(to: window) }
        }
    }
}
