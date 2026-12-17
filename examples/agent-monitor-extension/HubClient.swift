// SPDX-License-Identifier: GPL-3.0-only
import Foundation

/// Never follow redirects with a device credential (including same-origin redirects).
private final class HubSessionDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

enum HubFailure: Error, Equatable {
    case http(Int), protocolError, disconnected, tooLarge, invalidURL, credential, storage
    var message: String {
        switch self {
        case .http(401): "Credential rejected; reconnecting stopped."
        case .http(400): "Hub rejected the request."
        case .http(403): "This device can't answer."
        case .http(404): "Question no longer exists."
        case .http(409): "Question already answered."
        case .http(503): "Hub unavailable."
        case .http(let code): "Hub error \(code)."
        case .protocolError: "Hub response unclear. Check URL and connection."
        case .disconnected: "Disconnected. Reconnecting…"
        case .tooLarge: "Hub message too large."
        case .invalidURL: "Enter a URL like http://agents:8080."
        case .credential: "Enrollment returned no valid credential."
        case .storage: "Keychain unavailable. Unlock it and reconnect."
        }
    }
    static func safe(_ error: Error) -> String {
        (error as? HubFailure)?.message ?? "Network error. Check the connection."
    }
}

enum HubEvent {
    case connected(ConnectedEvent), snapshot(SessionsSnapshot), notification(NotificationEvent)
    case interaction(InteractionRequestEvent), status(ResponseStatusEvent), cancelled(RequestCancelledEvent)

    static func decode(name: String, data: Data) throws -> Self {
        try validate(name: name, data: data)
        let decoder = HubJSON.decoder()
        switch name {
        case "connected": return .connected(try decoder.decode(ConnectedEvent.self, from: data))
        case "sessions_snapshot": return .snapshot(try decoder.decode(SessionsSnapshot.self, from: data))
        case "notification": return .notification(try decoder.decode(NotificationEvent.self, from: data))
        case "interaction_request": return .interaction(try decoder.decode(InteractionRequestEvent.self, from: data))
        case "response_status": return .status(try decoder.decode(ResponseStatusEvent.self, from: data))
        case "request_cancelled": return .cancelled(try decoder.decode(RequestCancelledEvent.self, from: data))
        default: throw HubFailure.protocolError
        }
    }

    /// Reject unexpected envelope/nested fields rather than quietly interpreting a
    /// different API as this protocol. Decodable then checks required types/values.
    private static func validate(name: String, data: Data) throws {
        func object(_ value: Any, _ required: Set<String>, optional: Set<String> = []) throws -> [String: Any] {
            guard let value = value as? [String: Any], required.isSubset(of: Set(value.keys)),
                  Set(value.keys).isSubset(of: required.union(optional)) else { throw HubFailure.protocolError }
            return value
        }
        func uuid(_ value: Any?) throws {
            guard let text = value as? String, UUID(uuidString: text) != nil else { throw HubFailure.protocolError }
        }
        let json = try JSONSerialization.jsonObject(with: data)
        switch name {
        case "connected":
            let o = try object(json, ["client_id"]); try uuid(o["client_id"])
        case "notification":
            let o = try object(json, ["session_id", "request_id", "prompt"])
            try uuid(o["session_id"]); try uuid(o["request_id"])
        case "response_status":
            let o = try object(json, ["request_id", "response_id", "status"])
            try uuid(o["request_id"]); try uuid(o["response_id"])
        case "request_cancelled":
            let o = try object(json, ["request_id", "session_id"])
            try uuid(o["request_id"]); try uuid(o["session_id"])
        case "sessions_snapshot":
            let o = try object(json, ["revision", "hosts"])
            guard let hosts = o["hosts"] as? [Any] else { throw HubFailure.protocolError }
            for host in hosts {
                let h = try object(host, ["id", "name", "sessions"]); try uuid(h["id"])
                guard let sessions = h["sessions"] as? [Any] else { throw HubFailure.protocolError }
                for session in sessions {
                    let s = try object(session, ["id", "host_id", "agent", "state", "summary", "updated_at"])
                    try uuid(s["id"]); try uuid(s["host_id"])
                }
            }
        case "interaction_request":
            let o = try object(json, ["request", "notify"])
            let r = try object(o["request"] as Any, ["id", "session_id", "prompt", "actions"])
            try uuid(r["id"]); try uuid(r["session_id"])
            guard let actions = r["actions"] as? [Any] else { throw HubFailure.protocolError }
            for action in actions {
                let a = try object(action, ["id", "kind"], optional: ["params"])
                switch a["kind"] as? String {
                case "reply_text": if let params = a["params"] { _ = try object(params, []) }
                case "choose":
                    let p = try object(a["params"] as Any, ["choices"])
                    guard let choices = p["choices"] as? [Any], !choices.isEmpty else { throw HubFailure.protocolError }
                    for choice in choices { _ = try object(choice, ["id", "label"]) }
                default: throw HubFailure.protocolError
                }
            }
        default: throw HubFailure.protocolError
        }
    }
}

