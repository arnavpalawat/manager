import AppKit

/// The explorer must narrow freely even with a long file path open in the viewer.
/// Driven like a user: drag the explorer | tiles divider with posted mouse events.
extension SelfTest {
    static func explorerWidthChecks(_ main: MainSplitViewController) async {
        guard let window = main.view.window else { return check("explorer width: has a window", false) }
        let wasCollapsed = main.explorerItem.isCollapsed
        main.explorerItem.isCollapsed = false
        _ = await waitUntil(2) { !main.explorerItem.isCollapsed }
        // Absolute paths in a checkout are long; README.md's is far wider than 200pt.
        main.explorer.viewer.open(FileManager.default.currentDirectoryPath + "/README.md")
        await step(0.3)

        let target: CGFloat = 200
        await dragDivider(main, to: target, in: window)
        let width = main.explorer.view.frame.width
        check("explorer narrows to 200pt with a long path open (got \(Int(width)))",
              !main.explorerItem.isCollapsed && abs(width - target) <= 4)

        await dragDivider(main, to: main.view.bounds.width / 3, in: window)
        main.explorerItem.isCollapsed = wasCollapsed
        await step(0.3)
    }

    /// Press on the divider's center, drag horizontally to `x` (split view coordinates), release.
    private static func dragDivider(_ main: MainSplitViewController, to x: CGFloat, in window: NSWindow) async {
        let split = main.splitView
        let from = NSPoint(x: main.explorer.view.frame.maxX + split.dividerThickness / 2, y: split.bounds.midY)
        let steps: [(NSEvent.EventType, NSPoint)] = [(.leftMouseDown, from)]
            + (1...8).map { i in (.leftMouseDragged, NSPoint(x: from.x + (x - from.x) * CGFloat(i) / 8, y: from.y)) }
            + [(.leftMouseUp, NSPoint(x: x, y: from.y))]
        for (type, p) in steps {
            if let e = NSEvent.mouseEvent(with: type, location: split.convert(p, to: nil), modifierFlags: [],
                                          timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                          context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1) {
                NSApp.postEvent(e, atStart: false)
            }
        }
        _ = await waitUntil(6) { abs(main.explorer.view.frame.maxX - x) <= 4 }
        await step(0.2)
    }
}
