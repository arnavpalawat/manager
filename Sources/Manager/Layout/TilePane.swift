import AppKit
import ManagerKit

/// Anything that can live in a tile.
protocol TilePane: NSView {
    var paneID: PaneID { get }
    /// Make this pane the keyboard target.
    func focusContent()
    /// Release resources (processes, watchers) before the pane is discarded.
    func shutdown()
}
