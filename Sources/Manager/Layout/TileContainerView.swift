import AppKit
import ManagerKit

/// Lays panes out directly from a `LayoutNode` (no nested NSSplitViews):
/// one flipped container, pane frames computed from the tree, and thin
/// draggable dividers. The tree is the single source of truth for ratios.
final class TileContainerView: NSView {
    static let gap: CGFloat = 1

    /// Re-layout only on real changes: focus moves alone just reposition the ring.
    var tree: LayoutNode? { didSet { if oldValue != tree { needsLayout = true } } }
    var focused: PaneID? { didSet { if oldValue != focused { layoutFocusRing() } } }

    /// Pane views keyed by id; the controller owns their lifecycle.
    var paneViews: [PaneID: NSView] = [:] {
        didSet { syncSubviews(old: oldValue) }
    }

    /// Divider drag → new ratio for the split at `path`.
    var onRatioChange: ((_ path: [Bool], _ ratio: Double) -> Void)?

    private var dividers: [DividerView] = []
    private let focusRing = FocusRingView()

    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = Theme.divider.cgColor
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    private func syncSubviews(old: [PaneID: NSView]) {
        guard old.count != paneViews.count || paneViews.contains(where: { old[$0.key] !== $0.value }) else { return }
        for (id, v) in old where paneViews[id] !== v { v.removeFromSuperview() }
        for (_, v) in paneViews where v.superview !== self { addSubview(v, positioned: .below, relativeTo: nil) }
        needsLayout = true
    }

    /// For tests: number of full layout passes.
    private(set) var layoutPasses = 0

    override func layout() {
        super.layout()
        layoutPasses += 1
        guard let tree else {
            dividers.forEach { $0.isHidden = true }
            return
        }
        let bounds = Rect(x: 0, y: 0, width: Double(self.bounds.width), height: Double(self.bounds.height))
        let half = Double(Self.gap) / 2
        for (id, r) in tree.frames(in: bounds) {
            guard let v = paneViews[id] else { continue }
            // Inset internal edges only, leaving a 1pt gap that shows the divider colour.
            let x0 = r.x <= 0 ? r.x : r.x + half
            let y0 = r.y <= 0 ? r.y : r.y + half
            let x1 = r.maxX >= bounds.maxX ? r.maxX : r.maxX - half
            let y1 = r.maxY >= bounds.maxY ? r.maxY : r.maxY - half
            v.frame = NSRect(x: x0, y: y0, width: max(0, x1 - x0), height: max(0, y1 - y0))
        }
        layoutDividers(tree, in: bounds, path: [])
        layoutFocusRing()
    }

    // MARK: Dividers

    private func layoutDividers(_ tree: LayoutNode, in bounds: Rect, path: [Bool]) {
        var index = 0
        func walk(_ node: LayoutNode, _ r: Rect, _ path: [Bool]) {
            guard case .split(let axis, let ratio, let a, let b) = node else { return }
            let d = divider(at: index); index += 1
            d.axis = axis
            d.path = path
            d.splitRect = r
            let hit: CGFloat = 6
            switch axis {
            case .horizontal:
                let x = r.x + r.width * ratio
                d.frame = NSRect(x: x - hit / 2, y: r.y, width: hit, height: r.height)
                walk(a, Rect(x: r.x, y: r.y, width: r.width * ratio, height: r.height), path + [false])
                walk(b, Rect(x: x, y: r.y, width: r.width * (1 - ratio), height: r.height), path + [true])
            case .vertical:
                let y = r.y + r.height * ratio
                d.frame = NSRect(x: r.x, y: y - hit / 2, width: r.width, height: hit)
                walk(a, Rect(x: r.x, y: r.y, width: r.width, height: r.height * ratio), path + [false])
                walk(b, Rect(x: r.x, y: y, width: r.width, height: r.height * (1 - ratio)), path + [true])
            }
            d.isHidden = false
        }
        walk(tree, bounds, path)
        for i in index..<dividers.count { dividers[i].isHidden = true }
    }

    private func divider(at i: Int) -> DividerView {
        if i < dividers.count { return dividers[i] }
        let d = DividerView()
        d.onDrag = { [weak self] path, ratio in self?.onRatioChange?(path, ratio) }
        addSubview(d) // above panes, so it wins hit-testing on the gap
        dividers.append(d)
        return d
    }

    // MARK: Focus ring

    private func layoutFocusRing() {
        guard let focused, let v = paneViews[focused], paneViews.count > 1 else {
            focusRing.isHidden = true
            return
        }
        focusRing.frame = v.frame
        focusRing.isHidden = false
        if focusRing.superview == nil { addSubview(focusRing) }
    }

    func paneID(at windowPoint: NSPoint) -> PaneID? {
        let p = convert(windowPoint, from: nil)
        return paneViews.first { $0.value.frame.contains(p) }?.key
    }
}

/// Static outline over the focused pane; never intercepts clicks.
private final class FocusRingView: NSView {
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.borderWidth = 1
        layer?.borderColor = Theme.focusAccent.cgColor
    }
    required init?(coder: NSCoder) { fatalError("not used") }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// Invisible, draggable hit area over the gap between two panes.
private final class DividerView: NSView {
    var axis: SplitAxis = .horizontal
    var path: [Bool] = []
    var splitRect = Rect(x: 0, y: 0, width: 0, height: 0)
    var onDrag: (([Bool], Double) -> Void)?

    override var isFlipped: Bool { true }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: axis == .horizontal ? .resizeLeftRight : .resizeUpDown)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let container = superview else { return }
        let p = container.convert(event.locationInWindow, from: nil)
        let ratio: Double
        switch axis {
        case .horizontal: ratio = (Double(p.x) - splitRect.x) / max(1, splitRect.width)
        case .vertical: ratio = (Double(p.y) - splitRect.y) / max(1, splitRect.height)
        }
        onDrag?(path, ratio)
    }
}
