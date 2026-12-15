import XCTest
@testable import ManagerKit

final class HaikuBatchTests: XCTestCase {
    func testRedactsCommonSecrets() {
        let text = """
        export OPENAI_API_KEY=sk-proj-abcdefghijklmnop1234
        token ghp_abcdefghijklmnopqrstuvwxyz0123
        Authorization: Bearer abc.def.ghijklmnopqrst
        aws AKIAABCDEFGHIJKLMNOP
        db postgres://admin:hunter2@db.local/app
        DB_PASSWORD: correct-horse
        normal line with 42 words
        """
        let r = SecretRedactor.redact(text)
        for secret in ["sk-proj-abcdefghijklmnop1234", "ghp_abcdefghijklmnopqrstuvwxyz0123", "AKIAABCDEFGHIJKLMNOP",
                       "hunter2", "correct-horse", "abc.def.ghijklmnopqrst"] {
            XCTAssertFalse(r.contains(secret), "leaked \(secret)")
        }
        XCTAssertTrue(r.contains("OPENAI_API_KEY=[redacted]"))
        XCTAssertTrue(r.contains("normal line with 42 words"))
    }

    func testRedactsPrivateKeyBlock() {
        let r = SecretRedactor.redact("a\n-----BEGIN RSA PRIVATE KEY-----\nMIIabc\n-----END RSA PRIVATE KEY-----\nb")
        XCTAssertEqual(r, "a\n[redacted]\nb")
    }

    func testPromptIsBoundedAndRedacted() {
        let lines = (0..<100).map { "line \($0)" } + ["API_TOKEN=supersecretvalue"]
        let p = HaikuBatch.prompt([.init(id: 3, command: "npm test", status: "npm test · running", lines: lines)])
        XCTAssertTrue(p.contains("### Terminal 3"))
        XCTAssertFalse(p.contains("line 0\n"))
        XCTAssertFalse(p.contains("supersecretvalue"))
    }

    /// Regression: the status headline embeds the command line, so it must be redacted too.
    func testEveryFieldIsRedacted() {
        let cmd = #"sh -c 'echo API_TOKEN=supersecret123'"#
        let p = HaikuBatch.prompt([.init(id: 1, command: cmd, status: cmd + " · error", lines: [cmd])])
        XCTAssertFalse(p.contains("supersecret123"))
    }

    func testParseToleratesFormattingAndIgnoresJunk() {
        let text = """
        Here you go:
        1: Running jest tests, 2 failing in auth module
        - 2: Dev server up on port 5173
        Terminal 3: Waiting for deploy confirmation
        9: unknown terminal
        4:
        """
        let parsed = HaikuBatch.parse(text, ids: [1, 2, 3, 4])
        XCTAssertEqual(parsed, [1: "Running jest tests, 2 failing in auth module",
                                2: "Dev server up on port 5173",
                                3: "Waiting for deploy confirmation"])
    }

    func testResultJSON() {
        XCTAssertEqual(HaikuBatch.resultText(fromJSON: Data(#"{"type":"result","is_error":false,"result":"1: ok"}"#.utf8)), "1: ok")
        XCTAssertNil(HaikuBatch.resultText(fromJSON: Data(#"{"is_error":true,"result":"Not logged in"}"#.utf8)))
        XCTAssertNil(HaikuBatch.resultText(fromJSON: Data("garbage".utf8)))
    }

    func testArgumentsAndEnvironment() {
        let args = HaikuBatch.arguments()
        XCTAssertFalse(args.contains("--bare"))
        XCTAssertEqual(args[args.firstIndex(of: "--model")! + 1], "haiku")
        XCTAssertEqual(args[args.firstIndex(of: "--tools")! + 1], "")
        XCTAssertTrue(args.contains("--no-session-persistence"))
        let env = HaikuBatch.environment(from: ["ANTHROPIC_API_KEY": "k", "ANTHROPIC_AUTH_TOKEN": "t", "PATH": "/bin"])
        XCTAssertEqual(env, ["PATH": "/bin"])
    }
}
