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

    static let defaultsKey = "claudeModel.selection"
    static let profilesKey = "claudeModel.profiles"
    /// Written by the first version (a bare model name); read once to migrate.
    static let legacyKey = "claudeModel.global"
    /// How often queued live switches re-check the screen. Runs only while one is queued.
    static let retryInterval: TimeInterval = 0.4

    let runtime = SessionRuntime()
    /// False if the runtime couldn't be created: terminals then start without integration.
    private(set) var integrationReady = false

    /// The toolbar's selection: what every terminal without its own choice uses.
    private(set) var global: ModelSelection
    private(set) var profiles: ProfileSet
    /// Refreshes the toolbar popup (selection or profile list changed).
    var onGlobalChange: (() -> Void)?
    /// Opens the profile editor (set by the app delegate, which owns the window).
    var onEditProfiles: (() -> Void)?
    /// Usage from terminals' Claude status lines; nil until `prepare()` succeeds.
    private(set) var usage: UsageMonitor?
    /// Refreshes the toolbar's usage label.
    var onUsageChange: (() -> Void)?

    private var attachments: [PaneID: Weak] = [:]
    private struct Weak { weak var value: ModelAttachment? }
    private var keyMonitor: Any?
    private var gatewayObserver: NSObjectProtocol?
    private var writtenStatus: [PaneID: String] = [:]
    private var timer: DispatchSourceTimer?

    private init() {
        let d = UserDefaults.standard
        profiles = d.data(forKey: Self.profilesKey)
            .flatMap { try? JSONDecoder().decode(ProfileSet.self, from: $0) } ?? ProfileSet()
        if let s = d.string(forKey: Self.defaultsKey).flatMap(ModelSelection.init(storedValue:)) {
            global = profiles.validated(s)
        } else if let legacy = d.string(forKey: Self.legacyKey).flatMap(ModelChoice.init(storedValue:)),
                  let name = legacy.launchName {
            global = .model(name)
        } else {
            global = .default
        }
    }

    func launchConfig(for s: ModelSelection) -> LaunchConfig { profiles.resolve(s) }

    /// The launch config for one terminal: the models, plus the account gateway's address when
    /// the terminal's route goes through it.
    func launchConfig(for s: ModelSelection, pane: PaneID) -> LaunchConfig {
        var config = profiles.resolve(s)
        config.baseURL = GatewayController.shared.baseURL(for: pane)
        return config
    }

    /// Call once at launch, before any terminal starts.
    func prepare() {
        SessionRuntime.removeStale()
        do {
            try runtime.prepare()
            integrationReady = true
            let monitor = UsageMonitor(directory: runtime.usageDirectory)
            monitor.onChange = { [weak self] in self?.usageDidChange() }
            monitor.start()
            usage = monitor
        } catch {
            NSLog("Manager: model integration disabled, runtime dir failed: \(error)")
        }
        gatewayObserver = NotificationCenter.default.addObserver(
            forName: GatewayController.didChange, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.gatewayDidChange() }
        }
        installKeyMonitor()
    }

    /// Call on quit, after terminals have been shut down.
    func teardown() {
        usage?.stop()
        if let gatewayObserver { NotificationCenter.default.removeObserver(gatewayObserver) }
        gatewayObserver = nil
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
        do { try runtime.writeLaunch(launchConfig(for: global, pane: pane), for: pane) } catch { return [:] }
        return ShellIntegration.environment(
            userZDOTDIR: globalEnv["ZDOTDIR"] ?? base["ZDOTDIR"],
            zdotdir: runtime.zdotdir.path,
            modelFile: runtime.modelFile(for: pane).path,
            usageFile: runtime.usageFile(for: pane).path,
            statusFile: runtime.statusFile(for: pane).path,
            settingsFile: runtime.claudeSettings.path)
    }

    func writeLaunchFile(_ config: LaunchConfig, for pane: PaneID) {
        guard integrationReady else { return }
        do { try runtime.writeLaunch(config, for: pane) } catch {
            NSLog("Manager: couldn't write model file for pane \(pane): \(error)")
        }
    }

    // MARK: Attachments

    func register(_ a: ModelAttachment) {
        attachments[a.paneID] = Weak(value: a)
        writeStatus(for: a)
    }

    // MARK: Usage

    private func usageDidChange() {
        onUsageChange?()
        for a in liveAttachments { writeStatus(for: a) }
    }

    /// A route, the serving account, usage or a cooldown changed: a terminal whose route moved
    /// on or off the gateway gets a new launch file, and every status line is refreshed.
    private func gatewayDidChange() {
        for a in liveAttachments {
            // Usage and serving updates arrive per request; only a moved route needs a rewrite.
            if launchConfig(for: a.selection, pane: a.paneID) != a.applied { a.selectionsDidChange() }
            writeStatus(for: a)
        }
    }

    /// The text a terminal's Claude status line shows: "<profile> · 5h 54% · 7d 28% · ctx 62% · cache 91%".
    /// Each part after the profile appears only once it is known. A terminal routed through the
    /// account gateway shows "<account> · <model>" right after the profile.
    func statusText(for a: ModelAttachment) -> String {
        let parts = [profiles.displayName(a.selection), GatewayController.shared.servingText(for: a.paneID),
                     usage?.ledger.limitsText(now: Date()), usage?.paneText[a.paneID]]
        return parts.compactMap { $0 }.joined(separator: " · ")
    }

    /// Usage and gateway updates arrive per request, for every terminal at once; the file is
    /// rewritten only when its text actually changes.
    func writeStatus(for a: ModelAttachment) {
        guard integrationReady else { return }
        let text = statusText(for: a)
        guard writtenStatus[a.paneID] != text else { return }
        do {
            try runtime.writeStatus(text, for: a.paneID)
            writtenStatus[a.paneID] = text
        } catch {
            writtenStatus[a.paneID] = nil
        }
    }

    func unregister(_ pane: PaneID) {
        attachments[pane] = nil
        writtenStatus[pane] = nil
        runtime.removePane(pane)
        GatewayController.shared.removePane(pane)
    }

    private var liveAttachments: [ModelAttachment] {
        attachments = attachments.filter { $0.value.value != nil }
        return attachments.values.compactMap(\.value)
    }

    // MARK: Global choice

    func setGlobal(_ selection: ModelSelection) {
        let s = profiles.validated(selection)
        guard s != global else { return }
        global = s
        UserDefaults.standard.set(s.storedValue, forKey: Self.defaultsKey)
        onGlobalChange?()
        for a in liveAttachments { a.selectionsDidChange() }
    }

    /// Replace the profile set (from the editor). Selections of deleted profiles fall back
    /// to Default, and every terminal whose resolved config changed is updated.
    func setProfiles(_ set: ProfileSet) {
        guard set != profiles else { return }
        profiles = set
        if let data = try? JSONEncoder().encode(set) { UserDefaults.standard.set(data, forKey: Self.profilesKey) }
        let g = set.validated(global)
        if g != global {
            global = g
            UserDefaults.standard.set(g.storedValue, forKey: Self.defaultsKey)
        }
        onGlobalChange?()
        for a in liveAttachments { a.selectionsDidChange() }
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
