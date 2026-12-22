import XCTest
@testable import ManagerKit

final class SecretStoresTests: XCTestCase {
    var root: URL!
    var paths: AccountPaths!
    var store: FileSecretStore!
    let account = UUID()
    let secret = "sk-ant-api03-SECRETVALUE_0123456789abcdef"

    override func setUp() {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("secrets-\(UUID().uuidString)")
        paths = AccountPaths(root: root)
        store = FileSecretStore(paths: paths)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: root) }

    private func mode(_ url: URL) -> mode_t {
        var st = stat()
        XCTAssertEqual(lstat(url.path, &st), 0)
        return st.st_mode & 0o777
    }

    private func assertThrows(_ expected: SecretStoreError, _ body: () throws -> Void,
                              file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try body(), file: file, line: line) { error in
            XCTAssertEqual(error as? SecretStoreError, expected, file: file, line: line)
            XCTAssertFalse("\(error)".contains("SECRETVALUE"), file: file, line: line)
            XCTAssertFalse(error.localizedDescription.contains("SECRETVALUE"), file: file, line: line)
        }
    }

    // MARK: File store

    func testMissingSecretReadsAsNil() throws {
        XCTAssertNil(try store.secret(for: account))
    }

    func testRoundTripTrimsSurroundingWhitespace() throws {
        try store.setSecret("  \t\(secret)\n", for: account)
        XCTAssertEqual(try store.secret(for: account), secret)
        let raw = try String(contentsOf: paths.secretFile(for: account), encoding: .utf8)
        XCTAssertEqual(raw, secret + "\n")
    }

    func testCreatedFileIsOwnerOnlyAndFoldersAre0700() throws {
        try store.setSecret(secret, for: account)
        XCTAssertEqual(mode(paths.secretFile(for: account)), 0o600)
        XCTAssertEqual(mode(paths.directory(for: account)), 0o700)
        XCTAssertEqual(mode(root), 0o700)
    }

    func testFileStaysOwnerOnlyUnderPermissiveUmask() throws {
        let old = umask(0)
        defer { umask(old) }
        try store.setSecret(secret, for: account)
        XCTAssertEqual(mode(paths.secretFile(for: account)), 0o600)
    }

    func testReplaceIsAtomicAndLeavesNoTemporaryFiles() throws {
        try store.setSecret(secret, for: account)
        var before = stat()
        XCTAssertEqual(lstat(paths.secretFile(for: account).path, &before), 0)
        try store.setSecret("sk-ant-api03-second", for: account)
        var after = stat()
        XCTAssertEqual(lstat(paths.secretFile(for: account).path, &after), 0)
        // A rename installs a new inode; an in-place rewrite would keep the old one.
        XCTAssertNotEqual(before.st_ino, after.st_ino)
        XCTAssertEqual(try store.secret(for: account), "sk-ant-api03-second")
        let names = try FileManager.default.contentsOfDirectory(atPath: paths.directory(for: account).path)
        XCTAssertEqual(names, ["secret"])
    }

    func testReplaceOverSymlinkReplacesTheLinkNotItsTarget() throws {
        try paths.prepare(account)
        let target = root.appendingPathComponent("elsewhere")
        try Data("original".utf8).write(to: target)
        try FileManager.default.createSymbolicLink(at: paths.secretFile(for: account), withDestinationURL: target)
        try store.setSecret(secret, for: account)
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "original")
        XCTAssertEqual(try store.secret(for: account), secret)
    }

    func testSymlinkedSecretIsRefused() throws {
        try paths.prepare(account)
        let target = root.appendingPathComponent("planted")
        try Data("sk-ant-api03-planted\n".utf8).write(to: target)
        chmod(target.path, 0o600)
        try FileManager.default.createSymbolicLink(at: paths.secretFile(for: account), withDestinationURL: target)
        assertThrows(.insecureFile) { _ = try store.secret(for: account) }
    }

    func testGroupOrOtherReadableSecretIsRefused() throws {
        try store.setSecret(secret, for: account)
        for loose: mode_t in [0o640, 0o604, 0o620, 0o644] {
            XCTAssertEqual(chmod(paths.secretFile(for: account).path, loose), 0)
            assertThrows(.insecureFile) { _ = try store.secret(for: account) }
        }
    }

    func testDirectoryInPlaceOfSecretIsRefused() throws {
        try FileManager.default.createDirectory(at: paths.secretFile(for: account), withIntermediateDirectories: true)
        assertThrows(.notAFile) { _ = try store.secret(for: account) }
    }

    func testOversizedFileIsRefused() throws {
        try store.setSecret(secret, for: account)
        let big = Data(repeating: 0x61, count: SecretText.maxBytes + 10)
        let fd = open(paths.secretFile(for: account).path, O_WRONLY | O_TRUNC)
        XCTAssertGreaterThanOrEqual(fd, 0)
        _ = big.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        close(fd)
        assertThrows(.tooLong) { _ = try store.secret(for: account) }
    }

    func testFileWithControlCharactersIsRefused() throws {
        try store.setSecret(secret, for: account)
        let fd = open(paths.secretFile(for: account).path, O_WRONLY | O_TRUNC)
        _ = Data("sk-a\u{0}b\nsecond line\n".utf8).withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        close(fd)
        assertThrows(.invalidCharacters) { _ = try store.secret(for: account) }
    }

    func testBlankFileReadsAsNil() throws {
        try store.setSecret(secret, for: account)
        let fd = open(paths.secretFile(for: account).path, O_WRONLY | O_TRUNC)
        _ = Data("\n".utf8).withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        close(fd)
        XCTAssertNil(try store.secret(for: account))
    }

    func testValidationRejectsBadSecretsWithoutWriting() {
        assertThrows(.empty) { try store.setSecret("", for: account) }
        assertThrows(.empty) { try store.setSecret(" \n\t ", for: account) }
        assertThrows(.tooLong) { try store.setSecret(String(repeating: "a", count: SecretText.maxBytes + 1), for: account) }
        assertThrows(.invalidCharacters) { try store.setSecret("SECRETVALUE\nmore", for: account) }
        assertThrows(.invalidCharacters) { try store.setSecret("SECRETVALUE\u{0}", for: account) }
        assertThrows(.invalidCharacters) { try store.setSecret("SECRET\u{1B}[31mVALUE", for: account) }
        assertThrows(.invalidCharacters) { try store.setSecret("SECRET\rVALUE", for: account) }
        assertThrows(.invalidCharacters) { try store.setSecret("SECRET\u{200E}VALUE", for: account) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.secretFile(for: account).path))
    }

    func testSecretAtExactLimitIsAccepted() throws {
        let max = String(repeating: "a", count: SecretText.maxBytes)
        try store.setSecret(max, for: account)
        XCTAssertEqual(try store.secret(for: account), max)
    }

    func testRemoveDeletesAndMissingIsNotAnError() throws {
        try store.setSecret(secret, for: account)
        try store.removeSecret(for: account)
        XCTAssertNil(try store.secret(for: account))
        XCTAssertNoThrow(try store.removeSecret(for: account))
        XCTAssertNoThrow(try store.removeSecret(for: UUID()))
    }

    func testAccountsAreIsolated() throws {
        let other = UUID()
        try store.setSecret(secret, for: account)
        try store.setSecret("sk-other", for: other)
        XCTAssertEqual(try store.secret(for: account), secret)
        XCTAssertEqual(try store.secret(for: other), "sk-other")
    }

    func testConcurrentWritesLeaveOneCompleteValue() throws {
        let values = (0..<20).map { "sk-value-\($0)-" + String(repeating: "x", count: 2_000) }
        let s = store!, a = account
        let failures = NSCountedSet()
        DispatchQueue.concurrentPerform(iterations: values.count) { i in
            do { try s.setSecret(values[i], for: a) } catch { failures.add(i) }
        }
        XCTAssertEqual(failures.count, 0)
        XCTAssertTrue(values.contains(try XCTUnwrap(store.secret(for: account))))
        let names = try FileManager.default.contentsOfDirectory(atPath: paths.directory(for: account).path)
        XCTAssertEqual(names, ["secret"])
    }

    func testErrorDescriptionsNeverContainTheSecret() {
        let all: [SecretStoreError] = [.empty, .tooLong, .invalidCharacters, .insecureFile, .notAFile, .io("x")]
        for e in all {
            XCTAssertFalse(e.description.isEmpty)
            XCTAssertFalse(e.description.contains("SECRETVALUE"))
        }
    }

    // MARK: In-memory store

    func testInMemoryRoundTripAndRemove() throws {
        let mem = InMemorySecretStore()
        XCTAssertNil(try mem.secret(for: account))
        try mem.setSecret(" \(secret) ", for: account)
        XCTAssertEqual(try mem.secret(for: account), secret)
        try mem.removeSecret(for: account)
        XCTAssertNil(try mem.secret(for: account))
        XCTAssertNoThrow(try mem.removeSecret(for: account))
    }

    func testInMemoryAppliesTheSameValidation() {
        let mem = InMemorySecretStore()
        assertThrows(.empty) { try mem.setSecret("  ", for: account) }
        assertThrows(.invalidCharacters) { try mem.setSecret("a\nb", for: account) }
        assertThrows(.tooLong) { try mem.setSecret(String(repeating: "a", count: SecretText.maxBytes + 1), for: account) }
        XCTAssertNil(try mem.secret(for: account))
    }

    func testInMemoryInitialValuesAreCleaned() throws {
        let bad = UUID()
        let mem = InMemorySecretStore([account: "  key  ", bad: "a\nb"])
        XCTAssertEqual(try mem.secret(for: account), "key")
        XCTAssertNil(try mem.secret(for: bad))
    }
}
