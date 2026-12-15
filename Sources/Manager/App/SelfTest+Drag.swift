import AppKit
import ManagerKit

/// ⌃⌥-drag tiling, driven through TileDragController's session API (container coordinates),
/// plus one end-to-end pass with posted mouse events through the real monitors.
extension SelfTest {
    static func dragChecks(_ tiles: TilesViewController) async {
        let drag = tiles.drag
        tiles.splitDown(nil)
        await step(0.6)
        guard let leaves = tiles.tree?.leaves, leaves.count == 3 else {
            return check("drag: three panes to work with", false)
        }
        // Drops lay out on the next display pass; settle first so frames are current.
        func frame(_ id: PaneID) -> NSRect {
            tiles.view.layoutSubtreeIfNeeded()
            return tiles.panes[id]?.frame ?? .zero
        }
        func center(_ id: PaneID) -> NSPoint { NSPoint(x: frame(id).midX, y: frame(id).midY) }
        let shells = childCount()
        let (a, b, c) = (leaves[0], leaves[1], leaves[2])
        let objA = tiles.panes[a]

        // 1. Threshold: tiny moves don't start a drag.
        drag.begin(pane: a, at: center(a))
        drag.update(to: NSPoint(x: center(a).x + 2, y: center(a).y + 1))
        check("drag: below threshold stays pending", drag.isActive && drag.target == nil && drag.previewFrame == nil)

        // 2. Swap: center of b. No pane frame may change until the drop.
        let framesBefore = tiles.panes.mapValues(\.frame)
        let targetFrame = frame(b)
        drag.update(to: center(b))
        check("drag: center of a tile targets a swap", drag.target == .pane(b, .center))
        check("drag: swap preview is the target tile", drag.previewFrame == targetFrame)
        check("drag: no pane moves (no terminal reflow) during the drag", tiles.panes.mapValues(\.frame) == framesBefore)
        let treeBefore = tiles.tree
        drag.end(at: center(b))
        check("drag: drop swaps the tiles", tiles.tree == treeBefore?.swapping(a, b))
        check("drag: dropped tile is focused", tiles.focused == a)
        check("drag: tiles are moved, not recreated", tiles.panes[a] === objA && childCount() == shells)
        check("drag: frames valid after swap", framesValid(tiles))

        // 3. Edge: left band of c → a splits c and lands on its left. The preview is the landing spot.
        let cf = frame(c)
        let edgePoint = NSPoint(x: cf.minX + cf.width * 0.1, y: cf.midY)
        drag.begin(pane: a, at: center(a))
        drag.update(to: edgePoint)
        check("drag: edge band targets a split", drag.target == .pane(c, .edge(.left)))
        let preview = drag.previewFrame
        drag.end(at: edgePoint)
        check("drag: preview matched where the tile landed", preview != nil && preview == frame(a))
        check("drag: frames valid after edge drop", framesValid(tiles))

        // 4. Root dock: the container's left edge.
        let mover = tiles.tree!.leaves.last!
        let dockPoint = NSPoint(x: 3, y: tiles.containerBounds.midY)
        drag.begin(pane: mover, at: center(mover))
        drag.update(to: dockPoint)
        check("drag: container edge targets a dock", drag.target == .root(.left))
        drag.end(at: dockPoint)
        if case .split(.horizontal, _, .leaf(let first), _)? = tiles.tree {
            check("drag: docked tile spans the left side", first == mover)
        } else {
            check("drag: docked tile spans the left side", false)
        }

        // 5. Dropping a tile on itself is a no-op with no preview.
        let t5 = tiles.tree
        drag.begin(pane: a, at: center(a))
        drag.update(to: NSPoint(x: center(a).x + 30, y: center(a).y))
        check("drag: over itself shows no preview", drag.previewFrame == nil)
        drag.end(at: NSPoint(x: center(a).x + 30, y: center(a).y))
        check("drag: drop on itself changes nothing", tiles.tree == t5)

        // 6. Esc cancels (through the real session monitor).
        if let window = tiles.view.window,
           let esc = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                      windowNumber: window.windowNumber, context: nil, characters: "\u{1b}",
                                      charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53) {
            let t6 = tiles.tree
            drag.begin(pane: a, at: center(a))
            drag.update(to: center(b))
            NSApp.postEvent(esc, atStart: false)
            check("drag: Esc cancels", await waitUntil(3) { !drag.isActive } && tiles.tree == t6)
        }

        // 7. The layout changing mid-drag (a pane closed) cancels the drop.
        drag.begin(pane: a, at: center(a))
        drag.update(to: center(b))
        tiles.close(c)
        await step(0.6)
        let afterClose = tiles.tree
        drag.end(at: center(b))
        check("drag: layout change mid-drag cancels", !drag.isActive && tiles.tree == afterClose)

        // 8. End to end: posted ⌃⌥ mouse events go through the monitors; plain and ⌥ drags must not move tiles.
        if let window = tiles.view.window, let two = tiles.tree?.leaves, two.count == 2 {
            func post(_ flags: NSEvent.ModifierFlags, from src: PaneID, to dst: PaneID) async {
                let container = tiles.panes[src]!.superview!
                let p0 = container.convert(center(src), to: nil), p1 = container.convert(center(dst), to: nil)
                let steps: [(NSEvent.EventType, NSPoint)] = [(.leftMouseDown, p0)]
                    + (1...6).map { i in (.leftMouseDragged, NSPoint(x: p0.x + (p1.x - p0.x) * Double(i) / 6,
                                                                      y: p0.y + (p1.y - p0.y) * Double(i) / 6)) }
                    + [(.leftMouseUp, p1)]
                for (type, p) in steps {
                    if let e = NSEvent.mouseEvent(with: type, location: p, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                                                  windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                                                  clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1) {
                        NSApp.postEvent(e, atStart: false)
                    }
                }
                // Wait for the posted sequence to be fully handled (slow under load).
                _ = await waitUntil(3) { !tiles.drag.isActive && !tiles.drag.monitorsInstalled }
            }
            let t8 = tiles.tree
            await post([], from: two[0], to: two[1])
            check("drag: plain drag does not move tiles", tiles.tree == t8)
            await post([.option], from: two[0], to: two[1])
            check("drag: ⌥-drag (block select) does not move tiles", tiles.tree == t8)
            await post([.control, .option], from: two[0], to: two[1])
            check("drag: ⌃⌥-drag through real events swaps tiles",
                  await waitUntil(3) { tiles.tree == t8?.swapping(two[0], two[1]) })
        } else {
            check("drag: two panes left for end-to-end check", false)
        }

        // 9. Nothing left behind once idle.
        await step(0.3)
        check("drag: no overlay when idle", !tiles.view.subviews.contains { $0 is TileDragOverlay })
        check("drag: session monitors removed when idle", await waitUntil(2) { !drag.monitorsInstalled })
        check("drag: cursor restored", NSCursor.current !== NSCursor.closedHand)
        check("drag: frames valid at the end", framesValid(tiles))
    }
}
