import AppKit
import ManagerKit

/// Overview tile: one card per terminal with its summary, folder and git badge.
/// Plain views in a manual grid; updated only when a terminal's status changes.
final class DashboardPane: NSView, TilePane {
    let paneID: PaneID
    private var cards: [Card] = []
    /// Click on a card → focus that terminal.
    var onSelect: ((PaneID) -> Void)?

    struct Entry: Equatable {
        let id: PaneID
        let number: Int
        let status: TermStatus
        let cwd: String
        let git: String
        var ai: String? = nil
    }

    private(set) var entries: [Entry] = []

    override var isFlipped: Bool { true }

    init(id: PaneID = PaneID()) {
        paneID = id
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = Theme.terminalBackground.cgColor
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func focusContent() {}
    func shutdown() { onSelect = nil }

    func update(_ new: [Entry]) {
        guard new != entries else { return }
        entries = new
        while cards.count < new.count {
            let c = Card()
            c.onClick = { [weak self, weak c] in
                if let id = c?.entryID { self?.onSelect?(id) }
            }
            addSubview(c)
            cards.append(c)
        }
        while cards.count > new.count { cards.removeLast().removeFromSuperview() }
        for (card, e) in zip(cards, new) { card.show(e) }
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let pad: CGFloat = 10, h: CGFloat = 76
        let cols = max(1, Int((bounds.width - pad) / 260))
        let w = (bounds.width - pad * CGFloat(cols + 1)) / CGFloat(cols)
        for (i, card) in cards.enumerated() {
            let r = i / cols, c = i % cols
            card.frame = NSRect(x: pad + CGFloat(c) * (w + pad), y: pad + CGFloat(r) * (h + pad), width: w, height: h)
        }
    }
}

private final class Card: NSView {
    private let title = NSTextField(labelWithString: "")
    private let detail = NSTextField(labelWithString: "")
    private let footer = NSTextField(labelWithString: "")
    private(set) var entryID: PaneID?
    var onClick: (() -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = Theme.sidebarBackground.cgColor
        layer?.cornerRadius = 6
        layer?.borderWidth = 1
        for (l, size) in [(title, 12.0), (detail, 11.0), (footer, 10.5)] {
            l.font = .systemFont(ofSize: size)
            l.lineBreakMode = .byTruncatingTail
            l.translatesAutoresizingMaskIntoConstraints = false
            addSubview(l)
        }
        detail.textColor = .secondaryLabelColor
        footer.textColor = .tertiaryLabelColor
        NSLayoutConstraint.activate([
            title.topAnchor.constraint(equalTo: topAnchor, constant: 9),
            detail.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 4),
            footer.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8),
        ])
        for l in [title, detail, footer] {
            l.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10).isActive = true
            l.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10).isActive = true
        }
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func show(_ e: DashboardPane.Entry) {
        entryID = e.id
        let s = NSMutableAttributedString()
        s.append(NSAttributedString(string: "\(e.number)  ", attributes: [.foregroundColor: NSColor.tertiaryLabelColor]))
        s.append(NSAttributedString(string: "● ", attributes: [.foregroundColor: Theme.stateColor(e.status.state)]))
        s.append(NSAttributedString(string: e.status.headline, attributes: [.foregroundColor: Theme.sidebarText]))
        s.addAttribute(.font, value: NSFont.systemFont(ofSize: 12, weight: .medium), range: NSRange(location: 0, length: s.length))
        title.attributedStringValue = s
        detail.stringValue = e.ai.map { "✦ " + $0 } ?? e.status.detail ?? ""
        footer.stringValue = e.git.isEmpty ? e.cwd : "\(e.cwd)   \(e.git)"
        layer?.borderColor = (e.status.needsAttention ? Theme.stateColor(e.status.state) : Theme.divider).cgColor
    }

    override func mouseDown(with event: NSEvent) { onClick?() }
}
