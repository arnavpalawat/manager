import AppKit

/// Strip of tabs above the tiles. Purely a view: the controller pushes titles and the
/// active index, and receives select / close / new callbacks. Rebuilt only when the
/// titles or active tab actually change.
final class TabBarView: NSView {
    static let height: CGFloat = 28

    var onSelect: ((Int) -> Void)?
    var onClose: ((Int) -> Void)?
    var onNew: (() -> Void)?

    private let stack = NSStackView()
    private let newButton = NSButton(title: "+", target: nil, action: nil)
    private var shown: (titles: [String], active: Int) = ([], -1)

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = Theme.sidebarBackground.cgColor
        stack.orientation = .horizontal
        stack.spacing = 1
        stack.distribution = .fillEqually
        stack.translatesAutoresizingMaskIntoConstraints = false
        newButton.isBordered = false
        newButton.font = .systemFont(ofSize: 15)
        newButton.contentTintColor = Theme.sidebarText
        newButton.target = self
        newButton.action = #selector(newTab(_:))
        newButton.toolTip = "New Tab"
        newButton.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        addSubview(newButton)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -1),
            newButton.leadingAnchor.constraint(equalTo: stack.trailingAnchor, constant: 4),
            newButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            newButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            newButton.widthAnchor.constraint(equalToConstant: 22),
        ])
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func show(titles: [String], active: Int) {
        guard titles != shown.titles || active != shown.active else { return }
        shown = (titles, active)
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for (i, title) in titles.enumerated() {
            let item = TabItemView(title: title, isActive: i == active)
            item.onSelect = { [weak self] in self?.onSelect?(i) }
            item.onClose = { [weak self] in self?.onClose?(i) }
            stack.addArrangedSubview(item)
        }
    }

    var titles: [String] { shown.titles }

    @objc private func newTab(_ sender: Any?) { onNew?() }
}

private final class TabItemView: NSView {
    var onSelect: (() -> Void)?
    var onClose: (() -> Void)?

    init(title: String, isActive: Bool) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = (isActive ? Theme.terminalBackground : Theme.sidebarBackground).cgColor

        let label = NSTextField(labelWithString: title)
        label.font = .systemFont(ofSize: 11.5)
        label.textColor = isActive ? Theme.terminalForeground : .secondaryLabelColor
        label.lineBreakMode = .byTruncatingHead
        label.alignment = .center
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        label.translatesAutoresizingMaskIntoConstraints = false

        let close = NSButton(title: "×", target: nil, action: nil)
        close.isBordered = false
        close.font = .systemFont(ofSize: 13)
        close.contentTintColor = .secondaryLabelColor
        close.target = self
        close.action = #selector(closeTab(_:))
        close.toolTip = "Close Tab"
        close.translatesAutoresizingMaskIntoConstraints = false

        addSubview(label)
        addSubview(close)
        var constraints = [
            close.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            close.centerYAnchor.constraint(equalTo: centerYAnchor),
            close.widthAnchor.constraint(equalToConstant: 16),
            label.leadingAnchor.constraint(equalTo: close.trailingAnchor, constant: 2),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -22),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ]
        if isActive {
            let accent = NSView()
            accent.wantsLayer = true
            accent.layer?.backgroundColor = Theme.focusAccent.cgColor
            accent.translatesAutoresizingMaskIntoConstraints = false
            addSubview(accent)
            constraints += [
                accent.leadingAnchor.constraint(equalTo: leadingAnchor),
                accent.trailingAnchor.constraint(equalTo: trailingAnchor),
                accent.topAnchor.constraint(equalTo: topAnchor),
                accent.heightAnchor.constraint(equalToConstant: 1.5),
            ]
        }
        NSLayoutConstraint.activate(constraints)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    /// The label must not swallow clicks; only the close button is its own target.
    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        return hit is NSButton ? hit : (hit == nil ? nil : self)
    }

    override func mouseDown(with event: NSEvent) { onSelect?() }

    @objc private func closeTab(_ sender: Any?) { onClose?() }
}
