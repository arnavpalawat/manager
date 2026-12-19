import AppKit
import ManagerKit

/// Git tile, GitKraken-style: a header (repo, branch, upstream), a commit graph across all
/// branches with a WIP row on top, and a resizable panel listing working-tree changes.
/// Read-only: it never runs git commands that change the repo.
final class GitPane: NSView, TilePane {
    let paneID: PaneID
    private let header = NSTextField(labelWithString: "")
    private let graphView = GitGraphView()
    private let graphScroll = NSScrollView()
    private let changesView: NSTextView
    private let split = NSSplitView()
    private var splitPositioned = false
    private let queue = DispatchQueue(label: "manager.git-pane", qos: .utility)

    private(set) var repoRoot: String?
    private(set) var snapshot: Snapshot?

    struct Snapshot: Equatable {
        var root: String
        var status: GitStatus?
        var commits: [GitGraphCommit]
    }

    init(id: PaneID = PaneID()) {
        paneID = id
        changesView = NSTextView(usingTextLayoutManager: true)
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = Theme.terminalBackground.cgColor

        header.lineBreakMode = .byTruncatingTail
        header.translatesAutoresizingMaskIntoConstraints = false
        let headerBar = NSView()
        headerBar.wantsLayer = true
        headerBar.layer?.backgroundColor = Theme.sidebarBackground.cgColor
        headerBar.translatesAutoresizingMaskIntoConstraints = false
        headerBar.addSubview(header)

        graphScroll.documentView = graphView
        graphScroll.hasVerticalScroller = true
        graphScroll.autohidesScrollers = true
        graphScroll.drawsBackground = false
        graphScroll.contentView.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(graphClipResized),
                                               name: NSView.frameDidChangeNotification, object: graphScroll.contentView)

        changesView.isEditable = false
        changesView.isSelectable = true
        changesView.drawsBackground = false
        changesView.textContainerInset = NSSize(width: 10, height: 8)
        changesView.autoresizingMask = [.width]
        let changesScroll = NSScrollView()
        changesScroll.documentView = changesView
        changesScroll.hasVerticalScroller = true
        changesScroll.autohidesScrollers = true
        changesScroll.drawsBackground = false

        split.isVertical = false
        split.dividerStyle = .thin
        split.addArrangedSubview(graphScroll)
        split.addArrangedSubview(changesScroll)
        split.setHoldingPriority(.defaultLow - 1, forSubviewAt: 0) // graph absorbs tile resizes
        split.translatesAutoresizingMaskIntoConstraints = false

