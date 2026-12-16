import AppKit
import ManagerKit

/// Window toolbar: the session-folder picker (top left, in place of the title) and the global
/// Claude profile/model dropdown, which every terminal without its own choice follows.
@MainActor
final class MainToolbar: NSObject, NSToolbarDelegate {
    static let modelItem = NSToolbarItem.Identifier("claudeModel")
    static let usageItem = NSToolbarItem.Identifier("claudeUsage")
    static let rootItem = NSToolbarItem.Identifier("sessionRoot")

    let toolbar = NSToolbar(identifier: "ManagerMainToolbar")
    let popup = NSPopUpButton(frame: .zero, pullsDown: false)
    let usageLabel = NSTextField(labelWithString: "")
    let rootPicker = RootPicker()
    private let coordinator = ModelCoordinator.shared

    override init() {
        super.init()
        popup.controlSize = .small
        popup.font = .systemFont(ofSize: 12)
        popup.target = self
        popup.action = #selector(choose(_:))
        popup.toolTip = "Claude profile or model for all terminals that don't have their own. "
            + "New `claude` sessions start with it; running sessions switch their main model when their prompt is idle."
        sync()
        coordinator.onGlobalChange = { [weak self] in self?.sync() }
        usageLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        usageLabel.textColor = .secondaryLabelColor
        syncUsage()
        coordinator.onUsageChange = { [weak self] in self?.syncUsage() }

        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = false
    }

    /// Rebuild from the current profiles and select the global choice.
    private func sync() {
        popup.menu = ModelMenu.build(profiles: coordinator.profiles, globalTitle: nil)
        ModelMenu.select(coordinator.global, in: popup)
    }

    private func syncUsage() {
        guard let usage = coordinator.usage else { usageLabel.stringValue = ""; return }
        usageLabel.stringValue = usage.summary
        usageLabel.toolTip = usage.details
    }

    @objc private func choose(_ sender: Any?) {
        guard let item = popup.selectedItem else { return }
        if item.tag == ModelMenu.editTag {
            ModelMenu.select(coordinator.global, in: popup)
            coordinator.onEditProfiles?()
        } else if let s = ModelMenu.selection(of: item) {
            coordinator.setGlobal(s)
        }
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [Self.rootItem, .flexibleSpace, Self.usageItem, Self.modelItem]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        if id == Self.rootItem {
            let item = NSToolbarItem(itemIdentifier: id)
            item.label = "Folder"
            item.paletteLabel = "Session Folder"
            item.view = rootPicker.popup
            return item
        }
        if id == Self.usageItem {
            let item = NSToolbarItem(itemIdentifier: id)
            item.label = "Usage"
            item.paletteLabel = "Claude Usage"
            item.view = usageLabel
            return item
        }
        guard id == Self.modelItem else { return nil }
        let item = NSToolbarItem(itemIdentifier: id)
        item.label = "Claude"
        item.paletteLabel = "Claude"
        item.toolTip = popup.toolTip
        item.view = popup
        return item
    }
}
