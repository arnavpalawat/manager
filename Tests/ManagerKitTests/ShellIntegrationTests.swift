import XCTest
@testable import ManagerKit

final class SessionRuntimeTests: XCTestCase {
    private var parent: URL!

    override func setUpWithError() throws {
        parent = FileManager.default.temporaryDirectory.appendingPathComponent("rt-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: parent) }

    func testPrepareCreatesOwnerOnlyDirsAndZshenv() throws {
        let rt = SessionRuntime(parent: parent, pid: 4242)
        try rt.prepare()
        let perms = try FileManager.default.attributesOfItem(atPath: rt.root.path)[.posixPermissions] as? Int
        XCTAssertEqual(perms, 0o700)
        let zshenv = try String(contentsOf: rt.zdotdir.appendingPathComponent(".zshenv"), encoding: .utf8)
        XCTAssertEqual(zshenv, ShellIntegration.zshenv)
        try rt.prepare() // idempotent
    }

    func testModelFileRoundTrip() throws {
        let rt = SessionRuntime(parent: parent, pid: 1)
        try rt.prepare()
        let id = UUID()
        try rt.writeLaunch(LaunchConfig(orchestrator: .named("sonnet")), for: id)
        XCTAssertEqual(try String(contentsOf: rt.modelFile(for: id), encoding: .utf8), "model=sonnet\n")
        try rt.writeLaunch(LaunchConfig(), for: id)
        XCTAssertEqual(try String(contentsOf: rt.modelFile(for: id), encoding: .utf8), "")
        rt.removePane(id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: rt.modelFile(for: id).path))
    }

    func testRemoveStaleKeepsLiveRuns() throws {
        let live = SessionRuntime(parent: parent, pid: 100), dead = SessionRuntime(parent: parent, pid: 200)
        try live.prepare(); try dead.prepare()
        let other = parent.appendingPathComponent("unrelated-200")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        SessionRuntime.removeStale(in: parent, isAlive: { $0 == 100 })
        XCTAssertTrue(FileManager.default.fileExists(atPath: live.root.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: dead.root.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: other.path))
    }
}

final class ShellIntegrationTests: XCTestCase {
    func testSupportsOnlyZsh() {
        XCTAssertTrue(ShellIntegration.supports(shell: "/bin/zsh"))
        XCTAssertTrue(ShellIntegration.supports(shell: "/opt/homebrew/bin/zsh"))
        XCTAssertFalse(ShellIntegration.supports(shell: "/bin/bash"))
        XCTAssertFalse(ShellIntegration.supports(shell: "/opt/homebrew/bin/fish"))
    }

    func testEnvironmentLayer() {
        let env = ShellIntegration.environment(userZDOTDIR: nil, zdotdir: "/rt/zsh", modelFile: "/rt/p.model")
        XCTAssertEqual(env["ZDOTDIR"], "/rt/zsh")
        XCTAssertEqual(env[ShellIntegration.modelFileKey], "/rt/p.model")
        // Present with a nil value: actively removes any stale inherited value.
        XCTAssertEqual(env[ShellIntegration.userZDOTDIRKey], .some(nil))

        let withUser = ShellIntegration.environment(userZDOTDIR: "/u/dots", zdotdir: "/rt/zsh", modelFile: "m")
        XCTAssertEqual(withUser[ShellIntegration.userZDOTDIRKey], "/u/dots")
        let ownDir = ShellIntegration.environment(userZDOTDIR: "/rt/zsh", zdotdir: "/rt/zsh", modelFile: "m")
        XCTAssertEqual(ownDir[ShellIntegration.userZDOTDIRKey], .some(nil))
    }

    func testEnvBuilderSessionLayer() {
        let env = EnvBuilder.build(base: ["STALE": "x", "A": "1"], global: ["A": "2"],
                                   session: ["STALE": nil, "A": "3", "TERM": "dumb"])
        XCTAssertFalse(env.contains { $0.hasPrefix("STALE=") })
        XCTAssertTrue(env.contains("A=3"))
        XCTAssertTrue(env.contains("TERM=xterm-256color")) // invariants still win
    }

