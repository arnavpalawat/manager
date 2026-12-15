import AppKit
import ManagerKit

extension KeyChord {
    /// The chord a keyDown event represents. Characters are read with no modifiers
    /// applied, so ⇧⌘] is `]` + shift + cmd on every layout, not `}`.
    init?(event: NSEvent) {
        guard event.type == .keyDown else { return nil }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        var mods = Set<KeyMod>()
        if flags.contains(.command) { mods.insert(.cmd) }
        if flags.contains(.option) { mods.insert(.opt) }
        if flags.contains(.control) { mods.insert(.ctrl) }
        if flags.contains(.shift) { mods.insert(.shift) }
        if let key = Key(macKeyCode: event.keyCode) {
            self.init(key, mods)
            return
        }
        guard let chars = event.characters(byApplyingModifiers: [])?.lowercased(),
              chars.count == 1, let key = Key(token: chars) else { return nil }
        self.init(key, mods)
    }

    /// `NSMenuItem` key equivalent + mask, used only to *display* the binding in menus.
    var menuEquivalent: (key: String, mask: NSEvent.ModifierFlags) {
        var mask: NSEvent.ModifierFlags = []
        if mods.contains(.cmd) { mask.insert(.command) }
        if mods.contains(.opt) { mask.insert(.option) }
        if mods.contains(.ctrl) { mask.insert(.control) }
        if mods.contains(.shift) { mask.insert(.shift) }
        func fn(_ c: Int) -> String { String(UnicodeScalar(UInt16(c)).map(Character.init) ?? " ") }
        let key: String
        switch self.key {
        case .char(let c): key = c
        case .left: key = fn(NSLeftArrowFunctionKey)
        case .right: key = fn(NSRightArrowFunctionKey)
        case .up: key = fn(NSUpArrowFunctionKey)
        case .down: key = fn(NSDownArrowFunctionKey)
        case .delete: key = "\u{8}"
        case .forwardDelete: key = fn(NSDeleteFunctionKey)
        case .returnKey: key = "\r"
        case .tab: key = "\t"
        case .escape: key = "\u{1b}"
        case .space: key = " "
        case .home: key = fn(NSHomeFunctionKey)
        case .end: key = fn(NSEndFunctionKey)
        case .pageUp: key = fn(NSPageUpFunctionKey)
        case .pageDown: key = fn(NSPageDownFunctionKey)
        case .function(let n): key = fn(NSF1FunctionKey + n - 1)
        }
        return (key, mask)
    }
}
