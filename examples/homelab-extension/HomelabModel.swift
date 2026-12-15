// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Combine

struct CurrentStats: Decodable {
    struct Metrics: Decodable {
        let cpuPercent: Double?
        let memoryPercent: Double?
        let diskPercent: Double?
        let networkReceiveBytesPerSecond: Double?
        let networkTransmitBytesPerSecond: Double?
    }
    struct Reading: Decodable {
        let value: Double?
    }
    struct Load: Decodable { let load1: [Reading]? }
    let updatedAt: String?
    let fresh: Bool?
    let metrics: Metrics?
    let load: Load?
    let processCount: Double?

    // Multiple sources have no single host identity; never pick an arbitrary first reading.
    var load1: Double? {
        guard let readings = load?.load1, readings.count == 1 else { return nil }
        return readings[0].value
    }
}

struct ServiceStats: Decodable {
    struct Deployment: Decodable {
        let name: String?
        let desiredReplicas: Double?
        let availableReplicas: Double?
        let memoryWorkingSetBytes: Double?
        let status: String?
    }
    let updatedAt: String?
    let fresh: Bool?
    let deploymentDataFresh: Bool?
    let deployments: [String: [Deployment]]?
}

/// Declared in display order: exceptions first, healthy last.
enum ServiceStatus: String, CaseIterable, Comparable {
    case down, degraded, unknown, scaledToZero = "scaled-to-zero", healthy

    var isException: Bool { self < .scaledToZero }
    static func < (lhs: Self, rhs: Self) -> Bool { lhs.rank < rhs.rank }
    private var rank: Int {
        switch self {
        case .down: 0
        case .degraded: 1
        case .unknown: 2
        case .scaledToZero: 3
        case .healthy: 4
        }
    }
}

struct ServiceRow {
    let name: String
    let status: ServiceStatus
    let desired: Double?
    let available: Double?
    let memoryWorkingSetBytes: Double?
}

struct ServiceSummary {
    let rows: [ServiceRow]
    let known: Bool
    var exceptions: [ServiceRow] { rows.filter(\.status.isException) }
    func count(_ status: ServiceStatus) -> Int { rows.filter { $0.status == status }.count }

    init(_ stats: ServiceStats?, fresh: Bool) {
        let known = fresh && stats?.deployments != nil
        self.known = known
        rows = (stats?.deployments ?? [:]).flatMap { namespace, deployments in
            deployments.map { deployment in
                // Stale data and unrecognised future statuses are never presented as known.
                ServiceRow(name: namespace + "/" + (deployment.name ?? "—"),
                           status: known ? ServiceStatus(rawValue: deployment.status ?? "") ?? .unknown : .unknown,
                           desired: known ? deployment.desiredReplicas : nil,
                           available: known ? deployment.availableReplicas : nil,
                           memoryWorkingSetBytes: known ? deployment.memoryWorkingSetBytes : nil)
            }
        }.sorted { ($0.status, $0.name) < ($1.status, $1.name) }
    }
}

/// Origin only: an unset value disables networking. Do not guess or ship a private hostname.
func validatedBaseURL(_ input: String) -> URL? {
    guard !input.isEmpty, input == input.trimmingCharacters(in: .whitespacesAndNewlines),
          !input.contains("\\"), let parts = URLComponents(string: input),
          parts.scheme?.lowercased() == "https", let host = parts.host, !host.isEmpty,
          parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
          parts.path.isEmpty || parts.path == "/",
          parts.port.map({ (1...65535).contains($0) }) ?? true,
          let url = parts.url else { return nil }
    return url
}

nonisolated(unsafe) private let fractionalSecondsFormatter: ISO8601DateFormatter = {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return formatter
}()
nonisolated(unsafe) private let wholeSecondsFormatter: ISO8601DateFormatter = {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime]
    return formatter
}()

/// ISO8601DateFormatter is thread-safe for parsing, so the shared instances need no isolation.
func evaluationDate(_ value: String?) -> Date? {
    guard let value else { return nil }
    return fractionalSecondsFormatter.date(from: value) ?? wholeSecondsFormatter.date(from: value)
}

func recentEvaluation(_ value: String?, now: Date) -> Bool {
    guard let date = evaluationDate(value) else { return false }
    return (-30...90).contains(now.timeIntervalSince(date))
}

private final class NoRedirects: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

