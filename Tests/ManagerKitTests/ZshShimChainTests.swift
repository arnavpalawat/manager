import XCTest
@testable import ManagerKit

final class ZshShimChainTests: XCTestCase {
    let prompt = "/AS/Manager/shell/zsh"
    let model = "/tmp/manager-1/zsh"
    let userKey = ShellIntegration.userZDOTDIRKey
    let origKey = ZshShimChain.origZDOTDIRKey

    func modelSession(user: String?) -> [String: String?] {
        ShellIntegration.environment(userZDOTDIR: user, zdotdir: model, modelFile: "/tmp/m")
    }

    func testChainsBehindModelShim() {
        let out = ZshShimChain.compose(session: modelSession(user: "/Users/u/.config/zsh"),
                                       promptShim: prompt, userZDOTDIR: "/Users/u/.config/zsh")
        XCTAssertEqual(out["ZDOTDIR"], .some(model), "model shim runs first")
        XCTAssertEqual(out[userKey], .some(prompt), "model shim hands off to the prompt shim")
        XCTAssertEqual(out[origKey], .some("/Users/u/.config/zsh"), "prompt shim restores the user's dir")
        XCTAssertEqual(out[ShellIntegration.modelFileKey], .some("/tmp/m"), "model vars untouched")
    }

    func testChainWithUnsetUserZDOTDIR() {
        let out = ZshShimChain.compose(session: modelSession(user: nil), promptShim: prompt, userZDOTDIR: nil)
        XCTAssertEqual(out[userKey], .some(prompt))
        XCTAssertEqual(out[origKey], .some(""), "empty = unset ($HOME)")
    }

    func testPromptShimAloneWhenModelIntegrationOff() {
        let out = ZshShimChain.compose(session: [:], promptShim: prompt, userZDOTDIR: "/Users/u/z")
        XCTAssertEqual(out["ZDOTDIR"], .some(prompt))
        XCTAssertEqual(out[origKey], .some("/Users/u/z"))
        XCTAssertNil(out[userKey] ?? nil)
    }

    func testModelShimAloneWhenPromptIntegrationOff() {
        let session = modelSession(user: "/Users/u/z")
        XCTAssertEqual(ZshShimChain.compose(session: session, promptShim: nil, userZDOTDIR: "/Users/u/z"), session)
    }

    func testNeverRestoresToAShim() {
        let out = ZshShimChain.compose(session: [:], promptShim: prompt, userZDOTDIR: prompt)
        XCTAssertEqual(out[origKey], .some(""))
        let chained = ZshShimChain.compose(session: modelSession(user: prompt), promptShim: prompt, userZDOTDIR: prompt)
        XCTAssertEqual(chained[origKey], .some(""))
    }
}
