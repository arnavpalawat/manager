/// Cheap geometry for monospaced text, so views can be sized without laying it out.
public enum TextMetrics {
    /// Upper bound on the widest line, in monospace columns. One pass over UTF-8 bytes:
    /// a tab counts as 8 columns, any non-ASCII scalar as 2 (covers CJK/emoji). It is
    /// only used to size a no-wrap text container, so over-estimating is harmless.
    public static func widestLineColumns(_ text: String) -> Int {
        var text = text
        return text.withUTF8 { bytes in
            var widest = 0, cols = 0
            for b in bytes {
                switch b {
                case 0x0A: widest = max(widest, cols); cols = 0
                case 0x09: cols += 8
                case 0x80..<0xC0: break          // UTF-8 continuation byte
                case 0xC0...: cols += 2           // first byte of a non-ASCII scalar
                default: cols += 1
                }
            }
            return max(widest, cols)
        }
    }
}
