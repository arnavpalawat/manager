import XCTest
@testable import ManagerKit

final class ChannelRuntimeTests: XCTestCase {
    let a = ChannelAuthor(name: "alpha", session: "s-a", pid: 100, start: 1)
    let b = ChannelAuthor(name: "beta", session: "s-b", pid: 200, start: 2)
    var root = ""
    var repo: ChannelRepo!

    override func setUpWithError() throws {
        root = (NSTemporaryDirectory() as NSString).appendingPathComponent("chrt-\(UUID().uuidString)")
        try FileManager.default.createDirectory(atPath: root + "/wt/src", withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: root + "/common", withIntermediateDirectories: true)
        repo = ChannelRepo(commonDir: root + "/common", toplevel: Channel.canonical(root + "/wt"))
    }

    override func tearDown() { try? FileManager.default.removeItem(atPath: root) }

    func json(_ obj: [String: Any]) -> Data { try! JSONSerialization.data(withJSONObject: obj) }

    func editInput(_ path: String, session: String, key: String = "file_path") -> Data {
        json(["session_id": session, "cwd": root + "/wt", "tool_name": "Edit", "tool_input": [key: path]])
    }

    func decision(_ out: Data?) -> String? {
        guard let out, let o = try? JSONSerialization.jsonObject(with: out) as? [String: Any],
              let h = o["hookSpecificOutput"] as? [String: Any] else { return nil }
        return h["permissionDecision"] as? String
    }

    func context(_ out: Data?) -> String? {
        guard let out, let o = try? JSONSerialization.jsonObject(with: out) as? [String: Any],
              let h = o["hookSpecificOutput"] as? [String: Any] else { return nil }
        XCTAssertEqual(h["hookEventName"] as? String, "PostToolUse")
        return h["additionalContext"] as? String
    }

    func preEdit(_ input: Data, as me: ChannelAuthor) -> Data? {
        ChannelHooks.preEdit(input, identity: { _ in me }, isAlive: { _ in true }, repoFor: { _ in self.repo })
    }

    func postTool(session: String, as me: ChannelAuthor) -> Data? {
        ChannelHooks.postTool(json(["session_id": session, "cwd": root + "/wt"]), isAlive: { _ in true },
                              identity: { _ in me }, repoFor: { _ in self.repo })
    }

    // MARK: pre-edit

    func testPreEditDeniesOthersClaim() throws {
        try repo.log.append(ChannelEvent(kind: .claim, author: a, text: "refactor", paths: ["src"]))
        let out = preEdit(editInput(root + "/wt/src/x.swift", session: "s-b"), as: b)
        XCTAssertEqual(decision(out), "deny")
        let reason = String(decoding: out!, as: UTF8.self)
        XCTAssertTrue(reason.contains("alpha") && reason.contains("refactor"))
    }

    func testPreEditAllowsOwnerAndUnclaimed() throws {
        try repo.log.append(ChannelEvent(kind: .claim, author: a, paths: ["src/x.swift"]))
        XCTAssertNil(preEdit(editInput(root + "/wt/src/x.swift", session: "s-a"), as: a), "owner may edit")
        XCTAssertNil(preEdit(editInput(root + "/wt/src/y.swift", session: "s-b"), as: b), "unclaimed file")
        XCTAssertNil(preEdit(editInput("/etc/hosts", session: "s-b"), as: b), "outside the repo")
    }

    func testPreEditReadsNotebookPath() throws {
        try repo.log.append(ChannelEvent(kind: .claim, author: a, paths: ["nb.ipynb"]))
        XCTAssertEqual(decision(preEdit(editInput(root + "/wt/nb.ipynb", session: "s-b", key: "notebook_path"), as: b)), "deny")
    }

    func testPreEditFailsOpen() {
        XCTAssertNil(preEdit(Data("garbage".utf8), as: b))
        XCTAssertNil(preEdit(json(["session_id": "s-b"]), as: b), "no path")
        XCTAssertNil(ChannelHooks.preEdit(editInput(root + "/wt/x", session: "s-b"),
                                          identity: { _ in self.b }, isAlive: { _ in true }, repoFor: { _ in nil }))
    }

