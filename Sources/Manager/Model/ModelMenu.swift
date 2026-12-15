import AppKit
import ManagerKit

/// The model menu shared by the toolbar and every terminal's dropdown:
///
///     [Global · Max]          ← terminal dropdowns only
///     PROFILES  Default, Max, …
///     MODELS    Fable, Opus, Sonnet, Haiku
///     Edit Profiles…
@MainActor
enum ModelMenu {
    static let globalTag = -1
    static let editTag = -2
    static let choiceTag = 1

    static func build(profiles: ProfileSet, globalTitle: String?) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        if let globalTitle {
            let g = NSMenuItem(title: globalTitle, action: nil, keyEquivalent: "")
            g.tag = globalTag
            g.toolTip = "Follow the toolbar's choice"
            menu.addItem(g)
            menu.addItem(.separator())
        }
        menu.addItem(.sectionHeader(title: "Profiles"))
        for p in profiles.profiles {
            menu.addItem(item(p.isDefault ? "Default ✎" : p.name, .profile(p.id), tip: summary(p)))
        }
        menu.addItem(.sectionHeader(title: "Models"))
        for m in ProfileSet.models {
            menu.addItem(item(ModelChoice.named(m).displayName, .model(m),
                              tip: "Main model only; subagents and fallback use Claude's defaults"))
        }
        menu.addItem(.separator())
        let edit = NSMenuItem(title: "Edit Profiles…", action: nil, keyEquivalent: "")
        edit.tag = editTag
        menu.addItem(edit)
        return menu
    }

    private static func item(_ title: String, _ s: ModelSelection, tip: String) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        i.tag = choiceTag
        i.representedObject = s.storedValue
        i.toolTip = tip
        return i
    }

    static func selection(of item: NSMenuItem) -> ModelSelection? {
        (item.representedObject as? String).flatMap(ModelSelection.init(storedValue:))
    }

    /// Select `s` in the popup; nil selects the "Global" item.
    static func select(_ s: ModelSelection?, in popup: NSPopUpButton) {
        guard let s else { popup.selectItem(withTag: globalTag); return }
        if let i = popup.itemArray.firstIndex(where: { selection(of: $0) == s }) { popup.selectItem(at: i) }
    }

    /// One line describing what a profile launches with.
    static func summary(_ p: ModelProfile) -> String {
        func name(_ c: ModelChoice) -> String { c.launchName.map { ModelChoice.named($0).displayName } ?? "Claude default" }
        var parts = ["Main: " + name(p.orchestrator), "Subagents: " + name(p.subagent) + (p.forceSubagent ? " (forced)" : "")]
        let fb = p.launchConfig.cleanFallback
        parts.append("Fallback: " + (fb.isEmpty ? "none" : fb.joined(separator: " → ")))
        return parts.joined(separator: " · ")
    }
}
