import AppKit
import ManagerKit

/// Right-hand tiling area. For now it hosts a single terminal pane.
final class TilesViewController: NSViewController {
    private var pane: TermPane?
    /// User-defined env applied to every terminal (wired to the config store later).
    var globalEnv: [String: String] = [:]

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
        pane.start(environment: EnvBuilder.build(base: ProcessInfo.processInfo.environment, global: globalEnv))
        pane.focus()
        self.pane = pane
    }

    /// Terminate every PTY; called on app quit.
    func shutdown() {
        pane?.terminate()
    }
}
