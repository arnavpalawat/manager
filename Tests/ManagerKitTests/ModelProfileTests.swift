import XCTest
@testable import ManagerKit

final class ModelProfileTests: XCTestCase {
    func testDefaultAlwaysFirstAndUndeletable() {
        var set = ProfileSet(profiles: [ModelProfile(name: "Cheap")])
        XCTAssertTrue(set.profiles[0].isDefault)
        set.remove(ModelProfile.defaultID)
        XCTAssertTrue(set.profiles[0].isDefault)
        XCTAssertEqual(set.profiles.count, 2)
    }

    func testDefaultIsEditableButKeepsItsName() {
        var set = ProfileSet()
        var d = set.profiles[0]
        d.name = "Renamed"
        d.orchestrator = .named("opus")
        set.upsert(d)
        XCTAssertEqual(set.profiles[0].name, "Default")
        XCTAssertEqual(set.resolve(.default).orchestrator, .named("opus"))
    }

    func testResolveProfilesAndModels() {
        let cheap = ModelProfile(name: "Cheap", orchestrator: .named("sonnet"), subagent: .named("haiku"),
                                 forceSubagent: true, fallback: ["haiku"])
        let set = ProfileSet(profiles: [cheap])
        XCTAssertEqual(set.resolve(.profile(cheap.id)), cheap.launchConfig)
        XCTAssertEqual(set.resolve(.model("opus")), LaunchConfig(orchestrator: .named("opus")))
        // A deleted profile resolves to Default.
        XCTAssertEqual(set.resolve(.profile(UUID())), ModelProfile.builtInDefault.launchConfig)
        XCTAssertEqual(set.validated(.profile(UUID())), .default)
        XCTAssertEqual(set.displayName(.profile(cheap.id)), "Cheap")
        XCTAssertEqual(set.displayName(.model("opus")), "Opus")
    }

    func testCodableRoundTrip() throws {
        let set = ProfileSet(profiles: [ModelProfile(name: "Max", orchestrator: .named("opus"), subagent: .named("opus"))])
        let data = try JSONEncoder().encode(set)
        XCTAssertEqual(try JSONDecoder().decode(ProfileSet.self, from: data), set)
    }

    func testDecodingWithoutDefaultAddsIt() throws {
        let json = #"{"profiles":[{"id":"\#(UUID().uuidString)","name":"X","orchestrator":"opus","subagent":"","forceSubagent":false,"fallback":[]}]}"#
        let set = try JSONDecoder().decode(ProfileSet.self, from: Data(json.utf8))
        XCTAssertTrue(set.profiles[0].isDefault)
        XCTAssertEqual(set.profiles.count, 2)
    }

    func testSelectionStoredValues() {
        let id = UUID()
        for s in [ModelSelection.profile(id), .model("sonnet"), .default] {
            XCTAssertEqual(ModelSelection(storedValue: s.storedValue), s)
        }
        XCTAssertNil(ModelSelection(storedValue: "model:bad name"))
        XCTAssertNil(ModelSelection(storedValue: "opus"))
    }

    func testCleanName() {
        XCTAssertEqual(ModelProfile.cleanName("  Fast\n"), "Fast")
        XCTAssertEqual(ModelProfile.cleanName("a\u{1b}[31mb"), "a[31mb")
        XCTAssertEqual(ModelProfile.cleanName(""), "Untitled")
        XCTAssertEqual(ModelProfile.cleanName(String(repeating: "x", count: 99)).count, ModelProfile.maxNameLength)
    }
}

final class LaunchConfigTests: XCTestCase {
    func testEmptyConfigWritesNothing() {
        XCTAssertEqual(LaunchConfig().fileContents, "")
    }

    func testFullConfig() {
        let c = LaunchConfig(orchestrator: .named("opus"), subagent: .named("haiku"), forceSubagent: true,
                             fallback: ["sonnet", "haiku"])
        XCTAssertEqual(c.fileContents, "model=opus\nsubagent=haiku\nsubagent_force=1\nfallback=sonnet,haiku\n")
    }

