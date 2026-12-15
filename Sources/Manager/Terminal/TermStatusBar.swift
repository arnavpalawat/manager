import AppKit
import ManagerKit

/// One-line footer under each terminal: cwd on the left, git badge on the right.
/// Labels are only touched when their text actually changes.
final class TermStatusBar: NSView {
    static let height: CGFloat = 18

    private let left = NSTextField(labelWithString: "")
    private let right = NSTextField(labelWithString: "")

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = Theme.statusBarBackground.cgColor
        for l in [left, right] {
            l.font = .systemFont(ofSize: 10.5)
            l.textColor = .secondaryLabelColor
            l.translatesAutoresizingMaskIntoConstraints = false
            l.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            addSubview(l)
        }
        left.lineBreakMode = .byTruncatingHead
        right.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        NSLayoutConstraint.activate([
            left.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            left.centerYAnchor.constraint(equalTo: centerYAnchor),
            right.leadingAnchor.constraint(greaterThanOrEqualTo: left.trailingAnchor, constant: 8),
            right.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            right.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    var cwdText: String {
        get { left.stringValue }
        set { if left.stringValue != newValue { left.stringValue = newValue } }
    }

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
