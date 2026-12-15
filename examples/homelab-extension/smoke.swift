// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import Foundation

private enum Failure: Error { case assertion(String) }

@MainActor
private final class Requests {
    var urls: [URL] = []
    var pending: [Int: CheckedContinuation<Data, Error>] = [:]
    func fetch(_ url: URL) async throws -> Data {
        let index = urls.count
        urls.append(url)
        return try await withCheckedThrowingContinuation { pending[index] = $0 }
    }
    func succeed(_ index: Int, _ json: String) { pending.removeValue(forKey: index)!.resume(returning: Data(json.utf8)) }
    func fail(_ index: Int) { pending.removeValue(forKey: index)!.resume(throwing: URLError(.badServerResponse)) }
}

@main
struct HomelabSmoke {
    @MainActor static var assertions = 0
    @MainActor static var commands: [String] = []
    @MainActor static func require(_ value: @autoclosure () throws -> Bool, _ message: String) throws {
        assertions += 1
        if try !value() { throw Failure.assertion(message) }
    }
    @MainActor static func settle(_ predicate: () -> Bool) async throws {
        for _ in 0..<10_000 {
            if predicate() { return }
            await Task.yield()
        }
        throw Failure.assertion("Async work did not settle")
    }
    @MainActor static func main() async throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        try decoding()
        try await lifecycle()
        try await layouts()
        try package()
        print("PASS: \(assertions) assertions")
    }

    @MainActor static func decoding() throws {
        let decode = JSONDecoder()
        let missing = try decode.decode(CurrentStats.self, from: Data(#"{"metrics":{"cpuPercent":null},"processCount":null,"future":true}"#.utf8))
        try require(missing.metrics?.cpuPercent == nil && missing.metrics?.diskPercent == nil && missing.processCount == nil, "null and absent metrics")
        try require(number(nil) == "—" && rate(nil) == "—" && number(0) == "0.0", "missing is not zero")
        try require(rate(2048) == "2.0 KiB/s" && rate(1_048_576) == "1.0 MiB/s", "binary network units")
        try require(memory(nil) == "—" && memory(0) == "0 B", "missing memory is not observed zero")
        try require(memory(512) == "512 B" && memory(1024) == "1.0 KiB" && memory(1_572_864) == "1.5 MiB"
                    && memory(1_073_741_824) == "1.0 GiB" && memory(1_099_511_627_776) == "1.0 TiB", "binary memory units")
        try require(memory(-1) == "—" && memory(.infinity) == "—" && memory(.nan) == "—", "invalid memory unavailable")
        let current = try decode.decode(CurrentStats.self, from: Data(#"{"fresh":true,"metrics":{"cpuPercent":18.4,"memoryPercent":62.1,"diskPercent":34.5,"networkReceiveBytesPerSecond":1200,"networkTransmitBytesPerSecond":450},"load":{"load1":[{"metric":"node_load1","labels":{"instance":"host"},"value":0.7}]},"processCount":237}"#.utf8))
        try require(current.metrics?.cpuPercent == 18.4 && current.load1 == 0.7 && current.processCount == 237, "exact current API shape")
        for readings in ["[]", "[{\"value\":null}]", "[{\"value\":1},{\"value\":2}]"] {
            let value = try decode.decode(CurrentStats.self, from: Data("{\"load\":{\"load1\":\(readings)}}".utf8))
            try require(value.load1 == nil, "no arbitrary load source or null-to-zero")
        }
        let serviceJSON = #"{"fresh":true,"deploymentDataFresh":true,"deployments":{"apps":[{"name":"web","status":"healthy","desiredReplicas":2,"availableReplicas":2,"memoryWorkingSetBytes":1572864,"availabilityDays":[{}]},{"name":"worker","status":"degraded","desiredReplicas":2,"availableReplicas":1,"memoryWorkingSetBytes":0},{"name":"off","status":"scaled-to-zero","memoryWorkingSetBytes":null}],"media":[{"name":"web","status":"down"},{"name":"unknown","status":"future-status"}]}}"#
        let stats = try decode.decode(ServiceStats.self, from: Data(serviceJSON.utf8))
        let summary = ServiceSummary(stats, fresh: true)
        try require(summary.count(.healthy) == 1 && summary.count(.degraded) == 1 && summary.count(.down) == 1 && summary.count(.scaledToZero) == 1 && summary.count(.unknown) == 1, "all statuses counted")
        try require(summary.exceptions.map(\.name) == ["media/web", "apps/worker", "media/unknown"], "exception-first namespace identity")
        try require(summary.rows.first { $0.name == "apps/web" }?.memoryWorkingSetBytes == 1_572_864
                    && summary.rows.first { $0.name == "apps/worker" }?.memoryWorkingSetBytes == 0, "row memory preserves observed bytes and zero")
        try require(summary.rows.first { $0.name == "apps/off" }?.memoryWorkingSetBytes == nil
                    && summary.rows.first { $0.name == "media/web" }?.memoryWorkingSetBytes == nil, "null and absent memory decode independently of readiness")
        let stale = ServiceSummary(stats, fresh: false)
        try require(!stale.known && stale.count(.healthy) == 0 && stale.count(.unknown) == 5 && stale.rows.allSatisfy { $0.desired == nil && $0.available == nil && $0.memoryWorkingSetBytes == nil }, "stale overrides every known status")
        let empty = try decode.decode(ServiceStats.self, from: Data(#"{"deploymentDataFresh":true,"deployments":{}}"#.utf8))
        try require(ServiceSummary(empty, fresh: true).known && !ServiceSummary(empty, fresh: false).known, "empty map is not false green")
        let null = try decode.decode(ServiceStats.self, from: Data(#"{"deployments":null}"#.utf8))
        try require(!ServiceSummary(null, fresh: true).known, "missing inventory unknown")
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        try require(recentEvaluation("2023-11-14T22:13:20Z", now: now), "RFC3339 timestamp")
        try require(recentEvaluation("2023-11-14T22:13:20.123Z", now: now), "fractional timestamp")
        try require(!recentEvaluation(nil, now: now) && !recentEvaluation("bad", now: now), "missing evaluation unknown")
        try require(!recentEvaluation("2023-11-14T22:13:20Z", now: now.addingTimeInterval(91)), "aged response stale")
        try require(!recentEvaluation("2023-11-14T22:13:20Z", now: now.addingTimeInterval(-31)), "future response unknown")
        for valid in ["https://stats.example", "https://stats.example/", "https://stats.example:8443"] {
            try require(validatedBaseURL(valid) != nil, "valid HTTPS origin")
        }
        for invalid in ["", "http://stats.example", "https://user:pass@stats.example", "https://user@stats.example", "https://stats.example?", "https://stats.example#", "https://stats.example/path", "https://", " https://stats.example", "https://stats.example:0", "https://stats.example:65536", "https://stats.example\\evil"] {
            try require(validatedBaseURL(invalid) == nil, "reject unsafe or ambiguous URL: \(invalid)")
        }
    }

    @MainActor static func lifecycle() async throws {
        let suite = "homelab-smoke-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let requests = Requests()
        let model = HomelabModel(defaults: defaults, fetch: requests.fetch)
        try require(model.baseURL.isEmpty && !model.polling, "initial URL unset")
        try require(!model.configure("http://bad") && model.baseURL.isEmpty, "invalid edit does not mutate settings")
        try require(model.configure("https://one.example"), "valid configuration")
        try require(!model.polling && requests.urls.isEmpty, "settings alone never poll")
        model.mount(); model.mount()
        try await settle { requests.urls.count == 2 }
        try require(model.mounts == 2 && model.polling && requests.pending.count == 2, "one pair across multiple mounts")
        try require(Set(requests.urls.map(\.path)) == ["/api/stats/current", "/api/stats/services"], "only approved independent routes")
        let timestamp = ISO8601DateFormatter().string(from: Date())
        let currentJSON = "{\"fresh\":true,\"updatedAt\":\"\(timestamp)\",\"metrics\":{\"cpuPercent\":10}}"
        let serviceJSON = "{\"fresh\":true,\"deploymentDataFresh\":true,\"updatedAt\":\"\(timestamp)\",\"deployments\":{}}"
        let currentIndex = requests.urls.firstIndex { $0.path.hasSuffix("current") }!
        let servicesIndex = 1 - currentIndex
        requests.succeed(currentIndex, currentJSON)
        try await settle { model.current != nil }
        try require(model.currentFresh(now: Date()) && model.services == nil, "current does not await services")
        requests.fail(servicesIndex)
        try await settle { model.servicesError != nil }
        try require(model.currentFresh(now: Date()) && !model.servicesFresh(now: Date()), "services failure independent")
        model.unmount()
        try require(model.polling && model.mounts == 1 && requests.urls.count == 2, "refcount and no overlapping polls")
        for (pause, resume) in [("lock", "unlock"), ("sleep", "wake"), ("session-inactive", "session-active")] {
            model.event(pause)
            try require(!model.polling, "pause on \(pause)")
            let offset = requests.urls.count
            model.event(resume)
            try await settle { requests.urls.count == offset + 2 }
            // Pausing after requests start must invalidate even transports that ignore cancellation.
            model.event(pause)
            requests.succeed(offset, currentJSON)
            requests.succeed(offset + 1, serviceJSON)
            model.event(resume)
            try await settle { requests.urls.count == offset + 4 }
            requests.succeed(offset + 2, requests.urls[offset + 2].path.hasSuffix("current") ? currentJSON : serviceJSON)
            requests.succeed(offset + 3, requests.urls[offset + 3].path.hasSuffix("current") ? currentJSON : serviceJSON)
            try await settle { model.services != nil && model.servicesError == nil }
        }
        try require(model.servicesFresh(now: Date()), "fresh empty deployment inventory is known")
        model.event("lock")
        var offset = requests.urls.count
        model.event("unlock")
        try await settle { requests.urls.count == offset + 2 }
        let populated = serviceJSON.replacingOccurrences(of: "\"deployments\":{}", with: "\"deployments\":{\"apps\":[{\"name\":\"web\",\"status\":\"healthy\",\"desiredReplicas\":1,\"availableReplicas\":1,\"memoryWorkingSetBytes\":1024}]}")
        for index in offset..<(offset + 2) {
            requests.succeed(index, requests.urls[index].path.hasSuffix("current") ? currentJSON : populated)
        }
        try await settle { model.services?.deployments?["apps"] != nil }
        try require(ServiceSummary(model.services, fresh: model.servicesFresh(now: Date())).rows.first?.memoryWorkingSetBytes == 1024, "fresh observed memory available")
        model.event("lock")
        offset = requests.urls.count
        model.event("unlock")
        try await settle { requests.urls.count == offset + 2 }
        for index in offset..<(offset + 2) {
            if requests.urls[index].path.hasSuffix("current") { requests.succeed(index, currentJSON) }
            else { requests.fail(index) }
        }
        try await settle { model.servicesError != nil }
        let unavailable = ServiceSummary(model.services, fresh: model.servicesFresh(now: Date()))
        try require(model.services?.deployments?["apps"]?.first?.memoryWorkingSetBytes == 1024
                    && unavailable.count(.unknown) == 1 && unavailable.rows.allSatisfy { $0.available == nil && $0.desired == nil && $0.memoryWorkingSetBytes == nil }, "unavailable retains snapshot but suppresses authoritative readiness and memory")
        model.event("lock"); model.event("sleep"); model.event("unlock")
        try require(!model.polling, "independent lifecycle gates")
        model.event("wake")
        let beforeChange = requests.urls.count
        try await settle { requests.urls.count == beforeChange + 2 }
        let old = requests.pending.keys.sorted()
        let generation = model.generation
        try require(model.configure("https://two.example"), "change endpoint")
        try require(model.current == nil && model.services == nil && model.generation > generation, "endpoint change resets both states")
        try await settle { requests.urls.count == beforeChange + 4 }
        for index in old { requests.succeed(index, currentJSON) }
        for _ in 0..<20 { await Task.yield() }
        try require(model.current == nil && model.services == nil, "old endpoint cannot overwrite new state")
        let new = requests.pending.keys.sorted()
        for index in new {
            requests.succeed(index, requests.urls[index].path.hasSuffix("current") ? "not-json" : serviceJSON)
        }
        try await settle { model.currentError != nil && model.services != nil }
        try require(model.servicesFresh(now: Date()) && !model.currentFresh(now: Date()), "malformed current independent from valid services")
        model.regularPage = .services
        model.unmount()
        try require(!model.polling && model.mounts == 0, "last mount stops requests")
        model.mount()
        try require(model.regularPage == .services, "regular selection survives visibility remount")
        let beforeStop = requests.urls.count
        try await settle { requests.urls.count == beforeStop + 2 }
        model.stop()
        let retainedCurrent = model.current?.metrics?.cpuPercent
        for index in requests.pending.keys.sorted() { requests.succeed(index, currentJSON) }
        for _ in 0..<20 { await Task.yield() }
        try require(!model.available && !model.polling && model.current?.metrics?.cpuPercent == retainedCurrent, "destroy silences pending completions")
        model.mount(); model.event("wake")
        try require(!model.polling && !model.configure(""), "retained model remains inert")
        let restored = HomelabModel(defaults: defaults, fetch: requests.fetch)
        try require(restored.baseURL == "https://two.example" && !restored.polling && restored.regularPage == .current, "persist only configuration, not payload or navigation")
        restored.stop()
    }

    @MainActor static func layouts() async throws {
        let suite = "homelab-layout-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let timestamp = ISO8601DateFormatter().string(from: Date())
        let model = HomelabModel(defaults: defaults, fetch: { url in
            let json = url.path.hasSuffix("current")
                ? "{\"updatedAt\":\"STAMP\",\"fresh\":true,\"metrics\":{\"cpuPercent\":16.6,\"memoryPercent\":53,\"diskPercent\":52.2,\"networkReceiveBytesPerSecond\":2048,\"networkTransmitBytesPerSecond\":4400},\"processCount\":302}"
                : "{\"updatedAt\":\"STAMP\",\"fresh\":true,\"deploymentDataFresh\":true,\"deployments\":{\"apps\":[{\"name\":\"worker\",\"status\":\"degraded\",\"desiredReplicas\":2,\"availableReplicas\":1,\"memoryWorkingSetBytes\":1572864},{\"name\":\"web\",\"status\":\"healthy\",\"desiredReplicas\":2,\"availableReplicas\":2,\"memoryWorkingSetBytes\":35756441},{\"name\":\"off\",\"status\":\"scaled-to-zero\",\"desiredReplicas\":0,\"availableReplicas\":0,\"memoryWorkingSetBytes\":null}],\"monitoring\":[{\"name\":\"api\",\"status\":\"healthy\",\"desiredReplicas\":1,\"availableReplicas\":1,\"memoryWorkingSetBytes\":0},{\"name\":\"prometheus\",\"status\":\"healthy\",\"desiredReplicas\":1,\"availableReplicas\":1,\"memoryWorkingSetBytes\":333447168}]}}"
            let response = url.host == "stale.example"
                ? json.replacingOccurrences(of: "\"deploymentDataFresh\":true", with: "\"deploymentDataFresh\":false")
                : json
            return Data(response.replacingOccurrences(of: "STAMP", with: timestamp).utf8)
        })
        model.configure("https://fixture.example")
        model.mount()
        try await settle { model.current != nil && model.services != nil }
        try require(model.currentFresh(now: Date()) && model.servicesFresh(now: Date()), "populated layout fixture")
        // Smoke-render every layout offscreen: bounded size and a successful draw, no pixel comparisons.
        for (label, presentation, page, width, height) in [
            ("regular", "regular", HomelabModel.RegularPage.current, 578, 132),
            ("services", "regular", .services, 578, 132),
            ("services-small", "regular", .services, 419, 100),
            ("compact", "compact", .current, 336, 132)
        ] {
            model.regularPage = page
            let json = "{\"presentation\":\"\(presentation)\",\"contentSize\":{\"width\":\(width),\"height\":\(height)}}"
            let context = json.withCString { TabContext.decode($0)! }
            let controller = HomelabController(model: model, context: context)
            let window = NSWindow(contentRect: NSRect(x: -10_000, y: -10_000, width: width, height: height),
                                  styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentViewController = controller
            window.orderBack(nil)
            // Offscreen SwiftUI hosting needs a moment of wall time before it has a size to draw.
            try await Task.sleep(for: .milliseconds(200))
            controller.view.layoutSubtreeIfNeeded()
            let bitmap = controller.view.bitmapImageRepForCachingDisplay(in: controller.view.bounds)!
            controller.view.cacheDisplay(in: controller.view.bounds, to: bitmap)
            try require(controller.model.regularPage == page, "selection survives fresh controller: \(label)")
            try require(controller.view.bounds.size == CGSize(width: width, height: height), "bounded \(label) render")
            window.close()
        }
        model.configure("https://stale.example")
        try await settle { model.services != nil && model.current != nil }
        try require(model.currentFresh(now: Date()) && !model.servicesFresh(now: Date()), "deployment freshness false overrides services fresh true")
        let staleSummary = ServiceSummary(model.services, fresh: model.servicesFresh(now: Date()))
        try require(staleSummary.count(.unknown) == 5 && staleSummary.count(.degraded) == 0 && !staleSummary.known
                    && staleSummary.rows.allSatisfy { $0.available == nil && $0.desired == nil && $0.memoryWorkingSetBytes == nil }, "API stale flag overrides known deployment status")
        model.stop()
    }

    @MainActor static func package() throws {
        guard CommandLine.arguments.count == 2,
              let bundle = Bundle(path: CommandLine.arguments[1]), let binary = bundle.executableURL,
              let handle = dlopen(binary.path, RTLD_NOW | RTLD_LOCAL) else { throw Failure.assertion("signed bundle load") }
        // Swift metadata cannot safely be unloaded; keep the image loaded until process exit.
        func symbol<T>(_ name: String, _: T.Type) throws -> T {
            guard let address = dlsym(handle, name) else { throw Failure.assertion("missing \(name)") }
            return unsafeBitCast(address, to: T.self)
        }
        typealias Create = @convention(c) (UnsafeMutableRawPointer?, BNExtensionCommand) -> UnsafeMutableRawPointer?
        typealias Destroy = @convention(c) (UnsafeMutableRawPointer) -> Void
        typealias Update = @convention(c) (UnsafeMutableRawPointer, UnsafePointer<UInt8>, Int) -> Void
        typealias Settings = @convention(c) (UnsafeMutableRawPointer) -> UnsafeMutableRawPointer?
        typealias Snapshot = @convention(c) (UnsafeMutableRawPointer) -> UnsafePointer<CChar>?
        typealias Factory = @convention(c) (UnsafeMutableRawPointer, UnsafePointer<CChar>, UnsafePointer<CChar>) -> UnsafeMutableRawPointer?
        let create = try symbol("bn_extension_create_v1", Create.self)
        let destroy = try symbol("bn_extension_destroy_v1", Destroy.self)
        let update = try symbol("bn_extension_update_v1", Update.self)
        let settings = try symbol("bn_extension_settings_v1", Settings.self)
        let snapshot = try symbol("bn_extension_tabs_v1", Snapshot.self)
        let factory = try symbol("bn_extension_tab_view_v2", Factory.self)
        let instance = create(nil, { _, name, _ in
            if let name { MainActor.assumeIsolated { HomelabSmoke.commands.append(String(cString: name)) } }
        })!
        try require(commands.isEmpty, "no callback during create")
        let publication = try JSONSerialization.jsonObject(with: Data(String(cString: snapshot(instance)!).utf8)) as! [String: Any]
        let tabs = publication["tabs"] as! [[String: Any]]
        try require(tabs.count == 1 && tabs[0]["presentations"] as? [String] == ["regular", "compact"], "one tab, both presentations")
        let bytes = Array("{}".utf8)
        bytes.withUnsafeBufferPointer { update(instance, $0.baseAddress!, $0.count); update(instance, $0.baseAddress!, $0.count) }
        try require(commands == ["presentation.artwork", "presentation.active"], "opt out once after create")
        let borrowed = settings(instance)!
        let settingsController = Unmanaged<NSViewController>.fromOpaque(borrowed).takeUnretainedValue()
        try require(settings(instance) == borrowed && settingsController.preferredContentSize.height > 0, "stable borrowed settings ownership")
        func mount(_ json: String, id: String = "homelab") -> NSViewController? {
            guard let pointer = id.withCString({ id in json.withCString { factory(instance, id, $0) } }) else { return nil }
            return Unmanaged<NSViewController>.fromOpaque(pointer).takeRetainedValue()
        }
        let regularJSON = #"{"presentation":"regular","displayID":null,"contentSize":{"width":578,"height":132}}"#
        let compactJSON = #"{"presentation":"compact","displayID":"display-b","contentSize":{"width":336,"height":132},"future":true}"#
        let regular = mount(regularJSON)!
        let compact = mount(compactJSON)!
        let remount = mount(regularJSON)!
        try require(regular !== compact && regular !== remount && regular.view !== remount.view, "fresh retained controllers every mount")
        try require(regular.view.identifier?.rawValue == "homelab-regular" && compact.view.identifier?.rawValue == "homelab-compact", "intentional native layouts")
        try require(regular.preferredContentSize == CGSize(width: 578, height: 132) && compact.preferredContentSize == CGSize(width: 336, height: 132), "actual v2 dimensions")
        let custom = mount(compactJSON.replacingOccurrences(of: "336", with: "319"))!
        try require(custom.preferredContentSize.width == 319, "nonstandard mount dimensions honored")
        for invalid in ["{}", regularJSON.replacingOccurrences(of: "578", with: "0"), compactJSON.replacingOccurrences(of: "compact", with: "unknown"), regularJSON.replacingOccurrences(of: "578", with: "1e999"), String(repeating: " ", count: 65_537)] {
            try require(mount(invalid) == nil, "invalid context rejected")
        }
        try require(mount(regularJSON, id: "missing") == nil, "unknown tab rejected")
        // Exercise actual source controller visibility with a model that cannot touch a network.
        let suite = "homelab-controller-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = HomelabModel(defaults: defaults, fetch: { _ in throw URLError(.cancelled) })
        let context = regularJSON.withCString { TabContext.decode($0)! }
        try autoreleasepool {
            let visible = HomelabController(model: model, context: context)
            visible.viewDidAppear(); visible.viewDidAppear()
            try require(model.mounts == 1, "idempotent controller visibility")
            visible.viewDidDisappear()
            try require(model.mounts == 0, "controller disappearance releases mount")
            visible.viewDidAppear()
            visible.viewDidDisappear()
        }
        try require(model.mounts == 0, "repeated controller mounts release visibility")
        model.stop()
        destroy(instance)
        for controller in [regular, compact, remount, custom, settingsController] {
            controller.view.frame = NSRect(origin: .zero, size: controller.preferredContentSize)
            controller.view.layoutSubtreeIfNeeded()
        }
        try require(commands == ["presentation.artwork", "presentation.active"], "retained native views safe without callbacks after destroy")
    }
}
