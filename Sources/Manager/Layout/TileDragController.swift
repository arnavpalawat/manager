import AppKit
import ManagerKit

/// ⌃⌥-drag a tile onto another tile's center (swap), its edge (split beside it), or the
/// container's edge (dock full height/width).
///
/// Nothing is installed while idle: the tiles controller's existing mouse-down monitor asks
/// `shouldCapture`, and only then does a session add its monitor and observers. During a
/// session no pane frame changes, so terminals never reflow until the single layout on drop.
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
    var monitorsInstalled: Bool { sessionMonitor != nil || !observers.isEmpty }
    var draggedPane: PaneID? {
        switch phase {
        case .idle: return nil
        case .pending(let id, _), .dragging(let id): return id
        }
    }

    private weak var tiles: TilesViewController?
    private let container: TileContainerView
    private var treeAtStart: LayoutNode?
    private var sessionMonitor: Any?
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
        sessionMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDragged, .leftMouseUp, .keyDown]) { [weak self] event in
            guard let self, self.isActive else { return event }
            let p = self.container.convert(event.locationInWindow, from: nil)
            switch event.type {
            case .leftMouseDragged: self.update(to: p)
            case .leftMouseUp: self.end(at: p)
            case .keyDown: if event.keyCode == 53 { self.cancel() } // Esc; other keys are swallowed mid-drag
            default: return event
            }
            return nil
        }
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
        if let m = sessionMonitor {
            sessionMonitor = nil
            // Removed after the current event is handled; it ignores events once idle.
            DispatchQueue.main.async { NSEvent.removeMonitor(m) }
        }
        container.hideDragOverlay(fade: fade)
    }
}
