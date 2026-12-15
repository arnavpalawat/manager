import AppKit
import ManagerKit

/// "Keyboard Shortcuts" settings: every `ShortcutAction`, grouped by category, with a
/// recorder per row. All edits go through `KeymapStore.shared.update`, which persists and
/// broadcasts `didChange`; this window re-renders from that notification like everyone else.
///
/// Recording: one row at a time. While recording, the dispatcher is suspended and a local
/// event monitor (installed only for the duration) takes the next keyDown as the chord.
/// Esc cancels; bare modifier presses are ignored; clicking outside the recording cell or
/// the window resigning key cancels.
@MainActor
final class ShortcutsWindowController: NSWindowController, NSWindowDelegate,
    NSTableViewDataSource, NSTableViewDelegate, ShortcutCellDelegate {

    enum Row: Equatable {
        case group(ShortcutAction.Category)
        case action(ShortcutAction)
    }

    /// A recorded chord already used elsewhere, awaiting Replace / Cancel.
    struct Conflict: Equatable {
        let action: ShortcutAction
        let chord: KeyChord
        let others: [ShortcutAction]
    }

    private static let actionColumn = NSUserInterfaceItemIdentifier("action")
    private static let shortcutColumn = NSUserInterfaceItemIdentifier("shortcut")
    private static let resetColumn = NSUserInterfaceItemIdentifier("reset")
    private static let groupCell = NSUserInterfaceItemIdentifier("group")

    private let keys: KeyDispatcher
    let rows: [Row]
    let tableView = NSTableView()
    private let messageLabel = NSTextField(wrappingLabelWithString: "")
    private let replaceButton = NSButton(title: "Replace", target: nil, action: nil)
    private let cancelButton = NSButton(title: "Cancel", target: nil, action: nil)
    private let banner = NSStackView()

    /// The action whose recorder is listening, if any.
    private(set) var recording: ShortcutAction?
    private(set) var pendingConflict: Conflict?
    private var monitor: Any?
    private var suspendedBefore = false

    /// The inline message currently shown (empty when none).
    var message: String { banner.isHidden ? "" : messageLabel.stringValue }

    init(keys: KeyDispatcher) {
        self.keys = keys
        var rows: [Row] = []
        for category in ShortcutAction.Category.allCases {
            let actions = ShortcutAction.allCases.filter { $0.category == category }
            guard !actions.isEmpty else { continue }
            rows.append(.group(category))
            rows += actions.map(Row.action)
        }
        self.rows = rows

        let window = ShortcutsWindow(
            contentRect: NSRect(x: 0, y: 0, width: 560, height: 600),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Keyboard Shortcuts"
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = Theme.sidebarBackground
        window.minSize = NSSize(width: 440, height: 320)
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.delegate = self
        buildContent(in: window)
        window.setFrameAutosaveName("ManagerShortcutsWindow")
        if !window.setFrameUsingName("ManagerShortcutsWindow") { window.center() }

        NotificationCenter.default.addObserver(
            self, selector: #selector(keymapDidChange(_:)), name: KeymapStore.didChange, object: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    // MARK: Layout

    private func buildContent(in window: NSWindow) {
        let content = NSView()

        let actionCol = NSTableColumn(identifier: Self.actionColumn)
        actionCol.title = "Action"
        actionCol.minWidth = 160
        actionCol.width = 300
        let shortcutCol = NSTableColumn(identifier: Self.shortcutColumn)
        shortcutCol.title = "Shortcut"
        shortcutCol.minWidth = 156
        shortcutCol.width = 156
        let resetCol = NSTableColumn(identifier: Self.resetColumn)
        resetCol.title = ""
        resetCol.minWidth = 64
        resetCol.width = 64
        [actionCol, shortcutCol, resetCol].forEach(tableView.addTableColumn)

        tableView.dataSource = self
        tableView.delegate = self
        tableView.rowHeight = 28
        tableView.style = .plain
        tableView.selectionHighlightStyle = .none
        tableView.usesAlternatingRowBackgroundColors = false
        tableView.backgroundColor = Theme.terminalBackground
        tableView.gridStyleMask = []
        tableView.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        tableView.allowsColumnReordering = false

        let scroll = NSScrollView()
        scroll.documentView = tableView
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.drawsBackground = true
        scroll.backgroundColor = Theme.terminalBackground

        messageLabel.textColor = Theme.gitModified
        messageLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        for (b, sel) in [(replaceButton, #selector(replacePending(_:))), (cancelButton, #selector(cancelPending(_:)))] {
            b.bezelStyle = .rounded
            b.controlSize = .small
            b.target = self
            b.action = sel
        }
        banner.orientation = .horizontal
        banner.spacing = 8
        banner.edgeInsets = NSEdgeInsets(top: 6, left: 12, bottom: 6, right: 12)
        banner.addArrangedSubview(messageLabel)
        banner.addArrangedSubview(replaceButton)
        banner.addArrangedSubview(cancelButton)
        banner.isHidden = true

        let hint = NSTextField(labelWithString: "Click a shortcut to record a new one. Esc cancels.")
        hint.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        hint.textColor = .secondaryLabelColor
        hint.lineBreakMode = .byTruncatingTail
        hint.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let resetAllButton = NSButton(title: "Reset All", target: self, action: #selector(resetAll(_:)))
        resetAllButton.bezelStyle = .rounded
        let bottom = NSStackView(views: [hint, NSView(), resetAllButton])
        bottom.orientation = .horizontal
        bottom.edgeInsets = NSEdgeInsets(top: 8, left: 12, bottom: 10, right: 12)

        let stack = NSStackView(views: [scroll, banner, bottom])
        stack.orientation = .vertical
        stack.spacing = 0
        stack.alignment = .leading
        stack.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            stack.topAnchor.constraint(equalTo: content.topAnchor),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            scroll.widthAnchor.constraint(equalTo: stack.widthAnchor),
            banner.widthAnchor.constraint(equalTo: stack.widthAnchor),
            bottom.widthAnchor.constraint(equalTo: stack.widthAnchor),
        ])
        scroll.setContentHuggingPriority(.defaultLow, for: .vertical)
        window.contentView = content
        tableView.reloadData()
    }

    // MARK: Table

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, isGroupRow row: Int) -> Bool {
        if case .group = rows[row] { return true }
        return false
    }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { false }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        switch rows[row] {
        case .group(let category):
            let cell = tableView.makeView(withIdentifier: Self.groupCell, owner: nil) as? ShortcutLabelCell
                ?? ShortcutLabelCell(identifier: Self.groupCell, group: true)
            cell.textField?.stringValue = category.rawValue.uppercased()
            return cell
        case .action(let action):
            switch tableColumn?.identifier {
            case Self.shortcutColumn?:
                let cell = tableView.makeView(withIdentifier: ShortcutRecorderCell.id, owner: nil) as? ShortcutRecorderCell
                    ?? ShortcutRecorderCell()
                cell.delegate = self
                configure(cell, action)
                return cell
            case Self.resetColumn?:
                let cell = tableView.makeView(withIdentifier: ShortcutResetCell.id, owner: nil) as? ShortcutResetCell
                    ?? ShortcutResetCell()
                cell.delegate = self
                configure(cell, action)
                return cell
            default:
                let cell = tableView.makeView(withIdentifier: Self.actionColumn, owner: nil) as? ShortcutLabelCell
                    ?? ShortcutLabelCell(identifier: Self.actionColumn, group: false)
                cell.textField?.stringValue = action.title
                return cell
            }
        }
    }

    private func configure(_ cell: ShortcutRecorderCell, _ action: ShortcutAction) {
        cell.configure(action, chord: KeymapStore.shared.keymap.chord(for: action), recording: recording == action)
    }

    private func configure(_ cell: ShortcutResetCell, _ action: ShortcutAction) {
        cell.configure(action, customized: KeymapStore.shared.keymap.isCustomized(action))
    }

    /// Rows never change, only their state, so cells are updated in place. That keeps a
    /// button that is mid-click alive (a reload would swap it out from under the click).
    private func refreshCells() {
        tableView.enumerateAvailableRowViews { rowView, _ in
            for c in 0..<rowView.numberOfColumns {
                switch rowView.view(atColumn: c) {
                case let cell as ShortcutRecorderCell: if let a = cell.action { configure(cell, a) }
                case let cell as ShortcutResetCell: if let a = cell.action { configure(cell, a) }
                default: break
                }
            }
        }
    }

    func row(of action: ShortcutAction) -> Int? { rows.firstIndex(of: .action(action)) }

    func recorderCell(for action: ShortcutAction, makeIfNecessary: Bool = false) -> ShortcutRecorderCell? {
        guard let r = row(of: action), let c = tableView.tableColumns.firstIndex(where: { $0.identifier == Self.shortcutColumn })
        else { return nil }
        return tableView.view(atColumn: c, row: r, makeIfNecessary: makeIfNecessary) as? ShortcutRecorderCell
    }

    func resetCell(for action: ShortcutAction, makeIfNecessary: Bool = false) -> ShortcutResetCell? {
        guard let r = row(of: action), let c = tableView.tableColumns.firstIndex(where: { $0.identifier == Self.resetColumn })
        else { return nil }
        return tableView.view(atColumn: c, row: r, makeIfNecessary: makeIfNecessary) as? ShortcutResetCell
    }

    @objc private func keymapDidChange(_ note: Notification) {
        refreshCells()
    }

    // MARK: Cell callbacks

    func recorderClicked(_ action: ShortcutAction) {
        if recording == action { cancelRecording() } else { startRecording(action) }
    }

    func clearClicked(_ action: ShortcutAction) {
        cancelRecording()
        dismissMessage()
        apply { try $0.set(nil, for: action) }
    }

    func resetClicked(_ action: ShortcutAction) {
        cancelRecording()
        dismissMessage()
        apply { $0.reset(action) }
    }

    @objc func resetAll(_ sender: Any?) {
        cancelRecording()
        dismissMessage()
        apply { $0.resetAll() }
    }

    // MARK: Recording

    func startRecording(_ action: ShortcutAction) {
        cancelRecording()
        dismissMessage()
        recording = action
        suspendedBefore = keys.isSuspended
        keys.isSuspended = true
        monitor = NSEvent.addLocalMonitorForEvents(
            matching: [.keyDown, .flagsChanged, .leftMouseDown, .rightMouseDown, .otherMouseDown]
        ) { [weak self] event in
            guard let self else { return event }
            return self.routeWhileRecording(event)
        }
        refreshCells()
    }

    /// Stops listening without changing anything. Safe to call when not recording.
    func cancelRecording() {
        guard recording != nil else { return }
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        recording = nil
        keys.isSuspended = suspendedBefore
        refreshCells()
    }

    var isRecording: Bool { recording != nil }

    private func routeWhileRecording(_ event: NSEvent) -> NSEvent? {
        switch event.type {
        case .keyDown, .flagsChanged:
            // Keys always go to the key window; if that isn't us, we've lost the user.
            guard event.window === window else { cancelRecording(); return event }
            return handleRecorderEvent(event) ? nil : event
        default:
            // A click inside the recording cell (its button toggles off, × clears) is left
            // to the cell; any other click cancels and then proceeds normally.
            if event.window === window, let action = recording,
               let cell = recorderCell(for: action), let content = window?.contentView,
               let hit = content.hitTest(content.superview?.convert(event.locationInWindow, from: nil)
                                         ?? event.locationInWindow),
               hit.isDescendant(of: cell) {
                return event
            }
            cancelRecording()
            return event
        }
    }

    /// Handle one event while recording. Returns true when the event was consumed.
    /// Called by the monitor, and directly by the self-test with synthetic events.
    @discardableResult
    func handleRecorderEvent(_ event: NSEvent) -> Bool {
        guard let action = recording else { return false }
        switch event.type {
        case .flagsChanged:
            return false // a bare modifier press: keep listening
        case .keyDown:
            break
        default:
            return false
        }
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if event.keyCode == 53, flags.isEmpty {
            cancelRecording()
            return true
        }
        guard let chord = KeyChord(event: event) else {
            NSSound.beep() // a key we can't represent: keep listening
            return true
        }
        cancelRecording()
        propose(chord, for: action)
        return true
    }

    /// Validate a recorded chord and bind it, or explain why not.
    func propose(_ chord: KeyChord, for action: ShortcutAction) {
        dismissMessage()
        if chord.typesText {
            showMessage(Self.typesTextMessage(chord), prompt: false)
            return
        }
        let map = KeymapStore.shared.keymap
        guard map.chord(for: action) != chord else { return }
        let others = map.conflicts(for: chord, excluding: action)
        if !others.isEmpty {
            pendingConflict = Conflict(action: action, chord: chord, others: others)
            let names = others.map(\.title).joined(separator: ", ")
            showMessage("\(chord.display) is used by \(names)", prompt: true)
            return
        }
        apply { try $0.set(chord, for: action) }
    }

    static func typesTextMessage(_ chord: KeyChord) -> String {
        "\(chord.display) types text — add ⌘ or ⌃"
    }

    @objc func replacePending(_ sender: Any?) {
        guard let p = pendingConflict else { return }
        dismissMessage()
        apply { try $0.assign(p.chord, to: p.action) }
    }

    @objc func cancelPending(_ sender: Any?) {
        dismissMessage()
    }

    // MARK: Messages

    private func showMessage(_ text: String, prompt: Bool) {
        messageLabel.stringValue = text
        replaceButton.isHidden = !prompt
        cancelButton.isHidden = !prompt
        banner.isHidden = false
    }

    private func dismissMessage() {
        pendingConflict = nil
        messageLabel.stringValue = ""
        banner.isHidden = true
    }

    private func apply(_ body: (inout Keymap) throws -> Void) {
        do {
            try KeymapStore.shared.update(body)
        } catch KeymapError.typesText(let chord) {
            showMessage(Self.typesTextMessage(chord), prompt: false)
        } catch {
            showMessage("Could not change shortcut: \(error)", prompt: false)
        }
    }

    // MARK: NSWindowDelegate

    func windowDidResignKey(_ notification: Notification) {
        cancelRecording()
    }

    func windowWillClose(_ notification: Notification) {
        cancelRecording()
        dismissMessage()
    }
}

/// Closes on Esc and ⌘W. The dispatcher deliberately ignores pane actions (⌘W is Close
/// Pane) outside the main window and the menus never match key equivalents themselves,
/// so without this ⌘W would do nothing here. While recording, the recorder's monitor
/// consumes keys before they reach the window, so both stay recordable.
@MainActor
final class ShortcutsWindow: NSWindow {
    private static let closeChord = KeyChord(.char("w"), [.cmd])

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.type == .keyDown, KeyChord(event: event) == Self.closeChord {
            performClose(nil)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func cancelOperation(_ sender: Any?) {
        performClose(nil)
    }

    override func keyDown(with event: NSEvent) {
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if event.keyCode == 53, flags.isEmpty {
            cancelOperation(nil)
        } else {
            super.keyDown(with: event)
        }
    }
}
