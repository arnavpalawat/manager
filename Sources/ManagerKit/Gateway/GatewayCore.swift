import Foundation

/// Serves Claude Code's requests from the accounts of the pane's route.
///
/// Each request reads a fresh `GatewaySnapshot`, so a route edited in the app applies to a
/// running session's very next request. Account health (`RouterState`) is the only state kept
/// across requests; it lives in memory behind a lock and every change is reported as
/// `GatewayEvent.health` so the app can show which accounts are resting.
///
/// Failover on a plan limit happens inside the one request: Claude Code never retries a
/// plan-limit 429 itself, so the gateway has to. Throttling and server errors that say nothing
/// about the account are relayed instead, because Claude Code retries those on its own and a
/// second retry loop here would multiply the load.
public final class GatewayCore: GatewayHandling, @unchecked Sendable {
    /// Hop-by-hop and framing headers. The server frames the relayed body itself and the body
    /// bytes arrive already decoded, so these must not be copied from an upstream reply.
    static let droppedReplyHeaders: Set<String> = [
        "connection", "keep-alive", "proxy-authenticate", "proxy-authorization", "te", "trailer",
        "transfer-encoding", "upgrade", "content-length", "content-encoding",
    ]

    /// Used when an exhausted chain has no known reset time.
    static let unknownRetryAfter = 300

    private let config: GatewayConfigSource
    private let credentials: CredentialSource
    private let adapters: [Vendor: VendorAdapter]
    private let transport: HTTPTransport
    private let events: GatewayEventSink
    private let now: @Sendable () -> Date

    /// Recursive so a `health` event observer may read `state` or call `skip` synchronously.
    /// Events are emitted while it is held so concurrent requests can never deliver an older
    /// `RouterState` after a newer one.
    private let lock = NSRecursiveLock()
    private var routerState = RouterState()

    public init(config: GatewayConfigSource, credentials: CredentialSource, adapters: [Vendor: VendorAdapter],
                transport: HTTPTransport, events: @escaping GatewayEventSink,
                now: @escaping @Sendable () -> Date = { Date() }) {
        self.config = config
        self.credentials = credentials
        self.adapters = adapters
        self.transport = transport
        self.events = events
        self.now = now
    }

    // MARK: Health

    public var state: RouterState {
        lock.lock()
        defer { lock.unlock() }
        return routerState
    }

    /// The UI's "skip to next account": rests the account for `seconds` (at most
    /// `Router.maxCooldown`) without claiming anything about its quota.
    public func skip(account: UUID, for seconds: TimeInterval) {
        let span = seconds.isNaN ? 0 : min(max(seconds, 0), Router.maxCooldown)
        let until = now().addingTimeInterval(span)
        mutate { $0.health[account] = AccountHealth(reason: .skipped, until: until) }
    }

    /// Makes one account (or every account, for nil) available again, for example after the
    /// user logged in again.
    public func clearHealth(account: UUID?) {
        mutate { state in
            if let account { state.health[account] = nil } else { state.health = [:] }
        }
    }

    /// Applies a change and reports the new state, but only when something actually changed:
    /// a success on a healthy account is the common case and is not worth an event.
    private func mutate(_ change: (inout RouterState) -> Void) {
        lock.lock()
        defer { lock.unlock() }
        var next = routerState
        change(&next)
        guard next != routerState else { return }
        routerState = next
        events(.health(next))
    }

    private func record(_ account: UUID, _ outcome: UpstreamOutcome) {
        let at = now()
        mutate { Router.reduce(&$0, account: account, outcome: outcome, now: at) }
    }

    // MARK: Entry point

    public func handle(_ request: GatewayRequest, sink: ResponseSink) async {
        let reply = ReplyWriter(sink)
        do {
            try await serve(request, reply)
        } catch is ClientGone {
            return
        } catch {
            // Only cancellation reaches here; the client is almost certainly gone, but the
            // contract is that every reply is completed.
        }
        await reply.close()
    }

