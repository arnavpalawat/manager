import AppKit
import ManagerKit

/// Tile showing working-tree changes attributed to terminals, grouped by source
/// or as a timeline. A view onto the shared `VCSTracker`; holds no attribution state.
final class ChangesPane: NSView, TilePane {
    enum Mode: Int { case grouped, timeline }

    let paneID = PaneID()
    private let tracker: VCSTracker
    /// Display name for a pane, or nil if it no longer exists.
    private let label: (PaneID) -> String?
    /// Live panes in reading order (matches ⌘1–9).
    private let order: () -> [PaneID]
    private let onFocusPane: (PaneID) -> Void

    private(set) var mode: Mode = .grouped
    private var subscription: UUID?
    private let title = NSTextField(labelWithString: "")
    private let modeControl = NSSegmentedControl(labels: ["Grouped", "Timeline"], trackingMode: .selectOne,
                                                 target: nil, action: nil)
    private let outline = NSOutlineView()
    private let placeholder = NSTextField(labelWithString: "")

    /// Rows are rebuilt on every update; groups keep collapse state by key.
    private(set) var rows: [Row] = []
    private var collapsed: Set<ChangeGroup.Key> = []
    private var isReloading = false

    final class Row {
        enum Kind {
            case group(ChangeGroup.Key, title: String, count: Int)
            case file(FileRecord)
            case event(ChangeEvent)
        }
        let kind: Kind
        var children: [Row]
        init(_ kind: Kind, children: [Row] = []) { self.kind = kind; self.children = children }
    }

    init(tracker: VCSTracker, label: @escaping (PaneID) -> String?, order: @escaping () -> [PaneID],
         onFocusPane: @escaping (PaneID) -> Void) {
        self.tracker = tracker
        self.label = label
        self.order = order
        self.onFocusPane = onFocusPane
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = Theme.terminalBackground.cgColor
        buildViews()
        subscription = tracker.subscribe { [weak self] in self?.reload() }
        reload()
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    // MARK: TilePane

    func focusContent() { window?.makeFirstResponder(outline) }

    func shutdown() {
        if let subscription { tracker.unsubscribe(subscription) }
        subscription = nil
    }

    // MARK: Layout

    private func buildViews() {
        title.font = .systemFont(ofSize: 11, weight: .semibold)
        title.textColor = Theme.terminalForeground
        title.lineBreakMode = .byTruncatingMiddle
        modeControl.controlSize = .small
        modeControl.selectedSegment = mode.rawValue
        modeControl.target = self
        modeControl.action = #selector(modeChanged(_:))

        let header = NSStackView(views: [title, NSView(), modeControl])
        header.orientation = .horizontal
        header.edgeInsets = NSEdgeInsets(top: 4, left: 8, bottom: 4, right: 6)
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let column = NSTableColumn(identifier: .init("main"))
        outline.addTableColumn(column)
        outline.outlineTableColumn = column
        outline.headerView = nil
        outline.backgroundColor = Theme.terminalBackground
        outline.rowSizeStyle = .small
        outline.indentationPerLevel = 12
        outline.style = .plain
        outline.dataSource = self
        outline.delegate = self
        outline.target = self
        outline.action = #selector(rowClicked(_:))

        let scroll = NSScrollView()
        scroll.documentView = outline
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.autohidesScrollers = true

        placeholder.textColor = .secondaryLabelColor
        placeholder.alignment = .center

        for v in [header, scroll, placeholder] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: topAnchor),
            header.leadingAnchor.constraint(equalTo: leadingAnchor),
            header.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.topAnchor.constraint(equalTo: header.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            placeholder.centerXAnchor.constraint(equalTo: scroll.centerXAnchor),
            placeholder.centerYAnchor.constraint(equalTo: scroll.centerYAnchor),
            placeholder.widthAnchor.constraint(lessThanOrEqualTo: scroll.widthAnchor, constant: -16),
        ])
    }

    // MARK: Data

    @objc private func modeChanged(_ sender: NSSegmentedControl) {
        setMode(Mode(rawValue: sender.selectedSegment) ?? .grouped)
    }

    func setMode(_ m: Mode) {
        mode = m
        modeControl.selectedSegment = m.rawValue
        reload()
    }

    func reload() {
        let attributor = tracker.attributor
        switch tracker.state {
        case .idle, .starting:
            title.stringValue = "Changes"
            placeholder.stringValue = "Loading…"
        case .notARepo:
            title.stringValue = "Changes"
            placeholder.stringValue = "The session folder is not in a git repository."
        case .tracking(let root):
            title.stringValue = "Changes · \((root as NSString).lastPathComponent)"
            placeholder.stringValue = mode == .grouped ? "No changes." : "No changes observed yet."
        }

        switch mode {
        case .grouped:
            let groups = attributor?.grouped(order: order()) ?? []
            rows = groups.map { g in
                Row(.group(g.key, title: groupTitle(g.key), count: g.files.count),
                    children: g.files.map { Row(.file($0)) })
            }
        case .timeline:
            rows = (attributor?.timeline ?? []).reversed().map { Row(.event($0)) }
        }
        placeholder.isHidden = !rows.isEmpty

        isReloading = true
        outline.reloadData()
        for r in rows {
            if case .group(let key, _, _) = r.kind, !collapsed.contains(key) { outline.expandItem(r) }
        }
        isReloading = false
    }

    private func groupTitle(_ key: ChangeGroup.Key) -> String {
        switch key {
        case .terminal(let id): return label(id) ?? "Closed terminal"
        case .ambiguous: return "Ambiguous (several terminals busy)"
        case .external: return "External (no terminal busy)"
        case .unobserved: return "Not observed (dirty before tracking)"
        }
    }

    @objc private func rowClicked(_ sender: Any?) {
        guard let row = outline.item(atRow: outline.clickedRow) as? Row else { return }
        switch row.kind {
        case .group(.terminal(let id), _, _): onFocusPane(id)
        case .event(let e): if case .terminal(let id) = e.attribution { onFocusPane(id) }
        default: break
        }
    }

    // MARK: Cell text

    private static let timeFormat: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    private func text(for row: Row) -> NSAttributedString {
        let s = NSMutableAttributedString()
        let mono = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        func add(_ str: String, _ color: NSColor, _ font: NSFont = mono) {
            s.append(NSAttributedString(string: str, attributes: [.foregroundColor: color, .font: font]))
        }
        switch row.kind {
        case .group(let key, let title, let count):
            let color: NSColor = { if case .terminal = key { return Theme.terminalForeground }; return .secondaryLabelColor }()
            add(title, color, .systemFont(ofSize: 11, weight: .semibold))
            add("  \(count)", .secondaryLabelColor, .systemFont(ofSize: 11))
        case .file(let r):
            addStatus(r.change, to: add)
            add(displayPath(r.change), Theme.terminalForeground)
            if !r.suspects.isEmpty {
                add("  " + r.suspects.map { label($0) ?? "closed" }.sorted().joined(separator: " / "), .secondaryLabelColor)
            }
        case .event(let e):
            add(Self.timeFormat.string(from: e.time) + "  ", .secondaryLabelColor)
            addStatus(PathChange(path: e.path, kind: e.kind), to: add)
            add(e.path, Theme.terminalForeground)
            add("  " + attributionText(e.attribution), .secondaryLabelColor)
        }
        return s
    }

    /// Same letters and colours as the git tile.
    private func addStatus(_ c: PathChange, to add: (String, NSColor, NSFont) -> Void) {
        add("\(c.code) ", Theme.gitColor(c.code), NSFont.monospacedSystemFont(ofSize: 11, weight: .bold))
    }

    private func displayPath(_ c: PathChange) -> String {
        if case .renamed(let from) = c.kind { return "\(from) → \(c.path)" }
        return c.path
    }

    private func attributionText(_ a: Attribution) -> String {
        switch a {
        case .terminal(let id): return label(id) ?? "closed terminal"
        case .ambiguous(let ids): return "ambiguous: " + ids.map { label($0) ?? "closed" }.sorted().joined(separator: " / ")
        case .external: return "external"
        }
    }
}

