import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private var window: NSWindow!
    private var mainSplit: MainSplitViewController!
    private var toolbar: MainToolbar!
    private var editRouter: EditRouter!
    private(set) var keys: KeyDispatcher!
    private(set) var mainMenu: MainMenu!
    private var keymapObserver: NSObjectProtocol?
    /// Created on first use, kept for the app's lifetime.
    private(set) var shortcuts: ShortcutsWindowController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Before any terminal spawns: they need the shell integration it writes.
        ModelCoordinator.shared.prepare()
        mainSplit = MainSplitViewController()
        editRouter = EditRouter()
        EditRouter.mainWindow = { [weak self] in self?.window }
        keys = KeyDispatcher(keymap: KeymapStore.shared.keymap) { [weak self] in self?.window }
        mainMenu = MainMenu(main: mainSplit, router: editRouter, delegate: keys)
        keys.menu = mainMenu
        mainMenu.apply(KeymapStore.shared.keymap)
        NSApp.mainMenu = mainMenu.menu
        // Must install after ModelCoordinator.prepare(): local monitors run in install order, and
        // its typing tracker has to see keys this dispatcher consumes (self-test guards this).
        keys.install()
        keymapObserver = NotificationCenter.default.addObserver(
            forName: KeymapStore.didChange, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let map = KeymapStore.shared.keymap
                self.keys.keymap = map
                self.mainMenu.apply(map)
            }
        }

        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1400, height: 880),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Manager"
        window.delegate = self
        window.appearance = NSAppearance(named: .darkAqua)
        toolbar = MainToolbar()
        window.toolbar = toolbar.toolbar
        ModelCoordinator.shared.onEditProfiles = { [weak self] in self?.editProfiles() }
        window.toolbarStyle = .unified
        window.contentViewController = mainSplit
        window.setFrameAutosaveName("ManagerMainWindow")
        if !window.setFrameUsingName("ManagerMainWindow") { window.center() }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)

        if SelfTest.isRequested { SelfTest.run(main: mainSplit, keys: keys) } else if Bench.isRequested { Bench.run(main: mainSplit) }
    }

    /// "Edit Profiles…" from any model dropdown: one sheet on the main window.
    @MainActor func editProfiles() {
        guard mainSplit.presentedViewControllers?.isEmpty ?? true else { return }
        let coord = ModelCoordinator.shared
        var current: UUID?
        if case .profile(let id) = coord.global { current = id }
        let editor = ProfileEditorController(profiles: coord.profiles, selecting: current)
        editor.onSave = { coord.setProfiles($0) }
        mainSplit.presentAsSheet(editor)
    }

    @MainActor @objc func showShortcuts(_ sender: Any?) {
        if shortcuts == nil { shortcuts = ShortcutsWindowController(keys: keys) }
        shortcuts?.showWindow(sender)
        shortcuts?.window?.makeKeyAndOrderFront(sender)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    // Unsaved editor changes: ask on both paths. Closing the window must ask itself, because
    // by the time the resulting terminate asks, the window is already gone.
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        mainSplit.explorer.viewer.confirmLeavingUnsavedChanges()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        mainSplit.explorer.viewer.confirmLeavingUnsavedChanges() ? .terminateNow : .terminateCancel
    }

    func applicationWillTerminate(_ notification: Notification) {
        mainSplit.tiles.shutdown()
        ModelCoordinator.shared.teardown()
    }
}