    private func serve(_ request: GatewayRequest, _ reply: ReplyWriter) async throws {
        if request.method == "HEAD" || (request.method == "GET" && request.path == "/api/hello") {
            try await reply.send(GatewayReply(status: 200))
            return
        }
        let snapshot = config.snapshot()
        guard let route = snapshot.routing.resolve(snapshot.selection(for: request.pane)) else {
            try await serveDirect(request, reply)
            return
        }

        let at = now()
        mutate { Router.expire(&$0, now: at) }
        let usable = Router.usableTargets(route: route, accounts: snapshot.accounts)
        guard !usable.isEmpty else {
            try await reply.send(.error(status: 400, type: "invalid_request_error",
                                        message: "Route \(route.name) has no usable accounts. "
                                            + "Add an enabled account to it in Manager."))
            return
        }
        let candidates = Router.candidates(route: route, accounts: snapshot.accounts, state: state, now: at)

        if request.method == "POST" && request.path == "/v1/messages" {
            try await serveMessages(request, route: route, candidates: candidates, snapshot: snapshot, reply)
        } else {
            try await serveOther(request, first: candidates.first ?? usable[0], snapshot: snapshot, reply)
        }
    }

    // MARK: Direct and other paths

    /// Direct panes still send their requests here when the pane was switched while Claude
    /// Code was running; they are relayed with Claude Code's own credential and no failover.
    private func serveDirect(_ request: GatewayRequest, _ reply: ReplyWriter) async throws {
        let placeholder = Account(vendor: .claude, kind: .subscription, label: "Direct")
        let target = ResolvedTarget(account: placeholder, credential: .clientOwn, model: .asRequested)
        try await relaySingle(request, target: target, reportUsage: false, reply)
    }

    /// Paths other than messages (token counting, model listing). Only Anthropic serves them,
    /// so they go to the first Claude target as they are; for other vendors the token count is
    /// estimated, which Claude Code tolerates because it falls back to estimates anyway.
    private func serveOther(_ request: GatewayRequest, first: RouteTarget, snapshot: GatewaySnapshot,
                            _ reply: ReplyWriter) async throws {
        let isCountTokens = request.method == "POST" && request.path == "/v1/messages/count_tokens"
        guard let account = snapshot.accounts.account(first.accountID), account.vendor == .claude else {
            if isCountTokens {
                try await reply.send(Self.tokenEstimate(request.body))
            } else {
                try await reply.send(.error(status: 404, type: "not_found_error",
                                            message: "This route does not serve \(Self.safePath(request.path))."))
            }
            return
        }
        let credential: Credential
        do {
            credential = try await credentials.credential(for: account, forceRefresh: false)
        } catch {
            try Task.checkCancellation()
            if isCountTokens {
                try await reply.send(Self.tokenEstimate(request.body))
            } else {
                try await reply.send(.error(status: 502, type: "api_error",
                                            message: "Account \(account.label) has no usable login right now."))
            }
            return
        }
        let target = ResolvedTarget(account: account, credential: credential, model: first.model,
                                    smallModel: first.smallModel)
        try await relaySingle(request, target: target, reportUsage: true, reply)
    }

    /// One attempt through the Claude adapter, relayed whatever its status.
    private func relaySingle(_ request: GatewayRequest, target: ResolvedTarget, reportUsage: Bool,
                             _ reply: ReplyWriter) async throws {
        guard let adapter = adapters[.claude] else {
            try await reply.send(.error(status: 502, type: "api_error", message: "Claude is not available."))
            return
        }
        let outbound: OutboundRequest
        do {
            outbound = try adapter.upstreamRequest(request, target: target)
        } catch let error as AdapterError {
            try await reply.send(Self.reply(for: error))
            return
        } catch {
            try await reply.send(.error(status: 502, type: "api_error", message: "Claude is not available."))
            return
        }
        let response: InboundResponse
        do {
            response = try await transport.send(outbound)
        } catch {
            try Task.checkCancellation()
            try await reply.send(.error(status: 502, type: "api_error", message: "Could not reach Claude."))
            return
        }
        if reportUsage, let sample = adapter.usage(headers: response.headers, now: now()) {
            events(.usage(account: target.account.id, sample: sample))
        }
        if (200..<300).contains(response.status) {
            try await relay(response, reply)
        } else {
            let body = await Self.collect(response)
            try await relayError(response, body: body, adapter: adapter, reply)
        }
    }

