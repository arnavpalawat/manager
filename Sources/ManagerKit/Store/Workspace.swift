import Foundation

/// How to (re)create one tile.
public struct PaneSpec: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable { case terminal, git, dashboard }

    public var kind: Kind
    /// Terminal working directory. In templates it may start with `${root}`.
    public var cwd: String?
    /// Command typed into the shell when the terminal starts (only if `autostart`).
    public var command: String?
    public var autostart: Bool

    public init(kind: Kind, cwd: String? = nil, command: String? = nil, autostart: Bool = false) {
        self.kind = kind; self.cwd = cwd; self.command = command; self.autostart = autostart
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        kind = try c.decode(Kind.self, forKey: .kind)
        cwd = try c.decodeIfPresent(String.self, forKey: .cwd)
        command = try c.decodeIfPresent(String.self, forKey: .command)
        // Hand-written templates usually mean "run this": default autostart to true when a command is given.
        autostart = try c.decodeIfPresent(Bool.self, forKey: .autostart) ?? (command != nil)
    }
}

/// A tiling layout plus what goes in each tile. Pane ids are UUID strings so the JSON stays readable.
public struct SavedLayout: Codable, Equatable, Sendable {
    public var tree: LayoutNode
    public var panes: [String: PaneSpec]

    public init(tree: LayoutNode, panes: [String: PaneSpec]) {
        self.tree = tree; self.panes = panes
    }

    public func spec(for id: PaneID) -> PaneSpec? { panes[id.uuidString] }

    /// Every leaf has a spec (a hand-edited file could break this).
    public var isValid: Bool { tree.leaves.allSatisfy { panes[$0.uuidString] != nil } }

    /// Same layout with fresh pane ids, so two instances never share ids.
    public func withFreshIDs() -> SavedLayout {
        var map: [PaneID: PaneID] = [:]
        let tree = self.tree.mappingLeaves { old in
            let new = PaneID(); map[old] = new; return new
        }
        var panes: [String: PaneSpec] = [:]
        for (old, new) in map { panes[new.uuidString] = self.panes[old.uuidString] }
        return SavedLayout(tree: tree, panes: panes)
    }
}

/// A folder the user worked in, with its last layout.
public struct Workspace: Codable, Equatable, Sendable {
    public var root: String
    public var layout: SavedLayout?
    public var lastOpened: Date

    public init(root: String, layout: SavedLayout?, lastOpened: Date) {
        self.root = root; self.layout = layout; self.lastOpened = lastOpened
    }

    public var name: String { (root as NSString).lastPathComponent }
}

/// Recent workspaces, most recent first. Stored as `workspaces.json`.
public struct WorkspaceList: Codable, Equatable, Sendable {
    public static let maxItems = 20
    public private(set) var items: [Workspace] = []

    public init(items: [Workspace] = []) { self.items = items }

    public func workspace(for root: String) -> Workspace? { items.first { $0.root == root } }

    /// Record `root` as just used (with its current layout, if any), keeping the list bounded.
    public mutating func touch(_ root: String, layout: SavedLayout?, at date: Date = Date()) {
        let previous = workspace(for: root)
        items.removeAll { $0.root == root }
        items.insert(Workspace(root: root, layout: layout ?? previous?.layout, lastOpened: date), at: 0)
        if items.count > Self.maxItems { items.removeLast(items.count - Self.maxItems) }
    }

    public mutating func remove(_ root: String) { items.removeAll { $0.root == root } }

    /// Drop folders that no longer exist.
    public mutating func pruneMissing(_ exists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }) {
        items.removeAll { !exists($0.root) }
    }
}