    func testForceWithoutSubagentIsOmitted() {
        XCTAssertEqual(LaunchConfig(forceSubagent: true).fileContents, "")
    }

    func testFallbackIsCleanedAndCapped() {
        let c = LaunchConfig(fallback: ["a", "bad name", "a", "b", "c", "d"])
        XCTAssertEqual(c.cleanFallback, ["a", "b", "c"])
        XCTAssertEqual(c.fileContents, "fallback=a,b,c\n")
    }

    func testInvalidNamesNeverWritten() {
        let c = LaunchConfig(orchestrator: .named("x\nsubagent=evil"), subagent: .named("$(rm)"))
        XCTAssertEqual(c.fileContents, "")
    }

    // MARK: Gateway base URL

    func testBaseURLAloneIsTheOnlyLine() {
        XCTAssertEqual(LaunchConfig(baseURL: GatewayURLFixture.valid).fileContents,
                       "base_url=\(GatewayURLFixture.valid)\n")
    }

    func testBaseURLIsAppendedAfterEveryOtherLine() {
        let c = LaunchConfig(orchestrator: .named("opus"), subagent: .named("haiku"), forceSubagent: true,
                             fallback: ["sonnet", "haiku"], baseURL: GatewayURLFixture.valid)
        XCTAssertEqual(c.fileContents, "model=opus\nsubagent=haiku\nsubagent_force=1\nfallback=sonnet,haiku\n"
                       + "base_url=\(GatewayURLFixture.valid)\n")
    }

    func testNilBaseURLLeavesOutputUnchanged() {
        let without = LaunchConfig(orchestrator: .named("opus"), fallback: ["haiku"])
        var with = without
        with.baseURL = nil
        XCTAssertEqual(with.fileContents, "model=opus\nfallback=haiku\n")
        XCTAssertEqual(with, without)
    }

    func testBaseURLTakesPartInEquality() {
        let a = LaunchConfig(orchestrator: .named("opus"), baseURL: GatewayURLFixture.valid)
        XCTAssertNotEqual(a, LaunchConfig(orchestrator: .named("opus")))
        XCTAssertNotEqual(a, LaunchConfig(orchestrator: .named("opus"), baseURL: GatewayURLFixture.otherPane))
        XCTAssertEqual(a, LaunchConfig(orchestrator: .named("opus"), baseURL: GatewayURLFixture.valid))
    }

    func testProfilesAndSelectionsNeverCarryABaseURL() {
        let set = ProfileSet(profiles: [ModelProfile.builtInLean])
        XCTAssertNil(ModelProfile.builtInLean.launchConfig.baseURL)
        XCTAssertNil(set.resolve(.default).baseURL)
        XCTAssertNil(set.resolve(.profile(ModelProfile.leanID)).baseURL)
        XCTAssertNil(set.resolve(.model("opus")).baseURL)
    }

    func testValidBaseURLEdgesAreAccepted() {
        for url in GatewayURLFixture.validEdges {
            XCTAssertTrue(LaunchConfig.isValidBaseURL(url), url)
            XCTAssertEqual(LaunchConfig(baseURL: url).fileContents, "base_url=\(url)\n")
        }
    }

    func testHostileBaseURLsAreRejectedAndNeverWritten() {
        for url in GatewayURLFixture.hostile {
            XCTAssertFalse(LaunchConfig.isValidBaseURL(url), url)
            XCTAssertEqual(LaunchConfig(orchestrator: .named("opus"), baseURL: url).fileContents, "model=opus\n", url)
        }
    }

    func testBaseURLWithANewlineCannotInjectALine() {
        for url in [GatewayURLFixture.valid + "\n", GatewayURLFixture.valid + "\nmodel=evil",
                    "x\nbase_url=" + GatewayURLFixture.valid, GatewayURLFixture.valid + "\r"] {
            XCTAssertFalse(LaunchConfig.isValidBaseURL(url), url)
            XCTAssertEqual(LaunchConfig(baseURL: url).fileContents, "", url)
        }
    }
}