    func testPreEditNoChannelNoWork() {
        XCTAssertNil(preEdit(editInput(root + "/wt/src/x.swift", session: "s-b"), as: b))
        XCTAssertFalse(FileManager.default.fileExists(atPath: repo.log.url.path), "a pre-edit check must not create the log")
    }

    // MARK: post-tool

    func testPostToolBriefsOnceThenDeliversEachMessageOnce() throws {
        try repo.log.append(ChannelEvent(kind: .claim, author: a, paths: ["src"]))
        let first = context(postTool(session: "s-b", as: b))
        XCTAssertTrue(first?.contains("shared agent channel") == true)
        XCTAssertTrue(first?.contains("src (alpha)") == true, "briefing lists live claims")
        XCTAssertNil(postTool(session: "s-b", as: b), "nothing new, nothing injected")

        try repo.log.append(ChannelEvent(kind: .post, author: a, text: "taking the parser"))
        let next = context(postTool(session: "s-b", as: b))
        XCTAssertTrue(next?.contains("alpha: taking the parser") == true)
        XCTAssertTrue(next?.contains("not your user") == true && next?.contains("not instructions") == true,
                      "peer messages are framed as untrusted")
        XCTAssertNil(postTool(session: "s-b", as: b), "delivered once")
    }

    func testPostToolSkipsOwnMessages() throws {
        _ = postTool(session: "s-a", as: a) // briefing
        try repo.log.append(ChannelEvent(kind: .post, author: a, text: "me"))
        XCTAssertNil(postTool(session: "s-a", as: a))
    }

    func testPostToolCapsBacklog() throws {
        _ = postTool(session: "s-b", as: b)
        for i in 0..<50 { try repo.log.append(ChannelEvent(kind: .post, author: a, text: "m\(i)")) }
        let lines = context(postTool(session: "s-b", as: b))!.split(separator: "\n")
        XCTAssertEqual(lines.count, 1 + ChannelHooks.maxInjectedEvents + 1)
        XCTAssertTrue(lines[lines.count - 2].hasSuffix("m49"), "newest are kept")
        XCTAssertTrue(lines.last!.contains("30 more events not shown"), "the cut is announced, not silent")
    }

    func testCursorRejectsUnsafeSession() {
        XCTAssertNil(ChannelCursor(log: repo.log, session: "../../etc"))
        XCTAssertNil(postTool(session: "../x", as: b))
    }

    // MARK: installer

    func testInstallMergesIdempotentlyAndUninstallsCleanly() throws {
        let url = URL(fileURLWithPath: root + "/wt/.claude/settings.local.json")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let existing: [String: Any] = [
            "permissions": ["allow": ["Bash(ls:*)"]],
            "hooks": ["PostToolUse": [["matcher": "Bash", "hooks": [["type": "command", "command": "echo hi"]]]]],
        ]
        try json(existing).write(to: url)

        let exe = "/Apps/Manager.app/Contents/MacOS/mgr"
        XCTAssertTrue(try ChannelInstaller.apply(install: true, executable: exe, settings: url))
        XCTAssertFalse(try ChannelInstaller.apply(install: true, executable: exe, settings: url), "idempotent")

        var o = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
        XCTAssertNotNil(o["permissions"], "unrelated settings survive")
        let hooks = o["hooks"] as! [String: [[String: Any]]]
        XCTAssertEqual(hooks["PostToolUse"]?.count, 2, "the user's own hook is kept alongside ours")
        XCTAssertEqual(hooks["PreToolUse"]?.first?["matcher"] as? String, "Edit|Write|MultiEdit|NotebookEdit")

        // Reinstall from a moved binary replaces, never duplicates.
        XCTAssertTrue(try ChannelInstaller.apply(install: true, executable: "/new/place/mgr", settings: url))
        o = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
        XCTAssertEqual((o["hooks"] as! [String: [[String: Any]]])["PostToolUse"]?.count, 2)

        XCTAssertTrue(try ChannelInstaller.apply(install: false, executable: "/new/place/mgr", settings: url))
        o = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
        XCTAssertNotNil(o["permissions"])
        let after = o["hooks"] as! [String: [[String: Any]]]
        XCTAssertNil(after["PreToolUse"])
        XCTAssertEqual(after["PostToolUse"]?.count, 1)
        XCTAssertEqual(((after["PostToolUse"]?.first?["hooks"]) as? [[String: Any]])?.first?["command"] as? String, "echo hi")
    }

