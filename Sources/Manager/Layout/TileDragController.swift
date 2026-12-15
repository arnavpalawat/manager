import AppKit
import ManagerKit

/// ⌃⌥-drag a tile onto another tile's center (swap), its edge (split beside it), or the
/// container's edge (dock full height/width).
///
/// Events come from the tiles controller's permanent mouse and key monitors (`shouldCapture`,
/// `handleMouse`, `handleKeyDown`); this class never adds or removes event monitors, because
/// that reorders AppKit's monitor list, which other monitors depend on (the model picker's
/// typing tracker must run before the shortcut dispatcher). A session only adds two
/// notification observers. No pane frame changes until the single layout on drop.
final class TileDragController {
    static let threshold: CGFloat = 4

    enum Phase: Equatable {
        case idle
        case pending(PaneID, start: NSPoint)
        case dragging(PaneID)
    }

    private(set) var phase = Phase.idle
    private(set) var target: DropTarget?
    var previewFrame: NSRect? { container.dragOverlay?.previewFrame }
    var isActive: Bool { phase != .idle }
    /// Session-only hooks (notification observers) are present.
    var monitorsInstalled: Bool { !observers.isEmpty }
    var draggedPane: PaneID? {
        switch phase {
        case .idle: return nil
        case .pending(let id, _), .dragging(let id): return id
        }
    }

    private weak var tiles: TilesViewController?
    private let container: TileContainerView
    private var treeAtStart: LayoutNode?
    private var observers: [NSObjectProtocol] = []
    private var cursorPushed = false

    init(tiles: TilesViewController, container: TileContainerView) {
        self.tiles = tiles
        self.container = container
    }

    // MARK: Event entry points

    /// Called from the tiles controller's mouse-down monitor. If this returns true the event
    /// must be swallowed, so terminals never start a selection or show a Ctrl-click menu.
    func shouldCapture(_ event: NSEvent) -> Bool {
        if isActive { cancel() } // a lost mouse-up left a stale session
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            .subtracting([.capsLock, .function, .numericPad])
        guard event.type == .leftMouseDown, mods == [.control, .option],
              (tiles?.tree?.leaves.count ?? 0) >= 2 else { return false }
        let p = container.convert(event.locationInWindow, from: nil)
        guard !container.isDivider(at: p), let id = container.paneID(at: event.locationInWindow) else { return false }
        begin(pane: id, at: p)
        return true
    }

    // MARK: Session API (container coordinates; the self-test drives these directly)

    func begin(pane: PaneID, at p: NSPoint) {
        if isActive { cancel() }
        guard let tree = tiles?.tree, tree.contains(pane) else { return }
        phase = .pending(pane, start: p)
        treeAtStart = tree
        installSessionHooks()
    }

    func update(to p: NSPoint) {
        switch phase {
        case .idle:
            return
        case .pending(let id, let start):
            guard hypot(p.x - start.x, p.y - start.y) >= Self.threshold else { return }
            phase = .dragging(id)
            _ = container.showDragOverlay(dimming: id)
            NSCursor.closedHand.push()
            cursorPushed = true
            retarget(id, at: p, force: true)
        case .dragging(let id):
            retarget(id, at: p, force: false)
        }
    }

    func end(at p: NSPoint) {
        switch phase {
        case .idle:
            return
        case .pending(let id, _):
            // ⌃⌥-click without moving: just focus (the swallowed mouse-down didn't).
            finish(fade: false)
            tiles?.focus(id)
        case .dragging(let id):
            retarget(id, at: p, force: false)
            guard let tiles, let tree = tiles.tree, tree == treeAtStart else { return cancel() }
            let moved = target.map { tree.moving(id, to: $0) } ?? tree
            finish(fade: moved != tree)
            tiles.applyDrop(moved, focusing: id)
        }
    }

    /// Mouse drags and releases while a drag is active. Returns true when consumed.
    func handleMouse(_ event: NSEvent) -> Bool {
        guard isActive else { return false }
        let p = container.convert(event.locationInWindow, from: nil)
        switch event.type {
        case .leftMouseDragged: update(to: p)
        case .leftMouseUp: end(at: p)
        default: return false
        }
        return true
    }

    /// Keys during a drag: Esc cancels, everything else is swallowed so nothing types into a
    /// terminal. Returns true when the key was consumed.
    func handleKeyDown(_ event: NSEvent) -> Bool {
        guard isActive else { return false }
        if event.keyCode == 53 { cancel() }
        return true
    }

    func cancel() {
        guard isActive else { return }
        finish(fade: false)
    }

    // MARK: Internals

    private func retarget(_ id: PaneID, at p: NSPoint, force: Bool) {
        NSCursor.closedHand.set() // terminals' cursor rects would otherwise flip it back to an I-beam
        guard let tree = tiles?.tree else { return }
        let bounds = container.modelBounds
        let t = DropGeometry.target(at: Point(x: Double(p.x), y: Double(p.y)), tree: tree, bounds: bounds)
        guard force || t != target else { return }
        target = t
        var landing: NSRect?
        if let t {
            let moved = tree.moving(id, to: t)
            if moved != tree, let r = moved.frames(in: bounds)[id] {
                landing = container.viewFrame(for: r, in: bounds)
            }
        }
        container.dragOverlay?.setPreview(landing)
    }

    private func installSessionHooks() {
        let nc = NotificationCenter.default
        observers = [
            nc.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in self?.cancel() },
            nc.addObserver(forName: NSWindow.didResignKeyNotification, object: container.window, queue: .main) { [weak self] _ in self?.cancel() },
        ]
    }

    /// The single exit path: every session ends here exactly once.
    private func finish(fade: Bool) {
        phase = .idle
        target = nil
        treeAtStart = nil
        if cursorPushed { NSCursor.pop(); cursorPushed = false }
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        observers = []
        container.hideDragOverlay(fade: fade)
    }
}
