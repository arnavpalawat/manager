import Foundation

public typealias PaneID = UUID

/// `.horizontal` = children side by side (vertical divider); `.vertical` = stacked.
public enum SplitAxis: String, Codable, Sendable {
    case horizontal, vertical
}

public enum Direction: Sendable {
    case left, right, up, down
}

/// Minimal geometry so this module stays free of AppKit/CoreGraphics.
/// Origin is top-left, y grows downward.
public struct Rect: Equatable, Sendable {
    public var x, y, width, height: Double
    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x; self.y = y; self.width = width; self.height = height
    }
    public var maxX: Double { x + width }
    public var maxY: Double { y + height }
    public var midX: Double { x + width / 2 }
    public var midY: Double { y + height / 2 }
}

/// Immutable binary split tree describing the tiling layout.
public indirect enum LayoutNode: Equatable, Codable, Sendable {
    case leaf(PaneID)
    /// `ratio` is the fraction of space given to `first`, clamped to [minRatio, 1 - minRatio].
    case split(axis: SplitAxis, ratio: Double, first: LayoutNode, second: LayoutNode)

    public static let minRatio = 0.1

    // MARK: Queries

    /// Panes in reading order (left→right, top→bottom); used for ⌘1–9.
    public var leaves: [PaneID] {
        switch self {
        case .leaf(let id): return [id]
        case .split(_, _, let a, let b): return a.leaves + b.leaves
        }
    }

    public func contains(_ id: PaneID) -> Bool { leaves.contains(id) }

    /// Frame of every pane within `bounds`.
    public func frames(in bounds: Rect) -> [PaneID: Rect] {
        var out: [PaneID: Rect] = [:]
        collectFrames(bounds, into: &out)
        return out
    }

    private func collectFrames(_ r: Rect, into out: inout [PaneID: Rect]) {
        switch self {
        case .leaf(let id):
            out[id] = r
        case .split(let axis, let ratio, let a, let b):
            switch axis {
            case .horizontal:
                let w = r.width * ratio
                a.collectFrames(Rect(x: r.x, y: r.y, width: w, height: r.height), into: &out)
                b.collectFrames(Rect(x: r.x + w, y: r.y, width: r.width - w, height: r.height), into: &out)
            case .vertical:
                let h = r.height * ratio
                a.collectFrames(Rect(x: r.x, y: r.y, width: r.width, height: h), into: &out)
                b.collectFrames(Rect(x: r.x, y: r.y + h, width: r.width, height: r.height - h), into: &out)
            }
        }
    }

    /// Spatial neighbour of `id` in `direction`: among panes touching that edge,
    /// the one with the greatest overlap along the shared edge
    /// (ties → closest centre → earliest in reading order, so results are deterministic).
    public func neighbor(of id: PaneID, _ direction: Direction) -> PaneID? {
        let unit = Rect(x: 0, y: 0, width: 1, height: 1)
        let all = frames(in: unit)
        guard let me = all[id] else { return nil }
        let eps = 1e-9
        var best: (id: PaneID, overlap: Double, dist: Double)?
        for other in leaves where other != id {
            let f = all[other]!
            let touches: Bool
            let overlap: Double
            let dist: Double
            switch direction {
            case .left:
                touches = abs(f.maxX - me.x) < eps
                overlap = min(f.maxY, me.maxY) - max(f.y, me.y)
                dist = abs(f.midY - me.midY)
            case .right:
                touches = abs(f.x - me.maxX) < eps
                overlap = min(f.maxY, me.maxY) - max(f.y, me.y)
                dist = abs(f.midY - me.midY)
            case .up:
                touches = abs(f.maxY - me.y) < eps
                overlap = min(f.maxX, me.maxX) - max(f.x, me.x)
                dist = abs(f.midX - me.midX)
            case .down:
                touches = abs(f.y - me.maxY) < eps
                overlap = min(f.maxX, me.maxX) - max(f.x, me.x)
                dist = abs(f.midX - me.midX)
            }
            guard touches, overlap > eps else { continue }
            // Strict comparisons: on a full tie the earlier pane in reading order is kept.
            if best == nil || overlap > best!.overlap + eps
                || (abs(overlap - best!.overlap) <= eps && dist < best!.dist - eps) {
                best = (other, overlap, dist)
            }
        }
        return best?.id
    }

    // MARK: Transformations (return new trees)

    /// Split `target` along `axis`, placing `newPane` after it (right / below), or before it
    /// (left / above) when `before` is true. The two halves share the space equally.
    public func splitting(_ target: PaneID, axis: SplitAxis, newPane: PaneID, before: Bool = false) -> LayoutNode {
        switch self {
        case .leaf(let id) where id == target:
            return before
                ? .split(axis: axis, ratio: 0.5, first: .leaf(newPane), second: self)
                : .split(axis: axis, ratio: 0.5, first: self, second: .leaf(newPane))
        case .leaf:
            return self
        case .split(let ax, let r, let a, let b):
            return .split(axis: ax, ratio: r,
                          first: a.splitting(target, axis: axis, newPane: newPane, before: before),
                          second: b.splitting(target, axis: axis, newPane: newPane, before: before))
        }
    }

    /// Remove `target`; its sibling takes the parent's place. Returns nil if the tree becomes empty.
    public func removing(_ target: PaneID) -> LayoutNode? {
        switch self {
        case .leaf(let id):
            return id == target ? nil : self
        case .split(let ax, let r, let a, let b):
            let na = a.removing(target)
            let nb = b.removing(target)
            switch (na, nb) {
            case (nil, nil): return nil
            case (let x?, nil): return x
            case (nil, let y?): return y
            case (let x?, let y?): return .split(axis: ax, ratio: r, first: x, second: y)
            }
        }
    }

    /// Exchange the positions of two panes.
    public func swapping(_ p: PaneID, _ q: PaneID) -> LayoutNode {
        switch self {
        case .leaf(let id):
            if id == p { return .leaf(q) }
            if id == q { return .leaf(p) }
            return self
        case .split(let ax, let r, let a, let b):
            return .split(axis: ax, ratio: r, first: a.swapping(p, q), second: b.swapping(p, q))
        }
    }

    /// Same shape with every pane id replaced via `f` (e.g. fresh ids for a template).
    public func mappingLeaves(_ f: (PaneID) -> PaneID) -> LayoutNode {
        switch self {
        case .leaf(let id): return .leaf(f(id))
        case .split(let ax, let r, let a, let b):
            return .split(axis: ax, ratio: r, first: a.mappingLeaves(f), second: b.mappingLeaves(f))
        }
    }

    /// Set the ratio of the split node at `path` (false = first child, true = second).
    public func settingRatio(_ ratio: Double, at path: [Bool]) -> LayoutNode {
        guard case .split(let ax, let r, let a, let b) = self else { return self }
        guard let head = path.first else {
            let clamped = min(max(ratio, Self.minRatio), 1 - Self.minRatio)
            return .split(axis: ax, ratio: clamped, first: a, second: b)
        }
        let rest = Array(path.dropFirst())
        return head
            ? .split(axis: ax, ratio: r, first: a, second: b.settingRatio(ratio, at: rest))
            : .split(axis: ax, ratio: r, first: a.settingRatio(ratio, at: rest), second: b)
    }
}