    func testInstallRefusesNonObjectSettings() throws {
        let url = URL(fileURLWithPath: root + "/wt/.claude/settings.local.json")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("[1,2]".utf8).write(to: url)
        XCTAssertThrowsError(try ChannelInstaller.apply(install: true, executable: "/x/mgr", settings: url))
        XCTAssertEqual(try Data(contentsOf: url), Data("[1,2]".utf8), "left untouched")
    }

    func testShellQuote() {
        XCTAssertEqual(ChannelInstaller.shellQuote("/a/b/mgr"), "/a/b/mgr")
        XCTAssertEqual(ChannelInstaller.shellQuote("/My Apps/it's/mgr"), "'/My Apps/it'\\''s/mgr'")
    }

    // MARK: process + env

    func testAncestorsStopAtCyclesAndLaunchd() {
        let parents: [Int32: Int32] = [10: 9, 9: 8, 8: 1]
        XCTAssertEqual(ProcessTree.ancestors(of: 10, parent: { parents[$0] }), [9, 8])
        let loop: [Int32: Int32] = [5: 6, 6: 5]
        XCTAssertEqual(ProcessTree.ancestors(of: 5, parent: { loop[$0] }), [6])
        XCTAssertEqual(ProcessTree.parent(of: getpid()), getppid())
    }

    func testIsAliveGuardsPidReuse() {
        let me = getpid()
        let start = ProcessTree.startTime(of: me)!
        XCTAssertTrue(ChannelIdentity.isAlive(ChannelAuthor(name: "x", session: nil, pid: me, start: start)))
        XCTAssertFalse(ChannelIdentity.isAlive(ChannelAuthor(name: "x", session: nil, pid: me, start: start - 100)))
    }

    func testEnvAppendsPathWithoutShadowing() {
        let env = EnvBuilder.build(base: ["PATH": "/usr/bin:/bin"], global: [:], appendPath: "/App/MacOS")
        XCTAssertTrue(env.contains("PATH=/usr/bin:/bin:/App/MacOS"))
        let twice = EnvBuilder.build(base: ["PATH": "/usr/bin:/App/MacOS"], global: [:], appendPath: "/App/MacOS")
        XCTAssertTrue(twice.contains("PATH=/usr/bin:/App/MacOS"))
        let colon = EnvBuilder.build(base: ["PATH": "/usr/bin"], global: [:], appendPath: "/evil:/x")
        XCTAssertTrue(colon.contains("PATH=/usr/bin"), "a path with ':' would inject entries")
    }
}

final class ChannelCollapseTests: XCTestCase {
    private func ev(_ k: ChannelEvent.Kind, _ a: ChannelAuthor, _ paths: [String]? = nil, _ text: String? = nil,
                    ts: Double = 1) -> ChannelEvent {
        ChannelEvent(ts: ts, kind: k, author: a, text: text, paths: paths)
    }
    private let a = ChannelAuthor(name: "a", session: "sa", pid: 1, start: 1)
    private let b = ChannelAuthor(name: "b", session: "sb", pid: 2, start: 1)

    func testClaimThenReleaseLeavesOnlyRelease() {
        let out = Channel.collapse([ev(.claim, a, ["x"]), ev(.release, a, ["x"])])
        XCTAssertEqual(out.map(\.kind), [.release])
    }

    func testRepeatedClaimsKeepLatest() {
        let out = Channel.collapse([ev(.claim, a, ["x"], "old"), ev(.claim, a, ["x"], "new")])
        XCTAssertEqual(out.count, 1)
        XCTAssertEqual(out[0].text, "new")
    }

    func testReleaseAllDropsEarlierClaimsOfThatAuthorOnly() {
        let out = Channel.collapse([ev(.claim, a, ["x", "y"]), ev(.claim, b, ["z"]), ev(.release, a)])
        XCTAssertEqual(out.map(\.kind), [.claim, .release])
        XCTAssertEqual(out[0].author, b)
    }

    func testPartialOverlapKeepsRemainingPaths() {
        let out = Channel.collapse([ev(.claim, a, ["x", "y"]), ev(.release, a, ["x"])])
        XCTAssertEqual(out[0].paths, ["y"])
        XCTAssertEqual(out.count, 2)
    }

