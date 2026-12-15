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

    /// Workspaces: switching saves the current layout and restores the target's. Destructive (replaces all tiles).
    static func workspaceChecks(_ main: MainSplitViewController) async {
        guard let ws = (NSApp.delegate as? AppDelegate)?.workspaces else { return check("workspace controller", false) }
        let tiles = main.tiles
        let repo = FileManager.default.currentDirectoryPath

        // Shape the current (repo) workspace: terminals + git tile.
        ws.open(repo)
        await step(0.8)
        tiles.splitRight(nil)
        tiles.toggleGitTile(nil)
        await step(1.0)
        let saved = tiles.snapshotLayout()
        check("snapshot records every tile", saved?.isValid == true && saved?.tree.leaves.count == tiles.panes.count)

        // Switch to another folder: a fresh single terminal there; old shells gone.
        let other = NSTemporaryDirectory() + "selftest-ws-\(getpid())"
        try? FileManager.default.createDirectory(atPath: other, withIntermediateDirectories: true)
        ws.open(other)
        await step(1.2)
        check("new workspace opens one terminal", tiles.panes.count == 1)
        check("its terminal starts in the folder", (tiles.panes.values.first as? TermPane)?.spec.cwd == other)
        check("previous workspace's shells are gone", childCount() == 1)
        check("explorer follows the workspace", main.explorer.tree.rootPath == other)

        // Back: the saved layout returns, same tile ids and kinds.
        ws.open(repo)
        await step(1.2)
        check("switching back restores the layout", tiles.tree == saved?.tree)
        check("restored git tile", tiles.gitPane != nil)
        check("restored terminals run shells", childCount() == (saved?.panes.values.filter { $0.kind == .terminal }.count ?? -1))

        // Persisted, most recent first.
        let onDisk = ws.store.load(WorkspaceList.self, from: WorkspaceController.file)
        check("workspaces.json lists both, most recent first", onDisk?.items.map(\.root).prefix(2) == [repo, other])

        // Template: capture the layout plus a running command, then apply it to another folder.
        if let term = tiles.focused.flatMap({ tiles.panes[$0] as? TermPane }) {
            term.terminalView.send(txt: "sleep 30\n")
            await waitFor(3) { term.foreground != nil }
        }
        let t = ws.saveTemplate(named: "selftest-template")
        let tplFile = ws.store.url(Template.fileName(for: "selftest-template"))
        check("template saved to templates/", FileManager.default.fileExists(atPath: tplFile.path))
        check("template stores folders relative to ${root}",
              t?.layout.panes.values.contains { $0.cwd?.hasPrefix(Template.rootToken) == true } == true)
        check("template captures the running command",
              t?.layout.panes.values.contains { $0.command == "sleep 30" && $0.autostart } == true)

        if let t {
            ws.open(other, layout: t.instantiate(root: other))
            await step(1.5)
            let terms = tiles.panes.values.compactMap { $0 as? TermPane }
            check("template recreates the tiles", tiles.panes.count == t.layout.panes.count && tiles.gitPane != nil)
            check("template expands ${root} to the new folder", terms.contains { $0.spec.cwd == other })
            await waitFor(3) { terms.contains { $0.foreground?.command == "sleep 30" } }
            check("template autostarts its command", terms.contains { $0.foreground?.command == "sleep 30" })
        }
        check("templates list includes it", ws.templates().contains { $0.name == "selftest-template" })

        // Launcher: shown without spawning shells; Skip opens home.
        tiles.deferFirstTerminal = true
        if let window = tiles.view.window { ws.showLauncher(over: window) }
        await step(0.3)
        check("launcher sheet is shown", ws.isLauncherVisible && tiles.view.window?.attachedSheet != nil)
        ws.dismissLauncher()
        await step(1.0)
        // Home was the adopted workspace at launch, so Skip restores its saved layout.
        check("Skip opens the home folder workspace", tiles.sessionRoot == NSHomeDirectory() && !tiles.panes.isEmpty)
        try? FileManager.default.removeItem(atPath: other)
    }

    /// Writes within the same second can keep the old mtime; force a distinct one.
    static func bumpModDate(_ url: URL) {
        try? FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(Double.random(in: 1...1000))],
                                               ofItemAtPath: url.path)
    }
}
