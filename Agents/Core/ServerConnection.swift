import Foundation

// MARK: - Craft Agents headless-server connection
//
// Speaks the WebSocket RPC protocol from craft-agents-oss (protocolVersion "1.0"):
//  - packages/shared/src/protocol/types.ts:20-65  envelope
//  - packages/server-core/src/transport/server.ts:390-553  handshake, auth, reconnect replay
//  - packages/server-core/src/transport/client.ts:406-417, 789, 828-836  client side
// Ported from the earlier app's CraftAgentsClient.swift, plus what the earlier app skipped: per-event `seq`,
// `sequence_ack` every 5 s, and reconnect with `reconnectClientId` + `lastSeq` so the server replays
// what we missed (or answers `stale`, which means refetch everything).
//
// One instance per server profile; nothing here is a singleton.

struct WireError: Error, LocalizedError {
    var code: String
    var message: String
    var errorDescription: String? { message }
}

enum ConnectionState: Equatable {
    case idle
    case connecting
    case connected
    /// Network-level failure: host not reachable (usually Tailscale off), DNS, timeout.
    case unreachable(String)
    /// The server answered but refused the token.
    case authFailed(String)
    case failed(String)

    var isConnected: Bool { self == .connected }
}

// Nov 23 2026: everything here runs on the main actor. Before, teardown()/state/task/ackTimer were touched from
// main (foreground resume), URLSession's delegate queue (receive failure), the task pool and a global queue at once,
// and the Duo crashed with use-after-frees in teardown / state.didSet when the app came back to the foreground.
@MainActor
final class ServerConnection: NSObject {
    let url: URL
    let token: String
    private(set) var workspaceId: String
    let allowSelfSigned: Bool

    /// Main-queue callbacks.
    var onState: ((ConnectionState) -> Void)?
    /// (channel, args) for every pushed event.
    var onEvent: ((String, [JSONValue]) -> Void)?
    /// Fired after a reconnect the server could not replay (`stale`), or after a fresh connect
    /// that followed a drop: the store should refetch everything.
    var onNeedsRefresh: (() -> Void)?
    /// Capabilities advertised in the handshake (server.ts:571 keeps them for the life of the client id).
    var clientCapabilities: [String] = []
    /// Server-to-client requests (`server.invokeClient`, server.ts:223). Answered as `response` envelopes the
    /// way client.ts:659-692 does: `result`, or `error: {code, message}`.
    var onServerRequest: (@MainActor (String, [JSONValue]) async throws -> JSONValue)?

    private(set) var state: ConnectionState = .idle {
        didSet { let s = state; DispatchQueue.main.async { self.onState?(s) } }
    }
    private(set) var serverVersion: String?
    private(set) var channels: Set<String> = []

    private var urlSession: URLSession?
    private var task: URLSessionWebSocketTask?
    private let lock = NSLock()
    private var pending: [String: CheckedContinuation<JSONValue, Error>] = [:]
    private var handshakeCont: CheckedContinuation<Void, Error>?
    private var handshakeId: UUID?

    // Reliable delivery (server.ts:621-634)
    private var clientId: String?
    private var lastSeq: Double = 0
    private var ackTimer: Timer?

    // Reconnect (client.ts:789)
    private var wantConnected = false
    private var attempt = 0
    private var reconnectWork: DispatchWorkItem?
    private var connectTask: Task<Void, Error>?

    nonisolated static let requestTimeout: TimeInterval = 30
    nonisolated static let handshakeTimeout: TimeInterval = 10

    init(url: URL, token: String, workspaceId: String, allowSelfSigned: Bool) {
        self.url = url
        self.token = token
        self.workspaceId = workspaceId
        self.allowSelfSigned = allowSelfSigned
    }

    // MARK: Lifecycle

    /// Connect (or join an in-flight connect). Throws the handshake failure.
    func connect() async throws {
        wantConnected = true
        if state == .connected, task != nil { return }
        if let t = connectTask { return try await t.value }
        let t = Task { try await self.openSocket() }
        connectTask = t
        defer { connectTask = nil }
        try await t.value
    }

