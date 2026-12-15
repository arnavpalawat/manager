import CoreServices
import Foundation
import ManagerKit

/// Shared, reference-counted git status per repository.
/// One FSEvents stream and one `git status` per repo, however many tiles/badges watch it.
/// Repos nobody watches have no stream and cost nothing.
final class RepoMonitor {
    static let shared = RepoMonitor()

    typealias Handler = (GitStatus?) -> Void

    /// For change attribution: which files changed, and every status run (not only changes)
    /// with the moment it started, so writes observed after that moment wait for the next run.
    struct ChangeHandlers {
        /// Relevant changed paths (canonical, file-level), on main, as soon as events arrive.
        var paths: ([String]) -> Void
        /// Every completed status run; `startedAt` precedes the `git status` call.
        var snapshot: (_ status: GitStatus?, _ startedAt: Date) -> Void
    }

    private final class Entry {
        let root: String
        var watcher: RepoWatcher?
        var status: GitStatus?
        var loaded = false
        var lastStartedAt = Date.distantPast
        var subscribers: [ObjectIdentifier: Handler] = [:]
        var changeSubscribers: [ObjectIdentifier: ChangeHandlers] = [:]
        var inFlight = false
        var pending = false
        init(root: String) { self.root = root }
        var isUnused: Bool { subscribers.isEmpty && changeSubscribers.isEmpty }
        /// File-level events cost more per callback; only pay for them when someone needs paths.
        var wantsFileEvents: Bool { !changeSubscribers.isEmpty }
    }

    private var entries: [String: Entry] = [:]
    private let gitQueue = DispatchQueue(label: "manager.repo-monitor.git", qos: .utility)

    /// Subscribe `owner` to `root`. The handler runs on main: immediately if a status is cached,
    /// then after every change. Re-subscribing replaces the handler.
    func subscribe(_ root: String, owner: AnyObject, _ handler: @escaping Handler) {
        let (entry, isNew) = self.entry(for: root)
        entry.subscribers[ObjectIdentifier(owner)] = handler
        activate(entry, isNew: isNew)
        if entry.loaded { handler(entry.status) }
    }

    /// Subscribe `owner` to changed paths and to every status run of `root` (see `ChangeHandlers`).
    /// A cached status is delivered immediately. Shares the stream and status runs with `subscribe`.
    func subscribeChanges(_ root: String, owner: AnyObject, _ handlers: ChangeHandlers) {
        let (entry, isNew) = self.entry(for: root)
        entry.changeSubscribers[ObjectIdentifier(owner)] = handlers
        activate(entry, isNew: isNew)
        if entry.loaded { handlers.snapshot(entry.status, entry.lastStartedAt) }
    }

    /// Remove `owner`'s status and change subscriptions to `root`.
    func unsubscribe(_ root: String, owner: AnyObject) {
        guard let entry = entries[root] else { return }
        entry.subscribers[ObjectIdentifier(owner)] = nil
        entry.changeSubscribers[ObjectIdentifier(owner)] = nil
        if entry.isUnused {
            entry.watcher?.stop()
            entries[root] = nil
        } else {
            syncWatcher(entry)
        }
    }

    private func entry(for root: String) -> (Entry, isNew: Bool) {
        if let e = entries[root] { return (e, false) }
        let e = Entry(root: root)
        entries[root] = e
        return (e, true)
    }

    /// After a subscriber is added: make sure the stream fits, and load a new repo's status.
    private func activate(_ entry: Entry, isNew: Bool) {
        syncWatcher(entry)
        if isNew { refresh(entry.root) }
    }

    /// (Re)create the stream when the needed event granularity changes. Events in the
    /// handover gap are covered by the refresh that follows.
    private func syncWatcher(_ entry: Entry) {
        let root = entry.root
        if let w = entry.watcher, w.fileEvents == entry.wantsFileEvents { return }
        let replacing = entry.watcher != nil
        entry.watcher?.stop()
        entry.watcher = RepoWatcher(root: root, fileEvents: entry.wantsFileEvents) { [weak self] paths in
            self?.filesChanged(root, paths)
        }
        if replacing { refresh(root) }
    }

    private func filesChanged(_ root: String, _ paths: [String]) {
        guard let entry = entries[root] else { return }
        entry.changeSubscribers.values.forEach { $0.paths(paths) }
        refresh(root)
    }

    /// Force a refresh (e.g. after a terminal command finished).
    func refresh(_ root: String) {
        guard let entry = entries[root] else { return }
        if entry.inFlight { entry.pending = true; return }
        entry.inFlight = true
        statusRuns += 1
        let startedAt = Date()
        gitQueue.async { [weak self] in
            let status = GitRepo.status(root)
            DispatchQueue.main.async {
                guard let self, let entry = self.entries[root] else { return }
                entry.inFlight = false
                let changed = !entry.loaded || status != entry.status
                entry.status = status
                entry.loaded = true
                entry.lastStartedAt = startedAt
                if changed { entry.subscribers.values.forEach { $0(status) } }
                entry.changeSubscribers.values.forEach { $0.snapshot(status, startedAt) }
                if entry.pending { entry.pending = false; self.refresh(root) }
            }
        }
    }

    /// For tests/diagnostics.
    var watchedRoots: Set<String> { Set(entries.keys) }
    func isFileLevel(_ root: String) -> Bool? { entries[root]?.watcher?.fileEvents }
    private(set) var statusRuns = 0
}

/// FSEvents stream over a repo, filtered by `RepoEventFilter`. Directory-level by default;
/// file-level when `fileEvents` (callers then get the individual changed files).
final class RepoWatcher {
    let fileEvents: Bool
    private var stream: FSEventStreamRef?
    private let queue = DispatchQueue(label: "manager.repo-watcher", qos: .utility)
    private let box: Unmanaged<Box>

    /// Callback context; kept separate from the watcher so in-flight callbacks never touch a freed object.
    private final class Box {
        var filter: RepoEventFilter?
        let onChange: ([String]) -> Void
        init(onChange: @escaping ([String]) -> Void) { self.onChange = onChange }
    }

    /// `onChange` runs on main with the relevant changed paths (canonical).
    init(root: String, fileEvents: Bool = false, onChange: @escaping ([String]) -> Void) {
        self.fileEvents = fileEvents
        let b = Box(onChange: { paths in DispatchQueue.main.async { onChange(paths) } })
        box = Unmanaged.passRetained(b)
        // FSEvents reports canonical paths (/private/var/...), so match against realpath(3).
        // (URL.resolvingSymlinksInPath strips /private, which would never match.)
        let canonical = realpath(root, nil).map { p in defer { free(p) }; return String(cString: p) } ?? root

        var ctx = FSEventStreamContext(version: 0, info: box.toOpaque(), retain: nil, release: nil, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, count, paths, _, _ in
            guard let info else { return }
            let box = Unmanaged<Box>.fromOpaque(info).takeUnretainedValue()
            let list = unsafeBitCast(paths, to: NSArray.self) as? [String] ?? []
            let relevant = box.filter.map { f in list.filter(f.isRelevant) } ?? list
            if !relevant.isEmpty { box.onChange(relevant) }
        }
        stream = FSEventStreamCreate(
            nil, callback, &ctx, [canonical] as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            0.3, // coalescing latency (seconds)
            FSEventStreamCreateFlags(kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagNoDefer
                | (fileEvents ? kFSEventStreamCreateFlagFileEvents : 0)))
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
