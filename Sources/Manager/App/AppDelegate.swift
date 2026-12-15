import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var window: NSWindow!
    private var mainSplit: MainSplitViewController!

    func applicationDidFinishLaunching(_ notification: Notification) {
        mainSplit = MainSplitViewController()
        NSApp.mainMenu = MainMenu.build(tiles: mainSplit.tiles)
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1400, height: 880),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Manager"
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentViewController = mainSplit
        window.setFrameAutosaveName("ManagerMainWindow")
        if !window.setFrameUsingName("ManagerMainWindow") { window.center() }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)

        if SelfTest.isRequested { SelfTest.run(main: mainSplit) } else if Bench.isRequested { Bench.run(main: mainSplit) }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationWillTerminate(_ notification: Notification) {
        mainSplit.tiles.shutdown()
    }
}
