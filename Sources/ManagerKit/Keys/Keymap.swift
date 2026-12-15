import Foundation

/// Every rebindable command. Raw values are stable IDs persisted in keybindings.json.
public enum ShortcutAction: String, CaseIterable, Sendable {
    // Tabs
    case newTab, closeTab, nextTab, previousTab
    // Panes
    case splitRight, splitDown, closePane
    case focusLeft, focusRight, focusUp, focusDown
    case moveLeft, moveRight, moveUp, moveDown
    case focusPane1, focusPane2, focusPane3, focusPane4, focusPane5
    case focusPane6, focusPane7, focusPane8, focusPane9
    // Editing (terminal when focused, otherwise the standard responder chain)
    case undo, redo, copy, cut, paste, selectAll
    // Terminal line editing
    case lineStart, lineEnd, deleteToLineStart
    // View / app
    case toggleExplorer, goToFile, toggleGitTile, pinGitTile, newChangesTile, toggleDashboard
    // File
    case openFolder, save
    case openShortcuts, hide, quit, minimize

    public enum Category: String, CaseIterable, Sendable {
        case tabs = "Tabs", panes = "Panes", editing = "Editing"
        case terminal = "Terminal", view = "View", file = "File", app = "App"
    }

    /// Where an action may fire.
    public enum Scope: Sendable {
        /// Anywhere in the main window.
        case app
        /// Terminal when it has focus, otherwise the standard AppKit edit action.
        case edit
        /// Only while a terminal has keyboard focus; otherwise the key passes through.
        case terminal
    }

    public var category: Category {
        switch self {
        case .newTab, .closeTab, .nextTab, .previousTab: return .tabs
        case .undo, .redo, .copy, .cut, .paste, .selectAll: return .editing
        case .lineStart, .lineEnd, .deleteToLineStart: return .terminal
        case .toggleExplorer, .goToFile, .toggleGitTile, .pinGitTile, .newChangesTile, .toggleDashboard: return .view
        case .openFolder, .save: return .file
        case .openShortcuts, .hide, .quit, .minimize: return .app
        default: return .panes
        }
    }

    public var scope: Scope {
        switch category {
        case .editing: return .edit
        case .terminal: return .terminal
        default: return .app
        }
    }

    /// 1–9 for focusPaneN, else nil.
    public var paneNumber: Int? {
        guard rawValue.hasPrefix("focusPane"), let n = Int(rawValue.dropFirst("focusPane".count)) else { return nil }
        return n
    }

    public static func focusPane(_ n: Int) -> ShortcutAction? { ShortcutAction(rawValue: "focusPane\(n)") }

    public var title: String {
        if let n = paneNumber { return "Focus Pane \(n)" }
        switch self {
        case .newTab: return "New Tab"
        case .closeTab: return "Close Tab"
        case .nextTab: return "Next Tab"
        case .previousTab: return "Previous Tab"
        case .splitRight: return "Split Right"
        case .splitDown: return "Split Down"
        case .closePane: return "Close Pane"
        case .focusLeft: return "Focus Left"
        case .focusRight: return "Focus Right"
        case .focusUp: return "Focus Up"
        case .focusDown: return "Focus Down"
        case .moveLeft: return "Move Left"
        case .moveRight: return "Move Right"
        case .moveUp: return "Move Up"
        case .moveDown: return "Move Down"
        case .undo: return "Undo"
        case .redo: return "Redo"
        case .copy: return "Copy"
        case .cut: return "Cut"
        case .paste: return "Paste"
        case .selectAll: return "Select All"
        case .lineStart: return "Go to Start of Line"
        case .lineEnd: return "Go to End of Line"
        case .deleteToLineStart: return "Delete to Start of Line"
        case .toggleExplorer: return "Toggle Explorer"
        case .goToFile: return "Go to File…"
        case .toggleGitTile: return "Toggle Git Tile"
        case .pinGitTile: return "Pin Git Tile to Current Repo"
        case .newChangesTile: return "New Changes Tile"
        case .toggleDashboard: return "Toggle Dashboard"
        case .save: return "Save"
        case .openFolder: return "Open Folder…"
        case .openShortcuts: return "Keyboard Shortcuts…"
        case .hide: return "Hide Manager"
        case .quit: return "Quit Manager"
        case .minimize: return "Minimize"
        default: return rawValue
        }
    }

