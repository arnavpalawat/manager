import AppKit
import ManagerKit

/// Custom-drawn commit graph: coloured lanes with nodes on the left, ref pills, subject,
/// and author/date on the right. One row per commit; only rows in the dirty rect are drawn.
final class GitGraphView: NSView {
    struct Item: Equatable {
        enum Kind: Equatable {
            case commit(GitGraphCommit, isHead: Bool)
            /// Uncommitted work, drawn above HEAD.
            case workInProgress(staged: Int, unstaged: Int, untracked: Int, conflicted: Int)
        }
        let kind: Kind
        let row: GraphRow
    }

    private(set) var items: [Item] = []
    private var visibleLanes = 1

    static let rowHeight: CGFloat = 26
    private static let laneWidth: CGFloat = 14
    private static let graphInset: CGFloat = 8
    private static let maxVisibleLanes = 12

    override var isFlipped: Bool { true }

    func setItems(_ new: [Item]) {
        guard new != items else { return }
        items = new
        visibleLanes = min(max(new.map(\.row.width).max() ?? 1, 1), Self.maxVisibleLanes)
        resize()
        needsDisplay = true
    }

    /// Keep our height matched to the rows and our width matched to the scroll view.
    func resize() {
        let width = enclosingScrollView?.contentSize.width ?? frame.width
        let height = max(CGFloat(items.count) * Self.rowHeight + 8, enclosingScrollView?.contentSize.height ?? 0)
        let size = NSSize(width: width, height: height)
        if frame.size != size { setFrameSize(size) }
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        needsDisplay = true
    }

    // MARK: Geometry

    private var graphWidth: CGFloat { Self.graphInset * 2 + CGFloat(visibleLanes) * Self.laneWidth }
    private func laneX(_ lane: Int) -> CGFloat {
        Self.graphInset + CGFloat(lane) * Self.laneWidth + Self.laneWidth / 2
    }

    // MARK: Drawing

    override func draw(_ dirtyRect: NSRect) {
        Theme.terminalBackground.setFill()
        dirtyRect.fill()
        guard !items.isEmpty else { return }
        let first = max(Int(dirtyRect.minY / Self.rowHeight), 0)
        let last = min(Int(dirtyRect.maxY / Self.rowHeight), items.count - 1)
        guard first <= last else { return }
        for i in first...last { drawRow(i) }
    }

