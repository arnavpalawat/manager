import AppKit
import ManagerKit

/// The route menu shared by the toolbar and every terminal's dropdown:
///
///     [Default · Work]        ← terminal dropdowns only
///     Direct
///     ROUTES    Work, Personal, …
///     Skip to Next Account    ← terminal dropdowns only
///     Edit Routes…
///     Accounts…
///
/// Items carry no action: the owning popup's action reads the selected item, as with
/// `ModelMenu`, so one menu works for both owners.
@MainActor
enum RouteMenu {
    static let defaultTag = -1
    static let editTag = -2
    static let accountsTag = -3
    static let skipTag = -4
    static let choiceTag = 1

    /// `defaultTitle` adds the "follow the app default" item; `servingPane` adds Skip to Next
    /// Account for that pane, enabled only while the gateway is serving it.
    static func build(routing: RoutingConfig, defaultTitle: String?, servingPane: PaneID?) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        if let defaultTitle {
            let d = NSMenuItem(title: defaultTitle, action: nil, keyEquivalent: "")
            d.tag = defaultTag
            d.toolTip = "Follow the toolbar's choice"
            menu.addItem(d)
            menu.addItem(.separator())
        }
        menu.addItem(item("Direct", .direct,
                          tip: "claude talks to Anthropic with this Mac's own login, no gateway"))
        // A header over nothing reads as broken; Edit Routes… below is how routes get made.
        if !routing.routes.isEmpty {
            menu.addItem(.sectionHeader(title: "Routes"))
            let tip = "Requests go to this route's accounts in order, moving on when one hits its limit"
            for r in routing.routes { menu.addItem(item(r.name, .route(r.id), tip: tip)) }
        }
        menu.addItem(.separator())
        if let servingPane {
            let skip = NSMenuItem(title: "Skip to Next Account", action: nil, keyEquivalent: "")
            skip.tag = skipTag
            skip.isEnabled = isServed(servingPane)
            let minutes = Int(GatewayController.skipInterval / 60)
            skip.toolTip = "Rest the account serving this terminal for \(minutes) minutes; "
                + "the next request goes to the next account in the route"
            menu.addItem(skip)
        }
        let edit = NSMenuItem(title: "Edit Routes…", action: nil, keyEquivalent: "")
        edit.tag = editTag
        menu.addItem(edit)
        let accounts = NSMenuItem(title: "Accounts…", action: nil, keyEquivalent: "")
        accounts.tag = accountsTag
        menu.addItem(accounts)
        return menu
    }

    private static func item(_ title: String, _ s: RouteSelection, tip: String) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        i.tag = choiceTag
        i.representedObject = s.storedValue
        i.toolTip = tip
        return i
    }

    /// Whether the gateway has served this pane on the route it is on now, which is what
    /// Skip to Next Account needs to know which account to rest.
    static func isServed(_ pane: PaneID) -> Bool {
        GatewayController.shared.servingText(for: pane) != nil
    }

    static func selection(of item: NSMenuItem) -> RouteSelection? {
        (item.representedObject as? String).flatMap(RouteSelection.init(storedValue:))
    }

    /// Select `s` in the popup; nil selects the "Default" item. A selection the menu doesn't
    /// list (a route deleted since) shows as Direct, which is what it resolves to.
    static func select(_ s: RouteSelection?, in popup: NSPopUpButton) {
        guard let s else { popup.selectItem(withTag: defaultTag); return }
        let target = popup.itemArray.contains { selection(of: $0) == s } ? s : .direct
        if let i = popup.itemArray.firstIndex(where: { selection(of: $0) == target }) { popup.selectItem(at: i) }
    }

    /// The collapsed popup's title: "Direct" or the route's name.
    static func title(for s: RouteSelection, routing: RoutingConfig) -> String {
        routing.displayName(s)
    }
}