    func testClaudeGetsUsageSettingsUnlessUserPassesTheirOwn() throws {
        let f = try fixture(userZDOTDIR: false, settings: true)
        defer { f.cleanup() }
        try f.rt.writeLaunch(LaunchConfig(orchestrator: .named("opus")), for: f.pane)
        let path = f.rt.claudeSettings.path
        var (_, out, _) = try runZsh(args: ["-i", "-c", "claude"], env: f.env)
        XCTAssertTrue(out.contains("ARGS:--model opus --settings \(path)\n"), out)
        (_, out, _) = try runZsh(args: ["-i", "-c", "claude --settings mine.json"], env: f.env)
        XCTAssertTrue(out.contains("ARGS:--model opus --settings mine.json\n"), out)
    }

    func testClaudeSettingsJSON() throws {
        let json = try XCTUnwrap(ShellIntegration.claudeSettings(statusLineScript: "/rt/statusline.sh"))
        let obj = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any]
        let sl = obj?["statusLine"] as? [String: String]
        XCTAssertEqual(sl?["type"], "command")
        XCTAssertEqual(sl?["command"], "'/rt/statusline.sh'")
        XCTAssertEqual(obj?.count, 1) // nothing else is overridden
        XCTAssertNil(ShellIntegration.claudeSettings(statusLineScript: "/a'b"))
    }

    func testStatusLineScriptSavesJSONAndAlwaysPrints() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("sl-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        let rt = SessionRuntime(parent: base, pid: 1)
        try rt.prepare()
        let pane = UUID()
        let env = [ShellIntegration.usageFileKey: rt.usageFile(for: pane).path,
                   ShellIntegration.statusFileKey: rt.statusFile(for: pane).path, "PATH": "/usr/bin:/bin"]
        let json = #"{"session_id":"s1","cost":{"total_cost_usd":0.5}}"#
        var out = try runScript(rt.statusLineScript.path, stdin: json, env: env)
        XCTAssertEqual(out, "Manager") // no status text yet: never empty
        XCTAssertEqual(try String(contentsOf: rt.usageFile(for: pane), encoding: .utf8), json)
        try rt.writeStatus("Max · 5h 54%", for: pane)
        out = try runScript(rt.statusLineScript.path, stdin: json, env: env)
        XCTAssertEqual(out, "Max · 5h 54%")
        rt.removePane(pane)
        XCTAssertFalse(FileManager.default.fileExists(atPath: rt.usageFile(for: pane).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: rt.statusFile(for: pane).path))
    }

