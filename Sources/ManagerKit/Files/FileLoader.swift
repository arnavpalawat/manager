import Foundation

/// Loads files for the viewer/editor with hard memory limits.
public enum FileLoader {
    public static let maxBytes = 2 * 1024 * 1024

    public enum Content: Equatable {
        /// `encoding` is what the bytes were decoded as, so a save can write the same encoding back.
        case text(String, encoding: String.Encoding = .utf8)
        case binary
        case tooLarge(bytes: Int)
        case unreadable
    }

    /// One descriptor for both the size check and the read, so a file that grows in
    /// between can't push us past `maxBytes`. Non-regular files (FIFOs, devices, sockets)
    /// are refused: reading them could block forever.
    public static func load(_ path: String, maxBytes: Int = maxBytes) -> Content {
        let fd = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return .unreadable }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return .unreadable }
        if Int(st.st_size) > maxBytes { return .tooLarge(bytes: Int(st.st_size)) }

        // Buffer sized from fstat (+1 byte to notice growth); grows only if the file
        // grows mid-read, and never past maxBytes + 1.
        let cap = maxBytes + 1
        var data = Data(count: min(cap, Int(st.st_size) + 1))
        var total = 0
        var ok = true
        while true {
            if total == data.count {
                if data.count >= cap { break }
                data.count = min(cap, data.count * 2)
            }
            let n = data.withUnsafeMutableBytes { read(fd, $0.baseAddress! + total, $0.count - total) }
            if n > 0 { total += n; continue }
            if n < 0 && errno == EINTR { continue }
            ok = n == 0
            break
        }
        guard ok else { return .unreadable }
        if total > maxBytes { return .tooLarge(bytes: total) }
        data.count = total

        if looksBinary(data) { return .binary }
        if let s = String(data: data, encoding: .utf8) { return .text(s) }
        // Latin-1 decodes any byte sequence, so legacy-encoded text still shows.
        return .text(String(data: data, encoding: .isoLatin1) ?? "", encoding: .isoLatin1)
    }

    /// Git's heuristic: a NUL byte in the first 8 KB means binary.
    public static func looksBinary(_ data: Data) -> Bool {
        data.prefix(8192).contains(0)
    }
}