    // MARK: Messages

    /// Why the most recent target was passed over; decides the reply when none could serve.
    private enum PassReason {
        case blocked
        case unreachable(Vendor)
        case unsupported(String)
    }

    private func serveMessages(_ request: GatewayRequest, route: Route, candidates: [RouteTarget],
                               snapshot: GatewaySnapshot, _ reply: ReplyWriter) async throws {
        var lastPass = PassReason.blocked
        for (index, target) in candidates.enumerated() {
            try Task.checkCancellation()
            // An account rested earlier in this same request (another model on it) is skipped too.
            guard let account = snapshot.accounts.account(target.accountID),
                  Router.isAvailable(account.id, state: state, now: now()) else { continue }
            guard let adapter = adapters[account.vendor] else {
                lastPass = .unsupported("\(account.vendor.displayName) is not available in this build.")
                continue
            }
            let failOver = { [self] (reason: AccountHealth.Reason) in
                let next = candidates[(index + 1)...].first {
                    $0.accountID != account.id && Router.isAvailable($0.accountID, state: state, now: now())
                }
                events(.failedOver(pane: request.pane, from: account.id, to: next?.accountID, reason: reason))
            }

            var forceRefresh = false
            attempts: while true {
                let credential: Credential
                do {
                    credential = try await credentials.credential(for: account, forceRefresh: forceRefresh)
                } catch CredentialError.missing, CredentialError.loginRequired {
                    record(account.id, .unauthorized)
                    failOver(.unauthorized)
                    lastPass = .blocked
                    break attempts
                } catch {
                    try Task.checkCancellation()
                    lastPass = .unreachable(account.vendor)
                    break attempts
                }

                let resolved = ResolvedTarget(account: account, credential: credential, model: target.model,
                                              smallModel: target.smallModel)
                let outbound: OutboundRequest
                do {
                    outbound = try adapter.upstreamRequest(request, target: resolved)
                } catch AdapterError.malformedRequest(let message) {
                    try await reply.send(Self.reply(for: .malformedRequest(message)))
                    return
                } catch AdapterError.unsupported(let message) {
                    lastPass = .unsupported(message)
                    break attempts
                } catch {
                    lastPass = .unsupported("\(account.vendor.displayName) cannot serve this request.")
                    break attempts
                }

                let response: InboundResponse
                do {
                    response = try await transport.send(outbound)
                } catch {
                    try Task.checkCancellation()
                    lastPass = .unreachable(account.vendor)
                    break attempts
                }

                let isOK = (200..<300).contains(response.status)
                let errorBody = isOK ? Data() : await Self.collect(response)
                try Task.checkCancellation()
                let outcome = adapter.outcome(status: response.status, headers: response.headers,
                                              errorBody: errorBody, now: now())
                if let sample = adapter.usage(headers: response.headers, now: now()) {
                    events(.usage(account: account.id, sample: sample))
                }

                switch outcome {
                case .success:
                    let model = target.model.name ?? Self.requestedModel(request.body)
                    events(.served(pane: request.pane, account: account.id, model: model))
                    record(account.id, .success)
                    let body = isOK ? response : InboundResponse(status: response.status, headers: response.headers,
                                                                 body: Self.replay(errorBody))
                    if let transcoder = adapter.transcoder(for: request, target: resolved) {
                        try await transcode(body, transcoder: transcoder, vendor: account.vendor,
                                            streaming: Self.isStreaming(request.body), reply)
                    } else {
                        try await relay(body, reply)
                    }
                    return
                case .limited:
                    record(account.id, outcome)
                    failOver(.limited)
                    lastPass = .blocked
                    break attempts
                case .unauthorized:
                    if !forceRefresh {
                        forceRefresh = true
                        continue attempts
                    }
                    record(account.id, .unauthorized)
                    failOver(.unauthorized)
                    lastPass = .blocked
                    break attempts
                case .transient, .other:
                    if isOK {
                        try await relay(response, reply)
                    } else {
                        try await relayError(response, body: errorBody, adapter: adapter, reply)
                    }
                    return
                }
            }
        }

        switch lastPass {
        case .unreachable(let vendor):
            try await reply.send(.error(status: 502, type: "api_error",
                                        message: "Could not reach \(vendor.displayName) for route \(route.name)."))
        case .unsupported(let message):
            try await reply.send(.error(status: 400, type: "invalid_request_error",
                                        message: "No account in route \(route.name) can serve this request. "
                                            + message))
        case .blocked:
            try await reply.send(exhausted(route: route, snapshot: snapshot))
        }
    }

