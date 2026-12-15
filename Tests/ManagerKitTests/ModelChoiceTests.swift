import XCTest
@testable import ManagerKit

final class ModelChoiceTests: XCTestCase {
    func testValidNames() {
        for n in ["opus", "sonnet", "claude-opus-5-5", "opus[1m]", "claude-3.5_x"] {
            XCTAssertTrue(ModelChoice.isValidName(n), n)
        }
    }

    func testInvalidNamesCannotInjectIntoTerminal() {
        for n in ["", "opus\r", "opus\n/exit", "a b", "opus;rm", "$(x)", "`x`", "é", "\u{1b}[A",
                  String(repeating: "a", count: ModelChoice.maxNameLength + 1)] {
            XCTAssertFalse(ModelChoice.isValidName(n), n.debugDescription)
            XCTAssertNil(ModelChoice.named(n).slashCommand, n.debugDescription)
            XCTAssertNil(ModelChoice.named(n).launchName, n.debugDescription)
        }
    }

    func testStoredValueRoundTrip() {
        for c in ModelChoice.catalog {
            XCTAssertEqual(ModelChoice(storedValue: c.storedValue), c)
        }
        XCTAssertEqual(ModelChoice(storedValue: ""), .inherit)
        XCTAssertNil(ModelChoice(storedValue: "bad name"))
    }

    func testEffectivePrefersOverride() {
        XCTAssertEqual(ModelChoice.effective(override: nil, global: .named("opus")), .named("opus"))
        XCTAssertEqual(ModelChoice.effective(override: .named("haiku"), global: .named("opus")), .named("haiku"))
        // An explicit per-pane Default still beats a global model.
        XCTAssertEqual(ModelChoice.effective(override: .inherit, global: .named("opus")), .inherit)
    }

    func testSlashCommands() {
        XCTAssertEqual(ModelChoice.named("sonnet").slashCommand, "/model sonnet")
        XCTAssertEqual(ModelChoice.inherit.slashCommand, "/model default")
        XCTAssertNil(ModelChoice.inherit.launchName)
    }

    func testDisplayNames() {
        XCTAssertEqual(ModelChoice.inherit.displayName, "Default")
        XCTAssertEqual(ModelChoice.named("opus").displayName, "Opus")
    }
}
