import Darwin

/// Walks the OS process tree below a terminal's shell.
/// Only the shell's own subtree is visited, so a poll costs a handful of syscalls.
public enum ProcessTree {
    /// `root` followed by all of its descendants, breadth-first.
    /// `children` is injectable so the walk can be unit-tested without real processes.
    public static func subtree(of root: Int32,
                               children: (Int32) -> [Int32] = { liveChildren(of: $0) }) -> [Int32] {
        var out: [Int32] = []
        var queue = [root]
        var seen = Set<Int32>()
        while !queue.isEmpty {
            let pid = queue.removeFirst()
            guard pid > 0, seen.insert(pid).inserted else { continue }
            out.append(pid)
            queue += children(pid)
        }
        return out
    }

    /// Direct children of `pid` (empty if it has none or no longer exists).
    public static func liveChildren(of pid: Int32) -> [Int32] {
        var buf = [pid_t](repeating: 0, count: 32)
        while true {
            // Returns the number of pids written (same contract SelfTest.childCount relies on).
            let n = Int(proc_listchildpids(pid, &buf, Int32(buf.count * MemoryLayout<pid_t>.size)))
            if n <= 0 { return [] }
            if n < buf.count { return Array(buf[0..<n]) }
            buf = [pid_t](repeating: 0, count: buf.count * 2) // possibly truncated: grow and retry
        }
    }

    /// Parent of `pid`, or nil if it doesn't exist.
    public static func parent(of pid: Int32) -> Int32? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return Int32(bitPattern: info.pbi_ppid)
    }

    /// `pid`'s ancestors, nearest first, stopping at launchd (pid 1) or after `limit` hops.
    public static func ancestors(of pid: Int32, limit: Int = 32,
                                 parent: (Int32) -> Int32? = { ProcessTree.parent(of: $0) }) -> [Int32] {
        var out: [Int32] = []
        var cur = pid
        while out.count < limit, let p = parent(cur), p > 1, p != pid, !out.contains(p) {
            out.append(p)
            cur = p
        }
        return out
    }

    /// Wall-clock start time of `pid` in seconds since 1970, or nil if it doesn't exist.
    public static func startTime(of pid: Int32) -> Double? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return Double(info.pbi_start_tvsec) + Double(info.pbi_start_tvusec) / 1_000_000
    }
}
