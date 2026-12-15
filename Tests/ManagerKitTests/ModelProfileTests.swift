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
}
