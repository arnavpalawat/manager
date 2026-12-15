import XCTest
@testable import ManagerKit

final class PromptReportTests: XCTestCase {
    func testParsesEditingWithEscapes() {
        // Exactly what the zsh integration emitted for `echo héllo wörld ;%` (verified in a pty).
        let r = PromptReport.parse(Array("s;19;echo h%E9;llo w%F6;rld %3B;%25;".utf8))
        XCTAssertEqual(r, .editing(text: "echo héllo wörld ;%", cursor: 19))
    }

    func testParsesEndedAndEmpty() {
        XCTAssertEqual(PromptReport.parse(Array("e".utf8)), .ended)
        XCTAssertEqual(PromptReport.parse(Array("s;0;".utf8)), .editing(text: "", cursor: 0))
        XCTAssertEqual(PromptReport.parse(Array("s;2;%1F600;x".utf8)), .editing(text: "😀x", cursor: 2))
    }

    func testRejectsMalformed() {
        for bad in ["", "x", "s;", "s;1", "s;-1;a", "s;5;ab", "s;0;%ZZ;", "s;0;%110000;", "s;0;a\u{1b}b", "s;0;%1234567;"] {
            XCTAssertNil(PromptReport.parse(Array(bad.utf8)), bad)
        }
    }

    func testDeleteCommand() {
        XCTAssertEqual(PromptReport.deleteCommand(5..<12), "\u{1b}[6973~5,12;")
    }
}

final class InputEditPlannerTests: XCTestCase {
    /// Rows from plain strings; one cell per character, wide chars take a continuation cell.
    func grid(_ lines: [String], cols: Int) -> [[GridCell]] {
        lines.map { line in
            var cells: [GridCell] = []
            for ch in line {
                let wide = ch.unicodeScalars.first.map { $0.value >= 0x1100 && ($0.value <= 0x115F || $0.value >= 0x2E80) } ?? false
                if wide { cells += [GridCell(String(ch), width: 2), GridCell("", width: 0)] }
                else { cells.append(ch == "·" ? GridCell("") : GridCell(String(ch))) }
            }
            while cells.count < cols { cells.append(GridCell("")) }
            return cells
        }
    }

    func testPositionsOnOneRow() throws {
        let rows = grid(["$ echo hi"], cols: 20)
        let p = try XCTUnwrap(InputEditPlanner.positions(rows: rows, cols: 20, cursor: GridPos(col: 9, row: 0),
                                                        input: "echo hi", cursorIndex: 7))
        XCTAssertEqual(p.first, GridPos(col: 2, row: 0))
        XCTAssertEqual(p.last, GridPos(col: 9, row: 0))
        XCTAssertEqual(p.count, 8)
    }

    func testPositionsCursorInMiddle() throws {
        let rows = grid(["$ echo hi"], cols: 20)
        let p = try XCTUnwrap(InputEditPlanner.positions(rows: rows, cols: 20, cursor: GridPos(col: 4, row: 0),
                                                        input: "echo hi", cursorIndex: 2))
        XCTAssertEqual(p[0], GridPos(col: 2, row: 0))
        XCTAssertEqual(p[7], GridPos(col: 9, row: 0))
    }

    func testPositionsAcrossSoftWrap() throws {
        // cols 6: "$ abcd" / "efg"
        let rows = grid(["$ abcd", "efg"], cols: 6)
        let p = try XCTUnwrap(InputEditPlanner.positions(rows: rows, cols: 6, cursor: GridPos(col: 3, row: 1),
                                                        input: "abcdefg", cursorIndex: 7))
        XCTAssertEqual(p[0], GridPos(col: 2, row: 0))
        XCTAssertEqual(p[4], GridPos(col: 0, row: 1))
        XCTAssertEqual(p[7], GridPos(col: 3, row: 1))
    }

    func testPositionsWideCharacters() throws {
        let rows = grid(["$ a漢b"], cols: 10)
        let p = try XCTUnwrap(InputEditPlanner.positions(rows: rows, cols: 10, cursor: GridPos(col: 6, row: 0),
                                                        input: "a漢b", cursorIndex: 3))
        XCTAssertEqual(p, [GridPos(col: 2, row: 0), GridPos(col: 3, row: 0), GridPos(col: 5, row: 0), GridPos(col: 6, row: 0)])
    }

    func testPositionsMultilineBuffer() throws {
        let rows = grid(["$ if true", "then"], cols: 20)
        let p = try XCTUnwrap(InputEditPlanner.positions(rows: rows, cols: 20, cursor: GridPos(col: 4, row: 1),
                                                        input: "if true\nthen", cursorIndex: 12))
        XCTAssertEqual(p[0], GridPos(col: 2, row: 0))
        XCTAssertEqual(p[7], GridPos(col: 9, row: 0), "the newline sits at the end of its row")
        XCTAssertEqual(p[8], GridPos(col: 0, row: 1))
    }

    func testPositionsRejectMismatch() {
        // A forged report claiming text that isn't on screen at the cursor.
        let rows = grid(["$ echo hi"], cols: 20)
        XCTAssertNil(InputEditPlanner.positions(rows: rows, cols: 20, cursor: GridPos(col: 9, row: 0),
                                                input: "rm -rf x", cursorIndex: 8))
        XCTAssertNil(InputEditPlanner.positions(rows: rows, cols: 20, cursor: GridPos(col: 9, row: 0),
                                                input: "echo hi there", cursorIndex: 7), "claims text past the cursor that isn't there")
    }

    func testLocateRequiresAnchor() {
        XCTAssertEqual(InputEditPlanner.locate("hi", in: "echo hi", anchor: 7), 5..<7)
        XCTAssertNil(InputEditPlanner.locate("hi", in: "echo hi", anchor: 1), "same text, selected elsewhere")
        XCTAssertNil(InputEditPlanner.locate("nope", in: "echo hi", anchor: 2))
        XCTAssertNil(InputEditPlanner.locate("", in: "echo hi", anchor: 0))
    }

    func testLocatePicksOccurrenceAtAnchor() {
        XCTAssertEqual(InputEditPlanner.locate("a", in: "a b a", anchor: 0), 0..<1)
        XCTAssertEqual(InputEditPlanner.locate("a", in: "a b a", anchor: 5), 4..<5)
    }

    func testLocateClampsPromptAndTrailingBlanks() {
        XCTAssertEqual(InputEditPlanner.locate("$ echo", in: "echo hi", anchor: 4, before: "$ "), 0..<4)
        XCTAssertNil(InputEditPlanner.locate("x echo", in: "echo hi", anchor: 4, before: "$ "), "prompt part must match the screen")
        XCTAssertEqual(InputEditPlanner.locate("hi   ", in: "echo hi", anchor: 7), 5..<7)
    }

    func testOffsetAtCell() {
        let p = [GridPos(col: 2, row: 0), GridPos(col: 3, row: 0), GridPos(col: 4, row: 0)]
        XCTAssertEqual(InputEditPlanner.offset(at: GridPos(col: 3, row: 0), in: p), 1)
        XCTAssertEqual(InputEditPlanner.offset(at: GridPos(col: 5, row: 0), in: p), 2, "one column of slack")
        XCTAssertNil(InputEditPlanner.offset(at: GridPos(col: 9, row: 0), in: p))
        XCTAssertNil(InputEditPlanner.offset(at: GridPos(col: 3, row: 4), in: p), "different row (e.g. output)")
    }
}
