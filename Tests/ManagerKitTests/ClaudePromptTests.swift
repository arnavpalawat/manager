import XCTest
@testable import ManagerKit

/// Screens below are transcribed from Claude Code 2.1.332 running in a PTY.
/// Text inside «…» is drawn dim (the input placeholder).
private enum Screen {
    static let rule = String(repeating: "─", count: 60)

    static func rows(_ lines: [String]) -> [[ClaudePrompt.Cell]] {
        lines.map { line in
            var cells: [ClaudePrompt.Cell] = []
            var dim = false
            for ch in line {
                if ch == "«" { dim = true; continue }
                if ch == "»" { dim = false; continue }
                cells.append(.init(text: String(ch), dim: dim))
            }
            return cells
        }
    }

    static func idle(_ box: String, footer: String = "  ⏵⏵ auto mode on (shift+tab to cycle)        ◐ medium · /effort") -> [[ClaudePrompt.Cell]] {
        rows([" ▗ ▗   ▖ ▖  Claude Code v2.1.332", "           Opus 5.5 · Claude Max", "", rule, box, rule, footer])
    }
}

final class ClaudePromptTests: XCTestCase {
    func testEmptyBoxWithPlaceholder() {
        let s = ClaudePrompt.classify(rows: Screen.idle("❯\u{a0}«Try \"fix lint errors\"»"))
        XCTAssertEqual(s, .ready(hasDraft: false, hasStash: false))
    }

    func testEmptyBoxAfterReply() {
        XCTAssertEqual(ClaudePrompt.classify(rows: Screen.idle("❯")), .ready(hasDraft: false, hasStash: false))
    }

    func testDraft() {
        XCTAssertEqual(ClaudePrompt.classify(rows: Screen.idle("❯\u{a0}fix the bug")),
                       .ready(hasDraft: true, hasStash: false))
    }

    func testMultiLineDraftOnSecondLine() {
        let rows = Screen.rows([Screen.rule, "❯", "  second line", Screen.rule, "  footer"])
        XCTAssertEqual(ClaudePrompt.classify(rows: rows), .ready(hasDraft: true, hasStash: false))
    }

    func testStashIndicator() {
        let s = ClaudePrompt.classify(rows: Screen.idle(
            "❯\u{a0}«Try \"refactor <filepath>\"»",
            footer: "  ⏵⏵ auto mode on        ◐ medium · /effort · draft stashed"))
        XCTAssertEqual(s, .ready(hasDraft: false, hasStash: true))
    }

    func testBusy() {
        let s = ClaudePrompt.classify(rows: Screen.idle(
            "❯", footer: "  ⏵⏵ auto mode on (shift+tab to cycle) · esc to interrupt     ◐ medium"))
        XCTAssertEqual(s, .busy)
    }

    func testTrustDialogIsUnavailable() {
        let rows = Screen.rows([
            " Quick safety check: Is this a project you created or one you trust?",
            "",
            " ❯ No, exit",
            "   Yes, I trust this folder",
            "",
            " Enter to confirm · Esc to cancel",
        ])
        XCTAssertEqual(ClaudePrompt.classify(rows: rows), .unavailable)
    }

    func testOptionListBelowABoxIsUnavailable() {
        let rows = Screen.rows([Screen.rule, "❯", Screen.rule, " Do you want to proceed?", " ❯ 1. Yes", "   2. No"])
        XCTAssertEqual(ClaudePrompt.classify(rows: rows), .unavailable)
    }

    func testPlainShellIsUnavailable() {
        XCTAssertEqual(ClaudePrompt.classify(rows: Screen.rows(["~/code $ ls", "a b c", "~/code $ "])), .unavailable)
    }

    func testEchoedPromptInTranscriptIsNotTheBox() {
        // A past "❯ prompt" line in the transcript isn't framed by rules; the real box below is.
        let rows = Screen.rows(["❯ reply with just: ok", "⏺ ok", Screen.rule, "❯\u{a0}draft", Screen.rule, "  footer"])
        XCTAssertEqual(ClaudePrompt.classify(rows: rows), .ready(hasDraft: true, hasStash: false))
    }

    func testShortRuleIsNotABox() {
        let rows = Screen.rows(["───", "❯ x", "───"])
        XCTAssertEqual(ClaudePrompt.classify(rows: rows), .unavailable)
    }
}

final class ModelSwitchPlanTests: XCTestCase {
    let sonnet = ModelChoice.named("sonnet")

    func testEmptyBoxSendsCommandThenEnter() {
        XCTAssertEqual(ModelSwitchPlan.step(for: sonnet, state: .ready(hasDraft: false, hasStash: false), secondsSinceUserInput: 5),
                       .send(["/model sonnet", "\r"]))
        // An existing stash doesn't matter when the box is empty: no Ctrl+S is sent.
        XCTAssertEqual(ModelSwitchPlan.step(for: sonnet, state: .ready(hasDraft: false, hasStash: true), secondsSinceUserInput: 5),
                       .send(["/model sonnet", "\r"]))
    }

    func testDraftIsStashedFirst() {
        XCTAssertEqual(ModelSwitchPlan.step(for: sonnet, state: .ready(hasDraft: true, hasStash: false), secondsSinceUserInput: 5),
                       .send(["\u{13}", "/model sonnet", "\r"]))
    }

    func testDraftWithExistingStashWaits() {
        XCTAssertEqual(ModelSwitchPlan.step(for: sonnet, state: .ready(hasDraft: true, hasStash: true), secondsSinceUserInput: 5), .wait)
    }

    func testBusyAndUnavailableWait() {
        XCTAssertEqual(ModelSwitchPlan.step(for: sonnet, state: .busy, secondsSinceUserInput: 5), .wait)
        XCTAssertEqual(ModelSwitchPlan.step(for: sonnet, state: .unavailable, secondsSinceUserInput: 5), .wait)
    }

    func testRecentTypingWaits() {
        XCTAssertEqual(ModelSwitchPlan.step(for: sonnet, state: .ready(hasDraft: false, hasStash: false), secondsSinceUserInput: 0.1), .wait)
    }

    func testInheritResetsToDefault() {
        XCTAssertEqual(ModelSwitchPlan.step(for: .inherit, state: .ready(hasDraft: false, hasStash: false), secondsSinceUserInput: 5),
                       .send(["/model default", "\r"]))
    }

    func testInvalidNameIsDropped() {
        XCTAssertEqual(ModelSwitchPlan.step(for: .named("x\r/exit"), state: .ready(hasDraft: false, hasStash: false), secondsSinceUserInput: 5), .drop)
    }
}
