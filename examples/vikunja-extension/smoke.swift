// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import Foundation

private enum Failure: Error { case assertion(String) }
@MainActor private final class MemoryToken {
    var value = ""
    var fail = false
    var store: TokenStore { TokenStore(load: {
        if self.fail { throw Failure.assertion("fixture") }; return self.value
    }, save: {
        if self.fail { throw Failure.assertion("fixture") }; self.value = $0
    }) }
}
@MainActor private final class Requests {
    typealias Reply = (Data, HTTPURLResponse)
    var requests: [URLRequest] = []
    var pending: [Int: CheckedContinuation<Reply, Error>] = [:]
    func send(_ request: URLRequest) async throws -> Reply {
        let index = requests.count; requests.append(request)
        return try await withCheckedThrowingContinuation { pending[index] = $0 }
    }
    func reply(_ index: Int, _ json: String, status: Int = 200) {
        pending.removeValue(forKey: index)!.resume(returning: (Data(json.utf8), HTTPURLResponse(url: requests[index].url!, statusCode: status, httpVersion: nil, headerFields: ["x-pagination-total-pages": "1"])!))
    }
}
@MainActor private final class ManualClock {
    var waits: [CheckedContinuation<Void, Error>] = []
    func pause() async throws { try await withCheckedThrowingContinuation { waits.append($0) } }
    func tick() { let old = waits; waits = []; old.forEach { $0.resume() } }
}

