import Darwin
import Foundation
import XCTest
@testable import ManagerKit

// Shared pieces of the gateway end-to-end harness: the real server, core, adapters and
// credential resolver wired the way GatewayController.prepare() wires them, with a scripted
// transport standing in for the vendors and an injected clock.

// MARK: Small thread-safe helpers

final class E2ELocked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value

    init(_ value: Value) { stored = value }

    var value: Value {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }

    func mutate<R>(_ change: (inout Value) -> R) -> R { lock.withLock { change(&stored) } }
}

final class E2EClock: @unchecked Sendable {
    private let current: E2ELocked<Date>

    init(_ start: Date) { current = E2ELocked(start) }

    var now: Date { current.value }

    func advance(_ seconds: TimeInterval) { current.mutate { $0 = $0.addingTimeInterval(seconds) } }
}

/// Stands in for GatewayController's SnapshotBox: the whole snapshot is replaced at once.
final class E2EConfig: GatewayConfigSource, @unchecked Sendable {
    private let box = E2ELocked(GatewaySnapshot())

    func snapshot() -> GatewaySnapshot { box.value }

    func set(_ snapshot: GatewaySnapshot) { box.value = snapshot }

    func update(_ change: (inout GatewaySnapshot) -> Void) { box.mutate { change(&$0) } }
}

final class E2EEvents: @unchecked Sendable {
    private let box = E2ELocked<[GatewayEvent]>([])

    var all: [GatewayEvent] { box.value }

    func append(_ event: GatewayEvent) { box.mutate { $0.append(event) } }

    func clear() { box.value = [] }

    /// Everything except `.health`, whose exact snapshots are asserted separately.
    var routing: [GatewayEvent] {
        all.filter { if case .health = $0 { return false } else { return true } }
    }

    var lastHealth: RouterState? {
        all.reversed().lazy.compactMap { event -> RouterState? in
            if case .health(let s) = event { return s } else { return nil }
        }.first
    }
}

/// A subscription login source (Codex or Gemini CLI) reduced to the credential it would yield.
struct E2ESubscriptionSource: CredentialSource {
    let credential: Credential

    func credential(for account: Account, forceRefresh: Bool) async throws -> Credential { credential }
}

/// Opened by the test; the scripted upstream waits on it (bounded) before continuing a stream.
final class E2EGate: @unchecked Sendable {
    private let flag = E2ELocked(false)
    private let expired = E2ELocked(false)

    var isOpen: Bool { flag.value }
    /// True when a waiter gave up before the gate was opened.
    var timedOut: Bool { expired.value }

    func open() { flag.value = true }

    /// Returns whether the gate was opened before the deadline. Throws on cancellation.
    func wait(timeout: TimeInterval = 10) async throws -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !isOpen && Date() < deadline { try await Task.sleep(nanoseconds: 1_000_000) }
        if !isOpen { expired.value = true }
        return isOpen
    }
}

// MARK: Scripted upstream

struct E2EUpstreamError: Error, CustomStringConvertible {
    var text: String
    var description: String { text }
}

/// One scripted vendor reply: a head, then body steps played in order.
struct E2EReply: @unchecked Sendable {
    enum Step {
        case chunk(Data)
        case pause(TimeInterval)
        case wait(E2EGate)
        /// The body breaks off with a transport error.
        case fail
        /// The body stays open until the consumer cancels it.
        case hold
    }

    var status: Int
    var headers: HTTPHeaders
    var steps: [Step]

    init(_ status: Int, headers: [(String, String)] = [], steps: [Step]) {
        self.status = status
        self.headers = HTTPHeaders(headers)
        self.steps = steps
    }

    static func body(_ status: Int, headers: [(String, String)] = [], _ text: String) -> E2EReply {
        E2EReply(status, headers: headers, steps: text.isEmpty ? [] : [.chunk(Data(text.utf8))])
    }

    static func sse(_ chunks: [String], headers: [(String, String)] = [("content-type", "text/event-stream")])
        -> E2EReply {
        E2EReply(200, headers: headers, steps: chunks.map { .chunk(Data($0.utf8)) })
    }
}