extension ChangesPane: NSOutlineViewDataSource, NSOutlineViewDelegate {
    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        (item as? Row)?.children.count ?? rows.count
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        (item as? Row)?.children[index] ?? rows[index]
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        !((item as? Row)?.children.isEmpty ?? true)
    }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let row = item as? Row else { return nil }
        let id = NSUserInterfaceItemIdentifier("cell")
        let cell = outlineView.makeView(withIdentifier: id, owner: nil) as? NSTableCellView ?? {
            let c = NSTableCellView()
            c.identifier = id
            let t = NSTextField(labelWithString: "")
            t.lineBreakMode = .byTruncatingMiddle
            t.translatesAutoresizingMaskIntoConstraints = false
            c.addSubview(t)
            c.textField = t
            NSLayoutConstraint.activate([
                t.leadingAnchor.constraint(equalTo: c.leadingAnchor, constant: 2),
                t.trailingAnchor.constraint(equalTo: c.trailingAnchor, constant: -2),
                t.centerYAnchor.constraint(equalTo: c.centerYAnchor),
            ])
            return c
        }()
        cell.textField?.attributedStringValue = text(for: row)
        return cell
    }

    func outlineViewItemDidCollapse(_ notification: Notification) {
        guard !isReloading, let row = notification.userInfo?["NSObject"] as? Row,
              case .group(let key, _, _) = row.kind else { return }
        collapsed.insert(key)
    }

    func outlineViewItemDidExpand(_ notification: Notification) {
        guard !isReloading, let row = notification.userInfo?["NSObject"] as? Row,
              case .group(let key, _, _) = row.kind else { return }
        collapsed.remove(key)
    }
}