    private func runScript(_ path: String, stdin: String, env: [String: String]) throws -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.environment = env
        let input = Pipe(), out = Pipe()
        p.standardInput = input
        p.standardOutput = out
        try p.run()
        input.fileHandleForWriting.write(Data(stdin.utf8))
        try input.fileHandleForWriting.close()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }

    func testAppendPathAppliesAfterSessionLayer() {
        let env = EnvBuilder.build(base: ["PATH": "/usr/bin"], global: [:],
                                   session: ["PATH": "/session/bin:/usr/bin"], appendPath: "/app/bin")
        XCTAssertTrue(env.contains("PATH=/session/bin:/usr/bin:/app/bin"), "\(env)")
        // Already present: not added twice.
        let again = EnvBuilder.build(base: [:], global: [:], session: ["PATH": "/app/bin:/x"], appendPath: "/app/bin")
        XCTAssertTrue(again.contains("PATH=/app/bin:/x"), "\(again)")
    }

    func testZshenvParses() throws {
        let (status, _, err) = try runZsh(args: ["-n", "-c", ShellIntegration.zshenv], env: [:])
        XCTAssertEqual(status, 0, err)
    }

    // MARK: End-to-end through a real zsh

    /// Fake HOME with the user's own startup files, a fake `claude` that prints its args,
    /// and the generated runtime. zsh is started exactly as TermPane would (ZDOTDIR → runtime).
    private func fixture(userZDOTDIR: Bool, settings: Bool = false) throws -> (env: [String: String], rt: SessionRuntime, pane: UUID, cleanup: () -> Void) {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("zi-\(UUID().uuidString)")
        let home = base.appendingPathComponent("home"), bin = base.appendingPathComponent("bin")
        let dots = userZDOTDIR ? base.appendingPathComponent("dots") : home
        for d in [home, bin, dots] { try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true) }
        try "export USER_ZSHENV=1\n".write(to: dots.appendingPathComponent(".zshenv"), atomically: true, encoding: .utf8)
        try "export USER_ZSHRC=1\n".write(to: dots.appendingPathComponent(".zshrc"), atomically: true, encoding: .utf8)
        let fake = bin.appendingPathComponent("claude")
        let script = "#!/bin/sh\necho \"ARGS:$*\"\n"
            + "echo \"ENV:sub=${CLAUDE_CODE_SUBAGENT_MODEL-unset} force=${CLAUDE_CODE_SUBAGENT_MODEL_FORCE-unset}\"\n"
            + "echo \"ENV:base=${ANTHROPIC_BASE_URL-unset}\"\n"
        try script.write(to: fake, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake.path)

        let rt = SessionRuntime(parent: base, pid: 1)
        try rt.prepare()
        let pane = UUID()
        var env = ["HOME": home.path, "PATH": bin.path + ":/usr/bin:/bin"]
        let layer = ShellIntegration.environment(userZDOTDIR: userZDOTDIR ? dots.path : nil,
                                                 zdotdir: rt.zdotdir.path, modelFile: rt.modelFile(for: pane).path,
                                                 usageFile: rt.usageFile(for: pane).path,
                                                 statusFile: rt.statusFile(for: pane).path,
                                                 settingsFile: settings ? rt.claudeSettings.path : nil)
        for (k, v) in layer { if let v { env[k] = v } }
        return (env, rt, pane, { try? FileManager.default.removeItem(at: base) })
    }

    private let probe = #"print -r -- "Z=${ZDOTDIR-unset} E=$USER_ZSHENV R=$USER_ZSHRC U=${MANAGER_USER_ZDOTDIR-unset}"; claude "#

    func testUserStartupFilesLoadAndModelIsPassed() throws {
        let f = try fixture(userZDOTDIR: false)
        defer { f.cleanup() }
        try f.rt.writeLaunch(LaunchConfig(orchestrator: .named("sonnet")), for: f.pane)
        let (status, out, err) = try runZsh(args: ["-i", "-c", probe + "mcp list"], env: f.env)
        XCTAssertEqual(status, 0, err)
        XCTAssertTrue(out.contains("Z=unset E=1 R=1 U=unset"), out)
        XCTAssertTrue(out.contains("ARGS:--model sonnet mcp list"), out)
    }

    func testUserZDOTDIRIsRestored() throws {
        let f = try fixture(userZDOTDIR: true)
        defer { f.cleanup() }
        try f.rt.writeLaunch(LaunchConfig(orchestrator: .named("opus")), for: f.pane)
        let (_, out, _) = try runZsh(args: ["-i", "-c", probe], env: f.env)
        let dots = f.env[ShellIntegration.userZDOTDIRKey]!
        XCTAssertTrue(out.contains("Z=\(dots) E=1 R=1 U=unset"), out)
        XCTAssertTrue(out.contains("ARGS:--model opus"), out)
    }

    func testModelChangeAppliesToNextLaunchInSameShell() throws {
        let f = try fixture(userZDOTDIR: false)
        defer { f.cleanup() }
        try f.rt.writeLaunch(LaunchConfig(orchestrator: .named("haiku")), for: f.pane)
        let file = f.rt.modelFile(for: f.pane).path
        // Same shell: launch, then the app rewrites the file, then launch again.
        let script = "claude; print -r -- model=fable > \(file); claude"
        let (_, out, _) = try runZsh(args: ["-i", "-c", script], env: f.env)
        XCTAssertTrue(out.contains("ARGS:--model haiku\n"), out)
        XCTAssertTrue(out.contains("ARGS:--model fable\n"), out)
    }

    func testDefaultAndExplicitFlagAndBadFileAddNoFlag() throws {
        let f = try fixture(userZDOTDIR: false)
        defer { f.cleanup() }
        let file = f.rt.modelFile(for: f.pane)
        try f.rt.writeLaunch(LaunchConfig(), for: f.pane)
        var (_, out, _) = try runZsh(args: ["-i", "-c", "claude -p hi"], env: f.env)
        XCTAssertTrue(out.contains("ARGS:-p hi"), out)

        try f.rt.writeLaunch(LaunchConfig(orchestrator: .named("sonnet")), for: f.pane)
        (_, out, _) = try runZsh(args: ["-i", "-c", "claude --model=opus; claude --model haiku"], env: f.env)
        XCTAssertTrue(out.contains("ARGS:--model=opus\n"), out)
        XCTAssertTrue(out.contains("ARGS:--model haiku\n"), out)

        try "model=x; rm -rf /tmp/nope\nsubagent=$(id)\nfallback=a,b,c,d\n".write(to: file, atomically: true, encoding: .utf8)
        (_, out, _) = try runZsh(args: ["-i", "-c", "claude"], env: f.env)
        XCTAssertTrue(out.contains("ARGS:\n"), out)
    }

    func testProfileSetsSubagentEnvAndFallback() throws {
        let f = try fixture(userZDOTDIR: false)
        defer { f.cleanup() }
        try f.rt.writeLaunch(LaunchConfig(orchestrator: .named("opus"), subagent: .named("haiku"),
                                          forceSubagent: true, fallback: ["sonnet", "haiku"]), for: f.pane)
        var (_, out, _) = try runZsh(args: ["-i", "-c", "claude -c"], env: f.env)
        XCTAssertTrue(out.contains("ARGS:--model opus --fallback-model sonnet,haiku -c\n"), out)
        XCTAssertTrue(out.contains("ENV:sub=haiku force=1"), out)

        try f.rt.writeLaunch(LaunchConfig(subagent: .named("sonnet")), for: f.pane)
        (_, out, _) = try runZsh(args: ["-i", "-c", "claude"], env: f.env)
        XCTAssertTrue(out.contains("ARGS:\n"), out)
        XCTAssertTrue(out.contains("ENV:sub=sonnet force=unset"), out)

        // Your own --fallback-model wins over the profile's.
        try f.rt.writeLaunch(LaunchConfig(fallback: ["haiku"]), for: f.pane)
        (_, out, _) = try runZsh(args: ["-i", "-c", "claude --fallback-model opus"], env: f.env)
        XCTAssertTrue(out.contains("ARGS:--fallback-model opus\n"), out)
    }

    // MARK: Gateway base URL

    func testGatewayBaseURLIsExportedAlongsideModelSubagentAndFallback() throws {
        let f = try fixture(userZDOTDIR: false)
        defer { f.cleanup() }
        let url = GatewayURLFixture.valid
        try f.rt.writeLaunch(LaunchConfig(orchestrator: .named("opus"), subagent: .named("haiku"), forceSubagent: true,
                                          fallback: ["sonnet", "haiku"], baseURL: url), for: f.pane)
        let (status, out, err) = try runZsh(args: ["-i", "-c", "claude -c"], env: f.env)
        XCTAssertEqual(status, 0, err)
        XCTAssertTrue(out.contains("ARGS:--model opus --fallback-model sonnet,haiku -c\n"), out)
        XCTAssertTrue(out.contains("ENV:sub=haiku force=1\n"), out)
        XCTAssertTrue(out.contains("ENV:base=\(url)\n"), out)
    }

    func testDirectLaunchExportsNoBaseURL() throws {
        let f = try fixture(userZDOTDIR: false)
        defer { f.cleanup() }
        try f.rt.writeLaunch(LaunchConfig(orchestrator: .named("opus")), for: f.pane)
        let (_, out, _) = try runZsh(args: ["-i", "-c", "claude"], env: f.env)
        XCTAssertTrue(out.contains("ARGS:--model opus\n"), out)
        XCTAssertTrue(out.contains("ENV:base=unset\n"), out)
    }

    func testValidPortEdgesAndUnknownKeysAreHandledByTheShell() throws {
        let f = try fixture(userZDOTDIR: false)
        defer { f.cleanup() }
        let file = f.rt.modelFile(for: f.pane)
        for url in GatewayURLFixture.validEdges {
            let contents = "future_key=anything at all\nbase_url=\(url)\nzzz=$(id)\n"
            try contents.write(to: file, atomically: true, encoding: .utf8)
            let (status, out, err) = try runZsh(args: ["-i", "-c", "claude"], env: f.env)
            XCTAssertEqual(status, 0, err)
            XCTAssertTrue(out.contains("ARGS:\n"), out)
            XCTAssertTrue(out.contains("ENV:base=\(url)\n"), out)
        }
    }

    /// Every hostile value is written straight into the launch file (bypassing the Swift check), so the
    /// zsh regex alone must refuse each one, including in a UTF-8 locale like a real terminal's.
    func testHostileBaseURLLinesExportNothingAndRunNothing() throws {
        let f = try fixture(userZDOTDIR: false)
        defer { f.cleanup() }
        let file = f.rt.modelFile(for: f.pane)
        let marker = file.deletingLastPathComponent().appendingPathComponent("pwned")
        var lines = GatewayURLFixture.hostile.map { "base_url=" + $0 }
        lines += ["base_url=\(GatewayURLFixture.valid)$(touch \(marker.path))",
                  "base_url=`touch \(marker.path)`", "base_url = \(GatewayURLFixture.valid)",
                  "BASE_URL=\(GatewayURLFixture.valid)", "base_url"]
        try (lines.joined(separator: "\n") + "\n").write(to: file, atomically: true, encoding: .utf8)
        for locale in ["C", "en_US.UTF-8"] {
            var env = f.env
            env["LANG"] = locale
            env["LC_ALL"] = locale
            let (status, out, err) = try runZsh(args: ["-i", "-c", "claude"], env: env)
            XCTAssertEqual(status, 0, err)
            XCTAssertTrue(out.contains("ARGS:\n"), out)
            XCTAssertTrue(out.contains("ENV:base=unset\n"), "\(locale): \(out)")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
    }

    func testUsersOwnBaseURLWinsOverTheGateway() throws {
        let f = try fixture(userZDOTDIR: false)
        defer { f.cleanup() }
        try f.rt.writeLaunch(LaunchConfig(orchestrator: .named("opus"), baseURL: GatewayURLFixture.valid), for: f.pane)
        var env = f.env
        env["ANTHROPIC_BASE_URL"] = "https://proxy.example.com/anthropic"
        let (_, out, _) = try runZsh(args: ["-i", "-c", "claude"], env: env)
        XCTAssertTrue(out.contains("ARGS:--model opus\n"), out)
        XCTAssertTrue(out.contains("ENV:base=https://proxy.example.com/anthropic\n"), out)
    }

    func testStaleManagerBaseURLIsReplacedOrRemoved() throws {
        let f = try fixture(userZDOTDIR: false)
        defer { f.cleanup() }
        var env = f.env
        env["ANTHROPIC_BASE_URL"] = GatewayURLFixture.otherPane
        try f.rt.writeLaunch(LaunchConfig(baseURL: GatewayURLFixture.valid), for: f.pane)
        var (_, out, _) = try runZsh(args: ["-i", "-c", "claude"], env: env)
        XCTAssertTrue(out.contains("ENV:base=\(GatewayURLFixture.valid)\n"), out)

        try f.rt.writeLaunch(LaunchConfig(orchestrator: .named("sonnet")), for: f.pane)
        (_, out, _) = try runZsh(args: ["-i", "-c", "claude -p hi"], env: env)
        XCTAssertTrue(out.contains("ARGS:--model sonnet -p hi\n"), out)
        XCTAssertTrue(out.contains("ENV:base=unset\n"), out)
    }

    private func runZsh(args: [String], env: [String: String]) throws -> (Int32, String, String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/zsh")
        p.arguments = args
        p.environment = env
        let out = Pipe(), err = Pipe()
        p.standardOutput = out
        p.standardError = err
        p.standardInput = FileHandle.nullDevice
        try p.run()
        let o = out.fileHandleForReading.readDataToEndOfFile()
        let e = err.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(decoding: o, as: UTF8.self), String(decoding: e, as: UTF8.self))
    }
}