@main struct VikunjaSmoke {
    @MainActor static var assertions = 0
    static let projects = #"[{"id":9,"title":"Project"},{"id":10,"title":"Other"}]"#
    static let views = #"[{"id":2,"project_id":9,"title":"List","view_kind":"list","bucket_configuration_mode":"none"},{"id":3,"project_id":9,"title":"Board","view_kind":"kanban","bucket_configuration_mode":"manual"}]"#
    static let multiple = #"[{"id":3,"project_id":9,"title":"Board","view_kind":"kanban","bucket_configuration_mode":"manual"},{"id":4,"project_id":9,"title":"Alternate","view_kind":"kanban","bucket_configuration_mode":"filter"}]"#
    static let task = #"{"id":1,"title":"Zero progress","project_id":9,"bucket_id":999,"done":false,"priority":5,"percent_done":0,"labels":[{"title":"Label","hex_color":"6d28d9"}]}"#
    static let completed = #"{"id":2,"title":"Completed here","project_id":9,"bucket_id":0,"done":true,"priority":1,"percent_done":0.2}"#
    static func buckets(_ tasks: String, count: Int = 2) -> String {
        "[{\"id\":7,\"project_view_id\":3,\"title\":\"Review\",\"position\":20,\"count\":\(count),\"tasks\":[\(tasks)]},{\"id\":8,\"project_view_id\":3,\"title\":\"Empty first\",\"position\":10,\"count\":0,\"tasks\":null}]"
    }
    @MainActor static func require(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
        assertions += 1
        if try !condition() { throw Failure.assertion(message) }
    }
    @MainActor static func settle(_ predicate: () -> Bool) async throws {
        for _ in 0..<10000 { if predicate() { return }; await Task.yield() }
        throw Failure.assertion("Async work did not settle")
    }
    @MainActor static func main() async throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        try decoding()
        try await network()
        try await viewFilters()
        try await savedFilters()
        try await lifecycle()
        try await layouts()
        try package()
        print("PASS: \(assertions) assertions")
    }
    @MainActor static func decoding() throws {
        for (input, expected) in [("https://host", "https://host/api/v1"), ("https://host/proxy/", "https://host/proxy/api/v1"), ("https://host/proxy/api/v1/", "https://host/proxy/api/v1"), ("https://host:8443/proxy/api", "https://host:8443/proxy/api/v1")] {
            try require(apiBase(input)?.absoluteString == expected, "normalize route")
        }
        for input in ["", "http://host", "https://user:pw@host", "https://host?", "https://host#", "https://host:0", "https://host:65536", "https://", " https://host", "https://host/../x", "https://host/%2e%2e", "https://host//x", "https://host/\\evil", "https://host/api/v2", "https://host/\nfoo"] {
            try require(apiBase(input) == nil, "unsafe URL")
        }
        let row = try JSONDecoder().decode(VikunjaTask.self, from: Data(task.utf8))
        try require(row.progress == nil && row.percent_done == 0 && row.labels?.first?.title == "Label" && row.priorityTitle == "DO NOW", "actual task metadata")
        for (priority, name) in ["None", "Low", "Medium", "High", "Urgent", "DO NOW", "Unknown"].enumerated() {
            let json = "{\"id\":1,\"title\":\"t\",\"project_id\":9,\"done\":true,\"priority\":\(priority)}"
            let row = try JSONDecoder().decode(VikunjaTask.self, from: Data(json.utf8))
            try require(row.priorityTitle == name && row.progress == nil, "priority and no synthesized completion progress")
        }
        for (value, expected) in [("0", nil), ("-0.1", nil), ("1.1", nil), ("null", nil), ("0.2", 0.2), ("1", 1.0)] as [(String, Double?)] {
            let json = "{\"id\":1,\"title\":\"t\",\"project_id\":9,\"done\":false,\"percent_done\":\(value)}"
            let row = try JSONDecoder().decode(VikunjaTask.self, from: Data(json.utf8))
            try require(row.progress == expected, "only positive in-range progress is displayed")
        }
        try require(labelRGB("#ff0000")?.0 == 1 && labelRGB("bad") == nil, "colors")
    }
    @MainActor static func network() async throws {
        var requests: [URLRequest] = []
        let api = VikunjaAPI(send: { request in
            requests.append(request)
            let path = request.url!.path
            let page = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!.queryItems?.first { $0.name == "page" }?.value
            let json: String
            if path.hasSuffix("projects") { json = page == "1" ? Self.projects : "null" }
            else if path.hasSuffix("views") { json = Self.views }
            else { json = Self.buckets(page == "1" ? Self.task : Self.completed) }
            return (Data(json.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: path.hasSuffix("tasks") ? ["x-pagination-total-pages": "1"] : [:])!)
        })
        let base = apiBase("https://host/proxy")!
        let projects = try await api.projects(base: base, token: "test")
        let views = try await api.views(base: base, token: "test", project: 9)
        let result = try await api.snapshot(base: base, token: "test", project: projects[0], view: views[0])
        try require(views.count == 1 && views[0].id == 3, "filter actual view_kind")
        try require(result.buckets.map(\.id) == [8, 7] && result.buckets[0].tasks!.isEmpty, "server ordering and empty bucket")
        try require(result.buckets[1].tasks!.map(\.id) == [1, 2] && result.buckets[1].count == 2, "all embedded task pages despite bucket header=1")
        try require(result.buckets[1].tasks![0].progress == nil && result.buckets[1].tasks![0].percent_done == 0 && result.buckets[1].tasks![1].done, "zero progress and completed task remain in server Review envelope, not task.bucket_id")
        try require(requests.count == 5 && requests.allSatisfy { $0.httpMethod == "GET" && $0.value(forHTTPHeaderField: "Authorization") == "Bearer test" && $0.url!.path.hasPrefix("/proxy/api/v1/") }, "authenticated GET routes including projects")
        try require(requests.filter { $0.url!.path.hasSuffix("tasks") }.allSatisfy { $0.url!.path == "/proxy/api/v1/projects/9/views/3/tasks" }, "tasks scoped to selected project/view")
        for (status, json) in [(401, "[]"), (403, "[]"), (302, "[]"), (503, "secret"), (200, "{}"), (200, "42")] {
            let bad = VikunjaAPI(send: { request in (Data(json.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!) })
            do { _ = try await bad.projects(base: base, token: "SECRET"); throw Failure.assertion("expected failure") }
            catch let error as VikunjaFailure {
                try require(!error.message.contains("SECRET") && !error.message.contains("secret"), "safe error")
                if status == 200 { try require(error.message == "Unexpected v1 API response from projects: incompatible schema.", "safe endpoint-aware project error") }
            }
        }
        let repeated = VikunjaAPI(send: { request in (Data(Self.buckets(Self.task).utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!) })
        do { _ = try await repeated.snapshot(base: base, token: "t", project: projects[0], view: views[0]); throw Failure.assertion("truncated tasks") }
        catch let error as VikunjaFailure { try require(error.message.contains("Incomplete"), "no silent task truncation") }
        for json in ["[]", "null", Self.buckets("", count: 0)] {
            let emptyAPI = VikunjaAPI(send: { request in
                (Data(json.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["x-pagination-total-pages": "1"])!)
            })
            let empty = try await emptyAPI.snapshot(base: base, token: "t", project: projects[0], view: views[0])
            try require(empty.buckets.allSatisfy { $0.tasks!.isEmpty && $0.count == 0 }, "no buckets and genuinely empty buckets without synthesis")
        }
        let unconfigured = try JSONDecoder().decode(VikunjaView.self, from: Data(#"{"id":3,"project_id":9,"title":"Unset","view_kind":"kanban","bucket_configuration_mode":"none"}"#.utf8))
        do { _ = try await api.snapshot(base: base, token: "t", project: projects[0], view: unconfigured); throw Failure.assertion("missing bucket setup") }
        catch let failure as VikunjaFailure { try require(failure.message.contains("Set it up"), "no bucket setup explicit") }
        var projectCalls = 0
        let virtualAPI = VikunjaAPI(send: { request in
            projectCalls += 1
            let json = projectCalls == 1 ? #"[{"id":9,"title":"Real"},{"id":-1,"title":"Favorites"}]"# : #"[{"id":-1,"title":"Favorites"}]"#
            return (Data(json.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        })
        let real = try await virtualAPI.projects(base: base, token: "t")
        try require(real.map(\.id) == [9] && projectCalls == 2, "virtual projects excluded and headerless pagination terminates")
        for headers in [false, true] {
            var pages = 0
            let paginated = VikunjaAPI(send: { request in
                pages += 1
                let real = pages == 1 ? #"{"id":9,"title":"First"},"# : pages == 2 ? #"{"id":10,"title":"Second"},"# : ""
                let json = "[" + real + #"{"id":-1,"title":"Favorites"},{"id":0,"title":"Invalid"},{"id":-8,"title":"Saved"}]"#
                return (Data(json.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil,
                    headerFields: headers ? ["x-pagination-total-pages": "2"] : nil)!)
            })
            let inventory = try await paginated.projects(base: base, token: "t")
            try require(inventory.filter { $0.id > 0 }.map(\.id) == [9, 10], "all real project pages survive repeated virtual entries")
            try require(inventory.filter(\.isSavedFilter).map(\.id) == [-8] && pages == (headers ? 2 : 3), "saved filters deduplicated without extending project pagination")
        }
        var repeatedPages = 0
        let repeatedProjects = VikunjaAPI(send: { request in
            repeatedPages += 1
            return (Data(#"[{"id":9,"title":"Repeated"},{"id":-8,"title":"Saved"}]"#.utf8),
                HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        })
        do { _ = try await repeatedProjects.projects(base: base, token: "t"); throw Failure.assertion("repeated projects accepted") }
        catch let error as VikunjaFailure { try require(error.message.contains("repeated project page") && repeatedPages == 2, "virtual entries do not mask repeated real pages") }
        let delegate = RejectRedirects(), session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        for destination in ["https://other.example/path", "https://host/path", "http://host/path"] {
            var refused = false
            delegate.urlSession(session, task: session.dataTask(with: base), willPerformHTTPRedirection: HTTPURLResponse(url: base, statusCode: 302, httpVersion: nil, headerFields: nil)!, newRequest: URLRequest(url: URL(string: destination)!)) { refused = $0 == nil }
            try require(refused, "production redirect refusal")
        }
    }
    /// A saved view filter mentioning bucket_id makes the server return flat tasks, so it
    /// is rejected before fetching; both the v0.24 string and current object forms count.
    @MainActor static func viewFilters() async throws {
        let base = apiBase("https://fixture.example")!
        let project = VikunjaProject(id: 9, title: "Project")
        let cases: [(json: String, rejected: Bool)] = [
            (#""bucket_id = 0""#, true), (#"{"filter":"bucket_id != 7","s":""}"#, true),
            (#""done = false""#, false), (#"{"filter":"done = false"}"#, false), ("null", false),
            // Unknown shapes read as no filter instead of breaking the whole view list.
            ("{}", false), (#"{"filter":42}"#, false), ("[]", false), ("42", false),
        ]
        for (filter, rejected) in cases {
            let viewJSON = #"[{"id":3,"project_id":9,"title":"Board","view_kind":"kanban","bucket_configuration_mode":"manual","filter":"# + filter + "}]"
            var taskRequests = 0
            let api = VikunjaAPI(send: { request in
                let isTasks = request.url!.path.hasSuffix("tasks")
                if isTasks { taskRequests += 1 }
                let json = isTasks ? Self.buckets(Self.task + "," + Self.completed) : viewJSON
                return (Data(json.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            })
            let views = try await api.views(base: base, token: "t", project: 9)
            do {
                let snapshot = try await api.snapshot(base: base, token: "t", project: project, view: views[0])
                try require(!rejected && snapshot.buckets.map(\.id) == [8, 7], "supported filter keeps server buckets: \(filter)")
            } catch let failure as VikunjaFailure {
                try require(rejected && failure.message.contains("Unsupported saved view filter") && taskRequests == 0, "bucket_id filter rejected before fetching: \(filter)")
            }
        }
        let bad = VikunjaAPI(send: { request in
            (Data("{\"private body\":\"SECRET\"}".utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        })
        let view = try JSONDecoder().decode([VikunjaView].self, from: Data(views.utf8))[1]
        do { _ = try await bad.snapshot(base: base, token: "SECRET", project: project, view: view); throw Failure.assertion("bad board accepted") }
        catch let error as VikunjaFailure {
            try require(error.message == "Unexpected v1 API response from view tasks (Kanban buckets): incompatible schema.", "safe endpoint-aware board error")
        }
    }
    @MainActor static func savedFilters() async throws {
        let suite = "vikunja-filters-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!, store = MemoryToken()
        defer { defaults.removePersistentDomain(forName: suite) }
        var requests: [URLRequest] = []
        var removed = false
        let model = VikunjaModel(defaults: defaults, store: store.store, send: { request in
            requests.append(request)
            let path = request.url!.path
            let json: String
            if path.hasSuffix("projects") {
                json = removed ? Self.projects : String(Self.projects.dropLast()) + #",{"id":-8,"title":"Saved across projects"}]"#
            } else if path.hasSuffix("views") {
                json = Self.multiple.replacingOccurrences(of: "\"project_id\":9", with: "\"project_id\":-8")
            } else { json = Self.buckets(Self.task + "," + Self.completed) }
            return (Data(json.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["x-pagination-total-pages": "1"])!)
        })
        model.configure(url: "https://filters.example/proxy", newToken: "fixture")
        model.discover()
        try await settle { !model.loading && model.savedFilters.count == 1 }
        try require(model.projects.map(\.id) == [9, 10] && model.savedFilters.map(\.id) == [-8], "separate project and saved-filter inventories")
        model.selectProject(-1)
        try require(model.projectID == nil, "Favorites cannot be selected")
        model.selectProject(-8)
        try await settle { !model.loading && model.views.count == 2 }
        try require(model.projectID == -8 && model.viewID == nil && model.snapshot == nil, "saved filter preserves multiple Kanban view choice")
        model.selectView(3)
        try await settle { !model.loading && model.snapshot != nil }
        try require(model.projectTitle == "Saved across projects" && model.snapshot?.projects[9] == "Project", "saved filter title and underlying task project labels")
        try require(requests.last?.url?.path == "/proxy/api/v1/projects/-8/views/3/tasks", "server-provided virtual ID uses unchanged Kanban route")
        let restored = VikunjaModel(defaults: defaults, store: store.store, send: { _ in throw Failure.assertion("unexpected hidden request") })
        try require(restored.projectID == -8 && restored.viewID == 3, "saved-filter and view selection restored for same route")
        restored.stop()
        removed = true; model.discover()
        try await settle { !model.loading && model.projectID == nil }
        try require(model.savedFilters.isEmpty && model.viewID == nil && model.snapshot == nil, "deleted saved filter clears persisted selection and board")
        try require(defaults.object(forKey: VikunjaModel.settingKey + ".project") == nil, "deleted selection removed from persistence")
        model.stop()
    }
    @MainActor static func lifecycle() async throws {
        let suite = "vikunja-smoke-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = MemoryToken(), requests = Requests(), clock = ManualClock()
        store.value = "orphan"
        let model = VikunjaModel(defaults: defaults, store: store.store, send: requests.send, pause: clock.pause)
        model.configure(url: "https://one.example", newToken: "")
        try require(model.settingsError != nil && store.value == "orphan" && requests.requests.isEmpty, "orphan token never forwarded")
        model.configure(url: "https://one.example", newToken: "test")
        try require(!model.polling && requests.requests.isEmpty, "save alone does not fetch hidden")
        try require(model.hasSavedToken == true, "saved credential state")
        model.discover()
        try await settle { requests.requests.count == 1 }
        requests.reply(0, projects)
        try await settle { !model.loading }
        try require(model.projects.count == 2 && model.projectID == nil && !model.polling && clock.waits.isEmpty, "explicit hidden discovery one shot, no automatic project choice")
        model.selectProject(9)
        try await settle { requests.requests.count == 2 }; requests.reply(1, projects)
        try await settle { requests.requests.count == 3 }; requests.reply(2, multiple)
        try await settle { !model.loading }
        try require(model.views.count == 2 && model.viewID == nil && model.snapshot == nil, "multiple views require choice")
        model.selectView(3)
        try await settle { requests.requests.count == 4 }; requests.reply(3, projects)
        try await settle { requests.requests.count == 5 }; requests.reply(4, views)
        try await settle { requests.requests.count == 6 }; requests.reply(5, buckets(task + "," + completed))
        try await settle { model.snapshot != nil && !model.loading }
        try require(model.viewID == 3 && model.selection == 8 && !model.polling, "sole Kanban auto-selected and real bucket selected")
        let timestamp = model.fetchedAt!
        let restored = VikunjaModel(defaults: defaults, store: store.store, send: requests.send)
        try require(restored.projectID == 9 && restored.viewID == 3 && restored.configured && restored.hasSavedToken == true, "route-bound persisted selection and token state")
        restored.stop()
        model.mount(); model.mount()
        try await settle { requests.requests.count == 7 }; requests.reply(6, "[]", status: 503)
        try await settle { model.error != nil && clock.waits.count == 1 }
        try require(model.snapshot != nil && model.fetchedAt == timestamp && model.freshness(now: timestamp).hasPrefix("Stale"), "failed refresh retains complete snapshot")
        model.unmount(); try require(model.polling && model.mounts == 1, "shared mounts")
        for (pause, resume) in [("lock", "unlock"), ("sleep", "wake"), ("session-inactive", "session-active")] {
            model.event(pause); clock.tick()
            try require(!model.polling, "lifecycle pause")
            let index = requests.requests.count
            model.event(resume)
            try await settle { requests.requests.count == index + 1 }
            model.event(pause); requests.reply(index, "[]")
            for _ in 0..<20 { await Task.yield() }
            try require(model.projectID == 9 && model.snapshot != nil, "cancelled reply cannot erase selection or data")
            model.event(resume)
            try await settle { requests.requests.count == index + 2 }
            requests.reply(index + 1, "[]", status: 503)
            try await settle { !model.loading && clock.waits.count == 1 }
        }
        model.unmount(); clock.tick()
        model.discover()
        let stale = requests.requests.count
        try await settle { requests.requests.count == stale + 1 }
        model.configure(url: "https://two.example", newToken: "new")
        requests.reply(stale, projects)
        for _ in 0..<30 { await Task.yield() }
        try require(model.projectID == nil && model.viewID == nil && model.projects.isEmpty && model.snapshot == nil, "route change clears selection and rejects late discovery")
        model.discover()
        let cancel = requests.requests.count
        try await settle { requests.requests.count == cancel + 1 }
        model.settingsClosed(); requests.reply(cancel, projects)
        for _ in 0..<30 { await Task.yield() }
        try require(model.projects.isEmpty && !model.polling, "settings close cancels hidden discovery")
        store.fail = true
        model.configure(url: "https://three.example", newToken: "replacement")
        try require(model.settingsError != nil && model.baseURL == "https://two.example" && store.value == "new", "save failure no partial update")
        store.fail = false
        model.configure(url: "https://three.example", newToken: "")
        try require(model.settingsError != nil && store.value == "new", "no credential forwarding")
        model.configure(url: "https://two.example/api/v1/", newToken: "")
        try require(model.configured && store.value == "new", "same normalized route retains token")
        model.discover()
        let empty = requests.requests.count
        try await settle { requests.requests.count == empty + 1 }; requests.reply(empty, projects)
        try await settle { !model.loading }
        model.selectProject(9)
        try await settle { requests.requests.count == empty + 2 }; requests.reply(empty + 1, projects)
        try await settle { requests.requests.count == empty + 3 }; requests.reply(empty + 2, "[]")
        try await settle { !model.loading }
        try require(model.setupMessage?.contains("No Kanban") == true && model.snapshot == nil, "explicit no-view state")
        model.selectProject(10)
        try await settle { requests.requests.count == empty + 4 }; requests.reply(empty + 3, projects)
        try await settle { requests.requests.count == empty + 5 }
        try require(requests.requests.last!.url!.path == "/api/v1/projects/10/views" && model.viewID == nil && model.snapshot == nil, "project switch resets view and uses only new project route")
        requests.reply(empty + 4, "{}")
        try await settle { !model.loading }
        try require(model.error?.contains("project views") == true && model.setupMessage == nil && !model.viewsDiscovered, "failed views fetch must not diagnose no Kanban")
        model.selectView(999)
        try require(model.viewID == nil, "undiscovered view cannot be selected")
        model.discover()
        let last = requests.requests.count
        try await settle { requests.requests.count == last + 1 }
        model.configure(url: "", newToken: "")
        try require(model.hasSavedToken == false, "credential deletion updates state")
        model.stop(); requests.reply(last, projects)
        for _ in 0..<30 { await Task.yield() }
        try require(!model.available && !model.polling, "destroy rejects late response")
        store.fail = true
        let unreadable = VikunjaModel(defaults: defaults, store: store.store, send: requests.send)
        try require(unreadable.hasSavedToken == nil && unreadable.settingsError != nil, "failed Keychain read is not no token")
        unreadable.stop()
    }
    @MainActor static func layouts() async throws {
        let suite = "vikunja-layout-" + UUID().uuidString, clock = ManualClock(), store = MemoryToken()
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        var emptyBoard = false
        var board = Self.buckets(Self.task + "," + Self.completed)
        let model = VikunjaModel(defaults: defaults, store: store.store, send: { request in
            let path = request.url!.path
            let json = path.hasSuffix("projects") ? Self.projects : path.hasSuffix("views") ? Self.views : emptyBoard ? "[]" : board
            return (Data(json.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["x-pagination-total-pages": "1"])!)
        }, pause: clock.pause)
        model.configure(url: "https://fixture.example", newToken: "fixture"); model.discover()
        try await settle { !model.loading && !model.projects.isEmpty }
        model.selectProject(9)
        try await settle { model.snapshot != nil }
        model.selection = 7
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("vikunja-native-tabs-validation")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for state in ["populated", "overflow", "unconfigured", "empty-board"] {
            if state == "overflow" {
                let tasks = (1...8).map { id in
                    Self.task.replacingOccurrences(of: "\"id\":1", with: "\"id\":\(id)")
                }.joined(separator: ",")
                let extraBuckets = (10...20).map { id in
                    ",{\"id\":\(id),\"project_view_id\":3,\"title\":\"Long bucket title \(id)\",\"position\":\(id + 20),\"count\":0,\"tasks\":[]}"
                }.joined()
                board = String(Self.buckets(tasks, count: 8).dropLast()) + extraBuckets + "]"
                model.discover()
                try await settle { !model.loading && model.snapshot?.buckets.count == 13 }
                model.selection = 7
            }
            if state == "unconfigured" { model.configure(url: "", newToken: "") }
            if state == "empty-board" {
                emptyBoard = true
                model.configure(url: "https://fixture.example", newToken: "fixture"); model.discover()
                try await settle { !model.loading && !model.projects.isEmpty }
                model.selectProject(9)
                try await settle { model.snapshot != nil }
                try require(model.snapshot!.buckets.isEmpty, "genuine empty board render fixture")
            }
            for (mode, width, height) in [("regular", 578, 132), ("regular", 419, 100), ("compact", 336, 132), ("compact", 280, 100)] {
                let json = "{\"presentation\":\"\(mode)\",\"contentSize\":{\"width\":\(width),\"height\":\(height)}}"
                let context = json.withCString { TabContext.decode($0)! }, controller = VikunjaController(model: model, context: json.withCString { TabContext.decode($0)! })
                let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: width, height: height), styleMask: .borderless, backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false; window.contentViewController = controller; window.orderBack(nil)
                try await Task.sleep(for: .milliseconds(150))
                controller.view.layoutSubtreeIfNeeded()
                let bitmap = controller.view.bitmapImageRepForCachingDisplay(in: controller.view.bounds)!
                controller.view.cacheDisplay(in: controller.view.bounds, to: bitmap)
                let png = bitmap.representation(using: .png, properties: [:])!
                try png.write(to: directory.appendingPathComponent("\(state)-\(mode)-\(width).png"))
                try require(controller.view.bounds.size == context.contentSize.size && !png.isEmpty, "native bounded layout")
                window.close()
            }
        }
        model.stop(); clock.tick()
        print("Offscreen layout PNGs: \(directory.path)")
    }
    @MainActor static func package() throws {
        guard CommandLine.arguments.count == 2, let bundle = Bundle(path: CommandLine.arguments[1]), let binary = bundle.executableURL, let handle = dlopen(binary.path, RTLD_NOW | RTLD_LOCAL) else { throw Failure.assertion("signed bundle load") }
        func symbol<T>(_ name: String, _: T.Type) throws -> T {
            guard let address = dlsym(handle, name) else { throw Failure.assertion("missing \(name)") }
            return unsafeBitCast(address, to: T.self)
        }
        typealias Create = @convention(c) (UnsafeMutableRawPointer?, BNExtensionCommand) -> UnsafeMutableRawPointer?
        typealias Destroy = @convention(c) (UnsafeMutableRawPointer) -> Void
        typealias Settings = @convention(c) (UnsafeMutableRawPointer) -> UnsafeMutableRawPointer?
        typealias Snapshot = @convention(c) (UnsafeMutableRawPointer) -> UnsafePointer<CChar>?
        typealias Factory = @convention(c) (UnsafeMutableRawPointer, UnsafePointer<CChar>, UnsafePointer<CChar>) -> UnsafeMutableRawPointer?
        let create = try symbol("bn_extension_create_v1", Create.self), destroy = try symbol("bn_extension_destroy_v1", Destroy.self)
        let settings = try symbol("bn_extension_settings_v1", Settings.self), snapshot = try symbol("bn_extension_tabs_v1", Snapshot.self), factory = try symbol("bn_extension_tab_view_v2", Factory.self)
        let instance = create(nil, { _, _, _ in })!
        try require(String(cString: snapshot(instance)!).contains("compact"), "published tab")
        let borrowed = settings(instance)!, controller = Unmanaged<NSViewController>.fromOpaque(borrowed).takeUnretainedValue()
        try require(settings(instance) == borrowed, "stable settings")
        let json = #"{"presentation":"compact","contentSize":{"width":319,"height":132}}"#
        let pointer = "vikunja".withCString { id in json.withCString { factory(instance, id, $0) } }!
        let tab = Unmanaged<NSViewController>.fromOpaque(pointer).takeRetainedValue()
        try require(tab.preferredContentSize.width == 319, "native context")
        destroy(instance)
        for view in [controller, tab] { view.view.layoutSubtreeIfNeeded() }
        try require(true, "surviving controllers after destroy")
    }
}
