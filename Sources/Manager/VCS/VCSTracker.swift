import Foundation
import ManagerKit

/// Attributes working-tree changes in the session's repo to terminals.
/// One per window; Changes tiles are views onto it. Watching and `git status` come from the
/// shared `RepoMonitor`, so the git tile and badges reuse the same stream and runs.
/// All state lives on the main thread.
@MainActor
final class VCSTracker {
    enum State: Equatable {
        case idle
        case starting
        case notARepo
        case tracking(root: String)
    }

    private(set) var state: State = .idle
    private(set) var attributor: ChangeAttributor?
    /// Current activity of every live terminal; sampled as file events arrive.
    var activityProvider: () -> [TerminalActivity] = { [] }
    /// Status runs applied; for diagnostics and the self-test.
    private(set) var snapshotCount = 0

    private var observers: [UUID: () -> Void] = [:]
    /// Root as RepoMonitor keys it (shared with terminals' badges).
    private var monitoredRoot: String?
    /// Bumped on start/stop; late callbacks from an older generation are ignored.
    private var generation = 0

    func start(sessionRoot: String) {
        stop()
        state = .starting
        let gen = generation
        RepoResolver.shared.root(for: sessionRoot) { [weak self] root in
            MainActor.assumeIsolated {
                guard let self, gen == self.generation else { return }
                guard let root, let canonical = Introspect.canonicalPath(root) else {
                    self.state = .notARepo
                    self.notify()
                    return
                }
                self.monitoredRoot = root
                self.state = .tracking(root: canonical)
                RepoMonitor.shared.subscribeChanges(root, owner: self, .init(
                    paths: { [weak self] paths in
                        MainActor.assumeIsolated { self?.observe(paths, generation: gen) }
                    },
                    snapshot: { [weak self] status, startedAt in
                        MainActor.assumeIsolated { self?.apply(status, startedAt: startedAt, root: canonical, generation: gen) }
                    }))
                self.notify()
            }
        }
    }

    func stop() {
        generation += 1
        if let root = monitoredRoot { RepoMonitor.shared.unsubscribe(root, owner: self) }
        monitoredRoot = nil
        attributor = nil
        state = .idle
    }

    // MARK: Observers

    /// `onChange` runs on main after every state or attribution change.
    func subscribe(_ onChange: @escaping () -> Void) -> UUID {
        let id = UUID()
        observers[id] = onChange
        return id
    }

    func unsubscribe(_ id: UUID) { observers.removeValue(forKey: id) }

    var observerCount: Int { observers.count }

    private func notify() { observers.values.forEach { $0() } }

    // MARK: Monitor callbacks

    private func observe(_ paths: [String], generation gen: Int) {
        guard gen == generation else { return }
        // Sample terminals now: this is the closest we get to the moment of the write.
        attributor?.observe(paths: paths, at: Date(), activity: activityProvider())
    }

    private func apply(_ status: GitStatus?, startedAt: Date, root: String, generation gen: Int) {
        // A failed run keeps the previous state rather than clearing every attribution.
        guard gen == generation, let status else { return }
        let changes = status.pathChanges
        if attributor == nil {
            attributor = ChangeAttributor(repoRoot: root, baseline: changes)
        } else {
            attributor?.reconcile(status: changes, cutoff: startedAt)
        }
        snapshotCount += 1
        notify()
    }
}