/// Byte-incremental SSE framing. Bound incomplete frames; never decode network
/// chunks as JSON or dispatch a partial frame at EOF. Accept LF, CRLF and CR.
struct HubSSEParser {
    private var line: [UInt8] = []
    private var name: String?
    private var data: [String] = []
    private var size = 0
    private var afterCR = false
    static let limit = 1_048_576

    mutating func feed(_ byte: UInt8) throws -> HubEvent? {
        if afterCR { afterCR = false; if byte == 10 { return nil } }
        size += 1
        guard size <= Self.limit else { throw HubFailure.tooLarge }
        if byte != 10 && byte != 13 { line.append(byte); return nil }
        afterCR = byte == 13
        guard let text = String(bytes: line, encoding: .utf8) else { throw HubFailure.protocolError }
        line.removeAll(keepingCapacity: true)
        if text.isEmpty {
            defer { name = nil; data.removeAll(keepingCapacity: true); size = 0 }
            if name == nil && data.isEmpty { return nil }
            guard let name, !data.isEmpty else { throw HubFailure.protocolError }
            return try HubEvent.decode(name: name, data: Data(data.joined(separator: "\n").utf8))
        }
        if text.hasPrefix(":") { return nil }
        let parts = text.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        var value = parts.count == 2 ? String(parts[1]) : ""
        if value.hasPrefix(" ") { value.removeFirst() }
        switch parts[0] {
        case "event": guard name == nil, !value.isEmpty else { throw HubFailure.protocolError }; name = value
        case "data": data.append(value)
        default: throw HubFailure.protocolError // no replay IDs/retry directives in this protocol
        }
        return nil
    }
}

protocol HubConnection: Sendable {
    var base: URL { get }
    func availability(_ available: Bool) async throws
    func answer(requestID: UUID, body: AnswerBody) async -> SubmitOutcome
    func events(_ receive: @Sendable (HubEvent) async throws -> Void) async throws
    func stopEvents() async
    func cancel() async
}

