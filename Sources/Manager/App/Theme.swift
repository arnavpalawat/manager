import AppKit
import ManagerKit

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

    // Dark+ syntax colours.
    private static let syntaxComment = hex(0x6a9955)
    private static let syntaxString = hex(0xce9178)
    private static let syntaxNumber = hex(0xb5cea8)
    private static let syntaxKeyword = hex(0x569cd6)
    private static let syntaxType = hex(0x4ec9b0)

    static func syntax(_ kind: TokenKind) -> NSColor {
        switch kind {
        case .comment: return syntaxComment
        case .string: return syntaxString
        case .number: return syntaxNumber
        case .keyword: return syntaxKeyword
        case .type: return syntaxType
        }
    }
}