        addSubview(headerBar)
        addSubview(split)
        NSLayoutConstraint.activate([
            headerBar.leadingAnchor.constraint(equalTo: leadingAnchor),
            headerBar.trailingAnchor.constraint(equalTo: trailingAnchor),
            headerBar.topAnchor.constraint(equalTo: topAnchor),
            headerBar.heightAnchor.constraint(equalToConstant: 30),
            header.leadingAnchor.constraint(equalTo: headerBar.leadingAnchor, constant: 10),
            header.trailingAnchor.constraint(lessThanOrEqualTo: headerBar.trailingAnchor, constant: -10),
            header.centerYAnchor.constraint(equalTo: headerBar.centerYAnchor),
            split.leadingAnchor.constraint(equalTo: leadingAnchor),
            split.trailingAnchor.constraint(equalTo: trailingAnchor),
            split.topAnchor.constraint(equalTo: headerBar.bottomAnchor),
            split.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        render()
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func layout() {
        super.layout()
        // Give the changes panel about a third of the tile the first time we have a real size.
        if !splitPositioned, split.bounds.height > 60 {
            splitPositioned = true
            split.setPosition(round(split.bounds.height * 0.65), ofDividerAt: 0)
        }
    }

    @objc private func graphClipResized() { graphView.resize() }

    // MARK: TilePane

    func focusContent() { window?.makeFirstResponder(changesView) }
    func shutdown() { setRepo(nil) }

    // MARK: Data

    /// Point the tile at a repo root (nil = not in a repo). Status comes from the shared
    /// RepoMonitor (live via FSEvents); the graph is re-read when HEAD or its upstream moves.
    func setRepo(_ root: String?) {
        guard root != repoRoot else { return }
        if let old = repoRoot { RepoMonitor.shared.unsubscribe(old, owner: self) }
        repoRoot = root
        snapshot = nil
        render()
        guard let root else { return }
        RepoMonitor.shared.subscribe(root, owner: self) { [weak self] status in
            self?.statusChanged(status, root: root)
        }
    }

    /// What, in a status, means the graph may have changed. Other branches moving elsewhere
    /// don't show up in status, so they are picked up on the next HEAD/upstream change.
    private static func graphKey(_ s: GitStatus?) -> [String] {
        [s?.oid ?? "", s?.branch ?? "", s?.upstream ?? "", "\(s?.ahead ?? 0)", "\(s?.behind ?? 0)"]
    }

    private func statusChanged(_ status: GitStatus?, root: String) {
        guard repoRoot == root else { return }
        let graphStale = snapshot == nil || Self.graphKey(snapshot?.status) != Self.graphKey(status)
        var next = snapshot ?? Snapshot(root: root, status: nil, commits: [])
        next.status = status
        snapshot = next
        render()
        guard graphStale else { return }
        queue.async { [weak self] in
            let commits = GitRepo.graph(root)
            DispatchQueue.main.async {
                // Drop results for a repo we've since moved away from.
                guard let self, self.repoRoot == root, self.snapshot?.commits != commits else { return }
                self.snapshot?.commits = commits
                self.render()
            }
        }
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        if let root = repoRoot { RepoMonitor.shared.unsubscribe(root, owner: self) }
    }

    // MARK: Rendering

    private func render() {
        renderHeader()
        renderGraph()
        renderChanges()
    }

    private static func attr(_ s: String, _ color: NSColor = Theme.terminalForeground, size: CGFloat = 12,
                             weight: NSFont.Weight = .regular, mono: Bool = false) -> NSAttributedString {
        let font = mono ? NSFont.monospacedSystemFont(ofSize: size, weight: weight)
                        : NSFont.systemFont(ofSize: size, weight: weight)
        return NSAttributedString(string: s, attributes: [.font: font, .foregroundColor: color])
    }

    private func renderHeader() {
        let out = NSMutableAttributedString()
        guard let root = repoRoot else {
            out.append(Self.attr("Not a git repository", .secondaryLabelColor))
            header.attributedStringValue = out
            return
        }
        out.append(Self.attr((root as NSString).lastPathComponent, size: 13, weight: .semibold))
        if let st = snapshot?.status {
            out.append(Self.attr("   ⎇ " + (st.branch ?? "detached @ \(st.oid?.prefix(7) ?? "?")"),
                                 Theme.focusAccent, weight: .medium))
            if let up = st.upstream {
                out.append(Self.attr("  → \(up)", .secondaryLabelColor, size: 11))
                if st.ahead > 0 { out.append(Self.attr("  ↑\(st.ahead)", Theme.gitAdded, size: 11, weight: .semibold)) }
                if st.behind > 0 { out.append(Self.attr("  ↓\(st.behind)", Theme.gitModified, size: 11, weight: .semibold)) }
            }
        } else if snapshot != nil {
            out.append(Self.attr("   git status failed", Theme.gitDeleted))
        } else {
            out.append(Self.attr("   Loading…", .secondaryLabelColor))
        }
        header.attributedStringValue = out
    }

    private func renderGraph() {
        guard let snap = snapshot else { graphView.setItems([]); return }
        let st = snap.status
        let headOid = st?.oid
        var nodes: [(id: String, parents: [String])] = []
        var kinds: [GitGraphView.Item.Kind] = []
        if let st, st.isDirty {
            nodes.append(("\u{0}WIP", headOid.map { [$0] } ?? []))
            kinds.append(.workInProgress(staged: st.staged.count, unstaged: st.unstaged.count,
                                         untracked: st.untracked.count, conflicted: st.conflicted.count))
        }
        for c in snap.commits {
            nodes.append((c.hash, c.parents))
            kinds.append(.commit(c, isHead: c.hash == headOid))
        }
        let rows = GraphLayout.layout(nodes)
        graphView.setItems(zip(kinds, rows).map { GitGraphView.Item(kind: $0, row: $1) })
    }

    private func renderChanges() {
        let out = NSMutableAttributedString()
        func add(_ s: String, _ color: NSColor = Theme.terminalForeground, size: CGFloat = 12,
                 weight: NSFont.Weight = .regular, mono: Bool = false) {
            out.append(Self.attr(s, color, size: size, weight: weight, mono: mono))
        }
        defer { changesView.textStorage?.setAttributedString(out) }
        guard let st = snapshot?.status else { return }
        if !st.isDirty { add("Working tree clean", .secondaryLabelColor); return }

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
        section("Unstaged", st.unstaged.map { ($0.code, $0.path) })
        section("Untracked", st.untracked.map { ("?", $0) })
    }

    /// For tests: header, graph rows, then the changes panel.
    var renderedText: String {
        [header.stringValue, graphView.renderedText, changesView.string].joined(separator: "\n")
    }

    /// For tests.
    var graphItemCount: Int { graphView.items.count }
}
