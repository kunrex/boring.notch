// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Combine
import Security

struct VikunjaTask: Decodable, Identifiable {
    struct Label: Decodable { let title: String; let hex_color: String? }
    let id: Int64
    let title: String
    let project_id: Int64
    let done: Bool
    let priority: Int?
    let percent_done: Double?
    let labels: [Label]?
    // Zero is also the API default; no progress-enabled field distinguishes it.
    // Never infer progress from done, subtasks, or bucket membership.
    var progress: Double? {
        guard let value = percent_done, value.isFinite, value > 0, value <= 1 else { return nil }
        return value
    }
    var priorityTitle: String {
        switch priority ?? 0 {
        case 0: return "None"
        case 1: return "Low"
        case 2: return "Medium"
        case 3: return "High"
        case 4: return "Urgent"
        case 5: return "DO NOW"
        default: return "Unknown"
        }
    }
}
struct VikunjaProject: Decodable, Identifiable {
    let id: Int64
    let title: String
    // Upstream saved_filters.go: project ID = -filter ID - 1; -1 is Favorites.
    var isSavedFilter: Bool { id < -1 }
}
struct VikunjaView: Decodable, Identifiable {
    let id: Int64
    let title: String
    let project_id: Int64
    let view_kind: String
    let bucket_configuration_mode: String
    // v0.24.6 sends a query string; current main sends a TaskCollection with it at
    // filter.filter. Any other shape reads as no filter instead of failing the view list.
    private struct SavedFilter: Decodable {
        let value: String?
        private struct Collection: Decodable { let filter: String? }
        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            value = (try? container.decode(String.self)) ?? (try? container.decode(Collection.self))?.filter
        }
    }
    private let savedFilter: SavedFilter?
    var filter: String? { savedFilter?.value }
    private enum CodingKeys: String, CodingKey {
        case id, title, project_id, view_kind, bucket_configuration_mode
        case savedFilter = "filter"
    }
}
struct VikunjaBucket: Decodable, Identifiable {
    let id: Int64
    let title: String
    let project_view_id: Int64
    let position: Double
    let count: Int
    var tasks: [VikunjaTask]?
}
struct VikunjaSnapshot {
    let buckets: [VikunjaBucket]
    let projects: [Int64: String]
}

/// Accept a server root, reverse-proxy root, or the complete v1 API root.
/// Require HTTPS; reject credentials, queries, fragments, dot segments and ambiguous encodings.
func apiBase(_ input: String) -> URL? {
    guard !input.isEmpty, !input.contains("\\"), !input.contains("%"),
          !input.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.contains($0) || CharacterSet.controlCharacters.contains($0) }),
          var parts = URLComponents(string: input), parts.scheme?.lowercased() == "https",
          let host = parts.host, !host.isEmpty, parts.user == nil, parts.password == nil,
          parts.query == nil, parts.fragment == nil,
          parts.port.map({ (1...65535).contains($0) }) ?? true else { return nil }
    let segments = parts.path.split(separator: "/", omittingEmptySubsequences: false)
    guard !segments.contains("."), !segments.contains(".."), !parts.path.contains("//") else { return nil }
    var path = parts.path
    while path.hasSuffix("/") { path.removeLast() }
    if !path.hasSuffix("/api/v1") {
        // Do not silently append v1 to a pasted unsupported API version.
        guard !path.contains("/api/") else { return nil }
        path += path.hasSuffix("/api") ? "/v1" : "/api/v1"
    }
    parts.scheme = "https"; parts.path = path
    return parts.url
}

struct VikunjaFailure: Error, LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

final class RejectRedirects: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

