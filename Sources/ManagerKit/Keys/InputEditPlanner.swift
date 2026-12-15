import Foundation

/// One terminal cell as the planner sees it: its text (empty for an unwritten cell
/// or the continuation half of a wide character) and its width (0 for that half).
public struct GridCell: Equatable, Sendable {
    public var text: String
    public var width: Int
    public init(_ text: String, width: Int = 1) {
        self.text = text
        self.width = width
    }
    var isBlank: Bool { text.isEmpty }
}

public struct GridPos: Equatable, Sendable {
    public var col: Int
    public var row: Int
    public init(col: Int, row: Int) {
        self.col = col
        self.row = row
    }
}

/// Pure geometry and text logic behind text-field-style prompt editing.
public enum InputEditPlanner {

    /// Screen position of every input offset `0...count` (the last one is the end, exclusive),
    /// found by walking outward from the cursor and checking each cell against the input text.
    /// Returns nil when the screen doesn't show that text at the cursor, which also guards
    /// against a forged report: the claim must match what is actually displayed.
    public static func positions(rows: [[GridCell]], cols: Int, cursor: GridPos,
                                 input: String, cursorIndex: Int) -> [GridPos]? {
        let s = Array(input.unicodeScalars)
        guard cols > 0, cursorIndex >= 0, cursorIndex <= s.count,
              rows.indices.contains(cursor.row) else { return nil }
        var pos = [GridPos?](repeating: nil, count: s.count + 1)
        pos[cursorIndex] = cursor

        func cell(_ r: Int, _ c: Int) -> GridCell? {
            guard rows.indices.contains(r), c >= 0 else { return nil }
            return c < rows[r].count ? rows[r][c] : GridCell("")
        }
        func scalars(_ c: GridCell) -> [Unicode.Scalar] { Array(c.text.unicodeScalars) }

        // Backward from the cursor.
        var r = cursor.row, c = cursor.col, i = cursorIndex
        while i > 0 {
            if s[i - 1] == "\n" {
                r -= 1
                guard rows.indices.contains(r) else { return nil }
                c = (rows[r].lastIndex { !$0.isBlank } ?? -1) + 1
                i -= 1
                pos[i] = GridPos(col: c, row: r)
                continue
            }
            c -= 1
            if c < 0 {
                r -= 1
                c = cols - 1
                // A wide character that didn't fit leaves the last column empty.
                if let last = cell(r, c), last.isBlank, last.width != 0 { c -= 1 }
            }
            while let cc = cell(r, c), cc.width == 0 { c -= 1 }
            guard let cc = cell(r, c), !cc.isBlank else { return nil }
            let t = scalars(cc)
            guard t.count <= i, Array(s[(i - t.count)..<i]) == t else { return nil }
            i -= t.count
            for k in 0..<t.count { pos[i + k] = GridPos(col: c, row: r) }
        }

        // Forward from the cursor.
        r = cursor.row; c = cursor.col; i = cursorIndex
        while i < s.count {
            if s[i] == "\n" {
                r += 1
                c = 0
                i += 1
                pos[i] = GridPos(col: c, row: r)
                continue
            }
            if c >= cols || (c == cols - 1 && (cell(r, c)?.isBlank ?? true)) {
                r += 1
                c = 0
            }
            guard let cc = cell(r, c), !cc.isBlank else { return nil }
            let t = scalars(cc)
            guard i + t.count <= s.count, Array(s[i..<(i + t.count)]) == t else { return nil }
            for k in 0..<t.count { pos[i + k] = GridPos(col: c, row: r) }
            c += max(1, cc.width)
            i += t.count
            pos[i] = GridPos(col: c, row: r)
        }
        return pos.compactMap { $0 }.count == pos.count ? pos.map { $0! } : nil
    }

    /// Where `selected` (the selection's text) lies inside `input`, in scalar offsets.
    ///
    /// `anchor` is the input offset where the selection was made (where the mouse was
    /// released). It is required: text alone can't tell a selection in the input from the
    /// same text selected in earlier output, so a match must also touch the anchor.
    /// A selection that also covers prompt text before the input, or blanks after it, is
    /// clamped to the input part; the prompt part must match `before`, the text shown on
    /// screen just before the input.
    public static func locate(_ selected: String, in input: String, anchor: Int,
                              before: String = "") -> Range<Int>? {
        let shownBefore = Array(before.unicodeScalars)
        let sel = Array(selected.unicodeScalars)
        let inp = Array(input.unicodeScalars)
        guard !sel.isEmpty, !inp.isEmpty else { return nil }

        var candidates: [Range<Int>] = []
        if sel.count <= inp.count {
            for start in 0...(inp.count - sel.count) where Array(inp[start..<(start + sel.count)]) == sel {
                candidates.append(start..<(start + sel.count))
            }
        }
        // Selection began in the prompt: a proper suffix of it is a prefix of the input.
        for k in stride(from: min(sel.count - 1, inp.count), through: 1, by: -1)
        where Array(sel.suffix(k)) == Array(inp.prefix(k))
            && shownBefore.suffix(sel.count - k).elementsEqual(sel.prefix(sel.count - k))
            && shownBefore.count >= sel.count - k {
            candidates.append(0..<k)
            break
        }
        // Selection ran past the end of the input into blank cells.
        for k in stride(from: min(sel.count - 1, inp.count), through: 1, by: -1)
        where Array(sel.prefix(k)) == Array(inp.suffix(k))
            && sel.dropFirst(k).allSatisfy({ $0 == " " || $0 == "\n" }) {
            candidates.append((inp.count - k)..<inp.count)
            break
        }
        guard let best = candidates.min(by: { distance($0, anchor) < distance($1, anchor) }),
              distance(best, anchor) <= 1 else { return nil }
        return best
    }

    private static func distance(_ r: Range<Int>, _ p: Int) -> Int {
        r.contains(p) ? 0 : min(abs(r.lowerBound - p), abs(r.upperBound - p))
    }

    /// The input offset at a screen cell, if that cell is part of the input's on-screen
    /// span (one column of slack either side, for a mouse released on the edge).
    public static func offset(at target: GridPos, in positions: [GridPos]) -> Int? {
        let onRow = positions.indices.filter { positions[$0].row == target.row }
        guard let best = onRow.min(by: { abs(positions[$0].col - target.col) < abs(positions[$1].col - target.col) }),
              abs(positions[best].col - target.col) <= 1 else { return nil }
        return best
    }
}
