import AppKit
import ManagerKit

/// Window toolbar: the session-folder picker (top left, in place of the title) and the global
/// Claude profile/model dropdown, which every terminal without its own choice follows.
@MainActor
final class MainToolbar: NSObject, NSToolbarDelegate {
    static let modelItem = NSToolbarItem.Identifier("claudeModel")
    static let usageItem = NSToolbarItem.Identifier("claudeUsage")
    static let rootItem = NSToolbarItem.Identifier("sessionRoot")
    static let routeItem = NSToolbarItem.Identifier("claudeRoute")

    let toolbar = NSToolbar(identifier: "ManagerMainToolbar")
    let popup = NSPopUpButton(frame: .zero, pullsDown: false)
    let usageLabel = NSTextField(labelWithString: "")
    let rootPicker = RootPicker()
    /// The app-default account route, which every terminal without its own route follows.
    let routePopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let coordinator = ModelCoordinator.shared
    /// What the route menu was last built from; the gateway's change notification also fires
    /// for usage and cooldowns, which this menu doesn't show.
    private var routeShown: RoutingConfig?
    private var gatewayObserver: NSObjectProtocol?

    override init() {
        super.init()
        routePopup.controlSize = .small
        routePopup.font = .systemFont(ofSize: 12)
        routePopup.target = self
        routePopup.action = #selector(chooseRoute(_:))
        routePopup.toolTip = "Which accounts serve Claude Code in terminals that don't pick their own"
        syncRoute()
        gatewayObserver = NotificationCenter.default.addObserver(
            forName: GatewayController.didChange, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.syncRoute() }
        }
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

    deinit {
        if let gatewayObserver { NotificationCenter.default.removeObserver(gatewayObserver) }
    }

    /// Rebuild the route menu when the routes or the default changed, and select the default.
    private func syncRoute() {
        let routing = GatewayController.shared.routing
        guard routing != routeShown else { return }
        routeShown = routing
        routePopup.menu = RouteMenu.build(routing: routing, defaultTitle: nil, servingPane: nil)
        RouteMenu.select(routing.defaultSelection, in: routePopup)
    }

    @objc private func chooseRoute(_ sender: Any?) {
        guard let item = routePopup.selectedItem else { return }
        let gateway = GatewayController.shared
        switch item.tag {
        case RouteMenu.editTag:
            RouteMenu.select(gateway.routing.defaultSelection, in: routePopup)
            gateway.onEditRoutes?()
        case RouteMenu.accountsTag:
            RouteMenu.select(gateway.routing.defaultSelection, in: routePopup)
            gateway.onShowAccounts?()
        default:
            if let s = RouteMenu.selection(of: item) { gateway.setDefault(s) }
        }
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
        [Self.rootItem, .flexibleSpace, Self.usageItem, Self.routeItem, Self.modelItem]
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
        if id == Self.routeItem {
            let item = NSToolbarItem(itemIdentifier: id)
            item.label = "Route"
            item.paletteLabel = "Route"
            item.toolTip = routePopup.toolTip
            item.view = routePopup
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
