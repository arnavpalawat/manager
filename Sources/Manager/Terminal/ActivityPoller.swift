import Foundation
import os

/// Last-output timestamp for one terminal, written from SwiftTerm's I/O thread.
final class ActivityStamp: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock(initialState: 0.0)
    func touch() { let now = CFAbsoluteTimeGetCurrent(); lock.withLock { $0 = now } }
    var last: CFAbsoluteTime { lock.withLock { $0 } }
}

/// Anything the poller inspects (terminals).
protocol ActivityPolled: AnyObject {
    var activity: ActivityStamp { get }
    /// Called on main for recently active terminals, at most ~1×/s.
    func poll()
}

/// One coalesced 1 Hz timer for all terminals, only while any terminal has
/// produced output in the last `activeWindow` seconds. Fully suspended otherwise,
/// so an idle app has no wakeups at all.
final class ActivityPoller: @unchecked Sendable {
    static let shared = ActivityPoller()

    let interval: TimeInterval = 1.0
    let activeWindow: TimeInterval = 10.0

    private var targets: [ObjectIdentifier: Weak] = [:]   // main only
    private var timer: DispatchSourceTimer?               // main only
    /// Readable from any thread so output batches only hop to main on the idle→active edge.
    private let suspended = OSAllocatedUnfairLock(initialState: true)

    private struct Weak { weak var value: ActivityPolled? }

    private(set) var ticks = 0 // diagnostics

    func register(_ t: ActivityPolled) { targets[ObjectIdentifier(t)] = Weak(value: t) }
    func unregister(_ t: ActivityPolled) { targets[ObjectIdentifier(t)] = nil }

    /// Call from any thread after output arrives.
    func noteActivity() {
        let wasSuspended = suspended.withLock { s -> Bool in
            let was = s; s = false; return was
        }
        if wasSuspended { DispatchQueue.main.async { self.resume() } }
    }

    var isSuspended: Bool { suspended.withLock { $0 } }

    private func resume() {
        guard timer == nil else { return }
        let t = DispatchSource.makeTimerSource(queue: .main)
        // Generous leeway lets the OS batch our wakeup with others (energy efficiency).
        t.schedule(deadline: .now(), repeating: interval, leeway: .milliseconds(300))
        t.setEventHandler { [weak self] in self?.tick() }
        timer = t
        t.resume()
    }

    private func tick() {
        ticks += 1
        let now = CFAbsoluteTimeGetCurrent()
        var anyActive = false
        for (key, w) in targets {
            guard let t = w.value else { targets[key] = nil; continue }
            // The window outlasts the last output by several ticks, so the settled state is captured.
            if now - t.activity.last < activeWindow {
                anyActive = true
                t.poll()
            }
        }
        if !anyActive {
            // Publish "suspended" first, then re-check: output that arrived while we were
            // deciding saw suspended == false and did not post a wake, so it must be caught here.
            // Output after this point sees suspended == true and wakes us itself.
            suspended.withLock { $0 = true }
            let after = CFAbsoluteTimeGetCurrent()
            let raced = targets.values.contains { w in
                w.value.map { after - $0.activity.last < activeWindow } ?? false
            }
            if raced {
                suspended.withLock { $0 = false }
            } else {
                timer?.cancel()
                timer = nil
            }
        }
    }
}
