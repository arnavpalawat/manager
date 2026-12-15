import AppKit
import ManagerKit

/// VS Code–style file editor. TextKit 2 lays out only the visible viewport, so
/// large files cost little beyond their string storage.
///
/// Only loaded text is editable; binary/oversized/placeholder messages stay read-only.
/// Edits are written back with ⌘S. Leaving a file with unsaved edits (opening another,
/// closing the window, quitting) asks Save / Don't Save / Cancel first.
final class CodeViewerViewController: NSViewController, NSTextViewDelegate, NSMenuItemValidation {
    private let header = NSTextField(labelWithString: "")
    private var textView: NSTextView!
    private(set) var currentPath: String?

    /// The loaded document, when `currentPath` is editable text.
    private struct Document {
        /// Text as last loaded or saved; unsaved = the view's text differs from it.
        var savedText: String
        var encoding: String.Encoding
        /// Modification date as last loaded or saved, to detect writes by other processes.
        var diskDate: Date?
    }
    private var document: Document?

    /// One undo history per opened file (not the window's, which terminals share).
    private let undo = UndoManager()
    private var rehighlight: DispatchWorkItem?

    static let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
    private static let textAttrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: Theme.terminalForeground]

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
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.delegate = self
        // Code, not prose: substitutions would silently corrupt values (curly quotes in a .env).
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isContinuousSpellCheckingEnabled = false
        textView.isAutomaticLinkDetectionEnabled = false
        textView.isAutomaticDataDetectionEnabled = false
        textView.smartInsertDeleteEnabled = false
        textView.drawsBackground = false
        textView.font = Self.font
        textView.textColor = Theme.terminalForeground
        textView.typingAttributes = Self.textAttrs
        textView.insertionPointColor = Theme.terminalForeground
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
        // Re-clicking the file being edited keeps the edits rather than reloading over them.
        if path == currentPath, hasUnsavedChanges { return }
        guard confirmLeavingUnsavedChanges() else { return }
        currentPath = path
        document = nil
        // Read the date before the bytes: a write landing in between then shows as a conflict on save.
        let diskDate = FileSaver.modificationDate(path)
        switch FileLoader.load(path) {
        case .text(let s, let encoding):
            document = Document(savedText: s, encoding: encoding, diskDate: diskDate)
            setText(s)
            highlight(path: path)
        case .binary:
            show(message: "Binary file — not shown")
        case .tooLarge(let bytes):
            show(message: "File too large to preview (\(ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)))")
        case .unreadable:
            show(message: "Cannot read file")
        }
        updateHeader()
    }

    // MARK: Saving

    /// Computed on demand (not tracked per keystroke), so it's exact even inside the
    /// highlight debounce window.
    var hasUnsavedChanges: Bool {
        guard let document else { return false }
        return textView.string != document.savedText
    }

    /// ⌘S (File ▸ Save). Targeted at this controller directly, so it works wherever focus is.
    @objc func saveDocument(_ sender: Any?) { _ = save() }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if item.action == #selector(saveDocument(_:)) { return document != nil }
        return true
    }

    /// Writes the current text. Returns false if nothing was written and the edits are still pending.
    @discardableResult
    func save() -> Bool {
        guard let path = currentPath, var doc = document else { return false }
        guard hasUnsavedChanges else { return true }
        let text = textView.string
        do {
            doc.diskDate = try FileSaver.save(text, encoding: doc.encoding, to: path, ifUnmodifiedSince: doc.diskDate)
        } catch FileSaver.Failure.changedOnDisk {
            guard ask("“\(name(path))” changed on disk since you opened it.",
                      info: "Overwriting replaces those changes with yours.",
                      buttons: ["Overwrite", "Cancel"]) == .alertFirstButtonReturn else { return false }
            do {
                doc.diskDate = try FileSaver.save(text, encoding: doc.encoding, to: path, ifUnmodifiedSince: nil)
            } catch {
                return fail(error, path)
            }
        } catch {
            return fail(error, path)
        }
        doc.savedText = text
        document = doc
        updateHeader()
        return true
    }

    /// Asks before unsaved edits are left behind. True when it's fine to move on
    /// (nothing pending, saved, or discarded); false to stay put.
    func confirmLeavingUnsavedChanges() -> Bool {
        guard hasUnsavedChanges, let path = currentPath else { return true }
        switch ask("Save changes to “\(name(path))”?", info: "Your changes will be lost if you don't save them.",
                   buttons: ["Save", "Don't Save", "Cancel"]) {
        case .alertFirstButtonReturn:
            return save()
        case .alertSecondButtonReturn:
            document?.savedText = textView.string // discard: nothing pending any more
            return true
        default:
            return false
        }
    }

    private func fail(_ error: Error, _ path: String) -> Bool {
        let info: String
        switch error as? FileSaver.Failure {
        case .unencodable?: info = "The text has characters that can't be written in this file's encoding (Latin-1)."
        case .writeFailed(let reason)?: info = reason
        default: info = error.localizedDescription
        }
        _ = ask("Couldn't save “\(name(path))”.", info: info, buttons: ["OK"])
        return false
    }

    private func ask(_ message: String, info: String, buttons: [String]) -> NSApplication.ModalResponse {
        let alert = NSAlert()
        alert.messageText = message
        alert.informativeText = info
        buttons.forEach { alert.addButton(withTitle: $0) }
        return alert.runModal()
    }

    private func name(_ path: String) -> String { (path as NSString).lastPathComponent }

    private func updateHeader() {
        header.stringValue = (hasUnsavedChanges ? "● " : "") + (currentPath ?? "")
    }

    // MARK: Editing

    func undoManager(for view: NSTextView) -> UndoManager? { undo }

    func textDidChange(_ notification: Notification) {
        updateHeader()
        // Re-tokenizing is a whole-document pass; do it once typing pauses, not per keystroke.
        rehighlight?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, let path = self.currentPath else { return }
            self.highlight(path: path)
        }
        rehighlight = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
    }

    private func setText(_ s: String) {
        rehighlight?.cancel()
        textView.isEditable = true
        textView.textStorage?.setAttributedString(NSAttributedString(string: s, attributes: Self.textAttrs))
        textView.typingAttributes = Self.textAttrs
        undo.removeAllActions() // undo must never cross into the previous file
        textView.scrollToBeginningOfDocument(nil)
    }

    /// Opens the current file (or the explorer root when none) in VS Code.
    var fallbackPath: () -> String? = { nil }

    @objc private func openInVSCode() {
        guard let path = currentPath ?? fallbackPath() else { return }
        VSCode.open(path)
    }

    /// One tokenizer pass, attributes applied in a single editing batch. Attribute-only
    /// changes to the storage don't register undo, so this never pollutes the undo stack.
    private func highlight(path: String) {
        guard let lang = SyntaxHighlighter.language(forPath: path), let storage = textView.textStorage else { return }
        let tokens = SyntaxHighlighter.tokenize(storage.string, lang)
        storage.beginEditing()
        storage.addAttribute(.foregroundColor, value: Theme.terminalForeground,
                             range: NSRange(location: 0, length: storage.length))
        for t in tokens {
            storage.addAttribute(.foregroundColor, value: Theme.syntax(t.kind),
                                 range: NSRange(location: t.location, length: t.length))
        }
        storage.endEditing()
    }

    private func show(message: String) {
        rehighlight?.cancel()
        textView.isEditable = false
        undo.removeAllActions()
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 12),
                                                    .foregroundColor: NSColor.secondaryLabelColor]
        textView.textStorage?.setAttributedString(NSAttributedString(string: message, attributes: attrs))
    }

    /// For tests.
    var displayedText: String { textView.string }
    var isEditableForTesting: Bool { textView.isEditable }
    var headerText: String { header.stringValue }

    /// For tests: a user-style edit (goes through the undo manager and delegate).
    func typeForTesting(_ s: String) {
        view.window?.makeFirstResponder(textView)
        textView.setSelectedRange(NSRange(location: (textView.string as NSString).length, length: 0))
        textView.insertText(s, replacementRange: textView.selectedRange())
    }

    /// For tests: foreground colour at the first occurrence of `word`.
    func colorOfFirst(_ word: String) -> NSColor? {
        let r = (textView.string as NSString).range(of: word)
        guard r.location != NSNotFound else { return nil }
        return textView.textStorage?.attribute(.foregroundColor, at: r.location, effectiveRange: nil) as? NSColor
    }
}
