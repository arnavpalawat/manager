import Foundation
import ManagerKit

/// Owns the live keymap and its file (`keybindings.json`, overrides only).
/// A file that fails to parse is set aside as `.bak` on the first save, never silently lost.
@MainActor
final class KeymapStore {
    static let shared = KeymapStore()
    static let didChange = Notification.Name("ManagerKeymapDidChange")

    private(set) var keymap = Keymap()
    let fileURL: URL
    private var unreadableFileOnDisk = false

    init(fileURL: URL = KeymapStore.defaultURL) {
        self.fileURL = fileURL
        load()
    }

    /// `MANAGER_KEYBINDINGS` overrides the location. A self-test run never touches the
    /// user's real file: without an override it gets a fresh per-process temp file.
    nonisolated static var defaultURL: URL {
        if let p = ProcessInfo.processInfo.environment["MANAGER_KEYBINDINGS"], !p.isEmpty {
            return URL(fileURLWithPath: p)
        }
        if CommandLine.arguments.contains("--selftest") {
            return FileManager.default.temporaryDirectory
                .appendingPathComponent("manager-selftest-keybindings-\(getpid()).json")
        }
        return AppSupport.directory.appendingPathComponent("keybindings.json")
    }

    func load() {
        guard let data = try? Data(contentsOf: fileURL) else { return }
        do {
            let (map, skipped) = try Keymap.fromOverridesJSON(data)
            keymap = map
            if !skipped.isEmpty { NSLog("Manager: ignored keybindings: \(skipped.joined(separator: ", "))") }
        } catch {
            unreadableFileOnDisk = true
            NSLog("Manager: \(fileURL.path) is not valid JSON; using default shortcuts (\(error))")
        }
    }

    /// Mutate, persist and broadcast. Throws (and changes nothing) if the edit is invalid.
    func update(_ body: (inout Keymap) throws -> Void) throws {
        var next = keymap
        try body(&next)
        guard next != keymap else { return }
        keymap = next
        save()
        NotificationCenter.default.post(name: Self.didChange, object: self)
    }

    private func save() {
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            if unreadableFileOnDisk {
                let bak = fileURL.appendingPathExtension("bak")
                try? fm.removeItem(at: bak)
                try? fm.moveItem(at: fileURL, to: bak)
                unreadableFileOnDisk = false
            }
            try keymap.overridesJSON().write(to: fileURL, options: .atomic)
        } catch {
            NSLog("Manager: could not save keybindings: \(error)")
        }
    }
}

enum AppSupport: Sendable {
    nonisolated static var directory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Manager", isDirectory: true)
    }
}