@MainActor
struct VikunjaAPI {
    typealias Send = (URLRequest) async throws -> (Data, HTTPURLResponse)
    let send: Send
    func projects(base: URL, token: String) async throws -> [VikunjaProject] {
        var result: [VikunjaProject] = []
        var seen: Set<Int64> = []
        for page in 1...1000 {
            let (data, response) = try await get("projects", base: base, token: token, page: page)
            let rows: [VikunjaProject] = try decode(data, endpoint: "projects")
            // Saved filters repeat on every page, outside real-project pagination.
            // Keep their server-provided virtual IDs; exclude Favorites (-1) and zero.
            let new = rows.filter { ($0.id > 0 || $0.isSavedFilter) && seen.insert($0.id).inserted }
            let newProjects = new.filter { $0.id > 0 }
            result += new
            if newProjects.isEmpty && rows.contains(where: { $0.id > 0 }) {
                throw VikunjaFailure(message: "Incomplete pagination response: repeated project page.")
            }
            if let header = response.value(forHTTPHeaderField: "x-pagination-total-pages") {
                guard let total = Int(header), (0...1000).contains(total) else {
                    throw VikunjaFailure(message: "Invalid pagination or more than 1,000 pages.")
                }
                if page >= total { return result }
                guard !rows.isEmpty else { throw VikunjaFailure(message: "Incomplete pagination response.") }
            } else if newProjects.isEmpty {
                // Without the header, short pages are not the end (servers may cap per_page);
                // an empty or virtual-only page is.
                return result
            }
        }
        throw VikunjaFailure(message: "Inventory exceeds 1,000-page safety limit.")
    }
    func views(base: URL, token: String, project: Int64) async throws -> [VikunjaView] {
        let (data, _) = try await get("projects/\(project)/views", base: base, token: token)
        let rows: [VikunjaView] = try decode(data, endpoint: "project views")
        guard rows.allSatisfy({ $0.project_id == project }) else { throw incomplete() }
        return rows.filter { $0.view_kind == "kanban" }
    }
    // v0.24.x tasks returns bucket envelopes, paginated *inside every bucket*.
    // The HTTP total-pages header describes buckets, NOT the embedded tasks.
    func snapshot(base: URL, token: String, project: VikunjaProject, view: VikunjaView) async throws -> VikunjaSnapshot {
        guard view.bucket_configuration_mode == "manual" || view.bucket_configuration_mode == "filter" else {
            throw VikunjaFailure(message: "This Kanban view has no bucket configuration. Set it up in Vikunja.")
        }
        // ReadAll merges the saved view filter before selecting the response shape.
        // Match upstream's case-sensitive substring check, including in quoted values.
        // In filter mode, filteringForBucket stays true even after bucket_id is
        // replaced by a configured bucket's filter: the result is still flat tasks.
        if view.filter?.contains("bucket_id") == true {
            throw VikunjaFailure(message: "Unsupported saved view filter: bucket_id returns flat tasks, not Kanban buckets. Select a view without bucket_id in its saved filter.")
        }
        let route = "projects/\(project.id)/views/\(view.id)/tasks"
        var buckets: [VikunjaBucket] = []
        var seen: [Int64: Set<Int64>] = [:]
        for page in 1...1000 {
            let (data, _) = try await get(route, base: base, token: token, page: page)
            let rows: [VikunjaBucket] = try decode(data, endpoint: "view tasks (Kanban buckets)")
            guard Set(rows.map(\.id)).count == rows.count,
                  rows.allSatisfy({ $0.project_view_id == view.id && $0.count >= 0 && $0.position.isFinite }) else { throw incomplete() }
            if page == 1 {
                buckets = rows.map { row in var row = row; row.tasks = []; return row }
            }
            guard rows.map(\.id) == buckets.map(\.id) else { throw incomplete() }
            var added = 0
            for index in rows.indices {
                let row = rows[index]
                guard row.count == buckets[index].count, row.title == buckets[index].title,
                      row.position == buckets[index].position else { throw incomplete() }
                for task in row.tasks ?? [] {
                    if seen[row.id, default: []].insert(task.id).inserted {
                        buckets[index].tasks!.append(task); added += 1
                    }
                }
                guard buckets[index].tasks!.count <= row.count else { throw incomplete() }
            }
            if buckets.allSatisfy({ $0.tasks!.count == $0.count }) {
                // Server order is position ascending; stable ties retain response order.
                buckets = buckets.enumerated().sorted {
                    $0.element.position == $1.element.position ? $0.offset < $1.offset : $0.element.position < $1.element.position
                }.map(\.element)
                return VikunjaSnapshot(buckets: buckets, projects: [project.id: project.title])
            }
            guard added > 0 else { throw incomplete() }
        }
        throw VikunjaFailure(message: "Bucket tasks exceed 1,000-page safety limit.")
    }
    private func incomplete() -> VikunjaFailure { VikunjaFailure(message: "Incomplete or changing bucket pagination. Retry refresh.") }
    private func decode<T: Decodable>(_ data: Data, endpoint: String) throws -> [T] {
        do { return try JSONDecoder().decode([T]?.self, from: data) ?? [] }
        catch { throw VikunjaFailure(message: "Unexpected v1 API response from \(endpoint): incompatible schema.") }
    }
    private func get(_ route: String, base: URL, token: String, page: Int? = nil) async throws -> (Data, HTTPURLResponse) {
        try Task.checkCancellation()
        var parts = URLComponents(url: base.appendingPathComponent(route), resolvingAgainstBaseURL: false)!
        if let page { parts.queryItems = [URLQueryItem(name: "page", value: String(page)), URLQueryItem(name: "per_page", value: "100")] }
        var request = URLRequest(url: parts.url!)
        request.httpMethod = "GET"
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await send(request)
        try Task.checkCancellation()
        guard response.statusCode == 200 else {
            switch response.statusCode {
            case 401, 403: throw VikunjaFailure(message: "Access denied. Check token and read permissions.")
            case 300..<400: throw VikunjaFailure(message: "Redirect refused. Set the final HTTPS API route.")
            default: throw VikunjaFailure(message: "Server returned HTTP \(response.statusCode).")
            }
        }
        guard data.count <= 10_000_000 else { throw VikunjaFailure(message: "API page exceeds 10 MB limit.") }
        return (data, response)
    }
}

