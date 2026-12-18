import AppKit
import ManagerKit

/// Sheet for editing Claude model profiles: a list on the left, the selected profile's
/// fields on the right. Edits go to a draft; Save hands it to the coordinator in one step.
@MainActor
final class ProfileEditorController: NSViewController, NSTableViewDataSource, NSTableViewDelegate,
                                     NSComboBoxDelegate, NSTextFieldDelegate {
    static let claudeDefault = "Claude default"
    static let none = "None"

    private(set) var draft: ProfileSet
    private var selectedID: UUID
    var onSave: ((ProfileSet) -> Void)?

    private let table = NSTableView()
    private let addRemove = NSSegmentedControl(labels: ["+", "−", "+ Lean"], trackingMode: .momentary, target: nil, action: nil)
    let nameField = NSTextField()
    let mainBox = NSComboBox()
    let subBox = NSComboBox()
    let forceBox = NSButton(checkboxWithTitle: "Force for all subagents (incl. built-in Explore/Plan)", target: nil, action: nil)
    let fallbackBoxes = (0..<ModelProfile.maxFallbacks).map { _ in NSComboBox() }
    private let errorLabel = NSTextField(labelWithString: "")
    /// Cost note under the force checkbox; empty unless force would make Explore/Plan pricier.
    let costWarningLabel = NSTextField(wrappingLabelWithString: "")
    let saveButton = NSButton(title: "Save", target: nil, action: nil)

    init(profiles: ProfileSet, selecting id: UUID? = nil) {
        draft = profiles
        selectedID = id.flatMap { profiles.profile($0)?.id } ?? ModelProfile.defaultID
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 640, height: 340))

        let col = NSTableColumn(identifier: .init("name"))
        table.addTableColumn(col)
        table.headerView = nil
        table.dataSource = self
        table.delegate = self
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        addRemove.target = self
        addRemove.action = #selector(addOrRemove(_:))

        let models = [Self.claudeDefault] + ProfileSet.models
        for box in [mainBox, subBox] {
            box.addItems(withObjectValues: models)
            box.completes = true
            box.delegate = self
        }
        for box in fallbackBoxes {
            box.addItems(withObjectValues: [Self.none] + ProfileSet.models)
            box.completes = true
            box.delegate = self
        }
        nameField.delegate = self
        forceBox.target = self
        forceBox.action = #selector(fieldChanged(_:))
        errorLabel.textColor = .systemRed
        costWarningLabel.textColor = .systemOrange
        costWarningLabel.font = .systemFont(ofSize: 11)
        errorLabel.font = .systemFont(ofSize: 11)

        let hint = NSTextField(wrappingLabelWithString:
            "Main model switches running sessions when their prompt is idle. Subagent and fallback settings "
            + "apply the next time `claude` starts. Type an alias or a full model id.")
        hint.font = .systemFont(ofSize: 11)
        hint.textColor = .secondaryLabelColor

        let fallbackRow = NSStackView(views: fallbackBoxes)
        fallbackRow.spacing = 6
        fallbackRow.distribution = .fillEqually
        let grid = NSGridView(views: [
            [label("Name"), nameField],
            [label("Main model"), mainBox],
            [label("Subagent model"), subBox],
            [NSGridCell.emptyContentView, forceBox],
            [NSGridCell.emptyContentView, costWarningLabel],
            [label("Fallback chain"), fallbackRow],
        ])
        grid.column(at: 0).xPlacement = .trailing
        grid.rowSpacing = 10
        grid.columnSpacing = 10

        saveButton.target = self
        saveButton.action = #selector(save(_:))
        saveButton.keyEquivalent = "\r"
        let cancel = NSButton(title: "Cancel", target: self, action: #selector(cancel(_:)))
        cancel.keyEquivalent = "\u{1b}"

        for v in [scroll, addRemove, grid, hint, errorLabel, saveButton, cancel] {
            v.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(v)
        }
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            scroll.topAnchor.constraint(equalTo: root.topAnchor, constant: 16),
            scroll.widthAnchor.constraint(equalToConstant: 160),
            scroll.bottomAnchor.constraint(equalTo: addRemove.topAnchor, constant: -6),
            addRemove.leadingAnchor.constraint(equalTo: scroll.leadingAnchor),
            addRemove.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -16),

            grid.leadingAnchor.constraint(equalTo: scroll.trailingAnchor, constant: 20),
            grid.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
            grid.topAnchor.constraint(equalTo: root.topAnchor, constant: 16),
            nameField.widthAnchor.constraint(greaterThanOrEqualToConstant: 300),
            hint.leadingAnchor.constraint(equalTo: grid.leadingAnchor),
            hint.trailingAnchor.constraint(equalTo: grid.trailingAnchor),
            hint.topAnchor.constraint(equalTo: grid.bottomAnchor, constant: 12),
            errorLabel.leadingAnchor.constraint(equalTo: grid.leadingAnchor),
            errorLabel.centerYAnchor.constraint(equalTo: saveButton.centerYAnchor),
            saveButton.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
            saveButton.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -16),
            cancel.trailingAnchor.constraint(equalTo: saveButton.leadingAnchor, constant: -8),
            cancel.centerYAnchor.constraint(equalTo: saveButton.centerYAnchor),
        ])
        view = root
        table.reloadData()
        selectRow(for: selectedID)
    }

    private func label(_ s: String) -> NSTextField { NSTextField(labelWithString: s) }

    // MARK: List

    func numberOfRows(in tableView: NSTableView) -> Int { draft.profiles.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let p = draft.profiles[row]
        let cell = NSTextField(labelWithString: p.isDefault ? "Default" : p.name)
        cell.lineBreakMode = .byTruncatingTail
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        let row = table.selectedRow
        guard draft.profiles.indices.contains(row) else { return }
        selectedID = draft.profiles[row].id
        loadFields()
    }

    private func selectRow(for id: UUID) {
        let row = draft.profiles.firstIndex { $0.id == id } ?? 0
        table.selectRowIndexes([row], byExtendingSelection: false)
        selectedID = draft.profiles[row].id
        loadFields()
    }

    @objc private func addOrRemove(_ sender: NSSegmentedControl) {
        if sender.selectedSegment == 0 {
            addProfile()
        } else if sender.selectedSegment == 2 {
            addLeanPreset()
        } else {
            removeSelected()
        }
    }

    func addProfile() {
        let p = ModelProfile(name: "New Profile")
        draft.upsert(p)
        table.reloadData()
        selectRow(for: p.id)
        view.window?.makeFirstResponder(nameField)
    }

    /// Adds the opt-in Lean profile (or selects it if it's already in the list).
    func addLeanPreset() {
        let id = draft.addPreset(.builtInLean)
        table.reloadData()
        selectRow(for: id)
    }

    func removeSelected() {
        guard selectedID != ModelProfile.defaultID else { return }
        draft.remove(selectedID)
        table.reloadData()
        selectRow(for: ModelProfile.defaultID)
    }

    // MARK: Fields

    private func loadFields() {
        guard let p = draft.profile(selectedID) else { return }
        nameField.stringValue = p.isDefault ? "Default" : p.name
        nameField.isEnabled = !p.isDefault
        mainBox.stringValue = p.orchestrator.launchName ?? Self.claudeDefault
        subBox.stringValue = p.subagent.launchName ?? Self.claudeDefault
        forceBox.state = p.forceSubagent ? .on : .off
        for (i, box) in fallbackBoxes.enumerated() {
            box.stringValue = i < p.fallback.count ? p.fallback[i] : Self.none
        }
        addRemove.setEnabled(!p.isDefault, forSegment: 1)
        validate()
    }

    /// nil when the text isn't a usable model name.
    static func parseModel(_ text: String, empty: String) -> ModelChoice? {
        let t = text.trimmingCharacters(in: .whitespaces)
        if t.isEmpty || t == empty { return .inherit }
        return ModelChoice.isValidName(t) ? .named(t) : nil
    }

    func controlTextDidChange(_ obj: Notification) { fieldChanged(obj.object) }
    func comboBoxSelectionDidChange(_ notification: Notification) {
        // The new value isn't in stringValue yet during this callback.
        DispatchQueue.main.async { self.fieldChanged(notification.object) }
    }

    @objc func fieldChanged(_ sender: Any?) {
        guard var p = draft.profile(selectedID) else { return }
        if !p.isDefault { p.name = nameField.stringValue }
        if let m = Self.parseModel(mainBox.stringValue, empty: Self.claudeDefault) { p.orchestrator = m }
        if let s = Self.parseModel(subBox.stringValue, empty: Self.claudeDefault) { p.subagent = s }
        p.forceSubagent = forceBox.state == .on
        p.fallback = fallbackBoxes.compactMap { Self.parseModel($0.stringValue, empty: Self.none)?.launchName }
        draft.upsert(p)
        if let row = draft.profiles.firstIndex(where: { $0.id == p.id }) {
            table.reloadData(forRowIndexes: [row], columnIndexes: [0])
        }
        validate()
    }

    /// Save is disabled while any field holds text that isn't a valid model name.
    @discardableResult
    func validate() -> Bool {
        let bad = [(mainBox, "Main model", Self.claudeDefault), (subBox, "Subagent model", Self.claudeDefault)]
            .filter { Self.parseModel($0.0.stringValue, empty: $0.2) == nil }.map(\.1)
            + fallbackBoxes.enumerated().filter { Self.parseModel($0.1.stringValue, empty: Self.none) == nil }
                .map { "Fallback \($0.0 + 1)" }
        costWarningLabel.stringValue = draft.profile(selectedID)?.subagentCostWarning ?? ""
        errorLabel.stringValue = bad.isEmpty ? "" : "Not a valid model name: " + bad.joined(separator: ", ")
        saveButton.isEnabled = bad.isEmpty
        return bad.isEmpty
    }

    // MARK: Buttons

    @objc func save(_ sender: Any?) {
        fieldChanged(nil)
        guard validate() else { return }
        onSave?(draft)
        dismiss(nil)
    }

    @objc private func cancel(_ sender: Any?) { dismiss(nil) }
}
