import AppKit
import ManagerKit

/// Self-test checks for config, workspaces and templates. Uses the throwaway test store.
extension SelfTest {
    static func configChecks(_ tiles: TilesViewController) async {
        guard let config = (NSApp.delegate as? AppDelegate)?.config else { return check("config controller", false) }
        check("test run uses a throwaway store, not ~/Library", !config.store.directory.path.contains("Application Support"))
        check("first run writes a default config.json", FileManager.default.fileExists(atPath: config.store.url("config.json").path))

        // Edit the file "in the background", then re-activate.
        let body = #"{ "env": { "MANAGER_SELFTEST_VAR": "hello-from-config" } }"#
        try? Data(body.utf8).write(to: config.store.url("config.json"))
        bumpModDate(config.store.url("config.json"))
        config.reloadIfChanged()
        check("edited config reloads on activation", tiles.globalEnv["MANAGER_SELFTEST_VAR"] == "hello-from-config")

        // New terminals get the global env.
        tiles.splitDown(nil)
        await step(1.0)
        let out = NSTemporaryDirectory() + "selftest-env-\(getpid()).txt"
        (tiles.panes[tiles.focused!] as? TermPane)?.terminalView.send(txt: "echo \"$MANAGER_SELFTEST_VAR\" > '\(out)'\n")
        await waitFor(4) { FileManager.default.fileExists(atPath: out) }
        let got = (try? String(contentsOfFile: out, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
        check("global env reaches a new terminal", got == "hello-from-config")
        try? FileManager.default.removeItem(atPath: out)
        tiles.closePane(nil)

        // A broken edit keeps the last good settings and surfaces an error.
        try? Data(#"{ "env": { "MANAGER_SELFTEST_VAR": }"#.utf8).write(to: config.store.url("config.json"))
        bumpModDate(config.store.url("config.json"))
        config.reloadIfChanged()
        check("invalid config keeps last good env", tiles.globalEnv["MANAGER_SELFTEST_VAR"] == "hello-from-config")
        check("invalid config shows an error", tiles.view.window?.subtitle.isEmpty == false)
        try? Data("{}".utf8).write(to: config.store.url("config.json"))
        bumpModDate(config.store.url("config.json"))
        config.reloadIfChanged()
        check("fixed config clears the error", tiles.view.window?.subtitle.isEmpty == true)
    }

    /// Writes within the same second can keep the old mtime; force a distinct one.
    static func bumpModDate(_ url: URL) {
        try? FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(Double.random(in: 1...1000))],
                                               ofItemAtPath: url.path)
    }
}