    /// The reply for a chain with nothing left to try. `retry-after` above 60 seconds makes
    /// Claude Code stop and show the error instead of retrying, which is what the user needs.
    private func exhausted(route: Route, snapshot: GatewaySnapshot) -> GatewayReply {
        let at = now()
        let next = Router.nextAvailable(route: route, accounts: snapshot.accounts, state: state, now: at)
        let seconds: Int
        let when: String
        if let next {
            seconds = max(1, Int(next.timeIntervalSince(at).rounded(.up)))
            when = "The first one resets in \(Self.describe(seconds: seconds))."
        } else {
            seconds = Self.unknownRetryAfter
            when = "None of them has a known reset time; log in again or clear them in Manager."
        }
        return .error(status: 429, type: "rate_limit_error",
                      message: "Every account in route \(route.name) is at its limit or unavailable. " + when,
                      headers: HTTPHeaders([("retry-after", String(seconds))]))
    }

    // MARK: Relaying

    /// Streams a successful Claude reply to Claude Code byte for byte.
    private func relay(_ response: InboundResponse, _ reply: ReplyWriter) async throws {
        try await reply.head(response.status, Self.relayable(response.headers))
        do {
            for try await chunk in response.body where !chunk.isEmpty {
                try await reply.write(chunk)
            }
        } catch is ClientGone {
            throw ClientGone()
        } catch {
            // The upstream broke off; without a transcoder there is no format-aware way to
            // say so, and ending the reply lets Claude Code see a truncated stream and retry.
        }
        try await reply.end()
    }

    /// Converts a translating vendor's reply. Whether Claude Code asked for a stream decides the
    /// framing: a stream is relayed as it is produced, a single reply is collected first so its
    /// HTTP status can say whether it is a message or an error.
    private func transcode(_ response: InboundResponse, transcoder: StreamTranscoder, vendor: Vendor,
                           streaming: Bool, _ reply: ReplyWriter) async throws {
        if streaming {
            try await transcodeStream(response, transcoder: transcoder, vendor: vendor, reply)
        } else {
            try await transcodeSingle(response, transcoder: transcoder, vendor: vendor, reply)
        }
    }

    /// Relays a transcoded stream, holding back only the reply head until the transcoder
    /// produces its first bytes or the upstream ends, whichever comes first.
    ///
    /// Every byte is still written the moment the transcoder returns it, so a healthy stream
    /// reaches Claude Code no later than before; what waits is the status line, which carries
    /// nothing Claude Code can act on until a first event follows it. In exchange, an upstream
    /// that fails before anything was produced is answered with a real error status (429, 529,
    /// 500…) that Claude Code's retry logic understands, instead of 200 and a lone `error`
    /// event. The cost is that a client timing out on the head now waits for the first event:
    /// acceptable, since a vendor silent for that long is broken either way. Once any bytes
    /// have gone out, a later failure can only be the `error` event inside the stream.
    private func transcodeStream(_ response: InboundResponse, transcoder: StreamTranscoder, vendor: Vendor,
                                 _ reply: ReplyWriter) async throws {
        var transcoder = transcoder
        let headers = transcoder.responseHeaders
        // Writes one piece of output; false when it was a lone error that ended the reply.
        func emit(_ out: Data) async throws -> Bool {
            guard !out.isEmpty else { return true }
            if !reply.isHeadSent {
                if let error = Self.soleErrorEvent(out) {
                    try await reply.send(Self.completeReply(error, headers: HTTPHeaders()))
                    return false
                }
                try await reply.head(200, headers)
            }
            try await reply.write(out)
            return true
        }

        var failed = false
        do {
            for try await chunk in response.body {
                guard try await emit(transcoder.feed(chunk)) else { return }
            }
        } catch is ClientGone {
            throw ClientGone()
        } catch {
            failed = true
        }
        if Task.isCancelled {
            // With no head yet, `handle` completes the reply with an error instead.
            try await reply.end()
            return
        }
        let tail = failed ? transcoder.fail("The reply from \(vendor.displayName) broke off.") : transcoder.finish()
        guard try await emit(tail) else { return }
        try await reply.head(200, headers)
        try await reply.end()
    }

