import AppKit
import SwiftUI

enum ChangedWorkspaceDraft {
    case profile(UUID, String)
    case group(UUID, String)
    case newClient(UUID, String)

    var name: String {
        switch self {
        case .profile(_, let name), .group(_, let name): name
        case .newClient(_, let name): name.isEmpty ? "the new client card" : "the new client card for \(name)"
        }
    }

    var isNewClient: Bool {
        if case .newClient = self { return true }
        return false
    }

    var isProfile: Bool {
        if case .profile = self { return true }
        return false
    }
}

@MainActor
final class ProfileDraftGuard: NSObject, NSWindowDelegate {
    private weak var workspaceWindow: NSWindow?
    // AppKit accesses window delegates on the main thread, including these Objective-C forwarding hooks.
    nonisolated(unsafe) private weak var previousDelegate: (any NSWindowDelegate)?
    private var showingWarning = false
    private var approvedSheetQuit = false
    fileprivate let editorViews = NSHashTable<QuitDraftObserver.EditorView>.weakObjects()
    var changedDrafts: () -> [ChangedWorkspaceDraft] = { [] }
    var review: (ChangedWorkspaceDraft) -> Void = { _ in }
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
        changedDrafts = { [] }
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

    func requestQuit() {
        // AppKit handles modal sheets before asking the termination delegate.
        // Keep the editor attached until the owner has decided to leave.
        let sheets = editorViews.allObjects.compactMap(\.window).filter(\.isSheet)
        guard !sheets.isEmpty else { NSApp.terminate(nil); return }
        guard canTerminate() else { return }
        let blockingSheets = sheets.filter(\.preventsApplicationTerminationWhenModal)
        approvedSheetQuit = true
        for sheet in blockingSheets { sheet.preventsApplicationTerminationWhenModal = false }
        defer {
            approvedSheetQuit = false
            for sheet in blockingSheets { sheet.preventsApplicationTerminationWhenModal = true }
        }
        NSApp.terminate(nil)
    }

    func canTerminate() -> Bool { approvedSheetQuit || canLeaveWorkspace(quitting: true) }

    func canLeaveWorkspace(quitting: Bool = false) -> Bool {
        guard !showingWarning else { return false }
        // Closing the workspace and restoring a practice use the workspace guard.
        // Quit also covers drafts held by a sheet or a separate Settings window.
        let editors = quitting ? editorViews.allObjects.compactMap { view -> (name: String, window: NSWindow)? in
            guard let window = view.window, window.isVisible || window.isMiniaturized,
                  let name = view.changedDraftName?() else { return nil }
            return (name, window)
        } : []
        let drafts = changedDrafts()
        guard let firstName = editors.first?.name ?? drafts.first?.name else {
            if !quitting { discard() }
            return true
        }
        let alert = NSAlert()
        alert.alertStyle = .warning
        let profiles = drafts.filter(\.isProfile).count
        let newClients = drafts.filter(\.isNewClient).count
        let groups = drafts.count - profiles - newClients
        alert.messageText = editors.isEmpty && profiles == drafts.count ? "You have unsaved profile changes." : "You have unsaved changes."
        let affected = [
            profiles == 0 ? nil : (profiles == 1 ? "1 client profile" : "\(profiles) client profiles"),
            groups == 0 ? nil : (groups == 1 ? "1 group" : "\(groups) groups"),
            newClients == 0 ? nil : (newClients == 1 ? "1 new client" : "\(newClients) new clients"),
        ].compactMap { $0 } + editors.map(\.name)
        let description = drafts.count + editors.count == 1 ? firstName : affected.formatted(.list(type: .and))
        alert.informativeText = "Changes to \(description) will be discarded if you leave."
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
            if let window = editors.first?.window {
                (window.sheetParent ?? window).makeKeyAndOrderFront(nil)
            } else if let first = drafts.first {
                review(first)
                workspaceWindow?.makeKeyAndOrderFront(nil)
            }
            return false
        case .alertSecondButtonReturn:
            if !quitting { discard() }
            return true
        default:
            return false
        }
    }
}

extension EnvironmentValues {
    @Entry var quitDraftGuard: ProfileDraftGuard?
}

struct QuitDraftObserver: NSViewRepresentable {
    @Environment(\.quitDraftGuard) private var draftGuard
    let changedDraftName: () -> String?

    final class EditorView: NSView {
        var changedDraftName: (() -> String?)?
    }

    func makeNSView(context: Context) -> EditorView { EditorView() }

    func updateNSView(_ view: EditorView, context: Context) {
        view.changedDraftName = changedDraftName
        draftGuard?.editorViews.add(view)
    }
}

struct ProfileDraftWindowObserver: NSViewRepresentable {
    let draftGuard: ProfileDraftGuard
    let changedDrafts: () -> [ChangedWorkspaceDraft]
    let review: (ChangedWorkspaceDraft) -> Void
    let discard: () -> Void

    func makeNSView(context: Context) -> WorkspaceWindowView {
        WorkspaceWindowView(draftGuard: draftGuard)
    }

    func updateNSView(_ view: WorkspaceWindowView, context: Context) {
        draftGuard.changedDrafts = changedDrafts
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
