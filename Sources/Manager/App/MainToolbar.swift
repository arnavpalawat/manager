import AppKit
import ManagerKit

/// Window toolbar. Holds the global Claude model dropdown, which every terminal without
/// its own choice follows.
@MainActor
final class MainToolbar: NSObject, NSToolbarDelegate {
    static let modelItem = NSToolbarItem.Identifier("claudeModel")

    let toolbar = NSToolbar(identifier: "ManagerMainToolbar")
    let popup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let coordinator = ModelCoordinator.shared

    override init() {
        super.init()
        for c in ModelChoice.catalog { popup.addItem(withTitle: c.displayName) }
        popup.controlSize = .small
        popup.font = .systemFont(ofSize: 12)
        popup.target = self
        popup.action = #selector(choose(_:))
        popup.toolTip = "Claude model for all terminals that don't have their own. "
            + "New `claude` sessions start with it; running sessions switch when their prompt is idle."
        sync()
        coordinator.onGlobalChange = { [weak self] in self?.sync() }

        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = false
    }

    private func sync() {
        popup.selectItem(at: ModelChoice.catalog.firstIndex(of: coordinator.global) ?? 0)
    }

    @objc private func choose(_ sender: Any?) {
        let i = popup.indexOfSelectedItem
        guard ModelChoice.catalog.indices.contains(i) else { return }
        coordinator.setGlobal(ModelChoice.catalog[i])
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.flexibleSpace, Self.modelItem]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        guard id == Self.modelItem else { return nil }
        let item = NSToolbarItem(itemIdentifier: id)
        item.label = "Claude Model"
        item.paletteLabel = "Claude Model"
        item.toolTip = popup.toolTip
        item.view = popup
        return item
    }
}