    /// Collects a non-streamed transcoded reply and sends it with the status its body calls for.
    /// The head cannot go first here: a failure detected while reading upstream turns the whole
    /// body into an Anthropic error object, and Claude Code reads the status before the body.
    private func transcodeSingle(_ response: InboundResponse, transcoder: StreamTranscoder, vendor: Vendor,
                                 _ reply: ReplyWriter) async throws {
        var transcoder = transcoder
        let tooLarge = GatewayReply.error(status: 502, type: "api_error",
                                          message: "The reply from \(vendor.displayName) was too large.")
        var body = Data()
        var failed = false
        do {
            for try await chunk in response.body {
                body.append(transcoder.feed(chunk))
                if body.count > Self.maxSingleReplyBytes { break }
            }
        } catch {
            failed = true
        }
        // Cancelled: `handle` completes the reply with an error, since nothing was sent yet.
        try Task.checkCancellation()
        if body.count <= Self.maxSingleReplyBytes {
            body.append(failed ? transcoder.fail("The reply from \(vendor.displayName) broke off.")
                               : transcoder.finish())
        }
        guard body.count <= Self.maxSingleReplyBytes else {
            try await reply.send(tooLarge)
            return
        }
        try await reply.send(Self.completeReply(body, headers: transcoder.responseHeaders))
    }

    private func relayError(_ response: InboundResponse, body: Data, adapter: VendorAdapter,
                            _ reply: ReplyWriter) async throws {
        if let converted = adapter.errorReply(status: response.status, headers: response.headers, body: body) {
            try await reply.send(converted)
        } else {
            try await reply.send(GatewayReply(status: response.status, headers: Self.relayable(response.headers),
                                              body: body))
        }
    }

    /// Upstream headers minus hop-by-hop and framing fields, and minus anything that could
    /// not be written to a socket safely.
    static func relayable(_ headers: HTTPHeaders) -> HTTPHeaders {
        HTTPHeaders(headers.fields.filter {
            !droppedReplyHeaders.contains($0.name.lowercased())
                && HTTPHeaders.isValidName($0.name) && HTTPHeaders.isValidValue($0.value)
        })
    }

    // MARK: Transcoded reply framing

    /// The most a non-streamed transcoded reply may hold in memory before it is refused.
    static let maxSingleReplyBytes = 64 << 20

    /// True only when the request's top-level `stream` member is the JSON literal `true`, which
    /// is how the Messages API decides it too; a missing key, `false`, a number or unreadable
    /// JSON all mean one reply.
    static func isStreaming(_ body: Data) -> Bool {
        (try? JSONValue(data: body))?["stream"]?.asBool == true
    }

    /// A finished JSON body as one reply. An Anthropic error object (`"type": "error"`) gets the
    /// status Anthropic would have sent for its `error.type`, anything else 200.
    static func completeReply(_ body: Data, headers: HTTPHeaders) -> GatewayReply {
        var h = relayable(headers)
        h.set("content-type", "application/json")
        h.set("content-length", String(body.count))
        let status = errorType(body).map(AnthropicStreamWriter.httpStatusForFailure(type:)) ?? 200
        return GatewayReply(status: status, headers: h, body: body)
    }

    /// The `error.type` of an Anthropic error object ("" when it names none); nil for anything
    /// that is not one.
    static func errorType(_ body: Data) -> String? {
        guard let value = try? JSONValue(data: body), value["type"]?.asString == "error" else { return nil }
        return value["error"]?["type"]?.asString ?? ""
    }

