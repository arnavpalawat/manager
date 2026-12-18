import XCTest
@testable import ManagerKit

final class ModelSwitchCostTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_000_000)
    private let opus = ModelChoice.named("opus"), sonnet = ModelChoice.named("sonnet")

    func testWarmthFromPromptCache() {
        func w(_ warm: Bool?, _ expires: Double?) -> CacheWarmth {
            CacheWarmth(.init(warm: warm, expiresAt: expires), now: now)
        }
        XCTAssertEqual(w(true, 1_000_100), .warm)
        XCTAssertEqual(w(true, 999_999), .cold, "expired beats warm flag")
        XCTAssertEqual(w(true, nil), .warm)
        XCTAssertEqual(w(false, 1_000_100), .cold)
        XCTAssertEqual(w(nil, 1_000_100), .warm)
        XCTAssertEqual(w(nil, 999_000), .cold)
        XCTAssertEqual(w(nil, nil), .unknown)
        XCTAssertEqual(CacheWarmth(nil, now: now), .unknown)
    }

    func testThresholds() {
        func warn(_ n: Int?, _ wm: CacheWarmth = .warm) -> Bool {
            ModelSwitchCost.assess(contextTokens: n, warmth: wm, from: sonnet, to: opus).warn
        }
        XCTAssertFalse(warn(5_000))
        XCTAssertFalse(warn(9_999))
        XCTAssertFalse(warn(49_999))
        XCTAssertTrue(warn(50_000))
        XCTAssertTrue(warn(180_000))
        XCTAssertTrue(warn(80_000, .unknown))
        XCTAssertFalse(warn(180_000, .cold), "a cold cache pays the re-read anyway")
        XCTAssertFalse(warn(nil))
        XCTAssertFalse(warn(0))
    }

    func testSameModelCostsNothing() {
        let c = ModelSwitchCost.assess(contextTokens: 150_000, warmth: .warm, from: opus, to: opus)
        XCTAssertEqual(c.marginalTokens, 0)
        XCTAssertNil(c.message)
    }

    func testMessageAndFormatting() {
        XCTAssertEqual(ModelSwitchCost(marginalTokens: 150_400).message, "re-reads ~150k tokens")
        XCTAssertEqual(ModelSwitchCost.formatTokens(1_250_000), "1.2M")
        XCTAssertEqual(ModelSwitchCost.formatTokens(900), "900")
        XCTAssertNil(ModelSwitchCost(marginalTokens: 20_000).message)
        XCTAssertEqual(ModelSwitchCost(marginalTokens: -5).marginalTokens, 0)
    }

    func testTypesLiveSwitch() {
        XCTAssertFalse(ModelSwitchPlan.typesLiveSwitch(from: opus, to: opus))
        XCTAssertTrue(ModelSwitchPlan.typesLiveSwitch(from: sonnet, to: opus))
        XCTAssertTrue(ModelSwitchPlan.typesLiveSwitch(from: .inherit, to: opus))
        XCTAssertTrue(ModelSwitchPlan.typesLiveSwitch(from: opus, to: .inherit))
        XCTAssertFalse(ModelSwitchPlan.typesLiveSwitch(from: opus, to: .named("bad name; rm")), "unusable names are never typed")
    }

    func testDecide() {
        XCTAssertEqual(ModelSwitchPlan.decide(live: opus, target: opus, contextTokens: 200_000, warmth: .warm), .none)
        XCTAssertEqual(ModelSwitchPlan.decide(live: sonnet, target: opus, contextTokens: 5_000, warmth: .warm), .type)
        XCTAssertEqual(ModelSwitchPlan.decide(live: sonnet, target: opus, contextTokens: nil, warmth: .warm), .type)
        XCTAssertEqual(ModelSwitchPlan.decide(live: sonnet, target: opus, contextTokens: 200_000, warmth: .cold), .type)
        XCTAssertEqual(ModelSwitchPlan.decide(live: sonnet, target: opus, contextTokens: 120_000, warmth: .warm),
                       .ask(ModelSwitchCost(marginalTokens: 120_000)))
        XCTAssertEqual(ModelSwitchPlan.decide(live: opus, target: .named("bad name"), contextTokens: 200_000, warmth: .warm), .none)
    }
}

final class ReconcileLiveTests: XCTestCase {
    private let opus = ModelChoice.named("opus"), sonnet = ModelChoice.named("sonnet")
    func testSameSessionKeepsLive() {
        let r = ModelSwitchPlan.reconcileLive(live: sonnet, recorded: 10, current: 10, launchModel: opus)
        XCTAssertEqual(r.live, sonnet); XCTAssertFalse(r.changed)
    }
    func testRestartedSessionTakesLaunchModel() {
        let r = ModelSwitchPlan.reconcileLive(live: sonnet, recorded: 10, current: 11, launchModel: opus)
        XCTAssertEqual(r.live, opus); XCTAssertTrue(r.changed)
    }
    func testFirstSightingKeepsLive() {
        let r = ModelSwitchPlan.reconcileLive(live: sonnet, recorded: nil, current: 11, launchModel: opus)
        XCTAssertEqual(r.live, sonnet); XCTAssertFalse(r.changed)
    }
}
