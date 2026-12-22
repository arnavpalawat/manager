import XCTest
@testable import ManagerKit

final class AccountStoreTests: XCTestCase {
    var store: JSONStore!

    override func setUp() {
        store = JSONStore(directory: FileManager.default.temporaryDirectory
            .appendingPathComponent("acctstore-\(UUID().uuidString)"))
    }

    override func tearDown() { try? FileManager.default.removeItem(at: store.directory) }

    private func writeRaw(_ text: String, to name: String) throws -> Data {
        try FileManager.default.createDirectory(at: store.directory, withIntermediateDirectories: true)
        let data = Data(text.utf8)
        try data.write(to: store.url(name))
        return data
    }

    // MARK: Accounts

    func testMissingAccountsFileLoadsEmptyWithoutCreatingIt() {
        let (list, err) = store.loadAccounts()
        XCTAssertNil(err)
        XCTAssertEqual(list, AccountList())
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.url(JSONStore.accountsFileName).path))
    }

    func testAccountsRoundTrip() throws {
        let list = AccountList(accounts: [
            Account(vendor: .claude, kind: .subscription, label: "Work"),
            Account(vendor: .gemini, kind: .subscription, label: "Google", enabled: false, projectID: "proj-1"),
        ])
        try store.saveAccounts(list)
        let (loaded, err) = store.loadAccounts()
        XCTAssertNil(err)
        XCTAssertEqual(loaded, list)
    }

    func testBrokenAccountsFileIsReportedAndLeftUntouched() throws {
        let broken = try writeRaw(#"{"accounts": [ {"id": "#, to: JSONStore.accountsFileName)
        let (list, err) = store.loadAccounts()
        XCTAssertNotNil(err)
        XCTAssertEqual(list, AccountList())
        XCTAssertEqual(try Data(contentsOf: store.url(JSONStore.accountsFileName)), broken)
    }

    func testWrongShapeAccountsFileIsReported() throws {
        _ = try writeRaw(#"{"accounts": [{"id": "not-a-uuid", "vendor": "claude", "kind": "apiKey"}]}"#,
                         to: JSONStore.accountsFileName)
        let (list, err) = store.loadAccounts()
        XCTAssertNotNil(err)
        XCTAssertTrue(list.accounts.isEmpty)
    }

    func testUnreadableAccountsPathIsReported() throws {
        try FileManager.default.createDirectory(at: store.url(JSONStore.accountsFileName),
                                                withIntermediateDirectories: true)
        let (list, err) = store.loadAccounts()
        XCTAssertNotNil(err)
        XCTAssertTrue(list.accounts.isEmpty)
    }

    func testAccountsFileWithoutSecretsField() throws {
        let a = Account(vendor: .openai, kind: .apiKey, label: "Key")
        try store.saveAccounts(AccountList(accounts: [a]))
        let text = try String(contentsOf: store.url(JSONStore.accountsFileName), encoding: .utf8)
        XCTAssertFalse(text.lowercased().contains("secret"))
        XCTAssertFalse(text.lowercased().contains("token"))
    }

    // MARK: Routing

    func testMissingRoutingFileLoadsDirect() {
        let (routing, err) = store.loadRouting()
        XCTAssertNil(err)
        XCTAssertEqual(routing, RoutingConfig())
        XCTAssertEqual(routing.defaultSelection, .direct)
    }

    func testRoutingRoundTrip() throws {
        let route = Route(name: "Main", chain: [RouteTarget(accountID: UUID()),
                                               RouteTarget(accountID: UUID(), model: .named("gpt-5"), smallModel: "gpt-5-mini")])
        let routing = RoutingConfig(routes: [route], defaultSelection: .route(route.id))
        try store.saveRouting(routing)
        let (loaded, err) = store.loadRouting()
        XCTAssertNil(err)
        XCTAssertEqual(loaded, routing)
    }

    func testBrokenRoutingFileIsReportedAndLeftUntouched() throws {
        let broken = try writeRaw("not json at all", to: JSONStore.routingFileName)
        let (routing, err) = store.loadRouting()
        XCTAssertNotNil(err)
        XCTAssertEqual(routing, RoutingConfig())
        XCTAssertEqual(try Data(contentsOf: store.url(JSONStore.routingFileName)), broken)
    }

    func testErrorMessagesNameTheFile() throws {
        _ = try writeRaw("{", to: JSONStore.accountsFileName)
        _ = try writeRaw("{", to: JSONStore.routingFileName)
        XCTAssertTrue(store.loadAccounts().error?.contains("accounts.json") == true)
        XCTAssertTrue(store.loadRouting().error?.contains("routing.json") == true)
    }

    // MARK: Reconcile

    func testReconcilePrunesChainEntriesForDeletedAccounts() {
        let kept = Account(vendor: .claude, kind: .apiKey, label: "Kept")
        let gone = UUID()
        let route = Route(name: "R", chain: [RouteTarget(accountID: gone), RouteTarget(accountID: kept.id),
                                            RouteTarget(accountID: gone, model: .named("x"))])
        let other = Route(name: "Only gone", chain: [RouteTarget(accountID: gone)])
        let routing = RoutingConfig(routes: [route, other], defaultSelection: .route(other.id))
        let out = JSONStore.reconcile(accounts: AccountList(accounts: [kept]), routing: routing)
        XCTAssertEqual(out.route(route.id)?.chain.map(\.accountID), [kept.id])
        XCTAssertEqual(out.route(other.id)?.chain, [])
        // Routes themselves, and the default pointing at one, survive even when emptied.
        XCTAssertEqual(out.routes.map(\.id), [route.id, other.id])
        XCTAssertEqual(out.defaultSelection, .route(other.id))
    }

    func testReconcileWithNoAccountsEmptiesEveryChain() {
        let route = Route(name: "R", chain: [RouteTarget(accountID: UUID())])
        let out = JSONStore.reconcile(accounts: AccountList(), routing: RoutingConfig(routes: [route]))
        XCTAssertEqual(out.route(route.id)?.chain, [])
    }

    func testReconcileLeavesConsistentConfigUnchanged() {
        let a = Account(vendor: .gemini, kind: .apiKey, label: "G")
        let routing = RoutingConfig(routes: [Route(name: "R", chain: [RouteTarget(accountID: a.id)])])
        XCTAssertEqual(JSONStore.reconcile(accounts: AccountList(accounts: [a]), routing: routing), routing)
    }
}
