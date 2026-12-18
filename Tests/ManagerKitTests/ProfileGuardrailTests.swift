import XCTest
@testable import ManagerKit

final class ProfileGuardrailTests: XCTestCase {
    private func cfg(_ o: ModelChoice, _ s: ModelChoice, force: Bool = true) -> LaunchConfig {
        LaunchConfig(orchestrator: o, subagent: s, forceSubagent: force)
    }

    func testTierParsing() {
        XCTAssertEqual(LaunchConfig.Tier(modelName: "opus"), .opus)
        XCTAssertEqual(LaunchConfig.Tier(modelName: "opus[1m]"), .opus)
        XCTAssertEqual(LaunchConfig.Tier(modelName: "claude-sonnet-4-5"), .sonnet)
        XCTAssertEqual(LaunchConfig.Tier(modelName: "Claude-Haiku-4.5"), .haiku)
        XCTAssertNil(LaunchConfig.Tier(modelName: "fable"))
        XCTAssertNil(LaunchConfig.Tier(modelName: "claude-fable-5-2"))
        XCTAssertNil(LaunchConfig.Tier(modelName: "opusish"))
    }

    func testWarnsOnlyWhenForcedSubagentIsPricierThanMain() {
        XCTAssertNotNil(cfg(.named("sonnet"), .named("opus")).subagentCostWarning)
        XCTAssertNotNil(cfg(.named("haiku"), .named("sonnet")).subagentCostWarning)
        XCTAssertNil(cfg(.named("opus"), .named("sonnet")).subagentCostWarning)  // cheaper: no cost warning
        XCTAssertNil(cfg(.named("sonnet"), .named("sonnet")).subagentCostWarning)
        XCTAssertNil(cfg(.named("sonnet"), .named("opus"), force: false).subagentCostWarning)
        XCTAssertNil(cfg(.named("sonnet"), .inherit).subagentCostWarning)  // force has no effect without a subagent model
    }

    func testInheritWarnsOnlyForOpus() {
        XCTAssertNotNil(cfg(.inherit, .named("opus")).subagentCostWarning)
        XCTAssertNil(cfg(.inherit, .named("sonnet")).subagentCostWarning)
        XCTAssertNil(cfg(.inherit, .named("haiku")).subagentCostWarning)
    }

    func testUnknownTiersNeverWarn() {
        XCTAssertNil(cfg(.named("fable"), .named("opus")).subagentCostWarning)
        XCTAssertNil(cfg(.named("sonnet"), .named("fable")).subagentCostWarning)
        XCTAssertNil(cfg(.named("claude-fable-5-2"), .named("opus")).subagentCostWarning)
        XCTAssertNil(cfg(.inherit, .named("fable")).subagentCostWarning)
    }

    func testWarningNeverEchoesRawNames() {
        let w = cfg(.named("sonnet"), .named("opus[1m]")).subagentCostWarning
        XCTAssertEqual(w, "Force runs built-in Explore/Plan on Opus, pricier than the main model would.")
    }

    func testLeanPresetIsOptInAndNeverCostly() {
        XCTAssertEqual(ProfileSet().profiles.map(\.id), [ModelProfile.defaultID])
        let lean = ModelProfile.builtInLean
        XCTAssertEqual(lean.launchConfig, LaunchConfig(orchestrator: .inherit, subagent: .named("sonnet")))
        XCTAssertNil(lean.subagentCostWarning)
        XCTAssertFalse(lean.isDefault)
    }

    func testStoredSetsDecodeWithoutLean() throws {
        let stored = ProfileSet(profiles: [ModelProfile(name: "Mine")])
        let back = try JSONDecoder().decode(ProfileSet.self, from: JSONEncoder().encode(stored))
        XCTAssertEqual(back, stored)
        XCTAssertNil(back.profile(ModelProfile.leanID))
    }

    func testAddPresetIsIdempotentDeletableAndRecreatable() {
        var set = ProfileSet(profiles: [ModelProfile(name: "Mine")])
        XCTAssertEqual(set.addPreset(.builtInLean), ModelProfile.leanID)
        XCTAssertEqual(set.profiles.count, 3)
        // Default stays first; adding again neither duplicates nor resets edits.
        var edited = set.profile(ModelProfile.leanID)!
        edited.subagent = .named("haiku")
        set.upsert(edited)
        set.addPreset(.builtInLean)
        XCTAssertEqual(set.profiles.count, 3)
        XCTAssertEqual(set.profile(ModelProfile.leanID)?.subagent, .named("haiku"))
        XCTAssertTrue(set.profiles[0].isDefault)
        set.remove(ModelProfile.leanID)
        XCTAssertNil(set.profile(ModelProfile.leanID))
        set.addPreset(.builtInLean)
        XCTAssertEqual(set.profile(ModelProfile.leanID)?.subagent, .named("sonnet"))
        // A deleted Lean resolves to Default, like any deleted profile.
        set.remove(ModelProfile.leanID)
        XCTAssertEqual(set.resolve(.profile(ModelProfile.leanID)), ModelProfile.builtInDefault.launchConfig)
    }
}
