import Foundation

/// A modifier key. Declaration order is the macOS display order (⌃⌥⇧⌘).
public enum KeyMod: String, CaseIterable, Codable, Sendable, Comparable {
    case ctrl, opt, shift, cmd

    public var symbol: String {
        switch self {
        case .ctrl: return "⌃"
        case .opt: return "⌥"
        case .shift: return "⇧"
        case .cmd: return "⌘"
        }
    }

    public static func < (a: KeyMod, b: KeyMod) -> Bool {
        allCases.firstIndex(of: a)! < allCases.firstIndex(of: b)!
    }
}

/// The non-modifier part of a chord. Characters are stored unshifted and lowercased
/// (⇧⌘] is `.char("]")` + shift), so a chord never depends on keyboard shift state.
public enum Key: Hashable, Sendable {
    case char(String)
    case left, right, up, down
    case delete, forwardDelete
    case returnKey, tab, escape, space
    case home, end, pageUp, pageDown
    case function(Int)

    private static let named: [(String, Key)] = [
        ("left", .left), ("right", .right), ("up", .up), ("down", .down),
        ("delete", .delete), ("forwarddelete", .forwardDelete),
        ("return", .returnKey), ("tab", .tab), ("escape", .escape), ("space", .space),
        ("home", .home), ("end", .end), ("pageup", .pageUp), ("pagedown", .pageDown),
        ("plus", .char("+")),
    ]

    /// Canonical token, e.g. `d`, `left`, `f5`, `plus`.
    public var token: String {
        switch self {
        case .char("+"): return "plus"
        case .char(let c): return c
        case .function(let n): return "f\(n)"
        default: return Self.named.first { $0.1 == self }!.0
        }
    }

    public init?(token raw: String) {
        let t = raw.lowercased()
        if let hit = Self.named.first(where: { $0.0 == t }) { self = hit.1; return }
        if t.count > 1, t.hasPrefix("f"), let n = Int(t.dropFirst()), (1...20).contains(n) {
            self = .function(n); return
        }
        guard t.count == 1, let ch = t.first, !ch.isWhitespace else { return nil }
        self = .char(String(ch))
    }

    public var symbol: String {
        switch self {
        case .char(let c): return c.uppercased()
        case .left: return "←"
        case .right: return "→"
        case .up: return "↑"
        case .down: return "↓"
        case .delete: return "⌫"
        case .forwardDelete: return "⌦"
        case .returnKey: return "↩"
        case .tab: return "⇥"
        case .escape: return "⎋"
        case .space: return "Space"
        case .home: return "↖"
        case .end: return "↘"
        case .pageUp: return "⇞"
        case .pageDown: return "⇟"
        case .function(let n): return "F\(n)"
        }
    }
}

/// A key plus modifiers, e.g. ⇧⌘D. Canonical string form: `shift+cmd+d`.
public struct KeyChord: Hashable, Sendable, CustomStringConvertible {
    public var key: Key
    public var mods: Set<KeyMod>

    public init(_ key: Key, _ mods: Set<KeyMod> = []) {
        self.key = key
        self.mods = mods
    }

    /// Parses `cmd+shift+d` (modifiers in any order, case-insensitive).
    public init?(parsing s: String) {
        let parts = s.lowercased().split(separator: "+", omittingEmptySubsequences: false).map(String.init)
        guard let last = parts.last, let key = Key(token: last) else { return nil }
        var mods = Set<KeyMod>()
        for p in parts.dropLast() {
            guard let m = KeyMod(rawValue: p), !mods.contains(m) else { return nil }
            mods.insert(m)
        }
        self.init(key, mods)
    }

    public var canonical: String {
        (mods.sorted().map(\.rawValue) + [key.token]).joined(separator: "+")
    }

    /// Menu-style rendering, e.g. `⇧⌘D`.
    public var display: String {
        mods.sorted().map(\.symbol).joined() + key.symbol
    }

    public var description: String { canonical }

    /// A chord that would swallow ordinary typing or editing: any key without a
    /// modifier (or with only ⇧), except F-keys, and ⌥/⌥⇧ + character, which composes
    /// characters on macOS (⌥E → ´).
    public var typesText: Bool {
        if case .function = key { return false }
        if mods.isSubset(of: [.shift]) { return true }
        if case .char = key, mods.isSubset(of: [.opt, .shift]) { return true }
        return false
    }
}

public extension Key {
    /// Non-character keys by macOS virtual key code (Carbon `kVK_*`). Character keys
    /// return nil: they are read from the event's characters so keyboard layouts work.
    init?(macKeyCode code: UInt16) {
        switch code {
        case 123: self = .left
        case 124: self = .right
        case 125: self = .down
        case 126: self = .up
        case 51: self = .delete
        case 117: self = .forwardDelete
        case 36, 76: self = .returnKey
        case 48: self = .tab
        case 53: self = .escape
        case 49: self = .space
        case 115: self = .home
        case 119: self = .end
        case 116: self = .pageUp
        case 121: self = .pageDown
        default:
            let fkeys: [UInt16] = [122, 120, 99, 118, 96, 97, 98, 100, 101, 109,
                                   103, 111, 105, 107, 113, 106, 64, 79, 80, 90]
            guard let i = fkeys.firstIndex(of: code) else { return nil }
            self = .function(i + 1)
        }
    }
}
