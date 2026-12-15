import CoreServices
import Foundation
import ManagerKit

/// Shared, reference-counted git status per repository.
/// One FSEvents stream and one `git status` per repo, however many tiles/badges watch it.
/// Repos nobody watches have no stream and cost nothing.
final class RepoMonitor {
    static let shared = RepoMonitor()

    typealias Handler = (GitStatus?) -> Void

    private final class Entry {
        let root: String
        var watcher: RepoWatcher?
        var status: GitStatus?
        var loaded = false
        var subscribers: [ObjectIdentifier: Handler] = [:]
        var inFlight = false
        var pending = false
        init(root: String) { self.root = root }
    }

    private var entries: [String: Entry] = [:]
    private let gitQueue = DispatchQueue(label: "manager.repo-monitor.git", qos: .utility)

    /// Subscribe `owner` to `root`. The handler runs on main: immediately if a status is cached,
    /// then after every change. Re-subscribing replaces the handler.
    func subscribe(_ root: String, owner: AnyObject, _ handler: @escaping Handler) {
        let entry = entries[root] ?? {
            let e = Entry(root: root)
            entries[root] = e
            e.watcher = RepoWatcher(root: root) { [weak self] in self?.refresh(root) }
            refresh(root)
            return e
        }()
        entry.subscribers[ObjectIdentifier(owner)] = handler
        if entry.loaded { handler(entry.status) }
    }

    func unsubscribe(_ root: String, owner: AnyObject) {
        guard let entry = entries[root] else { return }
        entry.subscribers[ObjectIdentifier(owner)] = nil
        if entry.subscribers.isEmpty {
            entry.watcher?.stop()
            entries[root] = nil
        }
    }

    /// Force a refresh (e.g. after a terminal command finished).
    func refresh(_ root: String) {
        guard let entry = entries[root] else { return }
        if entry.inFlight { entry.pending = true; return }
        entry.inFlight = true
        statusRuns += 1
        gitQueue.async { [weak self] in
            let status = GitRepo.status(root)
            DispatchQueue.main.async {
                guard let self, let entry = self.entries[root] else { return }
                entry.inFlight = false
                let changed = !entry.loaded || status != entry.status
                entry.status = status
                entry.loaded = true
                if changed { entry.subscribers.values.forEach { $0(status) } }
                if entry.pending { entry.pending = false; self.refresh(root) }
            }
        }
    }

    /// For tests/diagnostics.
    var watchedRoots: Set<String> { Set(entries.keys) }
    private(set) var statusRuns = 0
}

/// Directory-level FSEvents stream over a repo, filtered by `RepoEventFilter`.
final class RepoWatcher {
    private var stream: FSEventStreamRef?
    private let queue = DispatchQueue(label: "manager.repo-watcher", qos: .utility)
    private let box: Unmanaged<Box>

    /// Callback context; kept separate from the watcher so in-flight callbacks never touch a freed object.
    private final class Box {
        var filter: RepoEventFilter?
        let onChange: () -> Void
        init(onChange: @escaping () -> Void) { self.onChange = onChange }
    }

    init(root: String, onChange: @escaping () -> Void) {
        let b = Box(onChange: { DispatchQueue.main.async(execute: onChange) })
        box = Unmanaged.passRetained(b)
        // FSEvents reports canonical paths (/private/var/...), so match against realpath(3).
        // (URL.resolvingSymlinksInPath strips /private, which would never match.)
        let canonical = realpath(root, nil).map { p in defer { free(p) }; return String(cString: p) } ?? root

        var ctx = FSEventStreamContext(version: 0, info: box.toOpaque(), retain: nil, release: nil, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, count, paths, _, _ in
            guard let info else { return }
            let box = Unmanaged<Box>.fromOpaque(info).takeUnretainedValue()
            let list = unsafeBitCast(paths, to: NSArray.self) as? [String] ?? []
            if box.filter?.anyRelevant(list) ?? true { box.onChange() }
        }
        stream = FSEventStreamCreate(
            nil, callback, &ctx, [canonical] as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            0.3, // coalescing latency (seconds)
            FSEventStreamCreateFlags(kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagNoDefer))
        guard let stream else { box.release(); return }
        FSEventStreamSetDispatchQueue(stream, queue)
        FSEventStreamStart(stream)
        // Compute the ignore filter off-main (one git call), on the same serial queue as callbacks.
        queue.async { b.filter = RepoEventFilter.forRepo(canonical) }
    }

    func stop() {
        guard let s = stream else { return }
        stream = nil
        FSEventStreamStop(s)
        FSEventStreamInvalidate(s)
        FSEventStreamRelease(s)
        // Release the context after any callback already queued has run.
        let box = self.box
        queue.async { box.release() }
    }

    deinit { stop() }
}
