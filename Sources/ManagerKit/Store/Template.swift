import Foundation

/// A reusable layout: tiles, startup commands and folders relative to `${root}`.
/// Stored as hand-editable JSON in `templates/<name>.json`.
public struct Template: Codable, Equatable, Sendable {
    public static let rootToken = "${root}"

    public var name: String
    public var layout: SavedLayout

    public init(name: String, layout: SavedLayout) {
        self.name = name; self.layout = layout
    }

    /// Capture a live layout. Folders inside `root` become `${root}/…`; others stay absolute.
    public static func make(name: String, from layout: SavedLayout, root: String) -> Template {
        let root = root.hasSuffix("/") && root.count > 1 ? String(root.dropLast()) : root
        var l = layout
        for (id, spec) in l.panes {
            guard let cwd = spec.cwd else { continue }
            if cwd == root {
                l.panes[id]?.cwd = rootToken
            } else if cwd.hasPrefix(root + "/") {
                l.panes[id]?.cwd = rootToken + cwd.dropFirst(root.count)
            }
        }
        return Template(name: name, layout: l)
    }

    /// A concrete layout for `root`: `${root}` (and `~`) expanded, fresh pane ids.
    public func instantiate(root: String) -> SavedLayout {
        var l = layout.withFreshIDs()
        for (id, spec) in l.panes {
            guard var cwd = spec.cwd else { continue }
            if cwd.hasPrefix(Self.rootToken) { cwd = root + cwd.dropFirst(Self.rootToken.count) }
            l.panes[id]?.cwd = (cwd as NSString).expandingTildeInPath
        }
        return l
    }

    /// File name for a template name (no path separators or leading dots).
    public static func fileName(for name: String) -> String {
        let cleaned = name.map { "/:\\".contains($0) ? "-" : $0 }
        let s = String(cleaned).trimmingCharacters(in: CharacterSet(charactersIn: ". ").union(.whitespaces))
        return "templates/" + (s.isEmpty ? "template" : s) + ".json"
    }
}

extension JSONStore {
    /// All valid templates, sorted by name. Broken files are skipped, not fatal.
    public func loadTemplates() -> [Template] {
        let dir = url("templates")
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "json" }
            .compactMap { try? JSONDecoder().decode(Template.self, from: Data(contentsOf: $0)) }
            .filter { $0.layout.isValid }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    public func saveTemplate(_ t: Template) throws {
        try save(t, to: Template.fileName(for: t.name))
    }
}
