import AppKit
import ManagerKit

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
    /// Created on first use, kept for the app's lifetime.
    private(set) var accounts: AccountsWindowController?

    /// Test/bench runs use a throwaway store so they never read or write the user's settings.
    static let isTestRun = CommandLine.arguments.contains { $0 == "--selftest" || $0.hasPrefix("--bench") }
    static let store: JSONStore = isTestRun
        ? JSONStore(directory: FileManager.default.temporaryDirectory.appendingPathComponent("manager-test-\(getpid())"))
        : .appSupport
    let config = ConfigController(store: AppDelegate.store)

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Before any terminal spawns: they need the gateway's address and the shell integration.
        GatewayController.shared.prepare(store: AppDelegate.store)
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
        installConfig()
        installWorkspaces()
        installNotifications()
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1400, height: 880),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Manager"
        // The folder picker takes the title's place; the title still names the window in menus.
        window.titleVisibility = .hidden
        window.delegate = self
        window.appearance = NSAppearance(named: .darkAqua)
        toolbar = MainToolbar()
        window.toolbar = toolbar.toolbar
        installRootPicker()
        ModelCoordinator.shared.onEditProfiles = { [weak self] in self?.editProfiles() }
        installAccounts()
        window.toolbarStyle = .unified
        window.contentViewController = mainSplit
        window.setFrameAutosaveName("ManagerMainWindow")
        if !window.setFrameUsingName("ManagerMainWindow") { window.center() }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)

        if Self.isTestRun {
            workspaces.adoptCurrent(root: mainSplit.tiles.sessionRoot)
        } else {
            workspaces.showLauncher(over: window)
        }
        if SelfTest.isRequested { SelfTest.run(main: mainSplit, keys: keys) } else if Bench.isRequested { Bench.run(main: mainSplit) }
    }

    /// Top-left folder picker: re-roots this window without touching running terminals.
    @MainActor private func installRootPicker() {
        let picker = toolbar.rootPicker
        picker.show(root: mainSplit.tiles.sessionRoot)
        picker.onChoose = { [weak self] path in self?.mainSplit.setSessionRoot(path) }
        picker.onChooseFolder = { [weak self] in self?.mainSplit.chooseSessionRoot(nil) }
        picker.recentRoots = { [weak self] in self?.workspaces.list.items.map(\.root) ?? [] }
        mainSplit.onSessionRootChange = { [weak picker] path in picker?.show(root: path) }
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

    // MARK: Accounts and routes

    /// Route menus and the app menu open the Accounts window and the route editor through here.
    @MainActor private func installAccounts() {
        GatewayController.shared.onShowAccounts = { [weak self] in self?.showAccounts(nil) }
        GatewayController.shared.onEditRoutes = { [weak self] in self?.editRoutes() }
        let item = NSMenuItem(title: "Accounts…", action: #selector(showAccounts(_:)), keyEquivalent: "")
        item.target = self
        NSApp.mainMenu?.item(at: 0)?.submenu?.insertItem(item, at: 1)
    }

    @MainActor @objc func showAccounts(_ sender: Any?) {
        if accounts == nil {
            let controller = AccountsWindowController()
            controller.onSignIn = { account, window in SignInSheetController.present(for: account, over: window) }
            accounts = controller
        }
        accounts?.showWindow(sender)
        accounts?.window?.makeKeyAndOrderFront(sender)
    }

    /// "Edit Routes…" from any route menu or the Accounts window: one sheet on the main window.
    @MainActor func editRoutes() {
        guard mainSplit.presentedViewControllers?.isEmpty ?? true else { return }
        let gateway = GatewayController.shared
        var current: UUID?
        if case .route(let id) = gateway.routing.defaultSelection { current = id }
        let editor = RouteEditorController(routing: gateway.routing, accounts: gateway.accounts, selecting: current)
        editor.onSave = { gateway.setRoutes($0) }
        window.makeKeyAndOrderFront(nil)
        mainSplit.presentAsSheet(editor)
    }

    @MainActor @objc func showShortcuts(_ sender: Any?) {
        if shortcuts == nil { shortcuts = ShortcutsWindowController(keys: keys) }
        shortcuts?.showWindow(sender)
        shortcuts?.window?.makeKeyAndOrderFront(sender)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    // MARK: Workspaces

    private(set) var workspaces: WorkspaceController!

    private func installWorkspaces() {
        workspaces = WorkspaceController(store: AppDelegate.store, main: mainSplit)
        mainSplit.onFolderChosen = { [weak self] path in self?.workspaces.open(path) }
        // The launcher picks the folder first: don't spawn a throwaway shell in ~.
        if !Self.isTestRun { mainSplit.tiles.deferFirstTerminal = true }
        if let fileMenu = NSApp.mainMenu?.items.first(where: { $0.submenu?.title == "File" })?.submenu {
            let recent = NSMenuItem(title: "Open Recent", action: nil, keyEquivalent: "")
            let sub = NSMenu(title: "Open Recent")
            sub.delegate = workspaces
            recent.submenu = sub
            fileMenu.addItem(recent)
            fileMenu.addItem(.separator())
            let fromTemplate = NSMenuItem(title: WorkspaceController.templatesMenuTitle, action: nil, keyEquivalent: "")
            let tsub = NSMenu(title: WorkspaceController.templatesMenuTitle)
            tsub.delegate = workspaces
            fromTemplate.submenu = tsub
            fileMenu.addItem(fromTemplate)
            let save = NSMenuItem(title: "Save Layout as Template…", action: #selector(WorkspaceController.saveLayoutAsTemplate(_:)), keyEquivalent: "s")
            save.keyEquivalentModifierMask = [.command, .option]
            save.target = workspaces
            fileMenu.addItem(save)
        }
    }

    // MARK: Notifications

    private(set) var notifier: Notifier!

    private func installNotifications() {
        let system = Self.isTestRun ? nil : SystemNoticeSink.makeIfBundled()
        notifier = Notifier(sink: system ?? RecordingNoticeSink())
        system?.onOpen = { [weak self] id in self?.mainSplit.tiles.focus(id) }
        notifier.isLooking = { [weak self] id in
            guard let self else { return false }
            return NSApp.isActive && self.window?.isKeyWindow == true && self.mainSplit.tiles.focused == id
        }
        mainSplit.tiles.notifier = notifier

        haiku = HaikuSummarizer(store: AppDelegate.store)
        haiku.terminals = { [weak self] in
            self?.mainSplit.tiles.panes.values.compactMap { $0 as? TermPane } ?? []
        }
        mainSplit.tiles.haiku = haiku
        haiku.enabled = config.config.haikuSummaries // config loaded before this existed
        if let paneMenu = NSApp.mainMenu?.items.first(where: { $0.submenu?.title == "Pane" })?.submenu {
            paneMenu.addItem(.separator())
            let mute = NSMenuItem(title: "Mute AI Summary for This Terminal", action: #selector(TilesViewController.toggleAIMute(_:)), keyEquivalent: "")
            mute.target = mainSplit.tiles
            paneMenu.addItem(mute)
        }
    }

    private(set) var haiku: HaikuSummarizer!

    // MARK: Config

    private func installConfig() {
        config.onApply = { [weak self] c, error in
            guard let self else { return }
            self.mainSplit.tiles.globalEnv = c.env
            TermPane.scrollbackLines = c.scrollbackLines
            self.haiku?.enabled = c.haikuSummaries
            self.window?.subtitle = error ?? ""
        }
        config.load()
        // No shortcut: ⌘, is the (rebindable) Keyboard Shortcuts action.
        let settings = NSMenuItem(title: "Edit Config…", action: #selector(ConfigController.editConfig(_:)), keyEquivalent: "")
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
        workspaces.saveCurrent() // before shells die, while cwds are still readable
        mainSplit.tiles.shutdown()
        ModelCoordinator.shared.teardown()
        GatewayController.shared.teardown()
    }
}
