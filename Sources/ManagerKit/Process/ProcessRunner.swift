import Foundation

/// Small synchronous subprocess helper for short-lived tools (git, etc.).
public enum ProcessRunner {
    public struct Result {
        public let status: Int32
        public let stdout: Data
        public var text: String { String(decoding: stdout, as: UTF8.self) }
    }

    /// Run `executable args…` in `cwd`, optionally feeding `stdin`. Stderr is discarded.
    /// Returns nil if the process could not be launched.
    public static func run(_ executable: String, _ args: [String], cwd: String? = nil,
                           stdin: Data? = nil, environment: [String: String]? = nil) -> Result? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: executable)
        p.arguments = args
        if let cwd { p.currentDirectoryURL = URL(fileURLWithPath: cwd) }
        if let environment { p.environment = environment }
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        let inPipe = stdin.map { _ in Pipe() }
        p.standardInput = inPipe ?? FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        if let inPipe, let stdin {
            // Write on a background queue so a full stdout pipe can't deadlock us.
            DispatchQueue.global(qos: .utility).async {
                inPipe.fileHandleForWriting.write(stdin)
                try? inPipe.fileHandleForWriting.close()
            }
        }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return Result(status: p.terminationStatus, stdout: data)
    }

    /// Absolute path of git (Finder-launched apps get a minimal PATH).
    public static let gitPath: String = {
        for candidate in ["/usr/bin/git", "/opt/homebrew/bin/git", "/usr/local/bin/git"]
        where FileManager.default.isExecutableFile(atPath: candidate) {
            return candidate
        }
        return "/usr/bin/git"
    }()
}
