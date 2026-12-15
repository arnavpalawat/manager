import Darwin
import Foundation
import ManagerKit

/// Direct Darwin process introspection: no shell integration or polling subprocesses.
enum Introspect {
    /// Current working directory of `pid` (PROC_PIDVNODEPATHINFO), or nil.
    static func cwd(of pid: pid_t) -> String? {
        guard pid > 0 else { return nil }
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return nil }
        return withUnsafeBytes(of: &info.pvi_cdir.vip_path) { raw in
            let s = String(cString: raw.bindMemory(to: CChar.self).baseAddress!)
            return s.isEmpty ? nil : s
        }
    }

    /// Foreground process group of the terminal (the job that owns the keyboard).
    static func foregroundGroup(ptyFD: Int32) -> pid_t? {
        guard ptyFD >= 0 else { return nil }
        let pg = tcgetpgrp(ptyFD)
        return pg > 0 ? pg : nil
    }

    /// argv of `pid` via KERN_PROCARGS2 (only works for the user's own processes, which these are).
    static func argv(of pid: pid_t) -> [String] {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 0 else { return [] }
        var buf = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buf, &size, nil, 0) == 0 else { return [] }
        return ProcArgs.parse(Data(buf.prefix(size)))
    }

    /// When `pid` started, from the kernel (exact, unlike the time we first noticed it).
    static func startTime(of pid: pid_t) -> Date? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return Date(timeIntervalSince1970: Double(info.pbi_start_tvsec) + Double(info.pbi_start_tvusec) / 1e6)
    }

    /// `path` as the kernel reports it (FSEvents, PROC_PIDVNODEPATHINFO): symlinks resolved,
    /// `/private` kept. (URL.resolvingSymlinksInPath strips /private, so it never matches.)
    static func canonicalPath(_ path: String) -> String? {
        guard let p = realpath(path, nil) else { return nil }
        defer { free(p) }
        return String(cString: p)
    }

    /// Short executable name of `pid` (up to 32 chars on macOS).
    static func name(of pid: pid_t) -> String? {
        var buf = [CChar](repeating: 0, count: 64)
        let n = proc_name(pid, &buf, UInt32(buf.count))
        return n > 0 ? String(cString: buf) : nil
    }
}
