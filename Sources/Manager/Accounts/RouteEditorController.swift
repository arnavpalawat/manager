import AppKit
import ManagerKit

/// Sheet for editing routes: the list on the left, the selected route's name and failover chain
/// on the right. Edits go to a draft that holds exactly what was typed (even invalid model names)
/// so `validate` can judge it; Save hands the whole list over in one step.
@MainActor
final class RouteEditorController: NSViewController, NSTableViewDataSource, NSTableViewDelegate,
                                   NSComboBoxDelegate, NSTextFieldDelegate {
    /// The Claude-only model choice that keeps whatever Claude Code asked for.
    static let asRequested = "As requested"

    /// Model names offered in the combo boxes. These are suggestions that go stale as vendors
    /// ship and retire models; the user may type any valid id, and the account's plan decides
    /// what is actually accepted. Claude needs none: "As requested" is its default.
    static let modelSuggestions: [Vendor: [String]] = [
        .claude: [],
        .openai: ["gpt-5.6-luna", "gpt-5.6-sol", "gpt-5.6-terra", "gpt-6-luna", "gpt-6-sol", "gpt-6.1-sol",
                  "gpt-6.2-sol"],
        .gemini: ["gemini-2.5-pro", "gemini-2.5-flash", "gemini-3-pro-preview", "gemini-3-flash-preview",
                  "gemini-3.1-pro-preview"],
    ]

    private static let positionColumn = NSUserInterfaceItemIdentifier("position")
    private static let accountColumn = NSUserInterfaceItemIdentifier("account")
    private static let modelColumn = NSUserInterfaceItemIdentifier("model")
    private static let smallColumn = NSUserInterfaceItemIdentifier("small")

    private(set) var draft: [Route]
    private let accounts: AccountList
    private var selectedID: UUID?
    var onSave: (([Route]) -> Void)?

    let routesTable = NSTableView()
    private let addRemove = NSSegmentedControl(labels: ["+", "−"], trackingMode: .momentary, target: nil, action: nil)
    let nameField = NSTextField()
    let chainTable = NSTableView()
    let addTargetButton = NSButton(title: "+ Add account", target: nil, action: nil)
    let removeTargetButton = NSButton(title: "−", target: nil, action: nil)
    let moveUpButton = NSButton(title: "Move Up", target: nil, action: nil)
    let moveDownButton = NSButton(title: "Move Down", target: nil, action: nil)
    let errorLabel = NSTextField(labelWithString: "")
    /// Orange note for a route that is valid but cannot serve anything (an empty chain).
    let noteLabel = NSTextField(wrappingLabelWithString: "")
    let saveButton = NSButton(title: "Save", target: nil, action: nil)

    init(routing: RoutingConfig, accounts: AccountList, selecting id: UUID? = nil) {
        draft = routing.routes
        self.accounts = accounts
        selectedID = id.flatMap { routing.route($0)?.id } ?? routing.routes.first?.id
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 820, height: 420))

        routesTable.addTableColumn(NSTableColumn(identifier: .init("name")))
        routesTable.headerView = nil
        routesTable.dataSource = self
        routesTable.delegate = self
        let routesScroll = scroll(routesTable)
        addRemove.target = self
        addRemove.action = #selector(addOrRemove(_:))

        for (id, title, width) in [(Self.positionColumn, "#", 24.0), (Self.accountColumn, "Account", 260),
                                   (Self.modelColumn, "Model", 190), (Self.smallColumn, "Small model", 170)] {
            let col = NSTableColumn(identifier: id)
            col.title = title
            col.width = width
            col.minWidth = id == Self.positionColumn ? 24 : 80
            chainTable.addTableColumn(col)
        }
        chainTable.rowHeight = 28
        chainTable.dataSource = self
        chainTable.delegate = self
        let chainScroll = scroll(chainTable)

        nameField.delegate = self
        for (button, action) in [(addTargetButton, #selector(addTargetClicked(_:))),
                                 (removeTargetButton, #selector(removeTargetClicked(_:))),
                                 (moveUpButton, #selector(moveUpClicked(_:))),
                                 (moveDownButton, #selector(moveDownClicked(_:)))] {
            button.target = self
            button.action = action
        }
        let chainButtons = NSStackView(views: [addTargetButton, removeTargetButton, moveUpButton, moveDownButton])
        chainButtons.spacing = 6

        errorLabel.textColor = .systemRed
        errorLabel.font = .systemFont(ofSize: 11)
        errorLabel.lineBreakMode = .byTruncatingTail
        errorLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        noteLabel.textColor = .systemOrange
        noteLabel.font = .systemFont(ofSize: 11)
        let hint = NSTextField(wrappingLabelWithString:
            "Requests go to the first account; when it hits its limit the next one takes over until the first resets.")
        hint.font = .systemFont(ofSize: 11)
        hint.textColor = .secondaryLabelColor

        let nameRow = NSStackView(views: [NSTextField(labelWithString: "Name"), nameField])
        nameRow.spacing = 10
        let chainLabel = NSTextField(labelWithString: "Failover order")

        saveButton.target = self
        saveButton.action = #selector(save(_:))
        saveButton.keyEquivalent = "\r"
        let cancel = NSButton(title: "Cancel", target: self, action: #selector(cancel(_:)))
        cancel.keyEquivalent = "\u{1b}"

        for v in [routesScroll, addRemove, nameRow, chainLabel, chainScroll, chainButtons, hint, noteLabel,
                  errorLabel, saveButton, cancel] {
            v.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(v)
        }
        NSLayoutConstraint.activate([
            routesScroll.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            routesScroll.topAnchor.constraint(equalTo: root.topAnchor, constant: 16),
            routesScroll.widthAnchor.constraint(equalToConstant: 160),
            routesScroll.bottomAnchor.constraint(equalTo: addRemove.topAnchor, constant: -6),
            addRemove.leadingAnchor.constraint(equalTo: routesScroll.leadingAnchor),
            addRemove.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -16),

            nameRow.leadingAnchor.constraint(equalTo: routesScroll.trailingAnchor, constant: 20),
            nameRow.topAnchor.constraint(equalTo: root.topAnchor, constant: 16),
            nameField.widthAnchor.constraint(equalToConstant: 300),
            chainLabel.leadingAnchor.constraint(equalTo: nameRow.leadingAnchor),
            chainLabel.topAnchor.constraint(equalTo: nameRow.bottomAnchor, constant: 14),
            chainScroll.leadingAnchor.constraint(equalTo: nameRow.leadingAnchor),
            chainScroll.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
            chainScroll.topAnchor.constraint(equalTo: chainLabel.bottomAnchor, constant: 6),
            chainScroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 150),
            chainButtons.leadingAnchor.constraint(equalTo: chainScroll.leadingAnchor),
            chainButtons.topAnchor.constraint(equalTo: chainScroll.bottomAnchor, constant: 6),
            hint.leadingAnchor.constraint(equalTo: chainScroll.leadingAnchor),
            hint.trailingAnchor.constraint(equalTo: chainScroll.trailingAnchor),
            hint.topAnchor.constraint(equalTo: chainButtons.bottomAnchor, constant: 10),
            noteLabel.leadingAnchor.constraint(equalTo: chainScroll.leadingAnchor),
            noteLabel.trailingAnchor.constraint(equalTo: chainScroll.trailingAnchor),
            noteLabel.topAnchor.constraint(equalTo: hint.bottomAnchor, constant: 6),
            noteLabel.bottomAnchor.constraint(lessThanOrEqualTo: saveButton.topAnchor, constant: -12),

            errorLabel.leadingAnchor.constraint(equalTo: chainScroll.leadingAnchor),
            errorLabel.trailingAnchor.constraint(lessThanOrEqualTo: cancel.leadingAnchor, constant: -12),
            errorLabel.centerYAnchor.constraint(equalTo: saveButton.centerYAnchor),
            saveButton.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
            saveButton.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -16),
            cancel.trailingAnchor.constraint(equalTo: saveButton.leadingAnchor, constant: -8),
            cancel.centerYAnchor.constraint(equalTo: saveButton.centerYAnchor),
        ])
        view = root
        routesTable.reloadData()
        selectRoute(selectedID)
    }

    private func scroll(_ table: NSTableView) -> NSScrollView {
        let s = NSScrollView()
        s.documentView = table
        s.hasVerticalScroller = true
        s.borderType = .bezelBorder
        return s
    }

    private var selectedIndex: Int? { selectedID.flatMap { id in draft.firstIndex { $0.id == id } } }

    // MARK: Pure helpers

    /// The draft value for a model combo's text. Empty or "As requested" means `.asRequested`;
    /// anything else is kept as typed (trimmed), valid or not, and judged by `validate`.
    static func parseModel(_ text: String) -> TargetModel {
        let t = text.trimmingCharacters(in: .whitespaces)
        return t.isEmpty || t == asRequested ? .asRequested : .named(t)
    }

    /// The draft value for a small-model combo's text: empty means nil (use the main model).
    static func parseSmallModel(_ text: String) -> String? {
        let t = text.trimmingCharacters(in: .whitespaces)
        return t.isEmpty ? nil : t
    }

    static func modelText(_ model: TargetModel) -> String { model.name ?? asRequested }

    /// What a freshly chosen account starts with: Claude keeps the requested model, the others
    /// need a name, so they start on the first suggestion.
    static func defaultModel(for vendor: Vendor) -> TargetModel {
        guard vendor != .claude else { return .asRequested }
        return modelSuggestions[vendor]?.first.map(TargetModel.named) ?? .asRequested
    }

    /// "Route N" with the smallest N no existing route already uses.
    static func newRouteName(existing: [Route]) -> String {
        let taken = Set(existing.map { Account.cleanLabel($0.name).lowercased() })
        var n = existing.count + 1
        while taken.contains("route \(n)") { n += 1 }
        return "Route \(n)"
    }

    static func accountTitle(_ a: Account) -> String {
        let kind = a.kind == .apiKey ? "API key" : "subscription"
        return "\(a.label) — \(a.vendor.displayName) \(kind)" + (a.enabled ? "" : " (off)")
    }

    /// The first problem that should block Save, or nil. Names are compared after
    /// `Account.cleanLabel` (and case-insensitively) because that is how menus show them.
    static func validate(_ routes: [Route], accounts: AccountList) -> String? {
        var seen = Set<String>()
        for route in routes {
            guard !route.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return "Every route needs a name."
            }
            let clean = Account.cleanLabel(route.name)
            guard seen.insert(clean.lowercased()).inserted else { return "Two routes are named “\(clean)”." }
            if route.chain.count > Route.maxTargets {
                return "“\(clean)” has more than \(Route.maxTargets) accounts."
            }
            for (i, target) in route.chain.enumerated() {
                let step = "“\(clean)” #\(i + 1)"
                let vendor = accounts.account(target.accountID)?.vendor
                switch target.model {
                case .asRequested:
                    if let vendor, vendor != .claude { return "\(step): \(vendor.displayName) needs a model name." }
                case .named(let n):
                    if !TargetModel.isValidName(n) { return "\(step): not a valid model name." }
                }
                if let small = target.smallModel, !TargetModel.isValidName(small) {
                    return "\(step): not a valid small model name."
                }
            }
        }
        return nil
    }

    // MARK: Tables

    func numberOfRows(in tableView: NSTableView) -> Int {
        if tableView === routesTable { return draft.count }
        return selectedIndex.map { draft[$0].chain.count } ?? 0
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        if tableView === routesTable {
            let cell = NSTextField(labelWithString: draft[row].name)
            cell.lineBreakMode = .byTruncatingTail
            return cell
        }
        guard let i = selectedIndex, draft[i].chain.indices.contains(row), let column = tableColumn else { return nil }
        let target = draft[i].chain[row]
        let account = accounts.account(target.accountID)
        switch column.identifier {
        case Self.positionColumn:
            return NSTextField(labelWithString: "\(row + 1)")
        case Self.accountColumn:
            return accountPopUp(selecting: target.accountID)
        case Self.modelColumn:
            let box = comboBox(Self.modelColumn)
            let vendor = account?.vendor ?? .claude
            box.addItems(withObjectValues: vendor == .claude ? [Self.asRequested] : Self.modelSuggestions[vendor] ?? [])
            box.stringValue = Self.modelText(target.model)
            box.toolTip = vendor == .claude
                ? "“As requested” keeps the model Claude Code asks for, so subagent and background calls keep working."
                : "Required: the \(vendor.displayName) model that answers these requests."
            return box
        case Self.smallColumn:
            let box = comboBox(Self.smallColumn)
            let vendor = account?.vendor ?? .claude
            box.addItems(withObjectValues: Self.modelSuggestions[vendor] ?? [])
            box.stringValue = target.smallModel ?? ""
            box.isEnabled = vendor != .claude
            box.toolTip = "Serves Claude Code's haiku-tier background requests (titles, summaries). "
                + "Leave empty to use the main model."
            return box
        default:
            return nil
        }
    }

    private func comboBox(_ id: NSUserInterfaceItemIdentifier) -> NSComboBox {
        let box = NSComboBox()
        box.identifier = id
        box.completes = true
        box.delegate = self
        return box
    }

    private func accountPopUp(selecting id: UUID) -> NSPopUpButton {
        let popUp = NSPopUpButton()
        popUp.isBordered = false
        if accounts.account(id) == nil {
            popUp.addItem(withTitle: "Removed account")
            popUp.lastItem?.representedObject = id
        }
        for a in accounts.accounts {
            popUp.addItem(withTitle: Self.accountTitle(a))
            popUp.lastItem?.representedObject = a.id
        }
        popUp.selectItem(at: popUp.itemArray.firstIndex { ($0.representedObject as? UUID) == id } ?? 0)
        popUp.target = self
        popUp.action = #selector(accountChosen(_:))
        return popUp
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        if notification.object as? NSTableView === routesTable {
            let row = routesTable.selectedRow
            guard draft.indices.contains(row), draft[row].id != selectedID else { return }
            selectedID = draft[row].id
            loadFields()
        } else {
            updateButtons()
        }
    }

    private func selectRoute(_ id: UUID?) {
        selectedID = id.flatMap { id in draft.first { $0.id == id }?.id } ?? draft.first?.id
        if let i = selectedIndex {
            routesTable.selectRowIndexes([i], byExtendingSelection: false)
        } else {
            routesTable.deselectAll(nil)
        }
        loadFields()
    }

    @objc private func addOrRemove(_ sender: NSSegmentedControl) {
        if sender.selectedSegment == 0 { addRoute() } else { removeSelectedRoute() }
    }

    func addRoute() {
        let r = Route(name: Self.newRouteName(existing: draft))
        draft.append(r)
        routesTable.reloadData()
        selectRoute(r.id)
        view.window?.makeFirstResponder(nameField)
    }

    /// No confirmation: nothing is saved until Save, and Cancel discards everything.
    func removeSelectedRoute() {
        guard let i = selectedIndex else { return }
        draft.remove(at: i)
        routesTable.reloadData()
        selectRoute(draft.isEmpty ? nil : draft[min(i, draft.count - 1)].id)
    }

    // MARK: Chain editing

    func addTarget() {
        guard let i = selectedIndex, draft[i].chain.count < Route.maxTargets else { return }
        let used = Set(draft[i].chain.map(\.accountID))
        let enabled = accounts.accounts.filter(\.enabled)
        guard let account = enabled.first(where: { !used.contains($0.id) }) ?? enabled.first ?? accounts.accounts.first
        else { return }
        draft[i].chain.append(RouteTarget(accountID: account.id, model: Self.defaultModel(for: account.vendor)))
        reloadChain(selecting: draft[i].chain.count - 1)
    }

    func removeSelectedTarget() {
        guard let i = selectedIndex, draft[i].chain.indices.contains(chainTable.selectedRow) else { return }
        let row = chainTable.selectedRow
        draft[i].chain.remove(at: row)
        reloadChain(selecting: min(row, draft[i].chain.count - 1))
    }

    /// Moves the selected target `offset` places (-1 = up, earlier in the failover order).
    func moveSelectedTarget(by offset: Int) {
        let row = chainTable.selectedRow
        guard let i = selectedIndex, draft[i].chain.indices.contains(row),
              draft[i].chain.indices.contains(row + offset) else { return }
        draft[i].chain.swapAt(row, row + offset)
        reloadChain(selecting: row + offset)
    }

    /// Points a target at another account. A change of vendor resets the models, since names
    /// from one vendor mean nothing to another.
    func setAccount(_ id: UUID, forTarget row: Int) {
        guard let i = selectedIndex, draft[i].chain.indices.contains(row) else { return }
        let old = accounts.account(draft[i].chain[row].accountID)?.vendor
        draft[i].chain[row].accountID = id
        if let vendor = accounts.account(id)?.vendor, vendor != old {
            draft[i].chain[row].model = Self.defaultModel(for: vendor)
            draft[i].chain[row].smallModel = nil
        }
        reloadChain(selecting: row)
    }

    func setModelText(_ text: String, forTarget row: Int) {
        guard let i = selectedIndex, draft[i].chain.indices.contains(row) else { return }
        draft[i].chain[row].model = Self.parseModel(text)
        validate()
    }

    func setSmallModelText(_ text: String, forTarget row: Int) {
        guard let i = selectedIndex, draft[i].chain.indices.contains(row) else { return }
        draft[i].chain[row].smallModel = Self.parseSmallModel(text)
        validate()
    }

    @objc private func accountChosen(_ sender: NSPopUpButton) {
        let row = chainTable.row(for: sender)
        guard row >= 0, let id = sender.selectedItem?.representedObject as? UUID else { return }
        setAccount(id, forTarget: row)
    }

    @objc private func addTargetClicked(_ sender: Any?) { addTarget() }
    @objc private func removeTargetClicked(_ sender: Any?) { removeSelectedTarget() }
    @objc private func moveUpClicked(_ sender: Any?) { moveSelectedTarget(by: -1) }
    @objc private func moveDownClicked(_ sender: Any?) { moveSelectedTarget(by: 1) }

    private func reloadChain(selecting row: Int?) {
        chainTable.reloadData()
        if let row, row >= 0, row < chainTable.numberOfRows {
            chainTable.selectRowIndexes([row], byExtendingSelection: false)
        }
        updateButtons()
        validate()
    }

    // MARK: Fields

    private func loadFields() {
        let route = selectedIndex.map { draft[$0] }
        nameField.stringValue = route?.name ?? ""
        nameField.isEnabled = route != nil
        addRemove.setEnabled(route != nil, forSegment: 1)
        reloadChain(selecting: route?.chain.isEmpty == false ? 0 : nil)
    }

    private func updateButtons() {
        let chain = selectedIndex.map { draft[$0].chain } ?? []
        let row = chainTable.selectedRow
        let hasRow = chain.indices.contains(row)
        addTargetButton.isEnabled = selectedIndex != nil && !accounts.accounts.isEmpty && chain.count < Route.maxTargets
        removeTargetButton.isEnabled = hasRow
        moveUpButton.isEnabled = hasRow && row > 0
        moveDownButton.isEnabled = hasRow && row < chain.count - 1
    }

    func controlTextDidChange(_ obj: Notification) { fieldChanged(obj.object) }

    func comboBoxSelectionDidChange(_ notification: Notification) {
        // The new value isn't in stringValue yet during this callback.
        DispatchQueue.main.async { [weak self] in self?.fieldChanged(notification.object) }
    }

    private func fieldChanged(_ sender: Any?) {
        guard let i = selectedIndex else { return }
        if let field = sender as? NSTextField, field === nameField {
            draft[i].name = nameField.stringValue
            routesTable.reloadData(forRowIndexes: [i], columnIndexes: [0])
            validate()
        } else if let box = sender as? NSComboBox {
            let row = chainTable.row(for: box)
            guard row >= 0 else { return }
            if box.identifier == Self.modelColumn {
                setModelText(box.stringValue, forTarget: row)
            } else if box.identifier == Self.smallColumn {
                setSmallModelText(box.stringValue, forTarget: row)
            }
        }
    }

    /// Save is disabled while any route has a blocking problem; an empty chain only warns.
    @discardableResult
    func validate() -> Bool {
        let error = Self.validate(draft, accounts: accounts)
        errorLabel.stringValue = error ?? ""
        errorLabel.toolTip = error
        if accounts.accounts.isEmpty, selectedIndex != nil {
            noteLabel.stringValue = "Add an account in the Accounts window before building a chain."
        } else if let i = selectedIndex, draft[i].chain.isEmpty {
            noteLabel.stringValue = "This route has no accounts yet, so it cannot serve anything."
        } else {
            noteLabel.stringValue = ""
        }
        saveButton.isEnabled = error == nil
        return error == nil
    }

    // MARK: Buttons

    @objc func save(_ sender: Any?) {
        guard validate() else { return }
        // Route.init cleans the name the way menus will show it.
        draft = draft.map { Route(id: $0.id, name: $0.name, chain: $0.chain) }
        onSave?(draft)
        dismiss(nil)
    }

    @objc private func cancel(_ sender: Any?) { dismiss(nil) }
}