/// Gateway URLs shared by the Swift and zsh validation tests, so both checks are held to one list.
enum GatewayURLFixture {
    static let pane = "0F1E2D3C-4B5A-6978-8796-A5B4C3D2E1F0"
    static let secret = "abcdefghij_KLMNOP-0123"
    static let valid = "http://127.0.0.1:52100/p/\(pane)/\(secret)"
    static let otherPane = "http://127.0.0.1:52100/p/\(UUID().uuidString)/\(secret)"

    static let validEdges = [
        "http://127.0.0.1:1/p/\(pane)/\(secret)",
        "http://127.0.0.1:65535/p/\(pane)/\(secret)",
        "http://127.0.0.1:52100/p/\(pane)/\(String(repeating: "a", count: 20))",
        "http://127.0.0.1:52100/p/\(pane)/\(String(repeating: "Z", count: 64))",
        "http://127.0.0.1:52100/p/\(UUID().uuidString)/---___---___---___--",
    ]

    /// Every entry must be refused. None contains a newline that would leave a valid line behind, so the
    /// zsh test can write each one as its own `base_url=` line.
    static let hostile = [
        "",
        valid + "/",
        valid + "?x=1",
        valid + "#frag",
        valid + "/v1",
        valid + "; rm -rf /",
        "http://127.0.0.1:1/p/\(pane)/x; rm -rf",
        "https://127.0.0.1:52100/p/\(pane)/\(secret)",
        "HTTP://127.0.0.1:52100/p/\(pane)/\(secret)",
        "http://localhost:52100/p/\(pane)/\(secret)",
        "http://127.0.0.2:52100/p/\(pane)/\(secret)",
        "http://evil.example.com:52100/p/\(pane)/\(secret)",
        "http://user:pw@127.0.0.1:52100/p/\(pane)/\(secret)",
        "http://127.0.0.1@evil.example.com:52100/p/\(pane)/\(secret)",
        "http://127.0.0.1/p/\(pane)/\(secret)",
        "http://127.0.0.1:/p/\(pane)/\(secret)",
        "http://127.0.0.1:0/p/\(pane)/\(secret)",
        "http://127.0.0.1:052100/p/\(pane)/\(secret)",
        "http://127.0.0.1:65536/p/\(pane)/\(secret)",
        "http://127.0.0.1:99999/p/\(pane)/\(secret)",
        "http://127.0.0.1:123456/p/\(pane)/\(secret)",
        "http://127.0.0.1:+80/p/\(pane)/\(secret)",
        "http://127.0.0.1:５２１００/p/\(pane)/\(secret)",
        "http://127.0.0.1:52100//p/\(pane)/\(secret)",
        "http://127.0.0.1:52100/q/\(pane)/\(secret)",
        "http://127.0.0.1:52100/p/\(pane.lowercased())/\(secret)",
        "http://127.0.0.1:52100/p/\(pane.replacingOccurrences(of: "-", with: ""))/\(secret)",
        "http://127.0.0.1:52100/p/{\(pane)}/\(secret)",
        "http://127.0.0.1:52100/p/\(pane)/\(String(repeating: "a", count: 19))",
        "http://127.0.0.1:52100/p/\(pane)/\(String(repeating: "a", count: 65))",
        "http://127.0.0.1:52100/p/\(pane)",
        "http://127.0.0.1:52100/p/\(pane)/",
        "http://127.0.0.1:52100/p/\(pane)/abcdefghij KLMNOP0123",
        "http://127.0.0.1:52100/p/\(pane)/abcdefghij\"KLMNOP0123",
        "http://127.0.0.1:52100/p/\(pane)/abcdefghij'KLMNOP0123",
        "http://127.0.0.1:52100/p/\(pane)/abcdefghij$(id)KLMNOP0123",
        "http://127.0.0.1:52100/p/\(pane)/abcdefghij`id`KLMNOP0123",
        "http://127.0.0.1:52100/p/\(pane)/abcdefghij%41KLMNOP0123",
        "http://127.0.0.1:52100/p/\(pane)/abcdefghijéKLMNOP0123",
        " " + valid,
        valid + " ",
        valid + "\t",
    ]
}
