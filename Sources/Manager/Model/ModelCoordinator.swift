import AppKit
import ManagerKit

/// App-wide Claude model selection.
///
/// Owns the global choice (toolbar), the per-launch runtime holding each terminal's
/// launch file, and the retry loop for live switches that are waiting for a safe moment.
/// Per-terminal state lives in each pane's `ModelAttachment`.
@MainActor
final class ModelCoordinator {
    static let shared = ModelCoordinator()

    static let defaultsKey = "claudeModel.global"
    /// How often queued live switches re-check the screen. Runs only while one is queued.
    static let retryInterval: TimeInterval = 0.4

    let runtime = SessionRuntime()
    /// False if the runtime couldn't be created: terminals then start without integration.
    private(set) var integrationReady = false

    private(set) var global: ModelChoice
    /// Refreshes the toolbar popup.
    var onGlobalChange: (() -> Void)?

    private var attachments: [PaneID: Weak] = [:]
    private struct Weak { weak var value: ModelAttachment? }
    private var keyMonitor: Any?
    private var timer: DispatchSourceTimer?

    private init() {
        global = UserDefaults.standard.string(forKey: Self.defaultsKey)
            .flatMap(ModelChoice.init(storedValue:)) ?? .inherit
    }

    /// Call once at launch, before any terminal starts.
    func prepare() {
        SessionRuntime.removeStale()
        do {
            try runtime.prepare()
            integrationReady = true
        } catch {
            NSLog("Manager: model integration disabled, runtime dir failed: \(error)")
        }
        installKeyMonitor()
    }

    /// Call on quit, after terminals have been shut down.
    func teardown() {
        timer?.cancel()
        timer = nil
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        runtime.remove()
    }

    // MARK: Launching terminals

    /// Session env layer for a terminal about to start; writes its launch file first so the
    /// very first `claude` already sees it. Empty when the shell can't be integrated.
    func sessionEnvironment(for pane: PaneID, shell: String,
                            base: [String: String], globalEnv: [String: String]) -> [String: String?] {
        guard integrationReady, ShellIntegration.supports(shell: shell) else { return [:] }
        do { try runtime.writeLaunch(LaunchConfig(orchestrator: global), for: pane) } catch { return [:] }
        return ShellIntegration.environment(
            userZDOTDIR: globalEnv["ZDOTDIR"] ?? base["ZDOTDIR"],
            zdotdir: runtime.zdotdir.path,
            modelFile: runtime.modelFile(for: pane).path)
    }

    func writeLaunchFile(_ choice: ModelChoice, for pane: PaneID) {
        guard integrationReady else { return }
        do { try runtime.writeLaunch(LaunchConfig(orchestrator: choice), for: pane) } catch {
            NSLog("Manager: couldn't write model file for pane \(pane): \(error)")
        }
    }

    // MARK: Attachments

    func register(_ a: ModelAttachment) { attachments[a.paneID] = Weak(value: a) }

    func unregister(_ pane: PaneID) {
        attachments[pane] = nil
        runtime.removeModel(for: pane)
    }

    private var liveAttachments: [ModelAttachment] {
        attachments = attachments.filter { $0.value.value != nil }
        return attachments.values.compactMap(\.value)
    }

    // MARK: Global choice

    func setGlobal(_ choice: ModelChoice) {
        guard choice != global else { return }
        global = choice
        UserDefaults.standard.set(choice.storedValue, forKey: Self.defaultsKey)
        onGlobalChange?()
        for a in liveAttachments { a.globalDidChange() }
    }

    // MARK: Queued live switches

    /// Start (or keep) the retry loop; it stops itself once nothing is queued.
    func schedulePendingChecks() {
        guard timer == nil else { return }
        let t = DispatchSource.makeTimerSource(queue: .main)
        t.schedule(deadline: .now() + Self.retryInterval, repeating: Self.retryInterval, leeway: .milliseconds(100))
        t.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.retryPending() }
        }
        timer = t
        t.resume()
    }

    private func retryPending() {
        var anyPending = false
        for a in liveAttachments where a.pending != nil {
            a.tryPendingSwitch()
            if a.pending != nil { anyPending = true }
        }
        if !anyPending {
            timer?.cancel()
            timer = nil
        }
    }

    var isRetrying: Bool { timer != nil }

    /// Records when the user last typed into each terminal, so a queued switch never types
    /// over keys that haven't been echoed yet. Runs per keystroke; cost is a short loop.
    private func installKeyMonitor() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if let self, let responder = event.window?.firstResponder {
                let now = CFAbsoluteTimeGetCurrent()
                for a in self.liveAttachments where a.ownsResponder(responder) { a.lastUserInput = now }
            }
            return event
        }
    }
}
