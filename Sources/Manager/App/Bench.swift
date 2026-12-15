import AppKit
import Darwin
import ManagerKit

/// In-process resource benchmark, run with `Manager --bench` (see `make bench`).
/// Drives the live window like `SelfTest` and prints `BENCH <key> <value>` lines,
/// so runs can be diffed against bench/BASELINE.md.
@MainActor
enum Bench {
    static var isRequested: Bool { CommandLine.arguments.contains("--bench") }

    static func run(main: MainSplitViewController) {
        let tiles = main.tiles
        Task { @MainActor in
            await SelfTest.step(1.5) // first shell up, window settled
            report("footprint_mb.launch_1pane", footprintMB())
            let anyPane = tiles.panes.values.first as? TermPane
            report("renderer_metal", anyPane?.terminalView.isUsingMetalRenderer == true ? 1 : 0)

            while tiles.panes.count < 4 { split(tiles) }
            await SelfTest.step(2)
            report("footprint_mb.4panes", footprintMB())

            while tiles.panes.count < 9 { split(tiles) }
            await SelfTest.step(2)
            report("footprint_mb.9panes", footprintMB())
            // Login shells can still be printing their first prompt (rc files, slow
            // machine); let that finish so the idle window measures idle.
            await SelfTest.step(6)

            // Idle: 9 shells at a prompt, focused cursor blinking. Rendering pauses while
            // the window is occluded, so idle numbers are only comparable when visible == 1.
            report("window_visible", main.view.window?.occlusionState.contains(.visible) == true ? 1 : 0)
            // CPU and wakeups are separate windows: spawning `top` (a fork of this
            // process) would otherwise be billed to the idle CPU figure.
            let idleSeconds = 15.0
            let cpu0 = cpuSeconds()
            await SelfTest.step(idleSeconds)
            report("idle_cpu_ms_per_s.9panes", (cpuSeconds() - cpu0) * 1000 / idleSeconds)
            report("idle_wakeups_per_s.9panes", await idleWakeups(seconds: idleSeconds))

            // Flood: 2M lines through one pane. seq can't finish before the PTY
            // drains, so the marker file appearing ≈ terminal has parsed it all.
            if let id = tiles.focused, let pane = tiles.panes[id] as? TermPane {
                let marker = NSTemporaryDirectory() + "bench-\(getpid()).done"
                try? FileManager.default.removeItem(atPath: marker)
                let (c0, t0) = (cpuSeconds(), now())
                pane.terminalView.send(txt: "seq 1 2000000; touch '\(marker)'\n")
                while !FileManager.default.fileExists(atPath: marker), now() - t0 < 120 {
                    await SelfTest.step(0.05)
                }
                report("flood_2M_lines.wall_s", now() - t0)
                report("flood_2M_lines.cpu_s", cpuSeconds() - c0)
                await SelfTest.step(1)
                report("footprint_mb.after_flood", footprintMB())
                try? FileManager.default.removeItem(atPath: marker)
            }

            while tiles.panes.count > 1 { tiles.closePane(nil) }
            await SelfTest.step(2)
            report("footprint_mb.closed_back_to_1", footprintMB())

            // Explorer: main-thread time to list a large directory.
            let big = FileManager.default.currentDirectoryPath + "/.build/checkouts/SwiftTerm/Sources/SwiftTerm"
            var t0 = now()
            main.explorer.setRoot(big)
            report("explorer_setroot_main_ms", (now() - t0) * 1000)
            await main.explorer.tree.settled()
            report("explorer_setroot_total_ms", (now() - t0) * 1000)
            report("explorer_setroot_entries", Double(main.explorer.tree.rootItems.count))

            // Viewer: a ~2 MB Swift file (just under the preview cap).
            let file = NSTemporaryDirectory() + "bench-\(getpid()).swift"
            FileManager.default.createFile(atPath: file, contents: Data(syntheticSwift(bytes: 2_000_000).utf8))
            let m0 = footprintMB()
            t0 = now()
            main.explorer.viewer.open(file)
            report("viewer_open_2mb.main_ms", (now() - t0) * 1000)
            await main.explorer.viewer.settled()
            report("viewer_open_2mb.total_ms", (now() - t0) * 1000)
            await SelfTest.step(1)
            report("viewer_open_2mb.footprint_delta_mb", footprintMB() - m0)
            try? FileManager.default.removeItem(atPath: file)

            report("binary_bytes", Double((try? FileManager.default.attributesOfItem(
                atPath: CommandLine.arguments[0])[.size] as? NSNumber)??.intValue ?? 0))
            print("BENCH done")
            fflush(stdout)
            tiles.shutdown()
            exit(0)
        }
    }

    private static func split(_ tiles: TilesViewController) {
        tiles.panes.count % 2 == 0 ? tiles.splitDown(nil) : tiles.splitRight(nil)
    }

    static func report(_ key: String, _ value: Double) {
        print("BENCH \(key) \(String(format: "%.2f", value))")
        fflush(stdout)
    }

    static func now() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e9 }

    /// Same metric Activity Monitor calls "Memory".
    static func footprintMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return kr == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : -1
    }

    /// User + system CPU of every thread in this process.
    static func cpuSeconds() -> Double {
        var u = rusage()
        getrusage(RUSAGE_SELF, &u)
        func s(_ t: timeval) -> Double { Double(t.tv_sec) + Double(t.tv_usec) / 1e6 }
        return s(u.ru_utime) + s(u.ru_stime)
    }

    /// Idle wakeups/s for this process over `seconds`, sampled by `top` from a
    /// background queue so the main thread stays genuinely idle meanwhile.
    static func idleWakeups(seconds: Double) async -> Double {
        let pid = getpid()
        return await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .utility).async {
                // IDLEW is cumulative in top's default mode: rate = (second − first) / interval.
                let r = ProcessRunner.run("/usr/bin/top",
                                          ["-l", "2", "-s", "\(Int(seconds))", "-pid", "\(pid)", "-stats", "idlew"])
                let lines = r?.text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) } ?? []
                let counts = lines.indices.compactMap { i -> Double? in
                    guard lines[i] == "IDLEW", i + 1 < lines.count else { return nil }
                    return Double(lines[i + 1].filter(\.isNumber))
                }
                cont.resume(returning: counts.count == 2 ? (counts[1] - counts[0]) / seconds : -1)
            }
        }
    }

    /// Plausible Swift source with comments, strings, numbers and keywords.
    static func syntheticSwift(bytes: Int) -> String {
        let chunk = """
        // MARK: - Generated block for benchmarking the viewer
        final class Widget\(0): NSObject {
            let name = "widget \\(value)" /* inline comment */
            var count: Int = 0x1F_FF
            func update(_ value: Double) -> Bool {
                guard value > 3.14 else { return false }
                for i in 0..<10 where i % 2 == 0 { count += i }
                return true
            }
        }

        """
        var out = ""
        out.reserveCapacity(bytes + chunk.utf8.count)
        while out.utf8.count < bytes { out += chunk }
        return out
    }
}