struct TokenStore {
    var load: () throws -> String
    var save: (String) throws -> Void
    static var keychain: TokenStore { TokenStore(load: {
        var query = keychainQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound { return "" }
        guard status == errSecSuccess, let data = item as? Data, let token = String(data: data, encoding: .utf8) else {
            throw keychainError(status)
        }
        return token
    }, save: { token in
        if token.isEmpty {
            let status = SecItemDelete(keychainQuery as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else { throw keychainError(status) }
        } else {
            let attributes = [kSecValueData as String: Data(token.utf8)]
            var status = SecItemUpdate(keychainQuery as CFDictionary, attributes as CFDictionary)
            if status == errSecItemNotFound {
                var query = keychainQuery
                query[kSecValueData as String] = Data(token.utf8)
                query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
                status = SecItemAdd(query as CFDictionary, nil)
            }
            guard status == errSecSuccess else { throw keychainError(status) }
        }
    }) }
}
private var keychainQuery: [String: Any] {
    [kSecClass as String: kSecClassGenericPassword,
     kSecAttrService as String: "org.example.boringnotch.vikunja", kSecAttrAccount as String: "api-token"]
}
private func keychainError(_ status: OSStatus) -> VikunjaFailure {
    VikunjaFailure(message: "Keychain access failed (OSStatus \(status)). Unlock your keychain and retry Save.")
}

@MainActor
final class VikunjaModel: ObservableObject {
    static let settingKey = "org.example.boringnotch.vikunja.baseURL"
    @Published private(set) var baseURL: String
    @Published private(set) var snapshot: VikunjaSnapshot?
    @Published private(set) var fetchedAt: Date?
    @Published private(set) var error: String?
    @Published private(set) var settingsError: String?
    // nil means Keychain could not be read; never expose the credential itself.
    @Published private(set) var hasSavedToken: Bool?
    @Published private(set) var viewsDiscovered = false
    @Published private(set) var loading = false
    @Published private(set) var available = true
    @Published var selection: Int64?
    @Published private(set) var projects: [VikunjaProject] = []
    @Published private(set) var savedFilters: [VikunjaProject] = []
    @Published private(set) var views: [VikunjaView] = []
    var projectTitle: String {
        (projects + savedFilters).first(where: { $0.id == projectID })?.title ?? "Select project"
    }
    @Published private(set) var projectID: Int64?
    @Published private(set) var viewID: Int64?
    var setupMessage: String? {
        // A failed request is not evidence that the server has no Kanban view.
        if error != nil { return nil }
        if projectID == nil { return "Select a project or saved filter next to Vikunja above." }
        if !viewsDiscovered { return "Refresh projects and saved filters using the menu above." }
        if views.isEmpty { return "No Kanban view. Create one for this project in Vikunja, then discover again." }
        if viewID == nil { return "Select a Kanban view in Settings." }
        if views.first(where: { $0.id == viewID })?.bucket_configuration_mode == "none" {
            return "This Kanban view has no bucket configuration. Set it up in Vikunja."
        }
        return nil
    }
    private var token = ""
    var configured: Bool { apiBase(baseURL) != nil && !token.isEmpty && settingsError == nil }
    private(set) var mounts = 0
    private(set) var generation = 0
    private(set) var polling = false
    private var locked = false, sleeping = false, inactive = false
    private var work: Task<Void, Never>?
    private var session: URLSession?
    private let defaults: UserDefaults
    private let store: TokenStore
    private let api: VikunjaAPI
    private let pause: () async throws -> Void