    func disconnect() {
        wantConnected = false
        reconnectWork?.cancel()
        teardown(reason: WireError(code: "CLIENT_DISCONNECTED", message: "Disconnected"))
        clientId = nil
        lastSeq = 0
        state = .idle
    }

    /// iOS kills sockets in the background without telling us (the earlier app, Aug 1 2026: sends into a dead
    /// pipe "succeed" and the request just times out). On foreground, always start a fresh socket; the
    /// reconnect handshake carries lastSeq so nothing is lost if the server still has us.
    func resumeFromBackground() {
        guard wantConnected else { return }
        teardown(reason: WireError(code: "CLIENT_DISCONNECTED", message: "Reconnecting"))
        state = .connecting
        attempt = 0
        Task { try? await connect() }
    }

    /// Start over as a brand-new client (no reconnectClientId), so a changed capability list takes effect:
    /// a resumed client keeps the capabilities it first connected with (server.ts:540-560).
    func reconnectFresh() async throws {
        guard wantConnected else { return }
        teardown(reason: WireError(code: "CLIENT_DISCONNECTED", message: "Reconnecting"))
        state = .connecting
        clientId = nil
        lastSeq = 0
        attempt = 0
        state = .connecting
        try await connect()
    }

    func switchWorkspace(_ id: String) async throws {
        workspaceId = id
        _ = try await invoke("window:switchWorkspace", [.string(id)])
    }

