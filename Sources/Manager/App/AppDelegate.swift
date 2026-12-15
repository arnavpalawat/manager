import AppKit
import ManagerKit

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private var window: NSWindow!
    private var mainSplit: MainSplitViewController!
    private var toolbar: MainToolbar!

    /// Test/bench runs use a throwaway store so they never read or write the user's settings.
    static let isTestRun = CommandLine.arguments.contains { $0 == "--selftest" || $0.hasPrefix("--bench") }
    static let store: JSONStore = isTestRun
        ? JSONStore(directory: FileManager.default.temporaryDirectory.appendingPathComponent("manager-test-\(getpid())"))
        : .appSupport
    let config = ConfigController(store: AppDelegate.store)

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Before any terminal spawns: they need the shell integration it writes.
        ModelCoordinator.shared.prepare()
        mainSplit = MainSplitViewController()
        NSApp.mainMenu = MainMenu.build(main: mainSplit)
        installConfig()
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

        if SelfTest.isRequested { SelfTest.run(main: mainSplit) } else if Bench.isRequested { Bench.run(main: mainSplit) }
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

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    // MARK: Config

    private func installConfig() {
        config.onApply = { [weak self] c, error in
            guard let self else { return }
            self.mainSplit.tiles.globalEnv = c.env
            TermPane.scrollbackLines = c.scrollbackLines
            self.window?.subtitle = error ?? ""
        }
        config.load()
        let settings = NSMenuItem(title: "Edit Config…", action: #selector(ConfigController.editConfig(_:)), keyEquivalent: ",")
        settings.target = config
        NSApp.mainMenu?.item(at: 0)?.submenu?.insertItem(settings, at: 0)
        NSApp.mainMenu?.item(at: 0)?.submenu?.insertItem(.separator(), at: 1)
    }

    /// Pick up edits to config.json made while the app was in the background.
    func applicationDidBecomeActive(_ notification: Notification) {
        config.reloadIfChanged()
    }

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
