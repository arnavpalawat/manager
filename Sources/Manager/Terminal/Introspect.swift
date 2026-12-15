import Darwin
import Foundation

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

    /// Short executable name of `pid` (up to 32 chars on macOS).
    static func name(of pid: pid_t) -> String? {
        var buf = [CChar](repeating: 0, count: 64)
        let n = proc_name(pid, &buf, UInt32(buf.count))
        return n > 0 ? String(cString: buf) : nil
    }
}
