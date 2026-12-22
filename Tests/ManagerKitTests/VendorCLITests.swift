import XCTest
@testable import ManagerKit

final class VendorCLITests: XCTestCase {
    private let home = "/Users/someone"
    private var root: URL!

    override func setUp() {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("vendorcli-\(UUID().uuidString)")
    }

    override func tearDown() { try? FileManager.default.removeItem(at: root) }

    private var paths: AccountPaths { AccountPaths(root: root) }

    // MARK: Finding the executable

    func testCandidatesListFixedFoldersThenPathThenClaudeLocal() {
        let got = VendorCLI.candidates(.claude, home: home, path: "/usr/bin:relative/bin::/opt/homebrew/bin:/bin",
                                       listDirectory: { _ in XCTFail("only gemini lists nvm"); return [] })
        XCTAssertEqual(got, [
            "/opt/homebrew/bin/claude", "/usr/local/bin/claude", "/Users/someone/.local/bin/claude",
            "/Users/someone/.npm-global/bin/claude", "/usr/bin/claude", "/bin/claude",
            "/Users/someone/.claude/local/claude",
        ])
    }

    func testCodexCandidatesEndWithTheChatGPTAppBundles() {
        let got = VendorCLI.candidates(.codex, home: home, path: "")
        XCTAssertEqual(Array(got.suffix(2)), [
            "/Applications/ChatGPT.app/Contents/Resources/codex-cli/bin/codex",
            "/Users/someone/Applications/ChatGPT.app/Contents/Resources/codex-cli/bin/codex",
        ])
        XCTAssertFalse(got.contains { $0.contains(".claude/local") })
    }

    func testGeminiCandidatesIncludeNvmVersionsNewestFirstAndIgnoreOddNames() {
        var listed: [String] = []
        let got = VendorCLI.candidates(.gemini, home: home, path: "", listDirectory: { dir in
            listed.append(dir)
            return ["v18.19.1", "v20.9.0", "garbage", "../../etc", "v20.11.0", "v4.2", "v1.2.3.4.5", "v20.x",
                    ".DS_Store"]
        })
        XCTAssertEqual(listed, ["/Users/someone/.nvm/versions/node"])
        XCTAssertEqual(Array(got.suffix(4)), [
            "/Users/someone/.nvm/versions/node/v20.11.0/bin/gemini",
            "/Users/someone/.nvm/versions/node/v20.9.0/bin/gemini",
            "/Users/someone/.nvm/versions/node/v18.19.1/bin/gemini",
            "/Users/someone/.nvm/versions/node/v4.2/bin/gemini",
        ])
    }

    func testCandidatesDropDuplicatesAndHomeFoldersWhenHomeIsNotAbsolute() {
        let got = VendorCLI.candidates(.claude, home: "relative", path: "/usr/local/bin:/usr/bin")
        XCTAssertEqual(got, ["/opt/homebrew/bin/claude", "/usr/local/bin/claude", "/usr/bin/claude"])
    }

    func testCandidatesSkipPathEntriesWithControlCharacters() {
        let got = VendorCLI.candidates(.claude, home: home, path: "/evil\n/bin:/ok/bin")
        XCTAssertFalse(got.contains { $0.contains("\n") })
        XCTAssertTrue(got.contains("/ok/bin/claude"))
    }

    func testFindReturnsTheFirstExecutableCandidate() {
        let present: Set = ["/usr/bin/claude", "/Users/someone/.local/bin/claude"]
        XCTAssertEqual(VendorCLI.find(.claude, home: home, path: "/usr/bin", isExecutable: present.contains),
                       "/Users/someone/.local/bin/claude")
        XCTAssertNil(VendorCLI.find(.claude, home: home, path: "/usr/bin", isExecutable: { _ in false }))
    }

    func testFindLocatesCodexInsideTheChatGPTApp() {
        let bundled = "/Applications/ChatGPT.app/Contents/Resources/codex-cli/bin/codex"
        XCTAssertEqual(VendorCLI.find(.codex, home: home, path: "/usr/bin", isExecutable: { $0 == bundled }), bundled)
    }

