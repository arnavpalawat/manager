import Foundation

// MARK: Errors

/// Why a secret could not be stored or read. Cases carry no secret material, only what went
/// wrong, so an error can be shown or logged without leaking a key.
public enum SecretStoreError: Error, Equatable, Sendable, CustomStringConvertible {
    /// Nothing left after trimming surrounding whitespace.
    case empty
    /// Longer than `SecretText.maxBytes`; no real key or token is anywhere near that.
    case tooLong
    /// Contains a newline, NUL or another control or format character. A secret is one line of
    /// text that ends up in an HTTP header, so anything else is a paste mistake or an attack.
    case invalidCharacters
    /// The stored file is a symlink, is not owned by this user, or is readable or writable by
    /// group or other. It is refused rather than trusted, since someone else could have
    /// planted or read it.
    case insecureFile
    /// Something other than a regular file sits where the secret should be.
    case notAFile
    /// A file system call failed. Holds the operation and the system's reason, never a path
    /// fragment that could hold user text and never the secret.
    case io(String)

    public var description: String {
        switch self {
        case .empty: return "The secret is empty."
        case .tooLong: return "The secret is too long."
        case .invalidCharacters: return "The secret contains line breaks or control characters."
        case .insecureFile: return "The stored secret file has unsafe permissions or is a link; save it again."
        case .notAFile: return "The stored secret is not a regular file."
        case .io(let reason): return "Could not access the stored secret: \(reason)."
        }
    }
}

// MARK: Validation

/// The rules both stores apply, so a secret accepted by the in-memory fake is exactly one the
/// file store would accept.
enum SecretText {
    static let maxBytes = 16 * 1024

    /// Trims surrounding whitespace and checks what is left is one line of printable text.
    static func clean(_ raw: String) throws -> String {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { throw SecretStoreError.empty }
        guard s.utf8.count <= maxBytes else { throw SecretStoreError.tooLong }
        let bad = CharacterSet.controlCharacters.union(.newlines).union(.illegalCharacters)
        guard !s.unicodeScalars.contains(where: { bad.contains($0) }) else {
            throw SecretStoreError.invalidCharacters
        }
        return s
    }
}

// MARK: File store

/// Keeps each account's secret as one line in `AccountPaths.secretFile(for:)`, mode 0600, in
/// an account folder that is 0700.
///
/// Writes go to a temporary file in the same folder that is created owner-only from the very
/// first byte (`open` with `O_CREAT|O_EXCL` and mode 0600), flushed with `fsync`, then renamed
/// over the old file. A reader therefore sees either the old secret or the new one, never half
/// of one, and the secret is never on disk with wider permissions even for a moment.
public struct FileSecretStore: SecretStore {
    public let paths: AccountPaths

    public init(paths: AccountPaths) { self.paths = paths }

    public func secret(for account: UUID) throws -> String? {
        let path = paths.secretFile(for: account).path
        var st = stat()
        if lstat(path, &st) != 0 {
            if errno == ENOENT { return nil }
            throw Self.ioError("stat")
        }
        try Self.checkSafe(st)
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ELOOP { throw SecretStoreError.insecureFile }
            if errno == ENOENT { return nil }
            throw Self.ioError("open")
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        // Checked again on the open descriptor: the file could have been swapped since lstat.
        var opened = stat()
        guard fstat(fd, &opened) == 0 else { throw Self.ioError("stat") }
        try Self.checkSafe(opened)
        let data: Data
        do {
            data = try handle.read(upToCount: SecretText.maxBytes + 2) ?? Data()
        } catch {
            throw SecretStoreError.io("read failed")
        }
        guard data.count <= SecretText.maxBytes + 1 else { throw SecretStoreError.tooLong }
        guard let text = String(data: data, encoding: .utf8) else { throw SecretStoreError.invalidCharacters }
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return nil }
        return try SecretText.clean(text)
    }

    public func setSecret(_ secret: String, for account: UUID) throws {
        let value = try SecretText.clean(secret)
        do {
            try paths.prepare(account)
        } catch {
            throw SecretStoreError.io("could not create the account folder")
        }
        let final = paths.secretFile(for: account).path
        let temp = paths.directory(for: account).appendingPathComponent(".secret-\(UUID().uuidString).tmp").path
        let fd = open(temp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        guard fd >= 0 else { throw Self.ioError("create") }
        var ok = false
        defer { if !ok { unlink(temp) } }
        do {
            defer { close(fd) }
            // The umask can only narrow the mode; this makes 0600 exact rather than "at most".
            guard fchmod(fd, 0o600) == 0 else { throw Self.ioError("chmod") }
            try Self.writeAll(fd, Data((value + "\n").utf8))
            guard fsync(fd) == 0 else { throw Self.ioError("fsync") }
        }
        guard rename(temp, final) == 0 else { throw Self.ioError("rename") }
        ok = true
        Self.syncDirectory(paths.directory(for: account).path)
    }

    public func removeSecret(for account: UUID) throws {
        if unlink(paths.secretFile(for: account).path) != 0, errno != ENOENT {
            throw Self.ioError("remove")
        }
    }

    // MARK: Helpers

    private static func checkSafe(_ st: stat) throws {
        let type = st.st_mode & S_IFMT
        if type == S_IFLNK { throw SecretStoreError.insecureFile }
        guard type == S_IFREG else { throw SecretStoreError.notAFile }
        guard st.st_mode & 0o077 == 0, st.st_uid == getuid() else { throw SecretStoreError.insecureFile }
    }

    private static func writeAll(_ fd: Int32, _ data: Data) throws {
        try data.withUnsafeBytes { (buf: UnsafeRawBufferPointer) in
            guard let base = buf.baseAddress else { return }
            var offset = 0
            while offset < buf.count {
                let n = write(fd, base + offset, buf.count - offset)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw ioError("write")
                }
                offset += n
            }
        }
    }

    /// Makes the rename itself durable. Best effort: the data is already safe either way.
    private static func syncDirectory(_ path: String) {
        let fd = open(path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { return }
        fsync(fd)
        close(fd)
    }

    private static func ioError(_ operation: String) -> SecretStoreError {
        .io("\(operation) failed (\(String(cString: strerror(errno))))")
    }
}

// MARK: In-memory store

/// A `SecretStore` that never touches disk, for tests and previews. Applies the same
/// validation as `FileSecretStore` so tests exercise the real rules.
public final class InMemorySecretStore: SecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var secrets: [UUID: String]

    public init(_ secrets: [UUID: String] = [:]) {
        self.secrets = secrets.compactMapValues { try? SecretText.clean($0) }
    }

    public func secret(for account: UUID) throws -> String? {
        lock.lock(); defer { lock.unlock() }
        return secrets[account]
    }

    public func setSecret(_ secret: String, for account: UUID) throws {
        let value = try SecretText.clean(secret)
        lock.lock(); defer { lock.unlock() }
        secrets[account] = value
    }

    public func removeSecret(for account: UUID) throws {
        lock.lock(); defer { lock.unlock() }
        secrets[account] = nil
    }
}
