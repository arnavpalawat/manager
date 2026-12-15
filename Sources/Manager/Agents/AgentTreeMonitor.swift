import Foundation
import ManagerKit

/// What a tile knows about the Claude session running inside it.
struct AgentTreeSnapshot: Equatable {
    var session: ClaudeSessionRecord
    var graph: AgentGraph
    /// The orchestrator `claude` process has exited; the tree is frozen as it last was.
    var orchestratorEnded: Bool
    var subagentTranscripts: [String: URL]
}

/// Watches one terminal's process subtree for a Claude session and keeps its agent graph current.
///
/// All work runs on a private serial queue; snapshots are delivered on the main queue, and only
/// when they change. Cost per tick with no Claude running: a walk of the shell's own subtree and a
/// failed open of `~/.claude/sessions/<pid>.json` per process in it.
final class AgentTreeMonitor {
    var onChange: ((AgentTreeSnapshot) -> Void)?

    /// Where terminals created from now on look for Claude files. Only the self-test changes it.
    static var filesForNewTerminals = ClaudeFiles()

    private let shellPid: Int32
    private let files: ClaudeFiles
    private let interval: TimeInterval
    private let queue = DispatchQueue(label: "manager.agent-tree", qos: .utility)
    private var timer: DispatchSourceTimer?

    // Queue-confined state.
    private var session: ClaudeSessionRecord?
    private var transcript: URL?
    private var index = TranscriptIndex()
    private var ended = false
    private var last: AgentTreeSnapshot?

    init(shellPid: Int32, files: ClaudeFiles = ClaudeFiles(), interval: TimeInterval = 1.5) {
        self.shellPid = shellPid
        self.files = files
        self.interval = interval
    }

    deinit { timer?.cancel() }

    func start() {
        guard timer == nil, shellPid > 0 else { return }
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now(), repeating: interval, leeway: .milliseconds(500))
        t.setEventHandler { [weak self] in self?.tick() }
        timer = t
        t.resume()
    }

    /// Stop polling. Safe to call more than once; no callbacks are delivered afterwards.
    func stop() {
        timer?.cancel()
        timer = nil
        onChange = nil
    }

    private func tick() {
        let found = files.session(inSubtreeOf: shellPid)
        if let found {
            if found.sessionId != session?.sessionId {
                // New session (fresh `claude`, or `/clear`): start a new tree.
                transcript = nil
                index = TranscriptIndex()
            }
            session = found
            ended = false
        } else if session != nil, !ended {
            // Orchestrator exited: one final pass below, then the tree stays frozen until the tile closes.
            ended = true
        } else {
            return
        }
        guard let session else { return }

        if transcript == nil { transcript = files.transcript(sessionId: session.sessionId) }
        guard let transcript else { return }

        index.ingest(fileAt: transcript, owner: .orchestrator)
        var metas: [String: SubagentMeta] = [:]
        var transcripts: [String: URL] = [:]
        for (id, urls) in ClaudeFiles.listSubagents(in: ClaudeFiles.subagentsDir(forTranscript: transcript)) {
            guard let data = try? Data(contentsOf: urls.meta),
                  let meta = try? JSONDecoder().decode(SubagentMeta.self, from: data) else { continue }
            metas[id] = meta
            transcripts[id] = urls.transcript
            index.ingest(fileAt: urls.transcript, owner: .agent(id))
        }

        var graph = AgentGraph.build(metas: metas, index: index)
        if ended {
            // Nothing can still be running once the orchestrator is gone.
            for id in graph.nodes.keys where graph.nodes[id]?.end == nil { graph.nodes[id]?.end = .unknown }
        }
        let snap = AgentTreeSnapshot(session: session, graph: graph, orchestratorEnded: ended,
                                     subagentTranscripts: transcripts)
        guard snap != last else { return }
        last = snap
        DispatchQueue.main.async { [weak self] in self?.onChange?(snap) }
    }
}