    func testFindLocatesGeminiInTheNewestNvmVersion() {
        let found = VendorCLI.find(.gemini, home: home, path: "",
                                   isExecutable: { $0.hasSuffix("/bin/gemini") && $0.contains("nvm") },
                                   listDirectory: { _ in ["v18.0.0", "v22.1.0"] })
        XCTAssertEqual(found, "/Users/someone/.nvm/versions/node/v22.1.0/bin/gemini")
    }

    func testDefaultExecutableCheckRejectsDirectories() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        XCTAssertFalse(VendorCLI.isExecutableFile(root.path))
        let script = root.appendingPathComponent("claude")
        try Data("#!/bin/sh\n".utf8).write(to: script)
        XCTAssertFalse(VendorCLI.isExecutableFile(script.path))
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        XCTAssertTrue(VendorCLI.isExecutableFile(script.path))
    }

    func testToolForEachVendor() {
        XCTAssertEqual(VendorCLI.Tool(vendor: .claude), .claude)
        XCTAssertEqual(VendorCLI.Tool(vendor: .openai), .codex)
        XCTAssertEqual(VendorCLI.Tool(vendor: .gemini), .gemini)
    }

    // MARK: Login plans

    func testClaudePlanRunsSetupTokenWithAnthropicVariablesUnset() throws {
        let account = Account(vendor: .claude, kind: .subscription, label: "Work")
        let exe = "/opt/homebrew/bin/claude"
        let plan = try XCTUnwrap(VendorCLI.loginPlan(for: account, paths: paths, executable: exe))
        XCTAssertEqual(plan.executable, "/opt/homebrew/bin/claude")
        XCTAssertEqual(plan.arguments, ["setup-token"])
        let unset: [String: String?] = ["ANTHROPIC_API_KEY": nil, "ANTHROPIC_AUTH_TOKEN": nil,
                                        "ANTHROPIC_BASE_URL": nil, "CLAUDE_CODE_OAUTH_TOKEN": nil]
        XCTAssertEqual(plan.environment, unset)
        XCTAssertEqual(plan.environment.count, 4)
        XCTAssertFalse(plan.note.isEmpty)
    }

    func testCodexPlanUsesTheAccountsOwnHomeAndFileStore() throws {
        let account = Account(vendor: .openai, kind: .subscription, label: "Plus")
        let plan = try XCTUnwrap(VendorCLI.loginPlan(for: account, paths: paths, executable: "/usr/local/bin/codex"))
        XCTAssertEqual(plan.arguments, ["login", "-c", "cli_auth_credentials_store=file"])
        XCTAssertEqual(plan.environment, ["CODEX_HOME": paths.codexHome(for: account.id).path])
        XCTAssertTrue(plan.environment["CODEX_HOME"]!!.contains(account.id.uuidString))
        XCTAssertTrue(plan.note.contains("one Codex login"))
    }

    func testGeminiPlanSetsCodeAssistModeAndUnsetsKeysAndStorageOverrides() throws {
        let account = Account(vendor: .gemini, kind: .subscription, label: "G", projectID: "my-proj-123")
        let plan = try XCTUnwrap(VendorCLI.loginPlan(for: account, paths: paths, executable: "/usr/local/bin/gemini"))
        XCTAssertEqual(plan.arguments, ["-p", "Reply with the single word ok"])
        let expected: [String: String?] = [
            "GEMINI_CLI_HOME": paths.geminiHome(for: account.id).path, "GOOGLE_GENAI_USE_GCA": "true",
            "GOOGLE_CLOUD_PROJECT": "my-proj-123",
            "GEMINI_FORCE_ENCRYPTED_FILE_STORAGE": nil, "GEMINI_FORCE_FILE_STORAGE": nil,
            "GEMINI_API_KEY": nil, "GOOGLE_API_KEY": nil,
        ]
        XCTAssertEqual(plan.environment, expected)
        XCTAssertEqual(plan.environment.count, 7)
    }

    func testGeminiPlanWithoutProjectUnsetsTheProjectVariable() throws {
        for project in [nil, ""] as [String?] {
            let account = Account(vendor: .gemini, kind: .subscription, label: "G", projectID: project)
            let plan = try XCTUnwrap(VendorCLI.loginPlan(for: account, paths: paths, executable: "/bin/gemini"))
            XCTAssertEqual(plan.environment["GOOGLE_CLOUD_PROJECT"], .some(nil))
        }
    }

    func testGeminiPlanRefusesHostileProjectIDs() {
        for project in ["a b", "x;rm -rf ~", "p\nq", "$(id)", "p'q", String(repeating: "a", count: 101)] {
            let account = Account(vendor: .gemini, kind: .subscription, label: "G", projectID: project)
            XCTAssertNil(VendorCLI.loginPlan(for: account, paths: paths, executable: "/bin/gemini"), project)
        }
        let legacy = Account(vendor: .gemini, kind: .subscription, label: "G", projectID: "example.com:my-proj")
        XCTAssertNotNil(VendorCLI.loginPlan(for: legacy, paths: paths, executable: "/bin/gemini"))
    }

    func testAPIKeyAccountsHaveNoLogin() {
        for vendor in Vendor.allCases {
            let account = Account(vendor: vendor, kind: .apiKey, label: "Key")
            XCTAssertNil(VendorCLI.loginPlan(for: account, paths: paths, executable: "/usr/local/bin/x"))
        }
    }

    func testPlansRefuseRelativeOrControlCharacterExecutables() {
        let account = Account(vendor: .claude, kind: .subscription, label: "Work")
        for exe in ["", "claude", "./claude", "bin/claude", "/usr/bin/claude\n--evil", "/usr/bin/cl\0aude",
                    "/usr/bin/claude\r"] {
            XCTAssertNil(VendorCLI.loginPlan(for: account, paths: paths, executable: exe), exe.debugDescription)
        }
    }

    func testPlansRefuseAnAccountRootWithControlCharacters() {
        let hostile = AccountPaths(root: URL(fileURLWithPath: "/tmp/a\nb"))
        let account = Account(vendor: .openai, kind: .subscription, label: "Plus")
        XCTAssertNil(VendorCLI.loginPlan(for: account, paths: hostile, executable: "/bin/codex"))
    }

    // MARK: Command line

    func testCommandLineQuotesSpacesAndSingleQuotes() {
        let plan = VendorCLI.LoginPlan(executable: "/Users/o'brien/My Tools/gemini",
                                       arguments: ["-p", "Reply with the single word ok", "it's"],
                                       environment: ["B_HOME": "/x y/z", "A_KEY": nil, "C": "plain"], note: "n")
        XCTAssertEqual(VendorCLI.commandLine(plan),
                       "env -u A_KEY 'B_HOME=/x y/z' C=plain '/Users/o'\\''brien/My Tools/gemini' -p "
                       + "'Reply with the single word ok' 'it'\\''s'")
    }

    func testCommandLineWithoutEnvironmentAndQuotesEmptyWords() {
        let plan = VendorCLI.LoginPlan(executable: "/bin/claude", arguments: ["", "$(id)"], environment: [:], note: "")
        XCTAssertEqual(VendorCLI.commandLine(plan), "/bin/claude '' '$(id)'")
    }

    // MARK: Token capture

    private let token = "sk-ant-oat01-" + String(repeating: "Ab3_-x", count: 15) + "AA"

    func testCapturesATokenFromPlainOutput() {
        let out = "Opening browser…\r\n\r\nYour OAuth token (valid for 1 year):\r\n\r\n\(token)\r\n\r\n"
            + "Store this token securely.\r\nUse it with: export CLAUDE_CODE_OAUTH_TOKEN=<token>\r\n"
        XCTAssertEqual(SetupTokenCapture.token(in: out), token)
    }

    func testCapturesATokenSurroundedByColourCodesAndCursorMovement() {
        let out = "\u{1B}]0;claude\u{07}\u{1B}[?25l\u{1B}[2K\u{1B}[1A\u{1B}[2K\u{1B}[G✓ Token created\n"
            + "\u{1B}[1m\u{1B}[38;2;255;153;51m\(token)\u{1B}[39m\u{1B}[22m\u{1B}[3;1H\u{1B}(BStore it\u{1B}[?25h"
        XCTAssertEqual(SetupTokenCapture.token(in: out), token)
    }

    func testCursorForwardIsNotGluedOntoTheToken() {
        let out = "\(token)\u{1B}[1Cnext"
        XCTAssertEqual(SetupTokenCapture.token(in: out), token)
    }

    func testCapturesATokenWrappedAcrossTwoLines() {
        let cut = token.index(token.startIndex, offsetBy: 60)
        let out = "Token:\n\n" + token[..<cut] + "\n" + token[cut...] + "\n\nStore this token securely.\n"
        XCTAssertEqual(SetupTokenCapture.token(in: out), token)
        XCTAssertEqual(SetupTokenCapture.token(in: out, columns: 60), token)
    }

    func testCapturesATokenWrappedAcrossThreeIndentedLinesWithKnownWidth() {
        let width = 40
        let line1 = "  " + token.prefix(width - 2)
        let rest = token.dropFirst(width - 2)
        let line2 = "  " + rest.prefix(width - 2)
        let line3 = "  " + rest.dropFirst(width - 2)
        let out = "Your token:\r\n" + line1 + "\r\n" + line2 + "\r\n" + line3 + "\r\nStore this token securely.\r\n"
        XCTAssertEqual(SetupTokenCapture.token(in: out, columns: width), token)
    }

    func testCapturesATokenWhoseBreakFallsInsideThePrefix() {
        let out = "......sk-an\n" + token.dropFirst(5) + "\n"
        XCTAssertEqual(SetupTokenCapture.token(in: out, columns: 11), token)
    }

    func testAFollowingWordIsNotJoinedOntoAnUnwrappedToken() {
        // The token line is the widest, but the next line is prose, not the rest of a token.
        let out = "x\n\(token)\nStore this token securely.\n"
        XCTAssertEqual(SetupTokenCapture.token(in: out), token)
    }

    func testTheLastOfSeveralTokensWins() {
        let first = "sk-ant-oat01-" + String(repeating: "f", count: 40)
        let out = "old: \(first)\nnew: \(token)\n"
        XCTAssertEqual(SetupTokenCapture.token(in: out), token)
    }

    func testNearMissesDoNotMatch() {
        let body = String(repeating: "a", count: 40)
        for text in ["sk-ant-api03-\(body)", "sk-ant-oat1-\(body)", "sk-ant-oat01-" + String(repeating: "a", count: 19),
                     "sk-ant-oat01-" + String(repeating: "a", count: 201), "xsk-ant-oat01-\(body)",
                     "sk-ant-oatAB-\(body)", "sk-ant-oat01_\(body)", "", "\u{1B}[", "\u{1B}]unterminated"] {
            XCTAssertNil(SetupTokenCapture.token(in: text), text)
        }
        XCTAssertNotNil(SetupTokenCapture.token(in: "sk-ant-oat01-" + String(repeating: "a", count: 200)))
    }

    func testRedactHidesTokensAndTokenFragments() {
        let text = "token \(token) and sk-ant-oat01-short, key sk-ant-api03-keep"
        let redacted = SetupTokenCapture.redact(text)
        XCTAssertEqual(redacted, "token sk-ant-oat…(redacted) and sk-ant-oat…(redacted), key sk-ant-api03-keep")
        XCTAssertFalse(redacted.contains("Ab3_"))
    }
}