    init(defaults: UserDefaults = .standard, store: TokenStore = .keychain, send: VikunjaAPI.Send? = nil,
         pause: @escaping () async throws -> Void = { try await Task.sleep(for: .seconds(60)) }) {
        self.defaults = defaults; self.store = store; self.pause = pause
        baseURL = defaults.string(forKey: Self.settingKey) ?? ""
        if let send { api = VikunjaAPI(send: send) } else {
            let config = URLSessionConfiguration.ephemeral
            config.httpCookieStorage = nil; config.urlCredentialStorage = nil; config.urlCache = nil
            config.timeoutIntervalForRequest = 25; config.timeoutIntervalForResource = 30
            let session = URLSession(configuration: config, delegate: RejectRedirects(), delegateQueue: nil)
            self.session = session
            api = VikunjaAPI(send: { request in
                let (data, response) = try await session.data(for: request)
                guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
                return (data, http)
            })
        }
        if let route = apiBase(baseURL)?.absoluteString, defaults.string(forKey: Self.settingKey + ".selectionRoute") == route {
            projectID = (defaults.object(forKey: Self.settingKey + ".project") as? NSNumber)?.int64Value
            viewID = (defaults.object(forKey: Self.settingKey + ".view") as? NSNumber)?.int64Value
            if projectID == 0 || projectID == -1 { projectID = nil; viewID = nil }
        }
        do { token = try store.load(); hasSavedToken = !token.isEmpty }
        catch { settingsError = "Could not read API token from Keychain. Retry Save." }
        if !baseURL.isEmpty && apiBase(baseURL) == nil { settingsError = "Saved server URL is invalid. Update settings." }
    }
    /// Empty token field keeps the existing token only for a known unchanged route; clearing the server deletes it.
    func configure(url: String, newToken: String) {
        guard available else { return }
        let value = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.isEmpty || apiBase(value) != nil else {
            settingsError = "Use an HTTPS server or /api/v1 route without credentials, query or fragment."
            cancel(); return
        }
        guard !newToken.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) || CharacterSet.whitespacesAndNewlines.contains($0) }) else {
            settingsError = "Token must not contain whitespace or control characters."
            cancel(); return
        }
        do {
            let savedToken = try store.load()
            let replacement = value.isEmpty ? "" : (newToken.isEmpty ? savedToken : newToken)
            // Do not carry an old server's credential to a new server, even if the edit is accidental.
            if !value.isEmpty && newToken.isEmpty && (apiBase(baseURL) == nil || apiBase(value) != apiBase(baseURL)) {
                throw VikunjaFailure(message: "Enter a token again when changing the server route.")
            }
            try store.save(replacement)
            let changedRoute = apiBase(baseURL) != apiBase(value)
            cancel(); token = replacement; hasSavedToken = !replacement.isEmpty; baseURL = value
            defaults.set(value, forKey: Self.settingKey)
            if changedRoute || value.isEmpty { projectID = nil; viewID = nil }
            projects = []; savedFilters = []; views = []; viewsDiscovered = false; persistSelection()
            snapshot = nil; selection = nil; fetchedAt = nil; error = nil; settingsError = nil
            reconcile()
        } catch {
            settingsError = (error as? VikunjaFailure)?.message ?? "Could not save API token in Keychain. Retry Save."
            cancel()
        }
    }
    private func persistSelection() {
        defaults.set(apiBase(baseURL)?.absoluteString, forKey: Self.settingKey + ".selectionRoute")
        defaults.set(projectID, forKey: Self.settingKey + ".project")
        defaults.set(viewID, forKey: Self.settingKey + ".view")
    }
    func selectProject(_ id: Int64?) {
        guard available, configured, id == nil || (projects + savedFilters).contains(where: { $0.id == id }) else { return }
        cancel(); projectID = id; viewID = nil; views = []; viewsDiscovered = false
        snapshot = nil; selection = nil; fetchedAt = nil; error = nil; persistSelection()
        reconcile(discover: true)
    }
    func selectView(_ id: Int64?) {
        guard available, configured, id == nil || views.contains(where: { $0.id == id }) else { return }
        cancel(); viewID = id; snapshot = nil; selection = nil; fetchedAt = nil; error = nil; persistSelection()
        reconcile(discover: true)
    }
    /// Explicit, one-shot authenticated discovery is permitted while the tab is hidden.
    func discover() { guard available, configured else { return }; cancel(); reconcile(discover: true) }
    func settingsClosed() { if mounts == 0 { cancel() } }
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
    func stop() { available = false; cancel(); token = ""; session?.invalidateAndCancel() }
    func freshness(now: Date) -> String {
        guard available else { return "Extension disabled" }
        guard let fetchedAt else { return loading ? "Loading…" : "Not fetched" }
        let seconds = max(0, now.timeIntervalSince(fetchedAt))
        let age = seconds < 60 ? "\(Int(seconds))s" : seconds < 3600 ? "\(Int(seconds / 60))m" : "\(Int(min(seconds / 3600, 999999)))h"
        return "\(error != nil || seconds > 120 ? "Stale · fetched" : "Fetched") \(age) ago\(loading ? " · refreshing" : "")"
    }
    private func cancel() { generation += 1; work?.cancel(); work = nil; polling = false; loading = false }
    private func reconcile(discover: Bool = false) {
        let eligible = available && (mounts > 0 || discover) && !locked && !sleeping && !inactive && configured
        guard eligible != polling else { return }
        guard eligible, let base = apiBase(baseURL) else { cancel(); return }
        polling = true
        let generation = generation
        work = Task { @MainActor [weak self, api, token, pause] in
            while !Task.isCancelled {
                self?.loading = true
                do {
                    let projects = try await api.projects(base: base, token: token)
                    guard !Task.isCancelled, let self, self.available, self.generation == generation else { return }
                    self.projects = projects.filter { $0.id > 0 }
                    self.savedFilters = projects.filter(\.isSavedFilter)
                    if let id = self.projectID, !projects.contains(where: { $0.id == id }) {
                        self.projectID = nil; self.viewID = nil; self.views = []; self.viewsDiscovered = false; self.snapshot = nil; self.fetchedAt = nil; self.selection = nil
                        self.persistSelection()
                    }
                    if let project = projects.first(where: { $0.id == self.projectID }) {
                        let views = try await api.views(base: base, token: token, project: project.id)
                        guard !Task.isCancelled, self.available, self.generation == generation else { return }
                        self.views = views; self.viewsDiscovered = true
                        let previousView = self.viewID
                        if views.count == 1 { self.viewID = views[0].id }
                        else if !views.contains(where: { $0.id == self.viewID }) { self.viewID = nil }
                        self.persistSelection()
                        if self.viewID != previousView { self.snapshot = nil; self.fetchedAt = nil; self.selection = nil }
                        if let view = views.first(where: { $0.id == self.viewID }), view.bucket_configuration_mode != "none" {
                            let result = try await api.snapshot(base: base, token: token, project: project, view: view)
                            guard !Task.isCancelled, self.available, self.generation == generation else { return }
                            self.snapshot = VikunjaSnapshot(buckets: result.buckets,
                                projects: Dictionary(uniqueKeysWithValues: self.projects.map { ($0.id, $0.title) }))
                            self.fetchedAt = Date()
                            if !result.buckets.contains(where: { $0.id == self.selection }) { self.selection = result.buckets.first?.id }
                        } else { self.snapshot = nil; self.fetchedAt = nil; self.selection = nil }
                    }
                    self.error = nil; self.loading = false
                } catch {
                    guard !Task.isCancelled, let self, self.available, self.generation == generation else { return }
                    self.error = (error as? VikunjaFailure)?.message ?? "Offline or network/TLS error. Retrying while visible."
                    self.loading = false
                }
                guard let model = self, model.available, model.generation == generation else { return }
                if model.mounts == 0 { model.polling = false; model.work = nil; return }
                do { try await pause() } catch { return }
            }
        }
    }
}

func labelRGB(_ value: String?) -> (Double, Double, Double)? {
    guard let value else { return nil }
    let text = value.hasPrefix("#") ? String(value.dropFirst()) : value
    guard text.count == 6, text.allSatisfy({ $0.isHexDigit }), let number = UInt32(text, radix: 16) else { return nil }
    return (Double((number >> 16) & 255) / 255, Double((number >> 8) & 255) / 255, Double(number & 255) / 255)
}