    private func drawRow(_ i: Int) {
        let item = items[i]
        let h = Self.rowHeight
        let top = CGFloat(i) * h, mid = top + h / 2, bottom = top + h
        let row = item.row
        let isWIP: Bool = { if case .workInProgress = item.kind { return true }; return false }()

        // Faint band in the node's lane colour behind HEAD / WIP rows.
        if isWIP || { if case .commit(_, true) = item.kind { return true }; return false }() {
            Theme.graphLane(row.color).withAlphaComponent(0.08).setFill()
            NSRect(x: 0, y: top, width: bounds.width, height: h).fill()
        }

        // Graph lanes, clipped to the graph column.
        NSGraphicsContext.saveGraphicsState()
        NSRect(x: 0, y: top, width: graphWidth, height: h).clip()
        let xc = laneX(row.column)
        for e in row.passing { stroke(lane: e) { $0.move(to: .init(x: laneX(e.lane), y: top)); $0.line(to: .init(x: laneX(e.lane), y: bottom)) } }
        for e in row.incoming {
            let xl = laneX(e.lane)
            stroke(lane: e) { p in
                p.move(to: .init(x: xl, y: top))
                if e.lane == row.column { p.line(to: .init(x: xc, y: mid)) }
                else { p.curve(to: .init(x: xc, y: mid), controlPoint1: .init(x: xl, y: mid), controlPoint2: .init(x: xl, y: mid)) }
            }
        }
        for e in row.outgoing {
            let xl = laneX(e.lane)
            stroke(lane: e, dashed: isWIP) { p in
                p.move(to: .init(x: xc, y: mid))
                if e.lane == row.column { p.line(to: .init(x: xl, y: bottom)) }
                else { p.curve(to: .init(x: xl, y: bottom), controlPoint1: .init(x: xl, y: mid), controlPoint2: .init(x: xl, y: mid)) }
            }
        }
        drawNode(item, at: NSPoint(x: xc, y: mid))
        NSGraphicsContext.restoreGraphicsState()

        // Text column.
        var x = graphWidth + 4
        let right = bounds.width - 10
        switch item.kind {
        case let .workInProgress(staged, unstaged, untracked, conflicted):
            x = drawText("// WIP", at: x, mid: mid, maxX: right, color: .secondaryLabelColor,
                         font: .systemFont(ofSize: 12, weight: .semibold)) + 10
            for (n, label, color) in [(conflicted, "!", Theme.gitConflict), (staged, "●", Theme.gitAdded),
                                      (unstaged, "✎", Theme.gitModified), (untracked, "+", Theme.gitUntracked)] where n > 0 {
                x = drawText("\(label) \(n)", at: x, mid: mid, maxX: right, color: color,
                             font: .monospacedSystemFont(ofSize: 11, weight: .medium)) + 10
            }
        case let .commit(c, isHead):
            let meta = "\(c.author) · \(c.relativeDate)"
            let metaFont = NSFont.systemFont(ofSize: 10.5)
            let showMeta = bounds.width - graphWidth > 360
            let metaWidth = showMeta ? (meta as NSString).size(withAttributes: [.font: metaFont]).width : 0
            let textRight = right - (showMeta ? metaWidth + 12 : 0)
            x = drawPills(Self.pills(for: c.refs), lane: row.color, at: x, mid: mid,
                          maxX: x + max((textRight - x) * 0.5, 60))
            _ = drawText(c.subject, at: x, mid: mid, maxX: textRight, color: Theme.terminalForeground,
                         font: .systemFont(ofSize: 12, weight: isHead ? .semibold : .regular))
            if showMeta {
                _ = drawText(meta, at: right - metaWidth, mid: mid, maxX: right, color: .secondaryLabelColor, font: metaFont)
            }
        }
    }

    private func stroke(lane e: GraphRow.Edge, dashed: Bool = false, _ build: (NSBezierPath) -> Void) {
        let p = NSBezierPath()
        p.lineWidth = 2
        p.lineCapStyle = .round
        if dashed { p.setLineDash([3, 3], count: 2, phase: 0) }
        build(p)
        Theme.graphLane(e.color).setStroke()
        p.stroke()
    }

