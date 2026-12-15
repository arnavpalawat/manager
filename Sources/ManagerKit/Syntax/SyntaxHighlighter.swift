import Foundation

/// Single-pass lexical highlighter for the read-only viewer.
/// Deliberately not a parser: comments, strings, numbers, keywords and
/// capitalised type names are enough for VS Code–style reading, at a tiny
/// fraction of the binary size and memory of tree-sitter grammars.
public enum TokenKind: Sendable, Equatable {
    case comment, string, number, keyword, type
}

public struct Token: Equatable, Sendable {
    /// UTF-16 offsets, directly usable as NSRange on NSString/NSTextStorage.
    public let location: Int
    public let length: Int
    public let kind: TokenKind
}

public struct LanguageSpec: Sendable {
    public var lineComments: [String] = []
    public var blockComments: [(open: String, close: String)] = []
    public var stringDelims: [String] = ["\"", "'"]
    /// Triple-quoted strings checked before single delimiters (Python, Swift, Kotlin).
    public var multilineStrings: [String] = []
    public var keywords: Set<String> = []
    /// Highlight Capitalised identifiers as types (C-family convention).
    public var capitalizedTypes = false
}

public enum SyntaxHighlighter {
    public static func language(forPath path: String) -> LanguageSpec? {
        let name = (path as NSString).lastPathComponent.lowercased()
        let ext = (path as NSString).pathExtension.lowercased()
        if ["makefile", "dockerfile", "gemfile", "rakefile"].contains(name) { return Languages.hashComments }
        if name.hasPrefix(".") && ext.isEmpty { return Languages.hashComments } // .env, .gitignore, .zshrc
        if name.hasPrefix(".env.") { return Languages.hashComments } // .env.local, .env.production
        return Languages.byExtension[ext]
    }

    public static func tokenize(_ text: String, _ lang: LanguageSpec) -> [Token] {
        let s = Array(text.utf16)
        let n = s.count
        var tokens: [Token] = []
        var i = 0

        let lineComments = lang.lineComments.map { Array($0.utf16) }
        let blocks = lang.blockComments.map { (Array($0.open.utf16), Array($0.close.utf16)) }
        let multis = lang.multilineStrings.map { Array($0.utf16) }
        let delims = lang.stringDelims.map { Array($0.utf16) }
        let keywords = KeywordTable(lang.keywords)
        // ASCII units that can open a comment or string; any other unit skips the prefix checks.
        var opensConstruct = [Bool](repeating: false, count: 128)
        for p in lineComments + blocks.map(\.0) + multis + delims {
            if let f = p.first, f < 128 { opensConstruct[Int(f)] = true }
        }
        let nonASCIIOpener = (lineComments + blocks.map(\.0) + multis + delims).contains { ($0.first ?? 0) >= 128 }

        @inline(__always) func at(_ i: Int, _ p: [UInt16]) -> Bool {
            guard i + p.count <= n else { return false }
            for k in 0..<p.count where s[i + k] != p[k] { return false }
            return true
        }
        @inline(__always) func isIdentStart(_ c: UInt16) -> Bool {
            (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || c == 95 || c == 36 || c >= 0x80
        }
        @inline(__always) func isIdent(_ c: UInt16) -> Bool { isIdentStart(c) || (c >= 48 && c <= 57) }
        @inline(__always) func isDigit(_ c: UInt16) -> Bool { c >= 48 && c <= 57 }

        scan: while i < n {
            let c = s[i]

            if c < 128 ? opensConstruct[Int(c)] : nonASCIIOpener {
                for p in lineComments where at(i, p) {
                    var j = i + p.count
                    while j < n && s[j] != 10 { j += 1 }
                    tokens.append(Token(location: i, length: j - i, kind: .comment))
                    i = j
                    continue scan
                }
                for (open, close) in blocks where at(i, open) {
                    var j = i + open.count
                    while j < n && !at(j, close) { j += 1 }
                    j = min(n, j + close.count)
                    tokens.append(Token(location: i, length: j - i, kind: .comment))
                    i = j
                    continue scan
                }
                for q in multis where at(i, q) {
                    var j = i + q.count
                    while j < n && !at(j, q) { j += (s[j] == 92 ? 2 : 1) }
                    j = min(n, j + q.count)
                    tokens.append(Token(location: i, length: j - i, kind: .string))
                    i = j
                    continue scan
                }
                for q in delims where at(i, q) {
                    // Single-line string: ends at the closing delimiter or end of line.
                    var j = i + q.count
                    while j < n && s[j] != 10 && !at(j, q) { j += (s[j] == 92 ? 2 : 1) }
                    j = min(n, j < n && s[j] != 10 ? j + q.count : j)
                    tokens.append(Token(location: i, length: j - i, kind: .string))
                    i = j
                    continue scan
                }
            }

            if isDigit(c) {
                var j = i + 1
                // Hex, underscores, decimals, exponents, suffixes: a loose but safe run.
                while j < n && (isIdent(s[j]) || s[j] == 46) { j += 1 }
                tokens.append(Token(location: i, length: j - i, kind: .number))
                i = j
                continue
            }

            if isIdentStart(c) {
                var j = i + 1
                while j < n && isIdent(s[j]) { j += 1 }
                if keywords.contains(s, i, j) {
                    tokens.append(Token(location: i, length: j - i, kind: .keyword))
                } else if lang.capitalizedTypes, c >= 65 && c <= 90 {
                    tokens.append(Token(location: i, length: j - i, kind: .type))
                }
                i = j
                continue
            }
            i += 1
        }
        return tokens
    }
}

/// Keyword lookup over a UTF-16 slice without allocating a String per identifier.
/// Built once per tokenize call (tens of words), queried once per identifier.
struct KeywordTable {
    private var buckets: [UInt64: [[UInt16]]] = [:]
    private var maxLength = 0

