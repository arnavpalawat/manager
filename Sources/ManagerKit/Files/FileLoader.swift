import Foundation

/// Loads files for the read-only viewer with hard memory limits.
public enum FileLoader {
    public static let maxBytes = 2 * 1024 * 1024

    public enum Content: Equatable {
        case text(String)
        case binary
        case tooLarge(bytes: Int)
        case unreadable
    }

    public static func load(_ path: String, maxBytes: Int = maxBytes) -> Content {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let size = (attrs[.size] as? NSNumber)?.intValue else { return .unreadable }
        if size > maxBytes { return .tooLarge(bytes: size) }
        guard let data = FileManager.default.contents(atPath: path) else { return .unreadable }
        if looksBinary(data) { return .binary }
        if let s = String(data: data, encoding: .utf8) { return .text(s) }
        // Latin-1 decodes any byte sequence, so legacy-encoded text still shows.
        return .text(String(data: data, encoding: .isoLatin1) ?? "")
    }

    /// Git's heuristic: a NUL byte in the first 8 KB means binary.
    public static func looksBinary(_ data: Data) -> Bool {
        data.prefix(8192).contains(0)
    }
}
