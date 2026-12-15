import Foundation

/// What Manager's zsh integration reports over its private OSC 6973 channel.
/// Offsets are in Unicode scalars, matching zsh's character indexing in multibyte mode.
public enum PromptReport: Equatable, Sendable {
    /// The line editor is active with this text and cursor.
    case editing(text: String, cursor: Int)
    /// The line was accepted or abandoned; no editable input until the next report.
    case ended

    public static let oscCode = 6973

    /// Parses `s;<cursor>;<encoded text>` or `e`. In the encoded text every character outside
    /// a safe ASCII set arrives as `%<hex codepoint>;`. Anything malformed returns nil.
    public static func parse(_ payload: [UInt8]) -> PromptReport? {
        guard let s = String(bytes: payload, encoding: .utf8) else { return nil }
        if s == "e" { return .ended }
        let parts = s.split(separator: ";", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0] == "s", let cursor = Int(parts[1]), cursor >= 0,
              let text = decode(parts[2]) else { return nil }
        guard cursor <= text.unicodeScalars.count else { return nil }
        return .editing(text: text, cursor: cursor)
    }

    static func decode(_ enc: Substring) -> String? {
        var out = String.UnicodeScalarView()
        var it = enc.unicodeScalars.makeIterator()
        while let c = it.next() {
            guard c == "%" else {
                guard c.isASCII, c.value >= 0x20 else { return nil }
                out.append(c)
                continue
            }
            var hex = ""
            while let h = it.next(), h != ";" {
                hex.unicodeScalars.append(h)
                if hex.count > 6 { return nil }
            }
            guard let v = UInt32(hex, radix: 16), let scalar = Unicode.Scalar(v) else { return nil }
            out.append(scalar)
        }
        return String(out)
    }

    /// Bytes that ask the zsh integration to delete characters `range` (scalar offsets).
    public static func deleteCommand(_ range: Range<Int>) -> String {
        "\u{1b}[6973~\(range.lowerBound),\(range.upperBound);"
    }
}
