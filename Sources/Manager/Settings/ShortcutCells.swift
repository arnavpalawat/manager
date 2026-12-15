import AppKit
import ManagerKit

/// Callbacks from row cells back to the shortcuts window. Cells are reused, so each
/// carries the action it currently shows.
@MainActor
protocol ShortcutCellDelegate: AnyObject {
    func recorderClicked(_ action: ShortcutAction)
    func clearClicked(_ action: ShortcutAction)
    func resetClicked(_ action: ShortcutAction)
}

/// A plain label cell (action titles and category group rows).
@MainActor
final class ShortcutLabelCell: NSTableCellView {
    init(identifier: NSUserInterfaceItemIdentifier, group: Bool) {
        super.init(frame: .zero)
        self.identifier = identifier
        let label = NSTextField(labelWithString: "")
        label.lineBreakMode = .byTruncatingTail
        label.translatesAutoresizingMaskIntoConstraints = false
        if group {
            label.font = .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .semibold)
            label.textColor = .secondaryLabelColor
        } else {
            label.textColor = Theme.sidebarText
        }
        addSubview(label)
        textField = label
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: group ? 4 : 8),
            label.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -4),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }
}

/// The shortcut column: a button showing the chord (click to record) and a × that unbinds.
@MainActor
final class ShortcutRecorderCell: NSTableCellView {
    static let id = NSUserInterfaceItemIdentifier("recorder")
    static let recordingTitle = "Type shortcut…"
    static let unboundTitle = "Record Shortcut"

    weak var delegate: ShortcutCellDelegate?
    private(set) var action: ShortcutAction?
    let button = NSButton(title: "", target: nil, action: nil)
    let clearButton = NSButton(title: "", target: nil, action: nil)

    init() {
        super.init(frame: .zero)
        identifier = Self.id
        button.bezelStyle = .rounded
        button.controlSize = .small
        button.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        button.target = self
        button.action = #selector(record(_:))
        button.translatesAutoresizingMaskIntoConstraints = false

        clearButton.isBordered = false
        clearButton.image = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: "Clear shortcut")
        clearButton.imagePosition = .imageOnly
        clearButton.contentTintColor = .tertiaryLabelColor
        clearButton.toolTip = "Clear shortcut"
        clearButton.target = self
        clearButton.action = #selector(clear(_:))
        clearButton.translatesAutoresizingMaskIntoConstraints = false

        addSubview(button)
        addSubview(clearButton)
        NSLayoutConstraint.activate([
            button.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            button.centerYAnchor.constraint(equalTo: centerYAnchor),
            button.widthAnchor.constraint(equalToConstant: 128),
            clearButton.leadingAnchor.constraint(equalTo: button.trailingAnchor, constant: 4),
            clearButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            clearButton.widthAnchor.constraint(equalToConstant: 16),
            clearButton.heightAnchor.constraint(equalToConstant: 16),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func configure(_ action: ShortcutAction, chord: KeyChord?, recording: Bool) {
        self.action = action
        if recording {
            button.title = Self.recordingTitle
            button.bezelColor = Theme.focusAccent
            button.contentTintColor = .white
        } else {
            button.title = chord?.display ?? Self.unboundTitle
            button.bezelColor = nil
            button.contentTintColor = chord == nil ? .tertiaryLabelColor : nil
        }
        button.toolTip = recording ? "Press a shortcut. Esc cancels." : "Click to record a new shortcut"
        clearButton.isHidden = chord == nil && !recording
    }

    @objc private func record(_ sender: Any?) {
        if let action { delegate?.recorderClicked(action) }
    }

    @objc private func clear(_ sender: Any?) {
        if let action { delegate?.clearClicked(action) }
    }
}

/// The small per-row Reset button, enabled only when the binding differs from the default.
@MainActor
final class ShortcutResetCell: NSTableCellView {
    static let id = NSUserInterfaceItemIdentifier("reset")

    weak var delegate: ShortcutCellDelegate?
    private(set) var action: ShortcutAction?
    let button = NSButton(title: "Reset", target: nil, action: nil)

    init() {
        super.init(frame: .zero)
        identifier = Self.id
        button.bezelStyle = .rounded
        button.controlSize = .small
        button.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        button.toolTip = "Restore the default shortcut"
        button.target = self
        button.action = #selector(reset(_:))
        button.translatesAutoresizingMaskIntoConstraints = false
        addSubview(button)
        NSLayoutConstraint.activate([
            button.centerXAnchor.constraint(equalTo: centerXAnchor),
            button.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func configure(_ action: ShortcutAction, customized: Bool) {
        self.action = action
        button.isEnabled = customized
    }

    @objc private func reset(_ sender: Any?) {
        if let action { delegate?.resetClicked(action) }
    }
}
