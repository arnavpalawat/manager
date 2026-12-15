import XCTest
@testable import ManagerKit

final class SyntaxHighlighterTests: XCTestCase {
    func kinds(_ text: String, _ path: String) -> [(String, TokenKind)] {
        let lang = SyntaxHighlighter.language(forPath: path)!
        let ns = text as NSString
        return SyntaxHighlighter.tokenize(text, lang).map {
            (ns.substring(with: NSRange(location: $0.location, length: $0.length)), $0.kind)
        }
    }

    func testSwiftBasics() {
        let t = kinds("let x: Int = 42 // answer\n", "a.swift")
        XCTAssertEqual(t.map(\.0), ["let", "Int", "42", "// answer"])
        XCTAssertEqual(t.map(\.1), [.keyword, .type, .number, .comment])
    }

    func testCommentMarkersInsideStringsAreIgnored() {
        let t = kinds("s = \"http://x\" # real\n", "a.py")
        XCTAssertEqual(t.map(\.0), ["\"http://x\"", "# real"])
    }

    func testEscapedQuoteStaysInString() {
        let t = kinds(#"x = "a\"b" + 1"#, "a.js")
        XCTAssertEqual(t.first?.0, #""a\"b""#)
        XCTAssertEqual(t.first?.1, .string)
    }

    func testBlockAndMultilineConstructs() {
        let t = kinds("/* a\nb */ `x\ny`", "a.ts")
        XCTAssertEqual(t.map(\.1), [.comment, .string])
        XCTAssertEqual(t[0].0, "/* a\nb */")
    }

    func testUnterminatedStringStopsAtNewline() {
        let t = kinds("x = 'oops\nreturn 1", "a.py")
        XCTAssertEqual(t.map(\.0), ["'oops", "return", "1"])
    }

    func testUTF16OffsetsWithEmoji() {
        // 👋 is 2 UTF-16 units; the comment must still be located correctly.
        let t = kinds("\"👋\" // hi", "a.swift")
        XCTAssertEqual(t.map(\.0), ["\"👋\"", "// hi"])
    }

    func testLanguageDetection() {
        XCTAssertNotNil(SyntaxHighlighter.language(forPath: "/x/Makefile"))
        XCTAssertNotNil(SyntaxHighlighter.language(forPath: "/x/.env"))
        XCTAssertNotNil(SyntaxHighlighter.language(forPath: "/x/.env.local"))
        XCTAssertNotNil(SyntaxHighlighter.language(forPath: "/x/.env.production"))
        XCTAssertNil(SyntaxHighlighter.language(forPath: "/x/README.md"))
    }

    func testLargeInputIsFast() {
        let line = "let value = compute(\"string\", 123) // comment\n"
        let text = String(repeating: line, count: 40_000) // ~2 MB
        let start = Date()
        let tokens = SyntaxHighlighter.tokenize(text, SyntaxHighlighter.language(forPath: "a.swift")!)
        XCTAssertEqual(tokens.count, 40_000 * 4)
        // Loose ceiling: catches quadratic regressions without flaking in parallel debug runs (~36 ms release).
        XCTAssertLessThan(Date().timeIntervalSince(start), 10.0)
    }
}
