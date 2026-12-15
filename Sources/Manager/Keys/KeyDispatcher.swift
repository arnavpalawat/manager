import AppKit
import ManagerKit

/// The single keyboard path for bound shortcuts: a local keyDown monitor that maps the
/// event to a `ShortcutAction` through the keymap and runs it via its menu item.
///
/// Rules:
/// - Unbound keys always pass through untouched.
/// - `.terminal` actions fire only while a terminal has focus.
/// - Without ⌘/⌃, `.app` actions defer to a focused text field or text view, so ⌥←
///   still jumps a word in Quick Open and the code viewer.
/// - In other windows (sheets, Settings) only app-wide and edit actions apply.
/// - While `isSuspended` (the shortcut recorder is listening), nothing is intercepted.
@MainActor
final class KeyDispatcher: NSObject, NSMenuDelegate {
    private let mainWindow: () -> NSWindow?
    var menu: MainMenu?
    var keymap: Keymap
    var isSuspended = false
    private var monitor: Any?

    init(keymap: Keymap, mainWindow: @escaping () -> NSWindow?) {
        self.keymap = keymap
        self.mainWindow = mainWindow
    }

    func install() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            return self.handle(event) ? nil : event
        }
    }

    deinit {
        if let monitor { NSEvent.removeMonitor(monitor) }
    }

    /// The action this event would trigger right now, or nil if it should pass through.
    func resolve(_ event: NSEvent) -> ShortcutAction? {
        guard !isSuspended, let chord = KeyChord(event: event),
              let action = keymap.action(for: chord) else { return nil }
        let inMainWindow = event.window != nil && event.window === mainWindow()
        let responder = event.window?.firstResponder
        switch action.scope {
        case .terminal:
            guard inMainWindow, EditRouter.focusedTerminal(in: event.window) != nil else { return nil }
        case .edit:
            break
        case .app:
            guard inMainWindow || action.category == .app else { return nil }
            let commandLike = chord.mods.contains(.cmd) || chord.mods.contains(.ctrl)
            if !commandLike, responder is NSText { return nil }
        }
        return action
    }

    func handle(_ event: NSEvent) -> Bool {
        // Text-field behaviour with a selection in a terminal: Delete removes it, typing replaces it.
        if !isSuspended, event.window != nil, event.window === mainWindow(),
           let pane = EditRouter.focusedTerminal(in: event.window),
           pane.handleKeyWithSelection(event) {
            return true
        }
        guard let action = resolve(event), let menu else { return false }
        // Edit keys are always consumed: when the command doesn't apply (⌘Z in a terminal,
        // ⌘C with nothing selected) the key must not fall through and be typed instead.
        if action.scope == .edit { menu.perform(action, validate: false); return true }
        return menu.perform(action)
    }

    // MARK: NSMenuDelegate

    /// AppKit must not match menu key equivalents on its own: the dispatcher already
    /// decided, and a second match would bypass the rules above.
    func menuHasKeyEquivalent(_ menu: NSMenu, for event: NSEvent,
                              target: AutoreleasingUnsafeMutablePointer<AnyObject?>,
                              action: UnsafeMutablePointer<Selector?>) -> Bool {
        false
    }
}
