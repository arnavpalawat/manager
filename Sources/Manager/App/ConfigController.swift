import AppKit
import ManagerKit

/// Owns `config.json`: loads it at launch, re-reads it when the app is re-activated
/// and the file changed (one stat call, no watcher), and applies it.
/// Changes apply to terminals opened afterwards; running shells keep their environment.
final class ConfigController {
    let store: JSONStore
    private(set) var config = AppConfig()
    private(set) var lastError: String?
    private var loadedModDate: Date?

    /// Called on main after (re)loading.
    var onApply: ((AppConfig, String?) -> Void)?

    init(store: JSONStore) { self.store = store }

    private var hasGoodConfig = false

    func load() {
        let (c, err) = store.loadConfig()
        loadedModDate = store.modificationDate("config.json")
        lastError = err
        // A typo while editing must not wipe working settings: keep the last good config.
        if err == nil || !hasGoodConfig { config = c }
        if err == nil { hasGoodConfig = true }
        onApply?(config, err)
    }

    /// Cheap check for edits made while the app was in the background.
    func reloadIfChanged() {
        let mod = store.modificationDate("config.json")
        if mod != loadedModDate { load() }
    }

    /// Open the config in VS Code if installed, otherwise the default editor for text.
    @objc func editConfig(_ sender: Any?) {
        if config == AppConfig(), !FileManager.default.fileExists(atPath: store.url("config.json").path) { load() }
        let path = store.url("config.json").path
        if VSCode.appURL != nil {
            VSCode.open(path)
        } else {
            NSWorkspace.shared.open([URL(fileURLWithPath: path)],
                                    withApplicationAt: URL(fileURLWithPath: "/System/Applications/TextEdit.app"),
                                    configuration: NSWorkspace.OpenConfiguration())
        }
    }
}