    private func openSocket() async throws {
        teardown(reason: nil)
        state = .connecting
        let config = URLSessionConfiguration.default
        config.waitsForConnectivity = false
        let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        urlSession = session
        let t = session.webSocketTask(with: url)
        // sessions:get is ~5 MB on the home server; iOS caps frames at 1 MiB by default (the earlier app Jul 29 2026).
        t.maximumMessageSize = 64 * 1024 * 1024
        task = t
        t.resume()
        receiveLoop(t)

        var hs: [String: Any] = [
            "id": UUID().uuidString, "type": "handshake", "protocolVersion": "1.0",
            "token": token, "workspaceId": workspaceId,
            "clientCapabilities": clientCapabilities,
        ]
        if let cid = clientId { hs["reconnectClientId"] = cid; hs["lastSeq"] = lastSeq }

        do {
            let hid = UUID()
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                lock.lock(); handshakeCont = c; handshakeId = hid; lock.unlock()
                Task { do { try await self.sendRaw(hs) } catch { self.failHandshake(error) } }
                // A Tailscale-only host with Tailscale off just never answers: give up after 10 s.
                Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: UInt64(Self.handshakeTimeout * 1_000_000_000))
                    guard let self else { return }
                    self.lock.lock(); let same = self.handshakeId == hid; self.lock.unlock()
                    guard same else { return }
                    self.failHandshake(WireError(code: "UNREACHABLE", message: "No answer from \(self.url.host ?? "the server")"))
                }
            }
        } catch {
            failHandshake(error)
            let s = Self.classify(error)
            state = s
            teardown(reason: error)
            if case .authFailed = s { wantConnected = false } else { scheduleReconnect() }
            throw error
        }
    }

    private func failHandshake(_ error: Error) {
        lock.lock(); let c = handshakeCont; handshakeCont = nil; handshakeId = nil; lock.unlock()
        c?.resume(throwing: error)
    }

    private func teardown(reason: Error?) {
        ackTimer?.invalidate(); ackTimer = nil
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
        urlSession?.invalidateAndCancel()
        urlSession = nil
        lock.lock()
        let toFail = pending; pending.removeAll()
        let hs = handshakeCont; handshakeCont = nil
        lock.unlock()
        let err = reason ?? WireError(code: "CLIENT_DISCONNECTED", message: "Connection closed")
        toFail.values.forEach { $0.resume(throwing: err) }
        hs?.resume(throwing: err)
    }

    private func scheduleReconnect() {
        guard wantConnected else { return }
        reconnectWork?.cancel()
        // min(1000 * 2^n, 30000) ms, as client.ts:789
        let delay = min(pow(2.0, Double(attempt)), 30)
        attempt += 1
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.wantConnected, self.state != .connected else { return }
            Task { try? await self.connect() }
        }
        reconnectWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// True for failures where the request never reached the server (socket down, reconnecting, offline):
    /// safe to retry quietly. A REQUEST_TIMEOUT is not included for sends (it may have run).
    nonisolated static func isNotDelivered(_ error: Error) -> Bool {
        if let w = error as? WireError { return ["CLIENT_DISCONNECTED", "UNREACHABLE"].contains(w.code) }
        let ns = error as NSError
        return ns.domain == NSURLErrorDomain || ns.domain == NSPOSIXErrorDomain
    }

    /// Network errors read as "unreachable" so the UI can say "check Tailscale" instead of a raw code.
    nonisolated static func classify(_ error: Error) -> ConnectionState {
        if let w = error as? WireError {
            switch w.code {
            case "AUTH_FAILED": return .authFailed(w.message)
            case "UNREACHABLE": return .unreachable(w.message)
            default: return .failed(w.message)
            }
        }
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain {
            switch ns.code {
            case NSURLErrorTimedOut, NSURLErrorCannotConnectToHost, NSURLErrorCannotFindHost,
                 NSURLErrorNetworkConnectionLost, NSURLErrorNotConnectedToInternet, NSURLErrorDNSLookupFailed,
                 NSURLErrorSecureConnectionFailed, NSURLErrorInternationalRoamingOff, NSURLErrorDataNotAllowed:
                return .unreachable(ns.localizedDescription)
            case NSURLErrorServerCertificateUntrusted, NSURLErrorServerCertificateHasUnknownRoot,
                 NSURLErrorServerCertificateHasBadDate, NSURLErrorServerCertificateNotYetValid:
                return .failed("The server's certificate isn't trusted. Turn on \"Self-signed certificate\" for this server.")
            default: break
            }
        }
        if ns.domain == NSPOSIXErrorDomain { return .unreachable(ns.localizedDescription) }
        return .failed(error.localizedDescription)
    }

    // MARK: RPC

    func invoke(_ channel: String, _ args: [JSONValue] = [], timeout: TimeInterval = requestTimeout) async throws -> JSONValue {
        // A foreground resume or capability reconnect tears the socket down while `state` still says connected
        // (Nov 6 2026: "Couldn't send: Not connected"). Wait for the new socket instead of failing.
        if state != .connected || task == nil { try await connect() }
        let id = UUID().uuidString
        let env: [String: Any] = ["id": id, "type": "request", "channel": channel, "args": args.map { $0.anyValue }]
        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<JSONValue, Error>) in
            lock.lock(); pending[id] = cont; lock.unlock()
            Task {
                do { try await self.sendRaw(env) } catch {
                    self.lock.lock(); let c = self.pending.removeValue(forKey: id); self.lock.unlock()
                    c?.resume(throwing: error)
                }
            }
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                guard let self else { return }
                self.lock.lock(); let c = self.pending.removeValue(forKey: id); self.lock.unlock()
                c?.resume(throwing: WireError(code: "REQUEST_TIMEOUT", message: "\(channel) timed out"))
            }
        }
    }

    func has(_ channel: String) -> Bool { channels.contains(channel) }

    // MARK: Wire

    private func sendRaw(_ obj: [String: Any]) async throws {
        guard let t = task else { throw WireError(code: "CLIENT_DISCONNECTED", message: "Not connected") }
        let data = try JSONSerialization.data(withJSONObject: obj)
        try await t.send(.string(String(decoding: data, as: UTF8.self)))
    }

    private func receiveLoop(_ t: URLSessionWebSocketTask) {
        t.receive { [weak self] result in
            // Parse here (off the main thread: sessions:get is ~5 MB), then act on the main actor.
            var env: JSONValue?
            var failure: Error?
            switch result {
            case .success(let message):
                let data: Data?
                switch message {
                case .string(let s): data = s.data(using: .utf8)
                case .data(let d): data = d
                @unknown default: data = nil
                }
                if let data { env = JSONValue.parse(data) }
            case .failure(let error): failure = error
            }
            Task { @MainActor [weak self, env, failure] in
                guard let self, self.task === t else { return }
                if let env { self.handle(env) }
                if let error = failure { self.receiveFailed(error) } else { self.receiveLoop(t) }
            }
        }
    }

    private func receiveFailed(_ error: Error) {
        let wasConnected = state == .connected
        teardown(reason: error)
        if wasConnected {
            state = Self.classify(error)
            scheduleReconnect()
        }
    }

    private func handle(_ env: JSONValue) {
        let type = env["type"]?.stringValue ?? ""
        switch type {
        case "handshake_ack":
            let resumed = env["reconnected"]?.boolValue == true
            let stale = env["stale"]?.boolValue == true
            let hadClient = clientId != nil
            if let cid = env["clientId"]?.stringValue {
                if cid != clientId { lastSeq = 0 }
                clientId = cid
            }
            channels = Set(env["registeredChannels"]?.arrayValue?.compactMap { $0.stringValue } ?? [])
            serverVersion = env["serverVersion"]?.stringValue
            attempt = 0
            state = .connected
            ackTimer?.invalidate()
            ackTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, self.lastSeq > 0 else { return }
                    try? await self.sendRaw(["id": UUID().uuidString, "type": "sequence_ack", "lastSeq": self.lastSeq])
                }
            }
            if hadClient && (stale || !resumed) { DispatchQueue.main.async { self.onNeedsRefresh?() } }
            lock.lock(); let c = handshakeCont; handshakeCont = nil; handshakeId = nil; lock.unlock()
            c?.resume()
        case "response":
            let id = env["id"]?.stringValue ?? ""
            lock.lock(); let c = pending.removeValue(forKey: id); lock.unlock()
            if let e = env["error"], !e.isNull {
                c?.resume(throwing: WireError(code: e["code"]?.stringValue ?? "ERROR", message: e["message"]?.stringValue ?? "Request failed"))
            } else {
                c?.resume(returning: env["result"] ?? .null)
            }
        case "request":
            guard let id = env["id"]?.stringValue else { return }
            let channel = env["channel"]?.stringValue ?? ""
            let args = env["args"]?.arrayValue ?? []
            Task { @MainActor in
                var reply: [String: Any] = ["id": id, "type": "response", "channel": channel]
                if let handler = self.onServerRequest {
                    do {
                        reply["result"] = try await handler(channel, args).anyValue
                    } catch let e as WireError {
                        reply["error"] = ["code": e.code, "message": e.message]
                    } catch {
                        reply["error"] = ["code": "HANDLER_ERROR", "message": error.localizedDescription]
                    }
                } else {
                    reply["error"] = ["code": "CHANNEL_NOT_FOUND", "message": "No handler for: \(channel)"]
                }
                try? await self.sendRaw(reply)
            }
        case "event":
            if let s = env["seq"]?.doubleValue, s > lastSeq { lastSeq = s }
            let channel = env["channel"]?.stringValue ?? ""
            let args = env["args"]?.arrayValue ?? []
            if channel == "server:shuttingDown" { wantConnected = false }
            DispatchQueue.main.async { self.onEvent?(channel, args) }
        case "error":
            let e = env["error"]
            let err = WireError(code: e?["code"]?.stringValue ?? "ERROR", message: e?["message"]?.stringValue ?? "Protocol error")
            lock.lock(); let c = handshakeCont; handshakeCont = nil; handshakeId = nil; lock.unlock()
            if let c { c.resume(throwing: err) } else { state = .failed(err.message) }
        default:
            break
        }
    }
}

// MARK: TLS
// the home server uses a self-signed cert: trust is granted only when the profile allows it, and only for
// the profile's own host. a second server has a real certificate and goes through normal checks.

extension ServerConnection: URLSessionDelegate {
    nonisolated func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        if allowSelfSigned,
           challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
           challenge.protectionSpace.host == url.host,
           let trust = challenge.protectionSpace.serverTrust {
            completionHandler(.useCredential, URLCredential(trust: trust))
        } else {
            completionHandler(.performDefaultHandling, nil)
        }
    }
}