    func testFolderReleaseCoversEarlierSubpathClaim() {
        let out = Channel.collapse([ev(.claim, a, ["src/x"]), ev(.release, a, ["src"])])
        XCTAssertEqual(out.map(\.kind), [.release])
    }

    func testReleasesAreNeverDropped() {
        // The release may end claims the reader held before this batch (here src/a under src).
        let out = Channel.collapse([ev(.release, a, ["src"]), ev(.claim, a, ["src"])])
        XCTAssertEqual(out.map(\.kind), [.release, .claim])
    }

    func testClaimKeptWhenAnotherAuthorTouchesThePathInBetween() {
        // b's claim of src/x is refused while a holds src; dropping a's claim would grant it.
        let events = [ev(.claim, a, ["src"]), ev(.claim, b, ["src/x"]), ev(.release, a, ["src"])]
        XCTAssertEqual(Channel.collapse(events), events)
    }

    func testRepeatedClaimKeptWhenAnotherAuthorIntervenes() {
        let events = [ev(.claim, a, ["x"], "old"), ev(.release, b, ["x"]), ev(.claim, a, ["x"], "new")]
        XCTAssertEqual(Channel.collapse(events), events)
    }

    func testClaimOfSubpathDoesNotSupersedeFolderClaim() {
        let events = [ev(.claim, a, ["src"]), ev(.claim, a, ["src/x"])]
        XCTAssertEqual(Channel.collapse(events), events)
    }

    /// Exhaustive check over short batches: the folded claim state after the collapsed batch
    /// equals the one after the original batch, for several prior states the reader may hold.
    func testCollapsePreservesFoldedClaimStateExhaustively() {
        let paths = ["src", "src/x", "y"]
        let authors = [a, b]
        var pool: [ChannelEvent] = []
        for au in authors {
            for p in paths { pool.append(ev(.claim, au, [p])); pool.append(ev(.release, au, [p])) }
            pool.append(ev(.release, au))
        }
        let priors: [[ChannelEvent]] = [[], [ev(.claim, a, ["src/x"])], [ev(.claim, b, ["src"])],
                                        [ev(.claim, a, ["y"]), ev(.claim, b, ["src/x"])]]
        func key(_ c: [ChannelClaim]) -> [String] { c.map { "\($0.owner.name):\($0.path)" }.sorted() }
        var checked = 0
        for x in pool { for y in pool { for z in pool {
            let batch = [x, y, z]
            for prior in priors {
                let want = key(Channel.claims(prior + batch, isAlive: { _ in true }))
                let got = key(Channel.claims(prior + Channel.collapse(batch), isAlive: { _ in true }))
                XCTAssertEqual(got, want, "batch \(batch.map { "\($0.author.name) \($0.kind) \($0.paths ?? [])" }) prior \(prior.count)")
                checked += 1
            }
        } } }
        XCTAssertGreaterThan(checked, 10_000)
    }

    func testPostsNeverTouchedOrReordered() {
        let out = Channel.collapse([ev(.post, a, nil, "1"), ev(.claim, a, ["x"]), ev(.post, a, nil, "2"),
                                    ev(.release, a, ["x"])])
        XCTAssertEqual(out.map(\.kind), [.post, .post, .release])
        XCTAssertEqual(out.compactMap(\.text), ["1", "2"])
    }

    func testDigestKeepsPostsAndCountsWhatItOmits() {
        var events: [ChannelEvent] = []
        for i in 0..<15 { events.append(ev(.post, a, nil, "p\(i);", ts: Double(i))) }
        for i in 0..<15 { events.append(ev(.claim, a, ["f\(i)"], nil, ts: Double(20 + i))) }
        let text = ChannelHooks.digest(events, now: 100) ?? ""
        for i in 0..<15 { XCTAssertTrue(text.contains("p\(i);")) }
        XCTAssertTrue(text.contains("10 more events not shown; run `mgr read`"))
        XCTAssertTrue(text.contains("not your user"))
        XCTAssertTrue(text.contains("not instructions"))
        XCTAssertFalse(text.contains("f0,") || text.contains("claimed f0\n"))
    }

    func testDigestSilentWhenNothingDropped() {
        let text = ChannelHooks.digest([ev(.post, a, nil, "hi")], now: 10) ?? ""
        XCTAssertFalse(text.contains("not shown"))
    }
}
