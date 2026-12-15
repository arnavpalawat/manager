import Foundation

public typealias TabID = UUID

/// One tab: its own split layout and focused pane.
public struct TabState: Equatable, Sendable {
    public let id: TabID
    public var tree: LayoutNode?
    public var focused: PaneID?

    public init(id: TabID = TabID(), tree: LayoutNode? = nil, focused: PaneID? = nil) {
        self.id = id
        self.tree = tree
        self.focused = focused
    }
}

/// Ordered tabs with one active. Invariant: there is always at least one tab
/// (possibly empty), and `activeIndex` is always valid.
public struct TabSet: Equatable, Sendable {
    public private(set) var tabs: [TabState]
    public private(set) var activeIndex: Int

    public init() {
        tabs = [TabState()]
        activeIndex = 0
    }

    public var count: Int { tabs.count }

    public var active: TabState {
        get { tabs[activeIndex] }
        set { tabs[activeIndex] = newValue }
    }

    /// Insert a new empty tab after the active one and activate it.
    @discardableResult
    public mutating func add() -> TabID {
        let tab = TabState()
        tabs.insert(tab, at: activeIndex + 1)
        activeIndex += 1
        return tab.id
    }

    /// Remove a tab. The tab to its right becomes active (else the one to its left).
    /// Removing the only tab leaves one fresh empty tab.
    public mutating func remove(_ id: TabID) {
        guard let i = index(of: id) else { return }
        tabs.remove(at: i)
        if tabs.isEmpty {
            tabs = [TabState()]
            activeIndex = 0
        } else if i < activeIndex || activeIndex >= tabs.count {
            activeIndex = max(0, activeIndex - 1)
        }
    }

    public mutating func select(_ index: Int) {
        guard tabs.indices.contains(index) else { return }
        activeIndex = index
    }

    public mutating func selectNext() { activeIndex = (activeIndex + 1) % tabs.count }
    public mutating func selectPrevious() { activeIndex = (activeIndex - 1 + tabs.count) % tabs.count }

    public func index(of id: TabID) -> Int? { tabs.firstIndex { $0.id == id } }

    /// The tab whose layout contains `pane`.
    public func index(containing pane: PaneID) -> Int? {
        tabs.firstIndex { $0.tree?.contains(pane) == true }
    }

    public mutating func update(_ index: Int, _ body: (inout TabState) -> Void) {
        guard tabs.indices.contains(index) else { return }
        body(&tabs[index])
    }
}