    init(_ words: Set<String>) {
        for w in words {
            let u = Array(w.utf16)
            buckets[Self.hash(u, 0, u.count), default: []].append(u)
            maxLength = max(maxLength, u.count)
        }
    }

    /// FNV-1a over s[lo..<hi].
    @inline(__always) static func hash(_ s: [UInt16], _ lo: Int, _ hi: Int) -> UInt64 {
        var h: UInt64 = 0xcbf29ce484222325
        for k in lo..<hi { h = (h ^ UInt64(s[k])) &* 0x100000001b3 }
        return h
    }

    @inline(__always) func contains(_ s: [UInt16], _ lo: Int, _ hi: Int) -> Bool {
        guard hi - lo <= maxLength, let candidates = buckets[Self.hash(s, lo, hi)] else { return false }
        outer: for c in candidates where c.count == hi - lo {
            for k in 0..<c.count where c[k] != s[lo + k] { continue outer }
            return true
        }
        return false
    }
}

enum Languages {
    static let cFamilyKeywords: Set<String> = [
        "if", "else", "for", "while", "do", "switch", "case", "default", "break", "continue", "return",
        "true", "false", "null", "nil", "void", "const", "static", "struct", "enum", "class", "public",
        "private", "protected", "import", "new", "this", "self", "try", "catch", "throw", "throws",
    ]

    static let swift = LanguageSpec(
        lineComments: ["//"], blockComments: [("/*", "*/")], stringDelims: ["\""], multilineStrings: ["\"\"\""],
        keywords: cFamilyKeywords.union(["func", "let", "var", "guard", "in", "init", "deinit", "extension",
                                         "protocol", "final", "override", "some", "any", "async", "await",
                                         "inout", "where", "defer", "fileprivate", "internal", "open",
                                         "typealias", "associatedtype", "weak", "unowned", "lazy", "mutating",
                                         "Self", "super", "is", "as", "repeat", "indirect", "@objc"]),
        capitalizedTypes: true)

    static let js = LanguageSpec(
        lineComments: ["//"], blockComments: [("/*", "*/")], stringDelims: ["\"", "'"], multilineStrings: ["`"],
        keywords: cFamilyKeywords.union(["function", "let", "var", "of", "in", "async", "await", "export",
                                         "from", "extends", "implements", "interface", "type", "typeof",
                                         "instanceof", "undefined", "yield", "delete", "as", "readonly",
                                         "declare", "namespace", "finally", "super", "keyof"]),
        capitalizedTypes: true)

    static let rust = LanguageSpec(
        lineComments: ["//"], blockComments: [("/*", "*/")], stringDelims: ["\""],
        keywords: ["fn", "let", "mut", "pub", "impl", "trait", "struct", "enum", "mod", "use", "crate", "self",
                   "Self", "super", "match", "if", "else", "for", "while", "loop", "return", "break", "continue",
                   "as", "where", "move", "ref", "async", "await", "dyn", "const", "static", "unsafe", "true",
                   "false", "in", "type"],
        capitalizedTypes: true)

    static let go = LanguageSpec(
        lineComments: ["//"], blockComments: [("/*", "*/")], stringDelims: ["\"", "'"], multilineStrings: ["`"],
        keywords: ["func", "var", "const", "type", "struct", "interface", "map", "chan", "package", "import",
                   "if", "else", "for", "range", "switch", "case", "default", "return", "break", "continue",
                   "go", "defer", "select", "nil", "true", "false", "fallthrough", "goto"],
        capitalizedTypes: true)