    private func drawNode(_ item: Item, at c: NSPoint) {
        let color = Theme.graphLane(item.row.color)
        func circle(_ r: CGFloat) -> NSBezierPath { NSBezierPath(ovalIn: NSRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r)) }
        switch item.kind {
        case .workInProgress:
            let p = circle(5.5)
            Theme.terminalBackground.setFill(); p.fill()
            p.lineWidth = 1.5
            p.setLineDash([2, 2], count: 2, phase: 0)
            color.setStroke(); p.stroke()
        case let .commit(commit, isHead):
            let r: CGFloat = commit.parents.count > 1 ? 4 : 5.5
            let p = circle(r)
            color.setFill(); p.fill()
            p.lineWidth = 2
            Theme.terminalBackground.setStroke(); p.stroke()
            if isHead {
                let ring = circle(r + 3)
                ring.lineWidth = 1.5
                Theme.terminalForeground.setStroke(); ring.stroke()
            }
        }
    }

    /// Draws one line of text vertically centred on `mid`, truncated at `maxX`; returns its right edge.
    @discardableResult
    private func drawText(_ s: String, at x: CGFloat, mid: CGFloat, maxX: CGFloat, color: NSColor, font: NSFont) -> CGFloat {
        guard maxX - x > 8 else { return x }
        let para = NSMutableParagraphStyle()
        para.lineBreakMode = .byTruncatingTail
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color, .paragraphStyle: para]
        let size = (s as NSString).size(withAttributes: attrs)
        let w = min(ceil(size.width), maxX - x)
        (s as NSString).draw(in: NSRect(x: x, y: mid - size.height / 2, width: w, height: size.height), withAttributes: attrs)
        return x + w
    }

    // MARK: Ref pills

    struct Pill: Equatable {
        let text: String
        let isRemoteOnly: Bool
        let isHead: Bool
    }

    /// Merge a local branch with same-named remote branches into one pill (marked ☁),
    /// put HEAD's pill first, and keep tags last.
    static func pills(for refs: [GitRef]) -> [Pill] {
        let locals = Set(refs.filter { $0.kind == .localBranch }.map(\.name))
        var tracked = Set<String>()
        var remotes: [Pill] = []
        for r in refs where r.kind == .remoteBranch {
            let short = r.name.split(separator: "/", maxSplits: 1).dropFirst().first.map(String.init) ?? r.name
            if locals.contains(short) { tracked.insert(short) } else { remotes.append(Pill(text: r.name, isRemoteOnly: true, isHead: false)) }
        }
        var out: [Pill] = []
        for r in refs where r.kind == .head { out.append(Pill(text: "HEAD", isRemoteOnly: false, isHead: true)) }
        for r in refs where r.kind == .localBranch {
            let text = (r.isHead ? "✓ " : "") + r.name + (tracked.contains(r.name) ? "  ☁" : "")
            out.append(Pill(text: text, isRemoteOnly: false, isHead: r.isHead))
        }
        out.sort { $0.isHead && !$1.isHead }
        out += remotes
        out += refs.filter { $0.kind == .tag }.map { Pill(text: "◆ " + $0.name, isRemoteOnly: false, isHead: false) }
        return out
    }

    private func drawPills(_ pills: [Pill], lane: Int, at startX: CGFloat, mid: CGFloat, maxX: CGFloat) -> CGFloat {
        guard !pills.isEmpty else { return startX }
        let font = NSFont.systemFont(ofSize: 10.5, weight: .medium)
        let color = Theme.graphLane(lane)
        var x = startX
        for (n, pill) in pills.enumerated() {
            let remaining = pills.count - n
            let text = pill.text as NSString
            let w = ceil(text.size(withAttributes: [.font: font]).width) + 12
            // Reserve room for a "+N" badge if more pills follow.
            let reserve: CGFloat = remaining > 1 ? 30 : 0
            if x + w > maxX - reserve {
                _ = drawText("+\(remaining)", at: x, mid: mid, maxX: maxX + 30, color: .secondaryLabelColor, font: font)
                return x + 30
            }
            let rect = NSRect(x: x, y: mid - 8, width: w, height: 16)
            let path = NSBezierPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), xRadius: 4, yRadius: 4)
            color.withAlphaComponent(pill.isRemoteOnly ? 0.10 : (pill.isHead ? 0.45 : 0.25)).setFill()
            path.fill()
            color.withAlphaComponent(pill.isRemoteOnly ? 0.5 : 0.9).setStroke()
            path.lineWidth = 1
            path.stroke()
            _ = drawText(pill.text, at: x + 6, mid: mid, maxX: x + w - 4,
                         color: pill.isRemoteOnly ? .secondaryLabelColor : Theme.terminalForeground, font: font)
            x += w + 4
        }
        return x + 4
    }

    // MARK: Text dump (tests)

    var renderedText: String {
        items.map { item in
            switch item.kind {
            case let .workInProgress(s, u, t, c): return "// WIP staged \(s) changes \(u) untracked \(t) conflicts \(c)"
            case let .commit(c, _):
                return (Self.pills(for: c.refs).map { "[\($0.text)]" } + [c.subject]).joined(separator: " ")
            }
        }.joined(separator: "\n")
    }
}
