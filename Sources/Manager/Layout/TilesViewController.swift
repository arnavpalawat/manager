import AppKit

/// Right-hand tiling area. For now it hosts a single terminal pane.
final class TilesViewController: NSViewController {
    private var pane: TermPane?

    override func loadView() {
        view = NSView()
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        guard pane == nil else { return }
        let pane = TermPane(spec: TermSpec(cwd: NSHomeDirectory(), startupCommand: nil))
        pane.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(pane)
        NSLayoutConstraint.activate([
            pane.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            pane.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            pane.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            pane.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        var env = ProcessInfo.processInfo.environment
        env["TERM"] = "xterm-256color"
        env["COLORTERM"] = "truecolor"
        pane.start(environment: env.map { "\($0.key)=\($0.value)" })
        pane.focus()
        self.pane = pane
    }
}
