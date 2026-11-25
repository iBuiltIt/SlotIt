import AppKit
import SwiftUI
import SlotItDomain

struct ProfileUndoContext {
    let practice: CalendarPractice
    let editingProfile: Bool
}

extension FocusedValues {
    @Entry var profileUndoContext: ProfileUndoContext?
}

struct ProfileUndoCommands: Commands {
    @FocusedValue(\.profileUndoContext) private var context
    let menu: ProfileUndoMenu

    var body: some Commands {
        CommandGroup(replacing: .undoRedo) {
            let undo = menu.presentation(redo: false, context: context)
            let redo = menu.presentation(redo: true, context: context)
            Button(undo.title) { menu.perform(redo: false, context: context) }
                .keyboardShortcut("z")
                .disabled(!undo.enabled)
            Button(redo.title) { menu.perform(redo: true, context: context) }
                .keyboardShortcut("z", modifiers: [.command, .shift])
                .disabled(!redo.enabled)
        }
    }
}

@Observable
@MainActor
final class ProfileUndoMenu: NSObject, NSApplicationDelegate {
    let profileDraftGuard = ProfileDraftGuard()
    private var responderChange = 0

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        profileDraftGuard.canLeaveWorkspace() ? .terminateNow : .terminateCancel
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let center = NotificationCenter.default
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification,
                     NSText.didBeginEditingNotification, NSText.didChangeNotification, NSText.didEndEditingNotification,
                     NSControl.textDidBeginEditingNotification, NSControl.textDidChangeNotification,
                     NSControl.textDidEndEditingNotification,
                     .NSUndoManagerDidUndoChange, .NSUndoManagerDidRedoChange] {
            center.addObserver(self, selector: #selector(responderDidChange(_:)), name: name, object: nil)
        }
    }

    @objc private func responderDidChange(_ notification: Notification) {
        // Read the new first responder and text undo group after AppKit finishes the edit.
        DispatchQueue.main.async { self.responderChange += 1 }
    }

    func presentation(redo: Bool, context: ProfileUndoContext?) -> (title: String, enabled: Bool) {
        _ = responderChange
        if let manager = textUndoManager {
            return redo ? (manager.redoMenuItemTitle, manager.canRedo) : (manager.undoMenuItemTitle, manager.canUndo)
        }
        let enabled = savedHistoryAvailable(redo: redo, context: context)
        if redo {
            return (enabled ? "Redo Edit Profile" : "Redo", enabled)
        }
        return (enabled ? "Undo Edit Profile" : "Undo", enabled)
    }

    private var textUndoManager: UndoManager? {
        guard let window = NSApp.keyWindow else { return nil }
        let responder = window.attachedSheet?.firstResponder ?? window.firstResponder
        guard let editor = responder as? NSTextView, editor.isEditable, editor.allowsUndo,
              let manager = editor.undoManager else { return nil }
        return manager.canUndo || manager.canRedo ? manager : nil
    }

    private func savedHistoryAvailable(redo: Bool, context: ProfileUndoContext?) -> Bool {
        guard let context, !context.editingProfile, let window = NSApp.keyWindow,
              window.sheetParent == nil, window.attachedSheet == nil, NSApp.modalWindow == nil else { return false }
        return redo ? context.practice.canRedoProfileEdit : context.practice.canUndoProfileEdit
    }

    func perform(redo: Bool, context: ProfileUndoContext?) {
        if let manager = textUndoManager {
            if redo && manager.canRedo { manager.redo() }
            if !redo && manager.canUndo { manager.undo() }
            return
        }
        guard savedHistoryAvailable(redo: redo, context: context),
              let practice = context?.practice, let window = NSApp.keyWindow else { return }
        do {
            if redo {
                try practice.redoProfileEdit()
            } else {
                try practice.undoProfileEdit()
            }
        } catch {
            let alert = NSAlert()
            alert.messageText = redo ? "Couldn’t redo profile edit" : "Couldn’t undo profile edit"
            if (error as? ScheduleError) == .clientProfileChanged {
                alert.informativeText = "This profile changed after your edit. The latest version is still saved."
            } else {
                alert.informativeText = "Your profile stayed as it was. Try again."
            }
            alert.addButton(withTitle: "OK")
            alert.beginSheetModal(for: window)
        }
    }
}
