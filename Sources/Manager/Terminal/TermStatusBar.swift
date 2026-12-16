import AppKit
import ManagerKit

/// One-line footer under each terminal: cwd on the left, git badge on the right.
/// Labels are only touched when their text actually changes.
final class TermStatusBar: NSView {
    static let height: CGFloat = 18

    private let left = NSTextField(labelWithString: "")
    private let right = NSTextField(labelWithString: "")
    private var rightTrailing: NSLayoutConstraint!
    private(set) var accessory: NSView?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = Theme.statusBarBackground.cgColor
        for l in [left, right] {
            l.font = .systemFont(ofSize: 10.5)
            // Labels default to unlimited lines: squeezed by a split, they grew taller than
            // the bar and spilled into the pane below instead of truncating.
            l.maximumNumberOfLines = 1
            l.textColor = .secondaryLabelColor
            l.translatesAutoresizingMaskIntoConstraints = false
            l.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            addSubview(l)
        }
        left.lineBreakMode = .byTruncatingHead
        right.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        rightTrailing = right.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8)
        NSLayoutConstraint.activate([
            left.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            left.centerYAnchor.constraint(equalTo: centerYAnchor),
            right.leadingAnchor.constraint(greaterThanOrEqualTo: left.trailingAnchor, constant: 8),
            rightTrailing,
            right.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    /// A control pinned to the far right, after the git badge (e.g. the model dropdown).
    func setAccessory(_ view: NSView) {
        guard accessory == nil else { return }
        accessory = view
        view.translatesAutoresizingMaskIntoConstraints = false
        view.setContentCompressionResistancePriority(.required, for: .horizontal)
        addSubview(view)
        rightTrailing.isActive = false
        NSLayoutConstraint.activate([
            view.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            view.centerYAnchor.constraint(equalTo: centerYAnchor),
            right.trailingAnchor.constraint(equalTo: view.leadingAnchor, constant: -8),
        ])
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    /// Working directory: shown on the left until a summary exists, then as the tooltip.
    var cwdText: String = "" {
        didSet { if cwdText != oldValue { renderLeft() } }
    }

    private var summary: TermStatus?
    private var ai: String?

    /// Optional AI line; shown (✦) in place of the rule-based detail while present.
    func setAI(_ text: String?) {
        guard text != ai else { return }
        ai = text
        renderLeft()
    }

    /// "● headline — detail" coloured by state; replaces the cwd on the left.
    func setSummary(_ status: TermStatus) {
        summary = status
        renderLeft()
    }

    private func renderLeft() {
        toolTip = cwdText
        let font = NSFont.systemFont(ofSize: 10.5)
        let s = NSMutableAttributedString()
        if let st = summary {
            left.lineBreakMode = .byTruncatingTail
            s.append(NSAttributedString(string: "● ", attributes: [.foregroundColor: Theme.stateColor(st.state)]))
            s.append(NSAttributedString(string: st.headline, attributes: [.foregroundColor: Theme.sidebarText]))
            if let a = ai {
                s.append(NSAttributedString(string: "  ✦ " + a, attributes: [.foregroundColor: Theme.focusAccent]))
            } else if let d = st.detail, !d.isEmpty {
                s.append(NSAttributedString(string: "  " + d, attributes: [.foregroundColor: NSColor.secondaryLabelColor]))
            }
        } else {
            left.lineBreakMode = .byTruncatingHead
            s.append(NSAttributedString(string: cwdText, attributes: [.foregroundColor: NSColor.secondaryLabelColor]))
        }
        s.addAttribute(.font, value: font, range: NSRange(location: 0, length: s.length))
        if left.attributedStringValue != s { left.attributedStringValue = s }
    }

    var summaryText: String { left.stringValue }

    /// nil = not in a repo.
    func setGit(_ status: GitStatus?, inRepo: Bool) {
        let s = NSMutableAttributedString()
        if inRepo, let st = status {
            s.append(NSAttributedString(string: "⎇ " + (st.branch ?? "detached"),
                                        attributes: [.foregroundColor: Theme.sidebarText]))
            if st.isDirty {
                s.append(NSAttributedString(string: " ●\(st.changeCount)",
                                            attributes: [.foregroundColor: Theme.gitModified]))
            }
            if st.ahead > 0 { s.append(NSAttributedString(string: " ↑\(st.ahead)", attributes: [.foregroundColor: Theme.gitAdded])) }
            if st.behind > 0 { s.append(NSAttributedString(string: " ↓\(st.behind)", attributes: [.foregroundColor: Theme.gitModified])) }
        }
        s.addAttribute(.font, value: NSFont.systemFont(ofSize: 10.5), range: NSRange(location: 0, length: s.length))
        if right.attributedStringValue != s { right.attributedStringValue = s }
    }

    var gitText: String { right.stringValue }
}
