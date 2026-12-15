import AppKit

/// VS Code Dark+–inspired palette, shared by all panes.
enum Theme {
    static let terminalBackground = NSColor(srgbRed: 0x1e / 255, green: 0x1e / 255, blue: 0x1e / 255, alpha: 1)
    static let terminalForeground = NSColor(srgbRed: 0xcc / 255, green: 0xcc / 255, blue: 0xcc / 255, alpha: 1)
    static let divider = NSColor(srgbRed: 0x3c / 255, green: 0x3c / 255, blue: 0x3c / 255, alpha: 1)
    static let focusAccent = NSColor(srgbRed: 0x00 / 255, green: 0x7a / 255, blue: 0xcc / 255, alpha: 0.9)
}