    static let cLike = LanguageSpec(
        lineComments: ["//"], blockComments: [("/*", "*/")], stringDelims: ["\"", "'"],
        keywords: cFamilyKeywords.union(["int", "char", "float", "double", "long", "short", "unsigned",
                                         "signed", "sizeof", "typedef", "extern", "inline", "auto", "goto",
                                         "namespace", "template", "typename", "virtual", "override", "using",
                                         "final", "extends", "implements", "interface", "package", "fun",
                                         "val", "var", "when", "object", "abstract", "boolean", "#include",
                                         "#define", "nullptr", "delete", "operator"]),
        capitalizedTypes: true)

    static let python = LanguageSpec(
        lineComments: ["#"], stringDelims: ["\"", "'"], multilineStrings: ["\"\"\"", "'''"],
        keywords: ["def", "class", "if", "elif", "else", "for", "while", "return", "import", "from", "as",
                   "with", "try", "except", "finally", "raise", "pass", "break", "continue", "lambda", "yield",
                   "async", "await", "in", "is", "not", "and", "or", "None", "True", "False", "self", "global",
                   "nonlocal", "assert", "del", "match", "case"],
        capitalizedTypes: true)

    static let ruby = LanguageSpec(
        lineComments: ["#"], stringDelims: ["\"", "'"],
        keywords: ["def", "class", "module", "if", "elsif", "else", "unless", "end", "do", "while", "until",
                   "for", "in", "return", "yield", "begin", "rescue", "ensure", "nil", "true", "false", "self",
                   "require", "attr_reader", "attr_accessor", "then", "case", "when"],
        capitalizedTypes: true)

    static let shell = LanguageSpec(
        lineComments: ["#"], stringDelims: ["\"", "'"],
        keywords: ["if", "then", "else", "elif", "fi", "for", "in", "do", "done", "while", "until", "case",
                   "esac", "function", "return", "export", "local", "readonly", "source", "echo", "exit"])

    static let hashComments = LanguageSpec(lineComments: ["#"], stringDelims: ["\"", "'"],
                                           keywords: ["true", "false", "null", "yes", "no"])

    static let json = LanguageSpec(stringDelims: ["\""], keywords: ["true", "false", "null"])

    static let css = LanguageSpec(blockComments: [("/*", "*/")], stringDelims: ["\"", "'"],
                                  keywords: ["important", "media", "import", "keyframes"])

    static let markup = LanguageSpec(blockComments: [("<!--", "-->")], stringDelims: ["\""])

    static let sql = LanguageSpec(
        lineComments: ["--"], blockComments: [("/*", "*/")], stringDelims: ["'"],
        keywords: ["select", "from", "where", "insert", "into", "update", "delete", "create", "table", "join",
                   "left", "right", "inner", "on", "and", "or", "not", "null", "group", "by", "order", "limit",
                   "SELECT", "FROM", "WHERE", "INSERT", "INTO", "UPDATE", "DELETE", "CREATE", "TABLE", "JOIN",
                   "LEFT", "RIGHT", "INNER", "ON", "AND", "OR", "NOT", "NULL", "GROUP", "BY", "ORDER", "LIMIT"])

    static let byExtension: [String: LanguageSpec] = {
        var m: [String: LanguageSpec] = [:]
        for e in ["swift"] { m[e] = swift }
        for e in ["js", "jsx", "ts", "tsx", "mjs", "cjs", "mts", "cts", "svelte", "vue"] { m[e] = js }
        for e in ["rs"] { m[e] = rust }
        for e in ["go"] { m[e] = go }
        for e in ["c", "h", "cc", "cpp", "cxx", "hpp", "hh", "m", "mm", "java", "kt", "kts", "cs", "scala",
                  "dart", "zig", "glsl", "metal"] { m[e] = cLike }
        for e in ["py", "pyi"] { m[e] = python }
        for e in ["rb", "rake"] { m[e] = ruby }
        for e in ["sh", "bash", "zsh", "fish"] { m[e] = shell }
        for e in ["yml", "yaml", "toml", "ini", "cfg", "conf", "env", "properties", "r"] { m[e] = hashComments }
        for e in ["json", "jsonc", "lock"] { m[e] = json }
        for e in ["css", "scss", "less"] { m[e] = css }
        for e in ["html", "htm", "xml", "svg", "plist", "xib", "storyboard"] { m[e] = markup }
        for e in ["sql"] { m[e] = sql }
        return m
    }()
}