/// Records every OutboundRequest and answers from a FIFO script, falling back to a responder.
/// An unscripted request fails like an unreachable host, which surfaces as a 502 to the client.
final class E2EUpstream: HTTPTransport, @unchecked Sendable {
    enum Ending: Equatable { case finished, cancelled }

    private struct State {
        var queue: [E2EReply] = []
        var log: [OutboundRequest] = []
        var endings: [Int: Ending] = [:]
    }

    private let state = E2ELocked(State())
    let responder = E2ELocked<(@Sendable (OutboundRequest) -> E2EReply?)?>(nil)

    var requests: [OutboundRequest] { state.value.log }
    var count: Int { state.value.log.count }

    /// How each request's body stream ended, by request index.
    var endings: [Int: Ending] { state.value.endings }

    func enqueue(_ replies: E2EReply...) { state.mutate { $0.queue += replies } }

    var unplayed: Int { state.value.queue.count }

    func send(_ request: OutboundRequest) async throws -> InboundResponse {
        let (index, scripted) = state.mutate { s -> (Int, E2EReply?) in
            s.log.append(request)
            return (s.log.count - 1, s.queue.isEmpty ? nil : s.queue.removeFirst())
        }
        guard let reply = scripted ?? responder.value?(request) else {
            throw E2EUpstreamError(text: "unscripted upstream request")
        }
        let steps = reply.steps
        let body = AsyncThrowingStream<Data, Error> { continuation in
            let producer = Task {
                do {
                    for step in steps {
                        switch step {
                        case .chunk(let data): continuation.yield(data)
                        case .pause(let seconds): try await Task.sleep(nanoseconds: UInt64(seconds * 1e9))
                        case .wait(let gate): _ = try await gate.wait()
                        case .fail:
                            continuation.finish(throwing: E2EUpstreamError(text: "connection reset by peer"))
                            return
                        case .hold: try await Task.sleep(nanoseconds: 30_000_000_000)
                        }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { [weak self] reason in
                let ending: Ending
                if case .cancelled = reason { ending = .cancelled } else { ending = .finished }
                self?.state.mutate { $0.endings[index] = ending }
                producer.cancel()
            }
        }
        return InboundResponse(status: reply.status, headers: reply.headers, body: body)
    }
}

// MARK: Harness

/// What the client got back, kept for the secrets-hygiene sweep.
struct E2EResponse {
    var status: Int
    var headers: [String: String]
    var body: Data

    var text: String { String(decoding: body, as: UTF8.self) }

    func header(_ name: String) -> String? {
        headers.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value
    }

    var errorType: String? { (try? JSONValue(data: body))?["error"]?["type"]?.asString }
}

final class E2EHarness: @unchecked Sendable {
    static let start = Date(timeIntervalSince1970: 1_800_000_000)
    static let clientToken = "sk-ant-oat01-client-own-token"
    static let claudeModel = "claude-sonnet-4-5-20250929"

    let clock: E2EClock
    let config: E2EConfig
    let events: E2EEvents
    let upstream: E2EUpstream
    let secrets: InMemorySecretStore
    let geminiAdapter: GeminiAdapter
    let core: GatewayCore
    let server: GatewayServer
    let port: UInt16
    let session: URLSession
    /// Every byte the gateway sent back to a client, for the hygiene sweep.
    let captured = E2ELocked<[Data]>([])
    /// Secrets the gateway must never echo to a client.
    let secretNeedles = E2ELocked<[String]>([])

    static let chatGPTToken = "eyJhbGciOiJSUzI1NiJ9.CHATGPT-ACCESS-TOKEN-e2e-9f8e7d6c5b4a"
    static let googleToken = "ya29.GOOGLE-ACCESS-TOKEN-e2e-0a1b2c3d4e5f6a7b"

    init(maxConnectionsPerHost: Int = 6) throws {
        let clock = E2EClock(E2EHarness.start), events = E2EEvents(), config = E2EConfig()
        let upstream = E2EUpstream(), secrets = InMemorySecretStore(), geminiAdapter = GeminiAdapter()
        self.clock = clock
        self.events = events
        self.config = config
        self.upstream = upstream
        self.secrets = secrets
        self.geminiAdapter = geminiAdapter
        let credentials = CredentialResolver(
            stored: StoredCredentialSource(secrets: secrets),
            codex: E2ESubscriptionSource(credential: .chatGPT(accessToken: Self.chatGPTToken, accountID: "acct-e2e")),
            gemini: E2ESubscriptionSource(credential: .geminiOAuth(accessToken: Self.googleToken,
                                                                   projectID: "e2e-project")))
        core = GatewayCore(config: config, credentials: credentials,
                           adapters: [.claude: ClaudeAdapter(), .openai: OpenAIAdapter(), .gemini: geminiAdapter],
                           transport: upstream, events: { events.append($0) }, now: { clock.now })
        server = GatewayServer(handler: core)
        port = try server.start()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = [:]
        configuration.timeoutIntervalForRequest = 10
        configuration.httpMaximumConnectionsPerHost = maxConnectionsPerHost
        configuration.urlCache = nil
        session = URLSession(configuration: configuration)
        secretNeedles.value = [Self.chatGPTToken, Self.googleToken, "CHATGPT-ACCESS-TOKEN", "GOOGLE-ACCESS-TOKEN"]
        if let secret = serverSecret { secretNeedles.mutate { $0.append(secret) } }
    }

    func shutdown() {
        server.stop()
        session.invalidateAndCancel()
    }

    // MARK: Accounts and routes

    /// Adds an account with a stored secret (when given) the way GatewayController.upsert does.
    func account(_ vendor: Vendor, _ kind: AccountKind, _ label: String, secret: String? = nil) throws -> Account {
        let account = Account(vendor: vendor, kind: kind, label: label)
        if let secret {
            try secrets.setSecret(secret, for: account.id)
            secretNeedles.mutate { $0.append(secret) }
        }
        return account
    }

    func snapshot(accounts: [Account], routes: [Route], default selection: RouteSelection,
                  overrides: [UUID: RouteSelection] = [:]) -> GatewaySnapshot {
        GatewaySnapshot(accounts: AccountList(accounts: accounts),
                        routing: RoutingConfig(routes: routes, defaultSelection: selection),
                        paneOverrides: overrides)
    }

    // MARK: Addresses

    func baseURL(_ pane: UUID) -> String { server.baseURL(for: pane) ?? "http://127.0.0.1:0/invalid" }

    var serverSecret: String? {
        server.baseURL(for: UUID()).flatMap { $0.split(separator: "/").last.map(String.init) }
    }

    /// The `/p/<pane>/<secret>` prefix as it appears on the request line.
    func prefix(_ pane: UUID) -> String {
        String(baseURL(pane).dropFirst("http://127.0.0.1:\(port)".count))
    }

    // MARK: Requests

    /// A request shaped like Claude Code's own.
    func claudeCodeRequest(pane: UUID, body: Data, path: String = "/v1/messages", query: String? = "beta=true",
                           extraHeaders: [(String, String)] = []) -> URLRequest {
        var text = baseURL(pane) + path
        if let query { text += "?" + query }
        var request = URLRequest(url: URL(string: text)!)
        request.httpMethod = "POST"
        request.setValue("Bearer " + Self.clientToken, forHTTPHeaderField: "Authorization")
        request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        request.setValue(E2EBodies.betas, forHTTPHeaderField: "anthropic-beta")
        request.setValue("claude-cli/2.1.332 (external, sdk-cli)", forHTTPHeaderField: "User-Agent")
        request.setValue("cli", forHTTPHeaderField: "x-app")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        for (name, value) in extraHeaders { request.setValue(value, forHTTPHeaderField: name) }
        request.httpBody = body
        return request
    }

    func send(_ request: URLRequest) async throws -> E2EResponse {
        let (data, response) = try await session.data(for: request)
        let http = try XCTUnwrap(response as? HTTPURLResponse)
        var headers: [String: String] = [:]
        for (key, value) in http.allHeaderFields {
            headers[String(describing: key)] = String(describing: value)
        }
        let result = E2EResponse(status: http.statusCode, headers: headers, body: data)
        capture(result)
        return result
    }

    func capture(_ response: E2EResponse) {
        var bytes = Data("\(response.status)\n".utf8)
        for (k, v) in response.headers { bytes += Data("\(k): \(v)\n".utf8) }
        bytes += response.body
        captured.mutate { $0.append(bytes) }
    }

    func captureRaw(_ data: Data) { captured.mutate { $0.append(data) } }

    /// Fails for every secret (or its distinctive core) found in anything a client received.
    func assertNoSecretsLeaked(file: StaticString = #filePath, line: UInt = #line) {
        let haystacks = captured.value.map { String(decoding: $0, as: UTF8.self) }
        for needle in secretNeedles.value where !needle.isEmpty {
            for (n, text) in haystacks.enumerated() where text.contains(needle) {
                XCTFail("response \(n) contains a secret (\(needle.prefix(6))…)", file: file, line: line)
            }
        }
    }

    // MARK: Waiting

    func waitUntil(_ timeout: TimeInterval = 5, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        return condition()
    }
}

// MARK: Bodies

enum E2EBodies {
    static let betas = "oauth-2025-04-20,interleaved-thinking-2025-05-14,claude-code-20250219"

    static let metadataUserID = #"{"account_uuid":"7f3c2a10-6b1e-4f7a-9d2c-1e5b8a0c4d21","#
        + #""device_id":"4b8e1f0a9c2d7e3f5a6b8c9d0e1f2a3b4c5d6e7f8a9b0c1d2e3f4a5b6c7d8e9f","#
        + #""session_id":"0d6a4c3e-2b1f-4a9e-8c7d-5f3e2a1b0c9d"}"#

    static let tools: JSONValue = [
        ["name": "Bash", "description": "Executes a given bash command and returns its output.",
         "input_schema": ["type": "object", "properties": ["command": ["type": "string",
                                                                         "description": "The command to execute"]],
                          "required": ["command"], "additionalProperties": false,
                          "$schema": "http://json-schema.org/draft-07/schema#"]],
        ["name": "Read", "description": "Reads a file from the local filesystem.",
         "input_schema": ["type": "object", "properties": ["file_path": ["type": "string"]],
                          "required": ["file_path"], "additionalProperties": false]],
    ]

    static let system: JSONValue = [
        ["type": "text", "text": "You are Claude Code, Anthropic's official CLI for Claude.",
         "cache_control": ["type": "ephemeral"]],
        ["type": "text", "text": "You are an interactive CLI tool that helps users with software engineering tasks.",
         "cache_control": ["type": "ephemeral"]],
    ]

    static let firstUserTurn: JSONValue = ["role": "user", "content": [
        ["type": "text", "text": "List the files in this directory.", "cache_control": ["type": "ephemeral"]],
    ]]

    /// A Messages request body as Claude Code sends it.
    static func messages(_ history: [JSONValue] = [firstUserTurn], model: String = E2EHarness.claudeModel,
                         stream: Bool = true) -> Data {
        let body: JSONValue = [
            "model": .string(model), "max_tokens": 32000, "stream": .bool(stream),
            "system": system, "messages": .array(history), "tools": tools,
            "metadata": ["user_id": .string(metadataUserID)],
        ]
        return body.serialized()
    }

    /// Anthropic's own SSE for a short text reply, split the way Anthropic flushes it.
    static func anthropicStream(text: String = "Here are the files.") -> [String] {
        let start = #"{"type":"message_start","message":{"id":"msg_01XFDUDYJgAACzvnptvVoYEL","type":"message","#
            + #""role":"assistant","model":"claude-sonnet-4-5-20250929","content":[],"stop_reason":null,"#
            + #""stop_sequence":null,"usage":{"input_tokens":12,"cache_creation_input_tokens":0,"#
            + #""cache_read_input_tokens":4021,"output_tokens":1,"service_tier":"standard"}}}"#
        return [
            "event: message_start\ndata: \(start)\n\n",
            "event: content_block_start\ndata: {\"type\":\"content_block_start\",\"index\":0,"
                + "\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\nevent: ping\ndata: {\"type\": \"ping\"}\n\n",
            "event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":0,"
                + "\"delta\":{\"type\":\"text_delta\",\"text\":\(JSONValue.string(text).serializedString())}}\n\n",
            "event: content_block_stop\ndata: {\"type\":\"content_block_stop\",\"index\":0}\n\n"
                + "event: message_delta\ndata: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\","
                + "\"stop_sequence\":null},\"usage\":{\"output_tokens\":6}}\n\n",
            "event: message_stop\ndata: {\"type\":\"message_stop\"}\n\n",
        ]
    }

    /// A Responses API stream: created, a message item with two text deltas, done, completed.
    static func openAIStream(_ parts: [String] = ["Here are ", "the files."]) -> [String] {
        func event(_ name: String, _ json: JSONValue) -> String {
            "event: \(name)\ndata: \(json.serializedString())\n\n"
        }
        let full = parts.joined()
        var out = [
            event("response.created", ["type": "response.created", "sequence_number": 0,
                                       "response": ["id": "resp_e2e1", "object": "response", "status": "in_progress",
                                                    "model": "gpt-5", "output": []]]),
            event("response.in_progress", ["type": "response.in_progress", "sequence_number": 1,
                                           "response": ["id": "resp_e2e1", "status": "in_progress"]]),
            event("response.output_item.added", ["type": "response.output_item.added", "sequence_number": 2,
                                                 "output_index": 0,
                                                 "item": ["id": "msg_e2e1", "type": "message", "status": "in_progress",
                                                          "role": "assistant", "content": []]]),
        ]
        for (n, part) in parts.enumerated() {
            out.append(event("response.output_text.delta", [
                "type": "response.output_text.delta", "sequence_number": .int(Int64(3 + n)), "item_id": "msg_e2e1",
                "output_index": 0, "content_index": 0, "delta": .string(part),
            ]))
        }
        out.append(event("response.output_item.done", [
            "type": "response.output_item.done", "sequence_number": 10, "output_index": 0,
            "item": ["id": "msg_e2e1", "type": "message", "status": "completed", "role": "assistant",
                     "content": [["type": "output_text", "text": .string(full), "annotations": []]]],
        ]))
        out.append(event("response.completed", [
            "type": "response.completed", "sequence_number": 11,
            "response": ["id": "resp_e2e1", "status": "completed", "model": "gpt-5",
                         "usage": ["input_tokens": 1200, "input_tokens_details": ["cached_tokens": 1000],
                                   "output_tokens": 42, "output_tokens_details": ["reasoning_tokens": 30],
                                   "total_tokens": 1242]],
        ]))
        return out
    }

    /// A Gemini `streamGenerateContent?alt=sse` reply that calls Bash, with a thought signature.
    static func geminiFunctionCallStream(signature: String) -> [String] {
        let first: JSONValue = [
            "candidates": [["content": ["role": "model", "parts": [
                ["text": "I'll list the files."],
            ]]]],
            "usageMetadata": ["promptTokenCount": 900, "candidatesTokenCount": 8, "totalTokenCount": 908],
            "modelVersion": "gemini-2.5-pro", "responseId": "gem-e2e-resp-1",
        ]
        let second: JSONValue = [
            "candidates": [["content": ["role": "model", "parts": [
                ["functionCall": ["name": "Bash", "args": ["command": "ls -la"]], "thoughtSignature": .string(signature)],
            ]], "finishReason": "STOP"]],
            "usageMetadata": ["promptTokenCount": 900, "candidatesTokenCount": 20, "totalTokenCount": 920],
            "modelVersion": "gemini-2.5-pro", "responseId": "gem-e2e-resp-1",
        ]
        return ["data: \(first.serializedString())\r\n\r\n", "data: \(second.serializedString())\r\n\r\n"]
    }

    static func geminiTextStream(_ text: String) -> [String] {
        let event: JSONValue = [
            "candidates": [["content": ["role": "model", "parts": [["text": .string(text)]]], "finishReason": "STOP"]],
            "usageMetadata": ["promptTokenCount": 1000, "candidatesTokenCount": 5, "totalTokenCount": 1005],
            "responseId": "gem-e2e-resp-2",
        ]
        return ["data: \(event.serializedString())\r\n\r\n"]
    }

    /// The headers Anthropic sends on a plan-limit 429.
    static func planLimitHeaders(reset: Date) -> [(String, String)] {
        [("content-type", "application/json"), ("anthropic-ratelimit-unified-status", "rejected"),
         ("anthropic-ratelimit-unified-5h-status", "rejected"),
         ("anthropic-ratelimit-unified-reset", String(Int(reset.timeIntervalSince1970))),
         ("anthropic-ratelimit-unified-5h-utilization", "1.0"), ("request-id", "req_limit")]
    }

    static let anthropicRateLimitBody = #"{"type":"error","error":{"type":"rate_limit_error","#
        + #""message":"This request would exceed your account's rate limit. Please try again later."}}"#
}

// MARK: SSE reading

enum E2ESSE {
    /// Parses a whole SSE body; each event's data as JSON.
    static func events(_ data: Data) -> [(name: String?, json: JSONValue)] {
        var parser = SSEParser()
        return parser.feed(data).compactMap { event in
            (try? JSONValue(parsing: event.data)).map { (event.event, $0) }
        }
    }

    static func types(_ data: Data) -> [String] {
        events(data).compactMap { $0.json["type"]?.asString }
    }

    /// True when the stream is a complete, well-formed Anthropic message: starts with
    /// message_start, ends with message_stop, and every started block stops.
    static func isWellFormedMessage(_ data: Data) -> Bool {
        let all = events(data).map(\.json).filter { $0["type"]?.asString != "ping" }
        guard all.first?["type"]?.asString == "message_start", all.last?["type"]?.asString == "message_stop" else {
            return false
        }
        var open = Set<Int>()
        for e in all {
            switch e["type"]?.asString {
            case "content_block_start": guard let i = e["index"]?.asInt, open.insert(i).inserted else { return false }
            case "content_block_stop": guard let i = e["index"]?.asInt, open.remove(i) != nil else { return false }
            case "error": return false
            default: break
            }
        }
        return open.isEmpty
    }
}

// MARK: Raw socket client

/// A blocking loopback client for heads no well-behaved HTTP client would send.
final class E2ERawClient {
    private var fd: Int32

    init(port: UInt16) throws {
        fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EBADF) }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        inet_pton(AF_INET, "127.0.0.1", &addr.sin_addr)
        var timeout = timeval(tv_sec: 0, tv_usec: 50_000)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var noSigPipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard rc == 0 else {
            Darwin.close(fd)
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .ECONNREFUSED)
        }
    }

    deinit { close() }

    func send(_ s: String) { send(Data(s.utf8)) }

    func send(_ data: Data) {
        data.withUnsafeBytes { buf in
            var offset = 0
            while offset < buf.count {
                let n = Darwin.send(fd, buf.baseAddress! + offset, buf.count - offset, 0)
                if n <= 0 { return }
                offset += n
            }
        }
    }

    func close() {
        if fd >= 0 { Darwin.close(fd) }
        fd = -1
    }

    /// Reads until `done` holds, the peer closes, or the time runs out.
    func read(until done: (Data) -> Bool = { _ in false }, timeout: TimeInterval = 5) -> Data {
        var data = Data()
        let deadline = Date().addingTimeInterval(timeout)
        var buf = [UInt8](repeating: 0, count: 65536)
        while Date() < deadline && !done(data) {
            let n = Darwin.recv(fd, &buf, buf.count, 0)
            if n > 0 {
                data.append(contentsOf: buf[0..<n])
            } else if n == 0 || (errno != EAGAIN && errno != EWOULDBLOCK) {
                break
            }
        }
        return data
    }

    static func statusLine(_ data: Data) -> String {
        String(String(decoding: data, as: UTF8.self).split(separator: "\r\n").first ?? "")
    }
}
