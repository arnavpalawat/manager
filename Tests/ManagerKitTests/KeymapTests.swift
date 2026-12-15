import XCTest
@testable import ManagerKit

final class KeymapTests: XCTestCase {
    func testParseAndCanonicalRoundTrip() throws {
        let c = try XCTUnwrap(KeyChord(parsing: "Shift+CMD+d"))
        XCTAssertEqual(c, KeyChord(.char("d"), [.cmd, .shift]))
        XCTAssertEqual(c.canonical, "shift+cmd+d")
        XCTAssertEqual(c.display, "⇧⌘D")
        for s in ["opt+left", "cmd+delete", "ctrl+opt+shift+cmd+f12", "cmd+plus", "cmd+,", "shift+cmd+]"] {
            XCTAssertEqual(KeyChord(parsing: s)?.canonical, s)
        }
    }

    func testParseRejectsGarbage() {
        for s in ["", "cmd+", "cmd+cmd+a", "hyper+a", "cmd+ab", "cmd+f99", "cmd+ "] {
            XCTAssertNil(KeyChord(parsing: s), s)
        }
    }

    func testTypesTextRule() {
        XCTAssertTrue(KeyChord(.char("a")).typesText)
        XCTAssertTrue(KeyChord(.char("a"), [.shift]).typesText)
        XCTAssertTrue(KeyChord(.char("e"), [.opt]).typesText, "⌥E composes ´")
        XCTAssertTrue(KeyChord(.left).typesText, "plain arrows belong to the shell")
        XCTAssertTrue(KeyChord(.delete).typesText)
        XCTAssertFalse(KeyChord(.left, [.opt]).typesText)
        XCTAssertFalse(KeyChord(.delete, [.cmd]).typesText)
        XCTAssertFalse(KeyChord(.function(5)).typesText)
        XCTAssertFalse(KeyChord(.char("a"), [.cmd]).typesText)
    }

    func testDefaultsAreUniqueAndValid() {
        var seen: [KeyChord: ShortcutAction] = [:]
        for a in ShortcutAction.allCases {
            guard let c = a.defaultChord else { continue }
            XCTAssertNil(seen[c], "\(a) collides with \(seen[c].map { "\($0)" } ?? "")")
            XCTAssertFalse(c.typesText, "\(a)")
            seen[c] = a
        }
        let k = Keymap()
        XCTAssertEqual(k.action(for: KeyChord(.char("t"), [.cmd])), .newTab)
        XCTAssertEqual(k.action(for: KeyChord(.right, [.opt])), .focusRight)
        XCTAssertEqual(k.action(for: KeyChord(.char("4"), [.cmd])), .focusPane4)
    }

    func testOverrideUnbindAndReset() throws {
        var k = Keymap()
        let new = KeyChord(.char("n"), [.cmd, .opt])
        try k.set(new, for: .newTab)
        XCTAssertEqual(k.chord(for: .newTab), new)
        XCTAssertEqual(k.action(for: new), .newTab)
        XCTAssertNil(k.action(for: KeyChord(.char("t"), [.cmd])))
        XCTAssertTrue(k.isCustomized(.newTab))

        try k.set(nil, for: .newTab)
        XCTAssertNil(k.chord(for: .newTab))
        XCTAssertTrue(k.isCustomized(.newTab))

        k.reset(.newTab)
        XCTAssertEqual(k.chord(for: .newTab), ShortcutAction.newTab.defaultChord)
        XCTAssertFalse(k.isCustomized(.newTab))
    }

    func testSettingDefaultClearsOverride() throws {
        var k = Keymap()
        try k.set(KeyChord(.f1Key), for: .newTab)
        try k.set(ShortcutAction.newTab.defaultChord, for: .newTab)
        XCTAssertTrue(k.overrides.isEmpty)
        XCTAssertEqual(k, Keymap())
    }

    func testConflictsAndAssignStealsBinding() throws {
        var k = Keymap()
        let cmdT = KeyChord(.char("t"), [.cmd])
        XCTAssertEqual(k.conflicts(for: cmdT, excluding: .splitRight), [.newTab])
        try k.assign(cmdT, to: .splitRight)
        XCTAssertEqual(k.action(for: cmdT), .splitRight)
        XCTAssertNil(k.chord(for: .newTab))
        XCTAssertEqual(k.conflicts(for: cmdT, excluding: .splitRight), [])
    }

    func testRejectsTypingChords() {
        var k = Keymap()
        XCTAssertThrowsError(try k.set(KeyChord(.char("x")), for: .cut))
        XCTAssertThrowsError(try k.assign(KeyChord(.up), to: .focusUp))
        XCTAssertEqual(k, Keymap())
    }

    func testJSONRoundTripAndTolerance() throws {
        var k = Keymap()
        try k.set(KeyChord(.char("n"), [.cmd, .opt]), for: .newTab)
        try k.set(nil, for: .quit)
        let (back, skipped) = try Keymap.fromOverridesJSON(k.overridesJSON())
        XCTAssertEqual(back, k)
        XCTAssertEqual(skipped, [])

        let messy = #"{"newTab":"cmd+opt+n","bogusAction":"cmd+k","cut":"x","copy":"cmd+???","quit":""}"#
        let (m, bad) = try Keymap.fromOverridesJSON(Data(messy.utf8))
        XCTAssertEqual(m.chord(for: .newTab), KeyChord(.char("n"), [.cmd, .opt]))
        XCTAssertNil(m.chord(for: .quit))
        XCTAssertEqual(m.chord(for: .cut), ShortcutAction.cut.defaultChord, "invalid entry keeps default")
        XCTAssertEqual(Set(bad), ["bogusAction", "cut", "copy"])

        XCTAssertThrowsError(try Keymap.fromOverridesJSON(Data("not json".utf8)))
    }
}

private extension Key {
    static let f1Key = Key.function(1)
}