    /// The error object carried by `out` when it is exactly one SSE `error` event and nothing
    /// else; output that already holds part of a message is not an error reply.
    static func soleErrorEvent(_ out: Data) -> Data? {
        var parser = SSEParser()
        let events = parser.feed(out)
        guard events.count == 1, let event = events.first, event.event == "error" else { return nil }
        let data = Data(event.data.utf8)
        return errorType(data) == nil ? nil : data
    }

    // MARK: Helpers

    /// An error body is only read for classification and relaying; a body that breaks off is
    /// treated as whatever arrived before it.
    private static func collect(_ response: InboundResponse) async -> Data {
        (try? await response.collect()) ?? Data()
    }

    private static func replay(_ data: Data) -> AsyncThrowingStream<Data, Error> {
        AsyncThrowingStream { continuation in
            if !data.isEmpty { continuation.yield(data) }
            continuation.finish()
        }
    }

    private static func reply(for error: AdapterError) -> GatewayReply {
        switch error {
        case .malformedRequest(let message):
            return .error(status: 400, type: "invalid_request_error", message: message)
        case .unsupported(let message):
            return .error(status: 404, type: "not_found_error", message: message)
        }
    }

    /// The model Claude Code asked for, as shown in the app. Anything that is not a plain model
    /// id is reported as "unknown" so a hostile body cannot put arbitrary text in the UI.
    static func requestedModel(_ body: Data) -> String {
        guard let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let model = object["model"] as? String, TargetModel.isValidName(model) else { return "unknown" }
        return model
    }

    /// Roughly four bytes per token: a documented estimate, not a count.
    static func tokenEstimate(_ body: Data) -> GatewayReply {
        let payload = ["input_tokens": max(1, body.count / 4)]
        let data = (try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])) ?? Data()
        return GatewayReply(status: 200, headers: HTTPHeaders([("content-type", "application/json")]), body: data)
    }

    /// The request path as echoed in an error message: only URL-path characters, capped.
    private static func safePath(_ path: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "/-_."))
        let kept = path.unicodeScalars.prefix(100).filter { $0.isASCII && allowed.contains($0) }
        return String(String.UnicodeScalarView(kept))
    }

    private static func describe(seconds: Int) -> String {
        if seconds < 120 { return "\(seconds) seconds" }
        if seconds < 2 * 3600 { return "\(seconds / 60) minutes" }
        if seconds < 2 * 86400 { return "\(seconds / 3600) hours" }
        return "\(seconds / 86400) days"
    }
}

// MARK: Reply writer

/// Thrown when writing to Claude Code failed: the client went away and the work just stops.
private struct ClientGone: Error {}

/// Keeps the sink's head-write-end order and guarantees the reply is completed exactly once.
/// Used by one task at a time, so it needs no lock.
private final class ReplyWriter {
    private let sink: ResponseSink
    private var headSent = false
    private var ended = false

    init(_ sink: ResponseSink) { self.sink = sink }

    /// Whether the status line is already decided; a transcoded stream holds it back.
    var isHeadSent: Bool { headSent }

    func head(_ status: Int, _ headers: HTTPHeaders) async throws {
        guard !headSent, !ended else { return }
        headSent = true
        do { try await sink.head(status: status, headers: headers) } catch { ended = true; throw ClientGone() }
    }

    func write(_ data: Data) async throws {
        guard headSent, !ended else { return }
        do { try await sink.write(data) } catch { ended = true; throw ClientGone() }
    }

    func end() async throws {
        guard headSent, !ended else { return }
        ended = true
        do { try await sink.end() } catch { throw ClientGone() }
    }

    func send(_ reply: GatewayReply) async throws {
        try await head(reply.status, reply.headers)
        if !reply.body.isEmpty { try await write(reply.body) }
        try await end()
    }

    /// Completes a reply that was interrupted (cancellation): an error if nothing was sent
    /// yet, otherwise just the end. Sink failures are ignored; the client is gone.
    func close() async {
        if !headSent {
            try? await send(.error(status: 502, type: "api_error", message: "The request was cancelled."))
        } else {
            try? await end()
        }
    }
}
