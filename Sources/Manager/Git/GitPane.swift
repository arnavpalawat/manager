import AppKit
import ManagerKit

/// Git status tile: branch, ahead/behind, changes and recent commits.
/// Rendered as one attributed string in one text view (no cell views).
final class GitPane: NSView, TilePane {
    let paneID: PaneID
    private let textView: NSTextView
    private let queue = DispatchQueue(label: "manager.git-pane", qos: .utility)

    private(set) var repoRoot: String?
    private(set) var snapshot: Snapshot?

    struct Snapshot: Equatable {
        var root: String
        var status: GitStatus?
        var commits: [GitCommit]
    }

    // Refresh coalescing (touched on main only).
    private var inFlight = false
    private var pending = false

    init(id: PaneID = PaneID()) {
        paneID = id
        textView = NSTextView(usingTextLayoutManager: true)
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = Theme.terminalBackground.cgColor

        textView.isEditable = false
        textView.isSelectable = true
        textView.drawsBackground = false
        textView.textContainerInset = NSSize(width: 10, height: 8)
        textView.autoresizingMask = [.width]
        let scroll = NSScrollView()
        scroll.documentView = textView
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scroll)
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.topAnchor.constraint(equalTo: topAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        render()
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    // MARK: TilePane

    func focusContent() { window?.makeFirstResponder(textView) }
    func shutdown() { repoRoot = nil }

    // MARK: Data

    /// Point the tile at a repo root (nil = not in a repo). Refreshes if it changed.
    func setRepo(_ root: String?) {
        guard root != repoRoot else { return }
        repoRoot = root
        snapshot = nil
        render()
        refresh()
    }

    /// Re-read git state off the main thread. Calls made while a refresh runs collapse into one.
    func refresh() {
        guard let root = repoRoot else { return }
        if inFlight { pending = true; return }
        inFlight = true
        queue.async { [weak self] in
            let snap = Snapshot(root: root, status: GitRepo.status(root), commits: GitRepo.log(root))
            DispatchQueue.main.async {
                guard let self else { return }
                self.inFlight = false
                // Drop results for a repo we've since moved away from.
                if self.repoRoot == root, snap != self.snapshot {
                    self.snapshot = snap
                    self.render()
                }
                if self.pending { self.pending = false; self.refresh() }
            }
        }
    }

    // MARK: Rendering

    private func render() {
        let out = NSMutableAttributedString()
        func add(_ s: String, _ color: NSColor = Theme.terminalForeground, size: CGFloat = 12,
                 weight: NSFont.Weight = .regular, mono: Bool = false) {
            let font = mono ? NSFont.monospacedSystemFont(ofSize: size, weight: weight)
                            : NSFont.systemFont(ofSize: size, weight: weight)
            out.append(NSAttributedString(string: s, attributes: [.font: font, .foregroundColor: color]))
        }

        guard let root = repoRoot else {
            add("Not a git repository", .secondaryLabelColor)
            textView.textStorage?.setAttributedString(out)
            return
        }
        add((root as NSString).lastPathComponent + "\n", size: 13, weight: .semibold)
        guard let snap = snapshot else {
            add("Loading…", .secondaryLabelColor)
            textView.textStorage?.setAttributedString(out)
            return
        }
        guard let st = snap.status else {
            add("git status failed", Theme.gitDeleted)
            textView.textStorage?.setAttributedString(out)
            return
        }

        add("⎇ " + (st.branch ?? "detached @ \(st.oid?.prefix(7) ?? "?")"), Theme.focusAccent, weight: .medium)
        if let up = st.upstream {
            add("  → \(up)", .secondaryLabelColor, size: 11)
            if st.ahead > 0 { add("  ↑\(st.ahead)", Theme.gitAdded, size: 11) }
            if st.behind > 0 { add("  ↓\(st.behind)", Theme.gitModified, size: 11) }
        }
        add("\n\n")

        if !st.isDirty { add("Working tree clean\n\n", .secondaryLabelColor) }

        func section(_ title: String, _ rows: [(Character, String)]) {
            guard !rows.isEmpty else { return }
            add("\(title.uppercased())  \(rows.count)\n", .secondaryLabelColor, size: 10, weight: .semibold)
            for (code, path) in rows.prefix(200) {
                add(" \(code) ", Theme.gitColor(code), mono: true)
                add(path + "\n", Theme.terminalForeground, size: 12)
            }
            if rows.count > 200 { add("   … \(rows.count - 200) more\n", .secondaryLabelColor, size: 11) }
            add("\n")
        }
        section("Conflicts", st.conflicted.map { ("U", $0) })
        section("Staged", st.staged.map { c in (c.code, c.origPath.map { "\($0) → \(c.path)" } ?? c.path) })
        section("Changes", st.unstaged.map { ($0.code, $0.path) })
        section("Untracked", st.untracked.map { ("?", $0) })

        if !snap.commits.isEmpty {
            add("RECENT COMMITS\n", .secondaryLabelColor, size: 10, weight: .semibold)
            for c in snap.commits {
                add(c.hash + " ", Theme.syntax(.number), size: 11, mono: true)
                add(c.subject, Theme.terminalForeground, size: 12)
                add("  \(c.relativeDate)\n", .secondaryLabelColor, size: 10)
            }
        }
        textView.textStorage?.setAttributedString(out)
    }

    /// For tests.
    var renderedText: String { textView.string }
}
