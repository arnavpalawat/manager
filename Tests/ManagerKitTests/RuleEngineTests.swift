import XCTest
@testable import ManagerKit

/// Fixture-style tests: realistic terminal tails → expected summary.
final class RuleEngineTests: XCTestCase {
    func eval(_ command: String?, _ text: String, fullScreen: Bool = false, previousPort: Int? = nil,
              last: String? = nil, duration: TimeInterval? = nil) -> TermStatus {
        RuleEngine.evaluate(TermContext(command: command, lastCommand: last, lastDuration: duration,
                                        isFullScreen: fullScreen,
                                        lines: text.components(separatedBy: "\n"), previousPort: previousPort))
    }

    // MARK: Idle

    func testIdleFresh() {
        XCTAssertEqual(eval(nil, "~/app $").state, .idle)
        XCTAssertEqual(eval(nil, "~/app $").headline, "idle")
    }

    func testIdleAfterSuccessfulCommand() {
        let s = eval(nil, "Build complete! (3.1s)\n~/app $", last: "swift build", duration: 3.2)
        XCTAssertEqual(s.headline, "swift build finished in 3s")
    }

    func testIdleAfterFailedCommand() {
        let s = eval(nil, "Sources/a.swift:3:5: error: cannot find 'x' in scope\n~/app $", last: "swift build", duration: 4)
        XCTAssertEqual(s.state, .failed)
        XCTAssertEqual(s.headline, "swift build failed in 4s")
        XCTAssertEqual(s.detail, "Sources/a.swift:3:5: error: cannot find 'x' in scope")
    }

    // MARK: Servers

    func testViteServer() {
        let s = eval("vite", """
          VITE v5.0.0  ready in 312 ms

          ➜  Local:   http://localhost:5173/
          ➜  Network: use --host to expose
        """)
        XCTAssertEqual(s.state, .serving)
        XCTAssertEqual(s.port, 5173)
        XCTAssertEqual(s.headline, "vite · serving :5173")
    }

    func testExpressListening() {
        XCTAssertEqual(eval("node server.js", "Server listening on port 3000").port, 3000)
    }

    func testServerPortSurvivesScrollingAway() {
        let s = eval("npm run dev", "GET /api/users 200 12ms\nGET /favicon.ico 404 1ms", previousPort: 3000)
        XCTAssertEqual(s.state, .serving)
        XCTAssertEqual(s.port, 3000)
    }

    func testServerThenErrorShowsError() {
        let s = eval("npm run dev", """
        Local: http://localhost:3000
        GET / 200
        TypeError: Cannot read properties of undefined (reading 'map')
        """)
        XCTAssertEqual(s.state, .failed)
        XCTAssertEqual(s.port, 3000)
        XCTAssertTrue(s.detail?.hasPrefix("TypeError") == true)
    }

    func testErrorThenRecompileClearsIt() {
        let s = eval("next dev", """
        error: Module not found
        ✓ Compiled successfully
        Local: http://localhost:3000
        """)
        XCTAssertEqual(s.state, .serving)
    }

    // MARK: Tests

    func testJestFailures() {
        let s = eval("npm test", """
        ● Sum › adds
          expect(received).toBe(expected)
        Tests:       2 failed, 10 passed, 12 total
        """)
        XCTAssertEqual(s.state, .failed)
        XCTAssertEqual(s.headline, "npm test · 2 failed, 10 passed")
    }

    func testPytestPass() {
        let s = eval("pytest", "==================== 42 passed in 1.23s ====================")
        XCTAssertEqual(s.state, .succeeded)
        XCTAssertEqual(s.headline, "pytest · 42 passed")
    }

    func testPytestFailedOnly() {
        XCTAssertEqual(eval("pytest", "========= 3 failed in 0.50s =========").headline, "pytest · 3 failed, 0 passed")
    }

    func testCargoTest() {
        let s = eval("cargo test", "test result: FAILED. 8 passed; 1 failed; 0 ignored; 0 measured")
        XCTAssertEqual(s.headline, "cargo test · 1 failed, 8 passed")
    }

    func testVitest() {
        XCTAssertEqual(eval("vitest", " Tests  1 failed | 20 passed (21)").headline, "vitest · 1 failed, 20 passed")
    }

    func testXCTest() {
        let s = eval("swift test", "\t Executed 52 tests, with 0 failures (0 unexpected) in 2.581 (2.588) seconds")
        XCTAssertEqual(s.headline, "swift test · 52 passed")
    }

    // MARK: Waiting for input

    func testYesNoPrompt() {
        let s = eval("npx create-app", "Need to install the following packages:\nOk to proceed? (y/n)")
        XCTAssertEqual(s.state, .waiting)
        XCTAssertEqual(s.headline, "npx create-app · needs input")
    }

    func testSudoPassword() {
        XCTAssertEqual(eval("sudo make install", "Password:").state, .waiting)
    }

    func testOldPromptAboveNewOutputIsNotWaiting() {
        let s = eval("./script", "Continue? [y/N] y\nstep 1\nstep 2\nstep 3\nstep 4")
        XCTAssertEqual(s.state, .running)
        XCTAssertEqual(s.detail, "step 4")
    }

    /// Regression: an answered prompt stays on screen when the next command prints nothing.
    func testAnsweredPromptFollowedBySilentCommandIsNotWaiting() {
        let s = eval("sleep 11", "Deploy to prod? [y/N] n\nme@mac app % sleep 11")
        XCTAssertEqual(s.state, .running)
    }

    func testQuestionAboveMenuIsWaitingAndShowsQuestion() {
        let s = eval("claude", "Do you want to proceed?\n❯ 1. Yes\n  2. No, and tell Claude what to do differently")
        XCTAssertEqual(s.state, .waiting)
        XCTAssertEqual(s.detail, "Do you want to proceed?")
    }

    func testClaudePermissionMenu() {
        let s = eval("claude", "Do you want to make this edit to App.swift?\n❯ 1. Yes\n  2. No", fullScreen: true)
        XCTAssertEqual(s.state, .waiting)
    }

    // MARK: Misc

    func testFullScreenApp() {
        XCTAssertEqual(eval("vim notes.md", "~\n~\n\"notes.md\" 3L", fullScreen: true).state, .fullscreen)
    }

    func testRunningShowsLastMeaningfulLine() {
        let s = eval("npm install", "added 120 packages\n⠋\n")
        XCTAssertEqual(s.state, .running)
        XCTAssertEqual(s.detail, "added 120 packages")
    }

    func testPythonTraceback() {
        let s = eval("python app.py", """
        Traceback (most recent call last):
          File "app.py", line 3, in <module>
        ZeroDivisionError: division by zero
        """)
        XCTAssertEqual(s.state, .failed)
        XCTAssertEqual(s.detail, "ZeroDivisionError: division by zero")
        // Same when the script has already exited: the exception line, not the header.
        let idle = eval(nil, "Traceback (most recent call last):\nZeroDivisionError: division by zero\n$",
                        last: "python app.py", duration: 1)
        XCTAssertEqual(idle.detail, "ZeroDivisionError: division by zero")
    }

    func testDurations() {
        XCTAssertEqual(RuleEngine.formatDuration(0.2), "1s")
        XCTAssertEqual(RuleEngine.formatDuration(75), "1m 15s")
        XCTAssertEqual(RuleEngine.formatDuration(3725), "1h 2m")
    }
}
