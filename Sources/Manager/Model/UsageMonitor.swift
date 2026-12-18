import AppKit
import ManagerKit

/// Collects Claude status-line snapshots written by terminals' `claude` sessions and keeps
/// today's usage ledger. Event-driven: a directory watcher fires when a snapshot lands, and
/// a one-shot timer wakes only at the next boundary (midnight or a limit window's reset).
@MainActor
final class UsageMonitor {
    static let defaultsKey = "claudeUsage.ledger"

    private(set) var ledger: UsageLedger
    /// Called on main after the ledger changed or a boundary passed.
    var onChange: (() -> Void)?

    private let directory: URL
    private var source: DispatchSourceFileSystemObject?
    private var boundaryTimer: DispatchSourceTimer?
    private var seen: [String: Date] = [:]   // file path → last processed mtime
    /// Per pane: "ctx 62% · cache 91%" from its newest snapshot (absent until Claude has responded).
    private(set) var paneText: [PaneID: String] = [:]
    /// Per pane: context size and prompt-cache state from its newest snapshot, for costing a model switch.
    private(set) var paneCache: [PaneID: (contextTokens: Int?, cache: StatusSnapshot.PromptCache?)] = [:]
    private var scanScheduled = false

    init(directory: URL) {
        self.directory = directory
        ledger = UserDefaults.standard.data(forKey: Self.defaultsKey)
            .flatMap { try? JSONDecoder().decode(UsageLedger.self, from: $0) } ?? UsageLedger()
        ledger.rollOver(now: Date())
    }

    func start() {
        guard source == nil else { return }
        let fd = open(directory.path, O_EVTONLY)
        guard fd >= 0 else { return NSLog("Manager: usage watch failed for \(directory.path)") }
        let s = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: .write, queue: .main)
        s.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.scheduleScan() } }
        s.setCancelHandler { close(fd) }
        source = s
        s.resume()
        scheduleBoundary()
    }

    func stop() {
        source?.cancel()
        source = nil
        boundaryTimer?.cancel()
        boundaryTimer = nil
    }

    /// Coalesce bursts (Claude debounces status updates at 300ms, but several panes may write).
    private func scheduleScan() {
        guard !scanScheduled else { return }
        scanScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            self?.scanScheduled = false
            self?.scan()
        }
    }

    /// Process every snapshot file that changed since it was last read.
    func scan() {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: directory.path) else { return }
        var changed = false
        for name in names where name.hasSuffix(".usage.json") {
            let path = directory.appendingPathComponent(name).path
            guard let mtime = (try? fm.attributesOfItem(atPath: path))?[.modificationDate] as? Date,
                  seen[path] != mtime else { continue }
            seen[path] = mtime
            // Snapshots are small; cap the read anyway in case something else wrote here.
            guard let data = fm.contents(atPath: path), data.count < 256 << 10,
                  let snap = StatusSnapshot.parse(data) else { continue }
            ledger.record(snap, now: Date())
            if let pane = Self.pane(fromFile: name) {
                paneText[pane] = snap.paneText
                paneCache[pane] = (snap.lastCall?.promptTokens, snap.promptCache)
            }
            changed = true
        }
        seen = seen.filter { fm.fileExists(atPath: $0.key) }
        paneText = paneText.filter { fm.fileExists(atPath: directory.appendingPathComponent($0.key.uuidString + ".usage.json").path) }
        paneCache = paneCache.filter { fm.fileExists(atPath: directory.appendingPathComponent($0.key.uuidString + ".usage.json").path) }
        if changed { persistAndNotify() }
    }

    /// "<pane uuid>.usage.json" → the pane, nil for any other name.
    private static func pane(fromFile name: String) -> PaneID? {
        UUID(uuidString: String(name.dropLast(".usage.json".count)))
    }

    private func persistAndNotify() {
        if let data = try? JSONEncoder().encode(ledger) { UserDefaults.standard.set(data, forKey: Self.defaultsKey) }
        scheduleBoundary()
        onChange?()
    }

    /// Wake once at the next moment the display changes without new data.
    private func scheduleBoundary() {
        boundaryTimer?.cancel()
        let now = Date()
        let midnight = Calendar.current.nextDate(after: now, matching: DateComponents(hour: 0, minute: 0, second: 5),
                                                 matchingPolicy: .nextTime) ?? now.addingTimeInterval(86_400)
        let (h5, d7) = ledger.liveLimits(now: now)
        let resets = [h5?.resetsAt, d7?.resetsAt].compactMap { $0 }.map { Date(timeIntervalSince1970: $0 + 1) }
        let next = ([midnight] + resets).min()!
        let t = DispatchSource.makeTimerSource(queue: .main)
        t.schedule(deadline: .now() + max(1, next.timeIntervalSince(now)), leeway: .seconds(5))
        t.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.ledger.rollOver(now: Date())
                self.persistAndNotify()
            }
        }
        boundaryTimer = t
        t.resume()
    }

    /// Put back a saved ledger (the self-test uses this so fake snapshots never persist).
    func restore(_ saved: UsageLedger) {
        ledger = saved
        persistAndNotify()
    }

    var summary: String { ledger.summary(now: Date()) }

    /// Reset times and what "today" covers, for tooltips.
    var details: String {
        let (h5, d7) = ledger.liveLimits(now: Date())
        let f = DateFormatter()
        f.dateFormat = "EEE h:mm a"
        var lines: [String] = []
        if let h5 { lines.append("5-hour limit: \(Int(h5.usedPercentage.rounded()))% · resets \(f.string(from: Date(timeIntervalSince1970: h5.resetsAt)))") }
        if let d7 { lines.append("Weekly limit: \(Int(d7.usedPercentage.rounded()))% · resets \(f.string(from: Date(timeIntervalSince1970: d7.resetsAt)))") }
        if lines.isEmpty { lines.append("Plan limits appear after a Claude response in a Manager terminal (Pro/Max plans).") }
        lines.append("Today: \(UsageLedger.formatCost(ledger.costUSD)) list-price estimate, "
                     + "\(UsageLedger.formatTokens(ledger.tokens)) tokens processed"
                     + (ledger.estimatedTokens > 0 ? " (\(UsageLedger.formatTokens(ledger.estimatedTokens)) estimated for skipped status updates)" : "")
                     + ", from sessions started in Manager.")
        return lines.joined(separator: "\n")
    }
}