    public var defaultChord: KeyChord? {
        func c(_ k: Key, _ m: Set<KeyMod>) -> KeyChord { KeyChord(k, m) }
        if let n = paneNumber { return c(.char("\(n)"), [.cmd]) }
        switch self {
        case .newTab: return c(.char("t"), [.cmd])
        case .closeTab: return c(.char("w"), [.cmd, .shift])
        case .nextTab: return c(.char("]"), [.cmd, .shift])
        case .previousTab: return c(.char("["), [.cmd, .shift])
        case .splitRight: return c(.char("d"), [.cmd])
        case .splitDown: return c(.char("d"), [.cmd, .shift])
        case .closePane: return c(.char("w"), [.cmd])
        case .focusLeft: return c(.left, [.opt])
        case .focusRight: return c(.right, [.opt])
        case .focusUp: return c(.up, [.opt])
        case .focusDown: return c(.down, [.opt])
        case .moveLeft: return c(.left, [.cmd, .shift])
        case .moveRight: return c(.right, [.cmd, .shift])
        case .moveUp: return c(.up, [.cmd, .shift])
        case .moveDown: return c(.down, [.cmd, .shift])
        case .undo: return c(.char("z"), [.cmd])
        case .redo: return c(.char("z"), [.cmd, .shift])
        case .copy: return c(.char("c"), [.cmd])
        case .cut: return c(.char("x"), [.cmd])
        case .paste: return c(.char("v"), [.cmd])
        case .selectAll: return c(.char("a"), [.cmd])
        case .lineStart: return c(.left, [.cmd])
        case .lineEnd: return c(.right, [.cmd])
        case .deleteToLineStart: return c(.delete, [.cmd])
        case .toggleExplorer: return c(.char("b"), [.cmd])
        case .goToFile: return c(.char("p"), [.cmd])
        case .toggleGitTile: return c(.char("g"), [.cmd])
        case .pinGitTile: return c(.char("g"), [.cmd, .opt])
        case .newChangesTile: return c(.char("g"), [.cmd, .shift])
        case .toggleDashboard: return c(.char("o"), [.cmd, .shift])
        case .save: return c(.char("s"), [.cmd])
        case .openFolder: return c(.char("o"), [.cmd])
        case .openShortcuts: return c(.char(","), [.cmd])
        case .hide: return c(.char("h"), [.cmd])
        case .quit: return c(.char("q"), [.cmd])
        case .minimize: return c(.char("m"), [.cmd])
        default: return nil
        }
    }
}

public enum KeymapError: Error, Equatable {
    /// The chord would intercept ordinary typing.
    case typesText(KeyChord)
}

/// Default bindings plus user overrides. Overrides only store what differs from the
/// defaults, so new default bindings reach users who never touched those actions.
public struct Keymap: Equatable, Sendable {
    /// action → chord, or nil when the user unbound it.
    public private(set) var overrides: [ShortcutAction: KeyChord?] = [:]
    private var index: [KeyChord: ShortcutAction] = [:]

    public init() { reindex() }

    public static let defaults = Keymap()

    public func chord(for action: ShortcutAction) -> KeyChord? {
        if let o = overrides[action] { return o }
        return action.defaultChord
    }

    /// First action (declaration order) bound to `chord`.
    public func action(for chord: KeyChord) -> ShortcutAction? { index[chord] }

    /// Other actions already bound to `chord`.
    public func conflicts(for chord: KeyChord, excluding action: ShortcutAction? = nil) -> [ShortcutAction] {
        ShortcutAction.allCases.filter { $0 != action && self.chord(for: $0) == chord }
    }

    public func isCustomized(_ action: ShortcutAction) -> Bool { overrides[action] != nil }

    /// Bind (or unbind, with nil). Does not touch other actions; callers resolve conflicts.
    public mutating func set(_ chord: KeyChord?, for action: ShortcutAction) throws {
        if let chord, chord.typesText { throw KeymapError.typesText(chord) }
        if chord == action.defaultChord {
            overrides[action] = nil
        } else {
            overrides[action] = .some(chord)
        }
        reindex()
    }

    /// Bind `chord` to `action`, unbinding every other action that used it.
    public mutating func assign(_ chord: KeyChord, to action: ShortcutAction) throws {
        if chord.typesText { throw KeymapError.typesText(chord) }
        for other in conflicts(for: chord, excluding: action) { try set(nil, for: other) }
        try set(chord, for: action)
    }

    public mutating func reset(_ action: ShortcutAction) {
        overrides[action] = nil
        reindex()
    }

    public mutating func resetAll() {
        overrides = [:]
        reindex()
    }

    private mutating func reindex() {
        index = [:]
        for a in ShortcutAction.allCases {
            if let c = chord(for: a), index[c] == nil { index[c] = a }
        }
    }

    // MARK: Persistence (overrides only: {"actionID": "cmd+shift+d" | ""})

    public func overridesJSON() throws -> Data {
        var dict: [String: String] = [:]
        for (a, c) in overrides { dict[a.rawValue] = c?.canonical ?? "" }
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try enc.encode(dict)
    }

    /// Decodes overrides. Unknown IDs, unparsable chords and text-typing chords are skipped
    /// and reported, so one bad entry never discards the rest of the file.
    public static func fromOverridesJSON(_ data: Data) throws -> (keymap: Keymap, skipped: [String]) {
        let dict = try JSONDecoder().decode([String: String].self, from: data)
        var map = Keymap()
        var skipped: [String] = []
        for (id, value) in dict.sorted(by: { $0.key < $1.key }) {
            guard let action = ShortcutAction(rawValue: id) else { skipped.append(id); continue }
            if value.isEmpty { try? map.set(nil, for: action); continue }
            guard let chord = KeyChord(parsing: value), (try? map.set(chord, for: action)) != nil else {
                skipped.append(id); continue
            }
        }
        return (map, skipped)
    }
}