/// Isolated from MainActor: incremental parsing/decoding and all HTTP I/O.
actor HubClient: HubConnection {
    let base: URL
    private let credential: String?
    private let session: URLSession
    private let mutationSession: URLSession
    private let mutationTimeout: TimeInterval
    private var streamTask: URLSessionTask?

    init(base: URL, credential: String? = nil, mutationTimeout: TimeInterval = 15) {
        self.base = base
        self.credential = credential
        self.mutationTimeout = mutationTimeout
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 7 * 24 * 3600
        config.httpShouldSetCookies = false
        config.urlCache = nil
        session = URLSession(configuration: config, delegate: HubSessionDelegate(), delegateQueue: nil)
        // Resource timeout bounds the entire mutation, even when bytes keep arriving.
        config.timeoutIntervalForRequest = mutationTimeout
        config.timeoutIntervalForResource = mutationTimeout
        mutationSession = URLSession(configuration: config, delegate: HubSessionDelegate(), delegateQueue: nil)
    }

    static func origin(_ text: String) throws -> URL {
        guard let c = URLComponents(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
              ["http", "https"].contains(c.scheme?.lowercased() ?? ""), c.host?.isEmpty == false,
              c.user == nil, c.password == nil, c.query == nil, c.fragment == nil,
              c.path.isEmpty || c.path == "/", let url = c.url else { throw HubFailure.invalidURL }
        var normalized = c
        normalized.scheme = url.scheme?.lowercased()
        normalized.host = c.host?.lowercased()
        normalized.path = ""
        guard let result = normalized.url else { throw HubFailure.invalidURL }
        return result
    }

    private func request(_ path: String, method: String = "GET", body: Data? = nil) -> URLRequest {
        var request = URLRequest(url: base.appendingPathComponent(path))
        request.httpMethod = method
        request.httpBody = body
        request.timeoutInterval = mutationTimeout
        if let credential { request.setValue("Bearer \(credential)", forHTTPHeaderField: "Authorization") }
        if body != nil { request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        return request
    }

    private func mutation(_ path: String, method: String = "POST", body: Data) async throws -> (Int, Data) {
        guard body.count <= 4096 else { throw HubFailure.tooLarge }
        let (bytes, response) = try await mutationSession.bytes(for: request(path, method: method, body: body))
        defer { bytes.task.cancel() }
        guard let response = response as? HTTPURLResponse else { throw HubFailure.protocolError }
        var data = Data()
        for try await byte in bytes {
            guard data.count < 65_536 else { throw HubFailure.tooLarge }
            data.append(byte)
        }
        return (response.statusCode, data)
    }

    func enroll(name: String) async throws -> String {
        let body = try JSONSerialization.data(withJSONObject: ["name": name, "capabilities": HubCapabilities.requested])
        let (code, data) = try await mutation("clients/register", body: body)
        guard code == 201 else { throw HubFailure.http(code) }
        struct Enrollment: Decodable { let credential: String }
        guard let value = try? JSONDecoder().decode(Enrollment.self, from: data).credential,
              UUID(uuidString: value) != nil else { throw HubFailure.credential }
        return value
    }

    func availability(_ available: Bool) async throws {
        let (code, _) = try await mutation("clients/availability", body: Data("{\"available\":\(available)}".utf8))
        guard code == 200 else { throw HubFailure.http(code) }
    }

    func answer(requestID: UUID, body: AnswerBody) async -> SubmitOutcome {
        do {
            let (code, data) = try await mutation("requests/\(requestID.uuidString.lowercased())/responses", body: JSONEncoder().encode(body))
            let status = (try? JSONDecoder().decode(ResponseStatusEvent.self, from: data)).flatMap { $0.request_id == requestID ? $0 : nil }
            if code == 202, let status, status.status == .accepted { return .accepted(responseID: status.response_id) }
            if code == 503, let status, status.status == .failed { return .deliveryFailed(responseID: status.response_id) }
            if code == 202 { return .unknown(HubFailure.protocolError.message) }
            // The only 503 that certainly wasn't accepted is the auth/database one.
            struct Failure: Decodable { let error: String }
            let authFailure = code == 503 && (try? JSONDecoder().decode(Failure.self, from: data))?.error == "client authentication unavailable"
            if [400, 401, 403, 404, 409].contains(code) || authFailure {
                return .rejected(status: code, error: HubFailure.http(code).message)
            }
            return .unknown(HubFailure.http(code).message)
        } catch { return .unknown(HubFailure.safe(error)) }
    }

    func events(_ receive: @Sendable (HubEvent) async throws -> Void) async throws {
        var req = request("clients/events")
        req.timeoutInterval = 7 * 24 * 3600 // hub has no idle heartbeat
        req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        let (bytes, response) = try await session.bytes(for: req)
        streamTask = bytes.task
        defer {
            bytes.task.cancel()
            // A newer stream may already have replaced this one.
            if streamTask === bytes.task { streamTask = nil }
        }
        guard let http = response as? HTTPURLResponse else { throw HubFailure.protocolError }
        guard http.statusCode == 200 else { throw HubFailure.http(http.statusCode) }
        guard http.value(forHTTPHeaderField: "Content-Type")?.split(separator: ";").first?.trimmingCharacters(in: .whitespaces).lowercased() == "text/event-stream" else { throw HubFailure.protocolError }
        var parser = HubSSEParser()
        var connected = false
        for try await byte in bytes {
            try Task.checkCancellation()
            if let event = try parser.feed(byte) {
                if case .connected = event {
                    guard !connected else { throw HubFailure.protocolError }
                    connected = true
                } else if !connected { throw HubFailure.protocolError }
                try await receive(event)
            }
        }
        throw HubFailure.disconnected // end of stream, including a truncated frame
    }

    func stopEvents() { streamTask?.cancel() }
    func cancel() {
        session.invalidateAndCancel()
        mutationSession.invalidateAndCancel()
    }
}
