import AppKit
import ManagerKit

/// Read-only, VS Code–style file viewer. TextKit 2 lays out only the visible
/// viewport, so large files cost little beyond their string storage.
final class CodeViewerViewController: NSViewController {
    private let header = NSTextField(labelWithString: "")
    private var textView: NSTextView!
    private(set) var currentPath: String?

    static let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)

    override func loadView() {
        let root = NSView()
        root.wantsLayer = true
        root.layer?.backgroundColor = Theme.terminalBackground.cgColor

        header.font = .systemFont(ofSize: 11, weight: .medium)
        header.textColor = Theme.sidebarText
        header.lineBreakMode = .byTruncatingHead
        header.translatesAutoresizingMaskIntoConstraints = false

        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.translatesAutoresizingMaskIntoConstraints = false

        textView = NSTextView(usingTextLayoutManager: true)
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = false
        textView.drawsBackground = false
        textView.font = Self.font
        textView.textColor = Theme.terminalForeground
        textView.textContainerInset = NSSize(width: 6, height: 6)
        // No wrapping (VS Code default): grow horizontally, scroll sideways.
        textView.isHorizontallyResizable = true
        textView.isVerticallyResizable = true
        textView.autoresizingMask = [.width]
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.textContainer?.widthTracksTextView = false
        textView.textContainer?.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude,
                                                       height: CGFloat.greatestFiniteMagnitude)
        scroll.documentView = textView

        let vscode = NSButton(title: "Open in VS Code", target: self, action: #selector(openInVSCode))
        vscode.bezelStyle = .inline
        vscode.controlSize = .small
        vscode.font = .systemFont(ofSize: 10)
        vscode.translatesAutoresizingMaskIntoConstraints = false
        vscode.isHidden = VSCode.appURL == nil

        root.addSubview(header)
        root.addSubview(vscode)
        root.addSubview(scroll)
        NSLayoutConstraint.activate([
            header.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 8),
            header.trailingAnchor.constraint(equalTo: vscode.leadingAnchor, constant: -6),
            vscode.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -6),
            vscode.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            header.topAnchor.constraint(equalTo: root.topAnchor, constant: 4),
            header.heightAnchor.constraint(equalToConstant: 16),
            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 2),
            scroll.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])
        view = root
        show(message: "Select a file to view it")
    }

    func open(_ path: String) {
        loadViewIfNeeded()
        currentPath = path
        header.stringValue = path
        switch FileLoader.load(path) {
        case .text(let s):
            setText(s)
            highlight(s, path: path)
        case .binary:
            show(message: "Binary file — not shown")
        case .tooLarge(let bytes):
            show(message: "File too large to preview (\(ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)))")
        case .unreadable:
            show(message: "Cannot read file")
        }
    }

    private func setText(_ s: String) {
        let attrs: [NSAttributedString.Key: Any] = [.font: Self.font, .foregroundColor: Theme.terminalForeground]
        textView.textStorage?.setAttributedString(NSAttributedString(string: s, attributes: attrs))
        textView.scrollToBeginningOfDocument(nil)
    }

    /// Opens the current file (or the explorer root when none) in VS Code.
    var fallbackPath: () -> String? = { nil }

    @objc private func openInVSCode() {
        guard let path = currentPath ?? fallbackPath() else { return }
        VSCode.open(path)
    }

    /// One tokenizer pass, attributes applied in a single editing batch.
    private func highlight(_ s: String, path: String) {
        guard let lang = SyntaxHighlighter.language(forPath: path), let storage = textView.textStorage else { return }
        let tokens = SyntaxHighlighter.tokenize(s, lang)
        storage.beginEditing()
        for t in tokens {
            storage.addAttribute(.foregroundColor, value: Theme.syntax(t.kind),
                                 range: NSRange(location: t.location, length: t.length))
        }
        storage.endEditing()
    }

    private func show(message: String) {
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 12),
                                                    .foregroundColor: NSColor.secondaryLabelColor]
        textView.textStorage?.setAttributedString(NSAttributedString(string: message, attributes: attrs))
    }

    /// For tests.
    var displayedText: String { textView.string }

    /// For tests: foreground colour at the first occurrence of `word`.
    func colorOfFirst(_ word: String) -> NSColor? {
        let r = (textView.string as NSString).range(of: word)
        guard r.location != NSNotFound else { return nil }
        return textView.textStorage?.attribute(.foregroundColor, at: r.location, effectiveRange: nil) as? NSColor
    }
}
