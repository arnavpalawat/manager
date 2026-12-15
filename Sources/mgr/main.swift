import Foundation
import ManagerKit

// mgr — the agent channel CLI. One channel per git repo (shared by its worktrees).
//
//   mgr post <text…>                 say something to everyone in this repo
//   mgr read [-n N]                  recent messages and claims (default 20)
//   mgr claim <paths…> [-m note]     reserve files/folders; others' edits to them are blocked
//   mgr release [paths…]             give back some, or all, of your claims
//   mgr who                          current live claims
//   mgr install | uninstall          add/remove the Claude Code hooks for this worktree
//   mgr hook pre-edit | post-tool    (called by Claude Code, reads hook JSON on stdin)

let usage = """
usage: mgr post <text…> | read [-n N] | claim <paths…> [-m note] | release [paths…] | who
       mgr install | uninstall
"""

func die(_ msg: String, _ code: Int32 = 1) -> Never {
    FileHandle.standardError.write(Data((msg + "\n").utf8))
    exit(code)
}

func say(_ s: String) { print(s) }

let cwd = FileManager.default.currentDirectoryPath
var args = Array(CommandLine.arguments.dropFirst())
guard let command = args.first else { die(usage, 2) }
args.removeFirst()

/// Pulls `-x value` out of args.
func option(_ flag: String) -> String? {
    guard let i = args.firstIndex(of: flag) else { return nil }
    guard i + 1 < args.count else { die("\(flag) needs a value", 2) }
    let v = args[i + 1]
    args.removeSubrange(i...(i + 1))
    return v
}

func repoOrDie() -> ChannelRepo {
    guard let repo = ChannelRepo.containing(cwd) else { die("mgr: not inside a git worktree") }
    return repo
}

func liveClaims(_ log: ChannelLog) -> [ChannelClaim] {
    Channel.claims(log.read().events, isAlive: ChannelIdentity.isAlive)
}

func relPaths(_ repo: ChannelRepo) -> [String] {
    let rels = args.map { p -> String in
        guard let rel = Channel.relative(p, toplevel: repo.toplevel, cwd: cwd) else { die("mgr: \(p) is outside this repo") }
        return rel
    }
    if rels.count > Channel.maxPaths { die("mgr: at most \(Channel.maxPaths) paths at once") }
    return rels
}

switch command {
case "hook":
    // Fail open: never let a coordination problem block or break the agent.
    let input = FileHandle.standardInput.readDataToEndOfFile()
    let out: Data?
    switch args.first {
    case "pre-edit": out = ChannelHooks.preEdit(input)
    case "post-tool": out = ChannelHooks.postTool(input)
    default: out = nil
    }
    if let out { FileHandle.standardOutput.write(out) }
    exit(0)

case "post":
    let text = args.joined(separator: " ")
    guard !Channel.clean(text).isEmpty else { die("usage: mgr post <text…>", 2) }
    let repo = repoOrDie()
    do { try repo.log.append(ChannelEvent(kind: .post, author: ChannelIdentity.current(), text: text)) }
    catch { die("mgr: couldn't write the channel: \(error)") }

case "read":
    guard let n = Int(option("-n") ?? "20") else { die("mgr: -n needs a number", 2) }
    let events = repoOrDie().log.read().events
    if events.isEmpty { say("(no messages yet)") }
    events.suffix(max(1, n)).forEach { say(Channel.render($0)) }

case "claim":
    let note = option("-m")
    let repo = repoOrDie()
    let paths = relPaths(repo)
    guard !paths.isEmpty else { die("usage: mgr claim <paths…> [-m note]", 2) }
    let me = ChannelIdentity.current()
    // Check first so a refused claim doesn't clutter the log; re-check after writing because
    // another agent may have claimed in between (the log order decides, first line wins).
    let blocked = paths.compactMap { p in Channel.conflict(for: p, me: me, in: liveClaims(repo.log)).map { (p, $0) } }
    if !blocked.isEmpty {
        blocked.forEach { say("✗ \($0.0) — held by \($0.1.owner.name) (claim on \($0.1.path))") }
        exit(1)
    }
    do { try repo.log.append(ChannelEvent(kind: .claim, author: me, text: note, paths: paths)) }
    catch { die("mgr: couldn't write the channel: \(error)") }
    let mine = liveClaims(repo.log).filter { $0.owner.isSame(as: me) }.map(\.path)
    var lost = false
    for p in paths {
        if mine.contains(p) { say("✓ claimed \(p)") } else { say("✗ \(p) — someone claimed it first"); lost = true }
    }
    exit(lost ? 1 : 0)

case "release":
    let repo = repoOrDie()
    let paths = relPaths(repo)
    do { try repo.log.append(ChannelEvent(kind: .release, author: ChannelIdentity.current(), paths: paths)) }
    catch { die("mgr: couldn't write the channel: \(error)") }
    say(paths.isEmpty ? "released all your claims" : "released \(paths.joined(separator: ", "))")

case "who":
    let claims = liveClaims(repoOrDie().log)
    if claims.isEmpty { say("(no live claims)") }
    claims.forEach { say("\($0.path)  —  \($0.owner.name)\($0.note.map { ": \($0)" } ?? "")") }

case "install", "uninstall":
    let repo = repoOrDie()
    guard let exe = Bundle.main.executableURL?.resolvingSymlinksInPath().path else { die("mgr: can't locate myself") }
    let url = URL(fileURLWithPath: repo.toplevel).appendingPathComponent(".claude/settings.local.json")
    do {
        let changed = try ChannelInstaller.apply(install: command == "install", executable: exe, settings: url)
        say(changed ? "\(command == "install" ? "installed hooks in" : "removed hooks from") \(url.path)"
                    : "nothing to do (\(url.path))")
        if command == "install", !ChannelInstaller.isIgnored(url, repo: repo) {
            say("note: \(url.lastPathComponent) is not gitignored here; it holds a path on this machine, so don't commit it.")
        }
    } catch {
        die("mgr: \(error)")
    }

default:
    die(usage, 2)
}
