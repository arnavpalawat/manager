import AppKit

/// VS Code Dark+–inspired palette, shared by all panes.
enum Theme {
    static func hex(_ rgb: UInt32, alpha: CGFloat = 1) -> NSColor {
        NSColor(srgbRed: CGFloat((rgb >> 16) & 0xff) / 255,
                green: CGFloat((rgb >> 8) & 0xff) / 255,
                blue: CGFloat(rgb & 0xff) / 255,
                alpha: alpha)
    }

    static let terminalBackground = hex(0x1e1e1e)
    static let terminalForeground = hex(0xcccccc)
    static let sidebarBackground = hex(0x252526)
    static let sidebarText = hex(0xcccccc)
    static let folderTint = hex(0xdcb67a)
    static let divider = hex(0x3c3c3c)
    static let focusAccent = hex(0x007acc, alpha: 0.9)
}