@MainActor
final class HomelabModel: ObservableObject {
    typealias Fetch = (URL) async throws -> Data
    enum RegularPage: String, CaseIterable { case current = "Current", services = "Services" }
    @Published var regularPage: RegularPage = .current
    static let settingKey = "org.example.boringnotch.homelab.baseURL"
    /// Each route waits this long after a request completes before its next request.
    static let interval: Duration = .seconds(30)
    @Published private(set) var baseURL: String
    @Published private(set) var current: CurrentStats?
    @Published private(set) var services: ServiceStats?
    @Published private(set) var currentError: String?
    @Published private(set) var servicesError: String?
    @Published private(set) var available = true
    private(set) var mounts = 0
    private(set) var generation = 0
    private(set) var polling = false
    private var locked = false
    private var sleeping = false
    private var inactive = false
    private var tasks: [Task<Void, Never>] = []
    private let defaults: UserDefaults
    private let fetch: Fetch
    private let session: URLSession?

    init(defaults: UserDefaults = .standard, fetch: Fetch? = nil) {
        self.defaults = defaults
        let saved = defaults.string(forKey: Self.settingKey) ?? ""
        baseURL = validatedBaseURL(saved) == nil ? "" : saved
        if let fetch {
            self.fetch = fetch
            session = nil
        } else {
            let configuration = URLSessionConfiguration.ephemeral
            // Ephemeral sessions still keep an in-memory response cache; polling must always hit the server.
            configuration.urlCache = nil
            configuration.timeoutIntervalForRequest = 25
            configuration.timeoutIntervalForResource = 28
            let session = URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
            self.session = session
            self.fetch = { url in
                let (data, response) = try await session.data(from: url)
                guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
                return data
            }
        }
    }

    @discardableResult
    func configure(_ value: String) -> Bool {
        guard available, value.isEmpty || validatedBaseURL(value) != nil else { return false }
        guard value != baseURL else { return true }
        cancel()
        baseURL = value
        defaults.set(value, forKey: Self.settingKey)
        current = nil; services = nil; currentError = nil; servicesError = nil
        reconcile()
        return true
    }

    func mount() { guard available else { return }; mounts += 1; reconcile() }
    func unmount() { mounts = max(0, mounts - 1); reconcile() }
    func event(_ name: String) {
        guard available else { return }
        switch name {
        case "lock": locked = true
        case "unlock": locked = false
        case "sleep": sleeping = true
        case "wake": sleeping = false
        case "session-inactive": inactive = true
        case "session-active": inactive = false
        default: return
        }
        reconcile()
    }
    func stop() {
        available = false
        cancel()
        session?.invalidateAndCancel()
    }

    func currentFresh(now: Date) -> Bool {
        available && currentError == nil && current?.fresh == true && recentEvaluation(current?.updatedAt, now: now)
    }
    func servicesFresh(now: Date) -> Bool {
        available && servicesError == nil && services?.fresh == true && services?.deploymentDataFresh == true
            && recentEvaluation(services?.updatedAt, now: now)
    }

    /// Bumping `generation` also silences completions from transports that ignore cancellation.
    private func cancel() {
        generation += 1
        tasks.forEach { $0.cancel() }
        tasks.removeAll()
        polling = false
    }
    private func reconcile() {
        let shouldPoll = available && mounts > 0 && !locked && !sleeping && !inactive && validatedBaseURL(baseURL) != nil
        guard shouldPoll != polling else { return }
        guard shouldPoll, let base = validatedBaseURL(baseURL) else { cancel(); return }
        polling = true
        let token = generation
        // Independent loops allow a slow/failing services route to leave current usable.
        for route in ["current", "services"] {
            tasks.append(Task { @MainActor [weak self, fetch] in
                while !Task.isCancelled {
                    do {
                        let data = try await fetch(base.appendingPathComponent("api/stats/" + route))
                        guard let self, self.generation == token else { return }
                        if route == "current" {
                            self.current = try JSONDecoder().decode(CurrentStats.self, from: data)
                            self.currentError = nil
                        } else {
                            self.services = try JSONDecoder().decode(ServiceStats.self, from: data)
                            self.servicesError = nil
                        }
                    } catch {
                        guard let self, self.generation == token else { return }
                        if route == "current" { self.currentError = "Unavailable" }
                        else { self.servicesError = "Unavailable" }
                    }
                    do { try await Task.sleep(for: Self.interval) } catch { return }
                }
            })
        }
    }
}

func number(_ value: Double?, decimals: Int = 1, suffix: String = "") -> String {
    guard let value, value.isFinite, value >= 0 else { return "—" }
    return String(format: "%.*f", decimals, value) + suffix
}

func memory(_ value: Double?) -> String {
    guard let value, value.isFinite, value >= 0 else { return "—" }
    for (unit, divisor) in [("TiB", 1_099_511_627_776.0), ("GiB", 1_073_741_824.0), ("MiB", 1_048_576.0), ("KiB", 1024.0)] {
        if value >= divisor { return number(value / divisor, suffix: " " + unit) }
    }
    return number(value, decimals: 0, suffix: " B")
}

func rate(_ value: Double?) -> String {
    let bytes = memory(value)
    return bytes == "—" ? bytes : bytes + "/s"
}
