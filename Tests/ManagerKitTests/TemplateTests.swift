import XCTest
@testable import ManagerKit

final class TemplateTests: XCTestCase {
    let a = UUID(), b = UUID(), c = UUID()

    var live: SavedLayout {
        SavedLayout(
            tree: .split(axis: .horizontal, ratio: 0.5, first: .leaf(a),
                         second: .split(axis: .vertical, ratio: 0.5, first: .leaf(b), second: .leaf(c))),
            panes: [a.uuidString: PaneSpec(kind: .terminal, cwd: "/work/app", command: "npm run dev", autostart: true),
                    b.uuidString: PaneSpec(kind: .terminal, cwd: "/work/app/api"),
                    c.uuidString: PaneSpec(kind: .terminal, cwd: "/elsewhere")])
    }

    func testMakeRelativizesInsideRootOnly() {
        let t = Template.make(name: "web", from: live, root: "/work/app/")
        XCTAssertEqual(t.layout.panes[a.uuidString]?.cwd, "${root}")
        XCTAssertEqual(t.layout.panes[b.uuidString]?.cwd, "${root}/api")
        XCTAssertEqual(t.layout.panes[c.uuidString]?.cwd, "/elsewhere")
        XCTAssertEqual(t.layout.panes[a.uuidString]?.command, "npm run dev")
    }

    func testSiblingWithSamePrefixIsNotRelativized() {
        var l = live
        l.panes[b.uuidString]?.cwd = "/work/app-old"
        XCTAssertEqual(Template.make(name: "x", from: l, root: "/work/app").layout.panes[b.uuidString]?.cwd, "/work/app-old")
    }

    func testInstantiateExpandsRootWithFreshIDs() {
        let t = Template.make(name: "web", from: live, root: "/work/app")
        let l = t.instantiate(root: "/other/proj")
        XCTAssertTrue(l.isValid)
        XCTAssertTrue(Set(l.tree.leaves).isDisjoint(with: [a, b, c]))
        let cwds = l.tree.leaves.compactMap { l.spec(for: $0)?.cwd }
        XCTAssertEqual(cwds, ["/other/proj", "/other/proj/api", "/elsewhere"])
        XCTAssertEqual(l.spec(for: l.tree.leaves[0])?.autostart, true)
    }

    func testHandWrittenTemplate() throws {
        let json = """
        {"name":"api","layout":{"tree":{"leaf":{"_0":"\(a.uuidString)"}},
         "panes":{"\(a.uuidString)":{"kind":"terminal","cwd":"~/x","command":"make dev"}}}}
        """
        let t = try JSONDecoder().decode(Template.self, from: Data(json.utf8))
        let l = t.instantiate(root: "/r")
        let spec = l.spec(for: l.tree.leaves[0])
        XCTAssertEqual(spec?.cwd, NSHomeDirectory() + "/x")
        XCTAssertEqual(spec?.autostart, true)
    }

    func testFileNameIsSafe() {
        XCTAssertEqual(Template.fileName(for: "../../etc/passwd"), "templates/-..-etc-passwd.json")
        XCTAssertEqual(Template.fileName(for: "  "), "templates/template.json")
        XCTAssertEqual(Template.fileName(for: "Web App"), "templates/Web App.json")
    }

    func testStoreSkipsBrokenFilesAndSorts() throws {
        let store = JSONStore(directory: FileManager.default.temporaryDirectory.appendingPathComponent("tpl-\(UUID())"))
        defer { try? FileManager.default.removeItem(at: store.directory) }
        try store.saveTemplate(Template.make(name: "zeta", from: live, root: "/work/app"))
        try store.saveTemplate(Template.make(name: "Alpha", from: live, root: "/work/app"))
        try Data("not json".utf8).write(to: store.url("templates/broken.json"))
        XCTAssertEqual(store.loadTemplates().map(\.name), ["Alpha", "zeta"])
    }

    /// The template and config examples in README.md must actually load.
    func testReadmeExamplesDecode() throws {
        let readme = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../README.md").standardizedFileURL
        let text = try String(contentsOf: readme, encoding: .utf8)
        let blocks = text.components(separatedBy: "```json\n").dropFirst().map { $0.components(separatedBy: "```")[0] }
        let template = try XCTUnwrap(blocks.first { $0.contains("\"layout\"") })
        let t = try JSONDecoder().decode(Template.self, from: Data(template.utf8))
        XCTAssertTrue(t.layout.isValid)
        let l = t.instantiate(root: "/r")
        XCTAssertEqual(l.tree.leaves.compactMap { l.spec(for: $0)?.kind }, [.terminal, .git])
        XCTAssertEqual(l.spec(for: l.tree.leaves[0])?.autostart, true)
        let config = try XCTUnwrap(blocks.first { $0.contains("\"scrollbackLines\"") })
        XCTAssertEqual(try JSONDecoder().decode(AppConfig.self, from: Data(config.utf8)).env["EDITOR"], "code -w")
    }

    func testShellCommand() {
        XCTAssertEqual(ProcArgs.shellCommand(["/usr/local/bin/node", "/usr/local/bin/npm", "run", "dev"]), "npm run dev")
        XCTAssertEqual(ProcArgs.shellCommand(["node", "server.js"]), "node server.js")
        XCTAssertEqual(ProcArgs.shellCommand(["/bin/echo", "hello world", "it's"]), #"echo 'hello world' 'it'\''s'"#)
        XCTAssertEqual(ProcArgs.shellCommand(["/opt/homebrew/bin/cargo", "watch", "-x", "test"]), "cargo watch -x test")
    }
}
