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
    static let statusBarBackground = hex(0x252526)
    static let divider = hex(0x3c3c3c)
    static let focusAccent = hex(0x007acc, alpha: 0.9)

    // Git decoration colours (VS Code).
    static let gitAdded = hex(0x81b88b)
    static let gitModified = hex(0xe2c08d)
    static let gitDeleted = hex(0xc74e39)
    static let gitUntracked = hex(0x73c991)
    static let gitConflict = hex(0xe4676b)

    static func gitColor(_ code: Character) -> NSColor {
        switch code {
        case "A": return gitAdded
        case "D": return gitDeleted
        case "?": return gitUntracked
        case "U": return gitConflict
        default: return gitModified
        }
    }

    /// Commit-graph lane colours, cycled by lane colour index.
    private static let graphLanes: [NSColor] = [
        0x15a0bf, 0x0669f7, 0x8e00c2, 0xc517b6, 0xd90171, 0xf25d2e, 0xf2ca33, 0x7bd938, 0x2ece9d,
    ].map { hex($0) }

    static func graphLane(_ index: Int) -> NSColor { graphLanes[index % graphLanes.count] }

    /// Status dot colour for a terminal summary.
    static func stateColor(_ state: TermStatus.State) -> NSColor {
        switch state {
        case .idle: return .tertiaryLabelColor
        case .running: return focusAccent
        case .waiting: return hex(0xcca700)
        case .serving, .succeeded: return gitAdded
        case .failed: return gitConflict
        case .fullscreen: return hex(0xc586c0)
        }
    }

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
