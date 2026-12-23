import AppKit
import ManagerKit

/// "Accounts": every login and API key the account gateway can route to, with the selected
/// account's settings underneath. All edits go through `GatewayController.shared`, which
/// stores secrets, persists the list and posts `didChange`; this window re-renders from that
/// notification like every other gateway view, so it never keeps a second copy of the truth.
///
/// Secrets only travel one way: the Key field is always shown empty, its text is handed to
/// `upsert(_:secret:)` on Save and cleared straight after, and nothing here reads a stored key.
@MainActor
final class AccountsWindowController: NSWindowController, NSWindowDelegate,
    NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate {

    /// One entry of the "+" menu: what the account is, and the label a new one starts with.
    struct NewKind: Equatable {
        let title: String
        let vendor: Vendor
        let kind: AccountKind
        let defaultLabel: String
    }

    static let newKinds: [NewKind] = [
        NewKind(title: "Claude subscription", vendor: .claude, kind: .subscription, defaultLabel: "Claude"),
        NewKind(title: "Claude API key", vendor: .claude, kind: .apiKey, defaultLabel: "Claude API"),
        NewKind(title: "ChatGPT subscription (Codex)", vendor: .openai, kind: .subscription, defaultLabel: "ChatGPT"),
        NewKind(title: "OpenAI API key", vendor: .openai, kind: .apiKey, defaultLabel: "OpenAI API"),
        NewKind(title: "Gemini Google login", vendor: .gemini, kind: .subscription, defaultLabel: "Gemini"),
        NewKind(title: "Gemini API key", vendor: .gemini, kind: .apiKey, defaultLabel: "Gemini API"),
    ]

    static let autosaveName = "ManagerAccountsWindow"
    private static let onColumn = NSUserInterfaceItemIdentifier("on")
    private static let labelColumn = NSUserInterfaceItemIdentifier("label")
    private static let typeColumn = NSUserInterfaceItemIdentifier("type")
    private static let statusColumn = NSUserInterfaceItemIdentifier("status")

    /// Presents the sign-in sheet for a subscription account on this window (set by the app
    /// delegate, which owns the sheet). Called by "Sign In…" and right after adding one.
    var onSignIn: ((Account, NSWindow) -> Void)?

    let tableView = NSTableView()
    /// Pull-down whose first item is the "+" title; the rest are `newKinds` in order.
    let addButton = NSPopUpButton(frame: .zero, pullsDown: true)
    let removeButton = NSButton(title: "−", target: nil, action: nil)
    let labelField = NSTextField()
    let keyField = NSSecureTextField()
    let saveKeyButton = NSButton(title: "Save", target: nil, action: nil)
    /// Orange note under the Key field when the typed text doesn't look like this vendor's key.
    let keyAdvisoryLabel = NSTextField(wrappingLabelWithString: "")
    let projectField = NSTextField()
    let signInButton = NSButton(title: "Sign In…", target: nil, action: nil)
    let clearCooldownButton = NSButton(title: "Clear Cooldown", target: nil, action: nil)
    /// Red: the accounts file could not be read, or the gateway is not listening.
    let footerLabel = NSTextField(wrappingLabelWithString: "")
    let geminiNoteLabel = NSTextField(wrappingLabelWithString: "")
    let revealFolderButton = NSButton(title: "Reveal Folder", target: nil, action: nil)
    let editRoutesButton = NSButton(title: "Edit Routes…", target: nil, action: nil)

    private let detailMessageLabel = NSTextField(wrappingLabelWithString: "")
    private let detailGrid = NSGridView()
    private let geminiRow = NSStackView()
    private var keyRow: NSGridRow?
    private var advisoryRow: NSGridRow?
    private var projectRow: NSGridRow?

    /// The table's rows, in `GatewayController.shared.accounts` order.
    private(set) var rows: [Account] = []
    /// The account whose values the detail fields hold. Commits use this rather than the
    /// table's selection, because a click on another row may change the selection first.
    private(set) var detailID: UUID?
    private var isObserving = false
    private var isReloading = false
    private var isSyncingDetail = false
    /// Set while the detail fields are resigned programmatically, so that doesn't commit.
    private var suppressCommit = false

    private var gateway: GatewayController { GatewayController.shared }

    init() {
        let window = ShortcutsWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 560),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Accounts"
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = Theme.sidebarBackground
        window.minSize = NSSize(width: 520, height: 440)
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.delegate = self
        buildContent(in: window)
        window.setFrameAutosaveName(Self.autosaveName)
        if !window.setFrameUsingName(Self.autosaveName) { window.center() }
        startObserving()
        reload()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    /// The observer is dropped on close, so it is restored (and the view caught up) on reopen.
    override func showWindow(_ sender: Any?) {
        startObserving()
        reload()
        super.showWindow(sender)
    }

    // MARK: Layout

    private func buildContent(in window: NSWindow) {
        let content = NSView()

        let columns: [(NSUserInterfaceItemIdentifier, String, CGFloat, CGFloat)] = [
            (Self.onColumn, "On", 32, 32),
            (Self.labelColumn, "Account", 100, 170),
            (Self.typeColumn, "Type", 100, 160),
            (Self.statusColumn, "Status", 100, 220),
        ]
        for (id, title, minWidth, width) in columns {
            let col = NSTableColumn(identifier: id)
            col.title = title
            col.minWidth = minWidth
            col.width = width
            if id == Self.onColumn { col.maxWidth = 40 }
            tableView.addTableColumn(col)
        }
        tableView.dataSource = self
        tableView.delegate = self
        tableView.rowHeight = 24
        tableView.style = .plain
        tableView.allowsEmptySelection = true
        tableView.allowsMultipleSelection = false
        tableView.usesAlternatingRowBackgroundColors = false
        tableView.backgroundColor = Theme.terminalBackground
        tableView.gridStyleMask = []
        tableView.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        tableView.allowsColumnReordering = false

        let scroll = NSScrollView()
        scroll.documentView = tableView
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.drawsBackground = true
        scroll.backgroundColor = Theme.terminalBackground

        // Pull-down: the first item is only the button's title.
        addButton.addItem(withTitle: "+")
        for k in Self.newKinds { addButton.addItem(withTitle: k.title) }
        addButton.controlSize = .small
        addButton.target = self
        addButton.action = #selector(addChosen(_:))
        addButton.toolTip = "Add an account"
        removeButton.controlSize = .small
        removeButton.bezelStyle = .rounded
        removeButton.target = self
        removeButton.action = #selector(removeClicked(_:))
        removeButton.toolTip = "Remove the selected account"
        let bar = NSStackView(views: [addButton, removeButton, NSView()])
        bar.orientation = .horizontal
        bar.spacing = 6
        bar.edgeInsets = NSEdgeInsets(top: 6, left: 12, bottom: 6, right: 12)

        buildDetail()

        footerLabel.textColor = .systemRed
        footerLabel.font = .systemFont(ofSize: 11)
        geminiNoteLabel.textColor = .systemOrange
        geminiNoteLabel.font = .systemFont(ofSize: 11)
        geminiNoteLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        revealFolderButton.controlSize = .small
        revealFolderButton.bezelStyle = .rounded
        revealFolderButton.target = self
        revealFolderButton.action = #selector(revealFolder(_:))
        geminiRow.orientation = .horizontal
        geminiRow.spacing = 8
        geminiRow.addArrangedSubview(geminiNoteLabel)
        geminiRow.addArrangedSubview(revealFolderButton)
        editRoutesButton.bezelStyle = .rounded
        editRoutesButton.target = self
        editRoutesButton.action = #selector(editRoutes(_:))
        let routesRow = NSStackView(views: [NSView(), editRoutesButton])
        routesRow.orientation = .horizontal
        let footer = NSStackView(views: [footerLabel, geminiRow, routesRow])
        footer.orientation = .vertical
        footer.alignment = .leading
        footer.spacing = 6
        footer.edgeInsets = NSEdgeInsets(top: 8, left: 12, bottom: 10, right: 12)

        let detail = NSStackView(views: [detailGrid, detailMessageLabel])
        detail.orientation = .vertical
        detail.alignment = .leading
        detail.spacing = 6
        detail.edgeInsets = NSEdgeInsets(top: 6, left: 12, bottom: 6, right: 12)

        let stack = NSStackView(views: [scroll, bar, detail, footer])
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
            scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 140),
            bar.widthAnchor.constraint(equalTo: stack.widthAnchor),
            detail.widthAnchor.constraint(equalTo: stack.widthAnchor),
            footer.widthAnchor.constraint(equalTo: stack.widthAnchor),
            routesRow.widthAnchor.constraint(equalTo: footer.widthAnchor, constant: -24),
            geminiRow.widthAnchor.constraint(lessThanOrEqualTo: footer.widthAnchor, constant: -24),
            footerLabel.widthAnchor.constraint(lessThanOrEqualTo: footer.widthAnchor, constant: -24),
            detailMessageLabel.widthAnchor.constraint(lessThanOrEqualTo: detail.widthAnchor, constant: -24),
        ])
        scroll.setContentHuggingPriority(.defaultLow, for: .vertical)
        window.contentView = content
    }

    private func buildDetail() {
        labelField.delegate = self
        labelField.placeholderString = "Name shown in menus and the status line"
        keyField.delegate = self
        saveKeyButton.bezelStyle = .rounded
        saveKeyButton.target = self
        saveKeyButton.action = #selector(saveKey(_:))
        keyAdvisoryLabel.textColor = .systemOrange
        keyAdvisoryLabel.font = .systemFont(ofSize: 11)
        projectField.delegate = self
        projectField.placeholderString = "Optional; paid and Workspace accounts need one"
        for (b, sel) in [(signInButton, #selector(signIn(_:))), (clearCooldownButton, #selector(clearCooldown(_:)))] {
            b.bezelStyle = .rounded
            b.target = self
            b.action = sel
        }
        clearCooldownButton.toolTip = "Make this account available again after a limit, a skip or a rejected sign-in"
        detailMessageLabel.textColor = .systemRed
        detailMessageLabel.font = .systemFont(ofSize: 11)
        detailMessageLabel.isHidden = true

        let keyRowViews = NSStackView(views: [keyField, saveKeyButton])
        keyRowViews.orientation = .horizontal
        keyRowViews.spacing = 8
        let buttons = NSStackView(views: [signInButton, clearCooldownButton])
        buttons.orientation = .horizontal
        buttons.spacing = 8

        detailGrid.addRow(with: [label("Label"), labelField])
        keyRow = detailGrid.addRow(with: [label("Key"), keyRowViews])
        advisoryRow = detailGrid.addRow(with: [NSGridCell.emptyContentView, keyAdvisoryLabel])
        projectRow = detailGrid.addRow(with: [label("Google Cloud project"), projectField])
        detailGrid.addRow(with: [NSGridCell.emptyContentView, buttons])
        detailGrid.column(at: 0).xPlacement = .trailing
        detailGrid.rowSpacing = 8
        detailGrid.columnSpacing = 10
        NSLayoutConstraint.activate([
            labelField.widthAnchor.constraint(greaterThanOrEqualToConstant: 300),
            keyField.widthAnchor.constraint(greaterThanOrEqualToConstant: 236),
            projectField.widthAnchor.constraint(greaterThanOrEqualToConstant: 300),
            keyAdvisoryLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 360),
        ])
    }

    private func label(_ s: String) -> NSTextField { NSTextField(labelWithString: s) }

    // MARK: Observing

    private func startObserving() {
        guard !isObserving else { return }
        isObserving = true
        NotificationCenter.default.addObserver(
            self, selector: #selector(gatewayDidChange(_:)), name: GatewayController.didChange, object: nil)
    }

    private func stopObserving() {
        guard isObserving else { return }
        isObserving = false
        NotificationCenter.default.removeObserver(self, name: GatewayController.didChange, object: nil)
    }

    @objc private func gatewayDidChange(_ note: Notification) { reload() }

    // MARK: Refresh

    /// Re-reads everything from the gateway. When only row contents changed, cells are
    /// updated in place, which keeps a checkbox that is mid-click alive and leaves the
    /// selection alone; only a change in which accounts exist reloads the table.
    func reload() {
        let next = gateway.accounts.accounts
        if next.map(\.id) == rows.map(\.id) {
            rows = next
            refreshVisibleCells()
        } else {
            let keep = detailID
            rows = next
            isReloading = true
            tableView.reloadData()
            if let keep, let r = rows.firstIndex(where: { $0.id == keep }) {
                tableView.selectRowIndexes([r], byExtendingSelection: false)
            } else {
                tableView.deselectAll(nil)
            }
            isReloading = false
        }
        syncDetail()
        refreshFooter()
    }

    private func refreshVisibleCells() {
        tableView.enumerateAvailableRowViews { rowView, row in
            guard rows.indices.contains(row) else { return }
            for (c, column) in tableView.tableColumns.enumerated() {
                if let v = rowView.view(atColumn: c) as? NSView { configure(v, column: column.identifier, rows[row]) }
            }
        }
    }

    var selectedAccount: Account? {
        let r = tableView.selectedRow
        return rows.indices.contains(r) ? rows[r] : nil
    }

    /// Points the detail area at the selected account, first committing what was typed for
    /// the previous one. Re-entrant calls (a commit posts `didChange`) are ignored.
    private func syncDetail() {
        guard !isSyncingDetail else { return }
        isSyncingDetail = true
        defer { isSyncingDetail = false }
        let id = selectedAccount?.id
        if id != detailID {
            if let old = detailID { commitEdits(for: old) }
            endFieldEditing()
            detailID = id
            loadFields()
        }
        refreshDetail()
    }

    /// Fills every field for `detailID`. The key field always starts empty.
    private func loadFields() {
        keyField.stringValue = ""
        showDetailMessage(nil)
        guard let a = detailAccount else { return }
        labelField.stringValue = a.label
        projectField.stringValue = a.projectID ?? ""
        updateKeyAdvisory()
    }

    /// Updates what can change underneath the user without touching a field being typed in.
    private func refreshDetail() {
        guard let a = detailAccount else {
            detailGrid.isHidden = true
            removeButton.isEnabled = false
            return
        }
        detailGrid.isHidden = false
        removeButton.isEnabled = true
        if labelField.currentEditor() == nil { labelField.stringValue = a.label }
        if projectField.currentEditor() == nil { projectField.stringValue = a.projectID ?? "" }

        let ready = gateway.isReady(a)
        let isKey = a.kind == .apiKey
        keyRow?.isHidden = !isKey
        advisoryRow?.isHidden = !isKey || keyAdvisoryLabel.stringValue.isEmpty
        projectRow?.isHidden = !(a.vendor == .gemini && a.kind == .subscription)
        keyField.placeholderString = ready ? "A key is saved; paste a new one to replace it" : "Paste the API key"
        signInButton.isHidden = isKey
        signInButton.title = ready ? "Sign In Again…" : "Sign In…"
        clearCooldownButton.isEnabled = gateway.health.health[a.id] != nil
    }

    private func refreshFooter() {
        var lines: [String] = []
        if let e = gateway.loadError {
            lines.append("Accounts could not be read; changes are not being saved: " + e)
        }
        if !gateway.isRunning { lines.append("The account gateway is not running") }
        footerLabel.stringValue = lines.joined(separator: "\n")
        footerLabel.isHidden = lines.isEmpty

        let hasGoogleLogin = rows.contains { $0.vendor == .gemini && $0.kind == .subscription }
        let needsClient = hasGoogleLogin && GeminiOAuthClient.load(paths: gateway.paths) == nil
        geminiNoteLabel.stringValue = "Gemini sign-ins need the Gemini CLI's OAuth client in "
            + GeminiOAuthClient.fileName
        geminiRow.isHidden = !needsClient
    }

    private var detailAccount: Account? { detailID.flatMap { id in rows.first { $0.id == id } } }

    private func showDetailMessage(_ text: String?) {
        detailMessageLabel.stringValue = text ?? ""
        detailMessageLabel.isHidden = text == nil
    }

    // MARK: Table

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let id = tableColumn?.identifier, rows.indices.contains(row) else { return nil }
        let view: NSView
        if id == Self.onColumn {
            let box = tableView.makeView(withIdentifier: id, owner: nil) as? NSButton
                ?? NSButton(checkboxWithTitle: "", target: self, action: #selector(toggleEnabled(_:)))
            box.identifier = id
            view = box
        } else {
            let text = tableView.makeView(withIdentifier: id, owner: nil) as? NSTextField
                ?? NSTextField(labelWithString: "")
            text.identifier = id
            text.lineBreakMode = .byTruncatingTail
            view = text
        }
        configure(view, column: id, rows[row])
        return view
    }

    private func configure(_ view: NSView, column: NSUserInterfaceItemIdentifier, _ a: Account) {
        switch column {
        case Self.onColumn:
            (view as? NSButton)?.state = a.enabled ? .on : .off
        case Self.labelColumn:
            (view as? NSTextField)?.stringValue = a.label
        case Self.typeColumn:
            (view as? NSTextField)?.stringValue = Self.typeText(a)
        case Self.statusColumn:
            let field = view as? NSTextField
            field?.stringValue = gateway.statusText(for: a)
            field?.textColor = .secondaryLabelColor
        default:
            break
        }
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !isReloading else { return }
        syncDetail()
    }

    /// "Claude · subscription", "OpenAI · API key", "Gemini · Google login".
    static func typeText(_ a: Account) -> String {
        let kind: String
        switch (a.vendor, a.kind) {
        case (_, .apiKey): kind = "API key"
        case (.gemini, .subscription): kind = "Google login"
        case (_, .subscription): kind = "subscription"
        }
        return a.vendor.displayName + " · " + kind
    }

    @objc private func toggleEnabled(_ sender: NSButton) {
        let row = tableView.row(for: sender)
        guard rows.indices.contains(row) else { return }
        setEnabled(sender.state == .on, for: rows[row].id)
    }

    func setEnabled(_ on: Bool, for id: UUID) {
        guard var a = gateway.accounts.account(id), a.enabled != on else { return }
        a.enabled = on
        save(a)
    }

    // MARK: Adding and removing

    @objc private func addChosen(_ sender: NSPopUpButton) {
        // Item 0 is the pull-down's title.
        let i = sender.indexOfSelectedItem - 1
        guard Self.newKinds.indices.contains(i) else { return }
        addAccount(Self.newKinds[i])
    }

    /// Creates the account, selects it, and starts what it needs next: the sign-in sheet for a
    /// subscription, the Key field for an API key.
    @discardableResult
    func addAccount(_ k: NewKind) -> Account? {
        let account = Account(vendor: k.vendor, kind: k.kind,
                              label: Self.uniqueLabel(k.defaultLabel, among: gateway.accounts.accounts))
        guard save(account) else { return nil }
        // Normally `didChange` already reloaded; not while the window is closed and unobserved.
        if !rows.contains(where: { $0.id == account.id }) { reload() }
        if let r = rows.firstIndex(where: { $0.id == account.id }) {
            tableView.selectRowIndexes([r], byExtendingSelection: false)
            tableView.scrollRowToVisible(r)
        }
        guard let window else { return account }
        if k.kind == .subscription {
            onSignIn?(account, window)
        } else {
            window.makeFirstResponder(keyField)
        }
        return account
    }

    /// "Claude", then "Claude 2", "Claude 3"… so new accounts can be told apart in menus.
    static func uniqueLabel(_ base: String, among accounts: [Account]) -> String {
        let used = Set(accounts.map(\.label))
        guard used.contains(base) else { return base }
        var n = 2
        while used.contains("\(base) \(n)") { n += 1 }
        return "\(base) \(n)"
    }

    @objc private func removeClicked(_ sender: Any?) {
        guard let a = selectedAccount, let window else { return }
        let alert = NSAlert()
        alert.messageText = "Remove “\(a.label)”?"
        alert.informativeText = a.kind == .apiKey
            ? "Its stored API key will be deleted from this Mac, and it will be taken out of every route."
            : "Its stored login will be deleted from this Mac, and it will be taken out of every route."
        alert.addButton(withTitle: "Remove")
        alert.addButton(withTitle: "Cancel")
        alert.buttons.first?.hasDestructiveAction = true
        let id = a.id
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn else { return }
            self?.removeAccount(id)
        }
    }

    /// Removes without asking; the "−" button confirms first.
    func removeAccount(_ id: UUID) {
        if detailID == id {
            endFieldEditing()
            keyField.stringValue = ""
        }
        gateway.remove(id)
    }

    // MARK: Detail edits

    func controlTextDidChange(_ obj: Notification) {
        if (obj.object as? NSTextField) === keyField { updateKeyAdvisory() }
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        guard !suppressCommit, let id = detailID else { return }
        switch obj.object as? NSTextField {
        case labelField?: commitLabel(for: id)
        case projectField?: commitProject(for: id)
        default: break
        }
    }

    private func commitEdits(for id: UUID) {
        commitLabel(for: id)
        commitProject(for: id)
    }

    private func commitLabel(for id: UUID) {
        guard var a = gateway.accounts.account(id) else { return }
        let clean = Account.cleanLabel(labelField.stringValue)
        guard clean != a.label else {
            if labelField.currentEditor() == nil { labelField.stringValue = clean }
            return
        }
        a.label = clean
        save(a)
    }

    /// An empty field clears the project; anything the Gemini CLI would refuse is not stored.
    private func commitProject(for id: UUID) {
        guard var a = gateway.accounts.account(id), a.vendor == .gemini, a.kind == .subscription else { return }
        let text = projectField.stringValue.trimmingCharacters(in: .whitespaces)
        let value: String? = text.isEmpty ? nil : text
        if let value, !VendorCLI.isValidProjectID(value) {
            showDetailMessage("Not a valid Google Cloud project id: use letters, digits, hyphens, "
                + "and at most \(VendorCLI.maxProjectIDLength) characters.")
            return
        }
        showDetailMessage(nil)
        guard value != a.projectID else { return }
        a.projectID = value
        save(a)
    }

    /// The advisory is a hint only: vendors change key formats, so saving is never blocked.
    private func updateKeyAdvisory() {
        let text = keyField.stringValue
        let hasText = !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        saveKeyButton.isEnabled = hasText
        if hasText, let a = detailAccount, a.kind == .apiKey,
           !SecretShape.looksValid(text, vendor: a.vendor, kind: a.kind) {
            keyAdvisoryLabel.stringValue = "This doesn't look like an API key for \(a.vendor.displayName). "
                + "You can still save it."
        } else {
            keyAdvisoryLabel.stringValue = ""
        }
        advisoryRow?.isHidden = keyAdvisoryLabel.stringValue.isEmpty || detailAccount?.kind != .apiKey
    }

    @objc func saveKey(_ sender: Any?) {
        guard let id = detailID, let a = gateway.accounts.account(id), a.kind == .apiKey else { return }
        let key = keyField.stringValue
        // Cleared before anything else runs, so the key never outlives this call in the UI,
        // including when storing it fails.
        keyField.stringValue = ""
        updateKeyAdvisory()
        guard !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        save(a, secret: key)
    }

    @objc func signIn(_ sender: Any?) {
        guard let a = detailAccount, a.kind == .subscription, let window else { return }
        onSignIn?(a, window)
    }

    @objc func clearCooldown(_ sender: Any?) {
        guard let id = detailID else { return }
        gateway.clearHealth(id)
    }

    /// Stores through the gateway and reports a failure under the fields. `SecretStoreError`
    /// and file errors carry no secret material, so the message is safe to show.
    @discardableResult
    private func save(_ account: Account, secret: String? = nil) -> Bool {
        do {
            try gateway.upsert(account, secret: secret)
            showDetailMessage(nil)
            return true
        } catch {
            showDetailMessage((secret == nil ? "Could not save the account: " : "Could not save the key: ")
                + String(describing: error))
            return false
        }
    }

    /// Ends typing in a detail field without committing it to whichever account is selected
    /// next; callers commit for the right account themselves.
    private func endFieldEditing() {
        guard [labelField, keyField, projectField].contains(where: { $0.currentEditor() != nil }) else { return }
        suppressCommit = true
        window?.makeFirstResponder(nil)
        suppressCommit = false
    }

    // MARK: Footer

    @objc private func revealFolder(_ sender: Any?) {
        NSWorkspace.shared.activateFileViewerSelecting([gateway.paths.root])
    }

    @objc private func editRoutes(_ sender: Any?) {
        gateway.onEditRoutes?()
    }

    // MARK: NSWindowDelegate

    /// The OAuth client file can appear while the window is in the background.
    func windowDidBecomeKey(_ notification: Notification) {
        refreshFooter()
    }

    func windowWillClose(_ notification: Notification) {
        if let id = detailID { commitEdits(for: id) }
        endFieldEditing()
        keyField.stringValue = ""
        updateKeyAdvisory()
        stopObserving()
    }
}
