// SPDX-License-Identifier: GPL-3.0-only
// Smoke test, run by smoke.sh: wire fixtures, model behaviour, the native
// Needs input pane, then the signed bundle through its C ABI.
import AppKit

private struct Failure: Error, CustomStringConvertible { let description: String }
private final class TestPanel: NSPanel { override var canBecomeKey: Bool { true } }

/// Returns `next` for every answer, optionally holding replies until `release()`.
@MainActor
private final class FakeTransport: AnswerTransport {
    var next = SubmitOutcome.accepted(responseID: UUID())
    var hold = false
    private(set) var sent: [(id: UUID, body: AnswerBody)] = []
    private var held: [CheckedContinuation<Void, Never>] = []
    func submit(requestID: UUID, body: AnswerBody) async -> SubmitOutcome {
        sent.append((requestID, body))
        if hold { await withCheckedContinuation { held.append($0) } }
        return next
    }
    func release() { held.forEach { $0.resume() }; held.removeAll() }
}

@main
struct Smoke {
    @MainActor static var checks = 0
    @MainActor static var commands: [String] = []
    static let renders = FileManager.default.temporaryDirectory.appendingPathComponent("agent-monitor-renders")

    @MainActor static func check(_ ok: Bool, _ what: String) throws {
        checks += 1
        if !ok { throw Failure(description: "FAILED: " + what) }
    }
    @MainActor static func settle(_ seconds: Double = 0.05) { RunLoop.current.run(until: Date().addingTimeInterval(seconds)) }
    @MainActor static func panel(_ width: CGFloat, _ height: CGFloat) -> NSWindow {
        let window = TestPanel(contentRect: NSRect(x: -10_000, y: -10_000, width: width, height: height), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        return window
    }
    @MainActor static func key(_ window: NSWindow, _ code: UInt16, _ text: String, modifiers: NSEvent.ModifierFlags = []) {
        window.sendEvent(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code)!)
    }
    @MainActor static func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
    @MainActor static func find(_ id: String, in view: NSView) -> NSView? { descendants(view).first { $0.identifier?.rawValue == id } }
    @MainActor static func render(_ view: NSView, _ name: String) throws {
        let image = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
        view.cacheDisplay(in: view.bounds, to: image)
        try image.representation(using: .png, properties: [:])!.write(to: renders.appendingPathComponent(name + ".png"))
    }

    @MainActor static func main() throws {
        NSSetUncaughtExceptionHandler { exception in
            fputs("UNCAUGHT: \(exception)\n", stderr)
            exit(1)
        }
        NSApplication.shared.setActivationPolicy(.prohibited)
        try FileManager.default.createDirectory(at: renders, withIntermediateDirectories: true)
        do {
            try wire()
            try model()
            try completion()
            try pane()
            try bundle()
        } catch {
            print(error); exit(1)
        }
        print("PASS: \(checks) checks. Renders: \(renders.path)")
    }

    // MARK: Wire fixtures match the client guide

    static let decoder = HubJSON.decoder()
    static func fixture<T: Decodable>(_ type: T.Type, _ json: String) throws -> T { try decoder.decode(type, from: Data(json.utf8)) }

    @MainActor static func wire() throws {
        let snapshot = try fixture(SessionsSnapshot.self, Fixtures.snapshot)
        let sessions = snapshot.hosts.flatMap(\.sessions)
        try check(snapshot.revision == 12 && snapshot.hosts.map(\.name) == ["homelab", "laptop", "workstation"], "hosts sorted by name")
        try check(snapshot.hosts.allSatisfy { host in host.sessions.allSatisfy { $0.host_id == host.id } && host.sessions.map(\.id) == host.sessions.map(\.id).sorted() }, "sessions grouped by host_id and sorted by ID")
        try check(Set(sessions.map(\.state.label)) == ["needs input", "working", "idle", "paused"], "every hub state, including needs_input and paused")
        let requests = try fixture([InteractionRequestEvent].self, Fixtures.interactionRequests)
        let notification = try fixture(NotificationEvent.self, Fixtures.notification)
        let ids = Set(sessions.map(\.id))
        try check(requests.allSatisfy { ids.contains($0.request.session_id) } && ids.contains(notification.session_id), "every question belongs to a session in the snapshot")
        try check(requests[1].request.actions[1].params == nil && requests[1].request.replyActionID == "reply", "action without params (hub omitempty)")
        _ = try fixture(ConnectedEvent.self, Fixtures.connected)

        let session = try fixture(HubSession.self, #"{"id":"s","host_id":"h","agent":"pi","state":"compacting","summary":"","updated_at":"2026-12-16T11:59:00.123456789Z","extra":1}"#)
        let base = try Date("2026-12-16T11:59:00Z", strategy: Date.ISO8601FormatStyle())
        try check(session.state == .other("compacting"), "unknown state kept instead of failing the snapshot")
        try check(abs(session.updated_at.timeIntervalSince(base) - 0.123) < 0.001, "Go nanosecond timestamp decodes")
        let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
        let body = String(data: try encoder.encode(AnswerBody(action_id: "pick", payload: .init(choice_id: "dev"))), encoding: .utf8)
        try check(body == #"{"action_id":"pick","payload":{"choice_id":"dev"}}"#, "answer body has only the offered IDs")
    }

    // MARK: Model

    /// A copy of `snapshot` with a new revision; nil removes the session.
    static func edited(_ snapshot: SessionsSnapshot, revision: UInt64, _ changes: [String: HubSession.State?]) -> SessionsSnapshot {
        SessionsSnapshot(revision: revision, hosts: snapshot.hosts.map { host in
            HubHost(id: host.id, name: host.name, sessions: host.sessions.compactMap { session in
                guard let change = changes[session.id] else { return session }
                return change.map { HubSession(id: session.id, host_id: session.host_id, agent: session.agent, state: $0, summary: session.summary, updated_at: session.updated_at) }
            })
        })
    }

    static func question(session: String, notify: Bool = false) -> InteractionRequestEvent {
        let choices = InteractionRequest.Action.Params(choices: [.init(id: "a", label: "A"), .init(id: "b", label: "B")])
        return InteractionRequestEvent(request: InteractionRequest(id: UUID(), session_id: session, prompt: "Question", actions: [.init(id: "pick", kind: "choose", params: choices)]), notify: notify)
    }

    @MainActor static func completion() throws {
        let snapshot = try fixture(SessionsSnapshot.self, Fixtures.snapshot)
        let id = snapshot.hosts.flatMap(\.sessions).first!.id
        var waits: [CheckedContinuation<Void, Never>] = []
        let model = AgentMonitorModel(completionWait: { await withCheckedContinuation { waits.append($0) } })
        let plugin = AgentsPlugin(context: nil, model: model) { _, command, _ in
            if let command { Smoke.commands.append(String(cString: command)) }
        }
        let pointer = Unmanaged.passUnretained(plugin).toOpaque()
        defer {
            plugin.stop()
            waits.forEach { $0.resume() }
            settle()
            commands.removeAll()
        }
        func apply(_ revision: UInt64, _ state: HubSession.State?) {
            model.apply(edited(snapshot, revision: revision, [id: state]))
            settle()
        }
        func view(_ activity: String, _ region: Int32) -> NSViewController? {
            activity.withCString { activity in
                activityViewAgents(pointer, activity, region, nil).map {
                    Unmanaged<NSViewController>.fromOpaque($0).takeRetainedValue()
                }
            }
        }
        func ids() throws -> [String] {
            let data = Data(String(cString: plugin.activitiesSnapshot()).utf8)
            let json = try JSONSerialization.jsonObject(with: data) as! [String: [[String: Any]]]
            return json["activities"]!.map { $0["id"] as! String }
        }
        let client = UUID()
        model.receiveConnected(ConnectedEvent(client_id: client))
        apply(1, .idle)
        try check(!model.agentFinished && waits.isEmpty, "initial idle is only a baseline")
        try check(view("agent-finished", 0) == nil, "inactive completion factory rejected")
        apply(2, .working)
        apply(2, .idle); apply(1, .idle)
        try check(!model.agentFinished && waits.isEmpty, "duplicate and stale snapshots cannot complete")
        commands.removeAll()
        apply(3, .idle)
        try check(model.agentFinished && waits.count == 1 && commands == ["activities.changed"], "accepted working to idle publishes completion")
        apply(3, .working); apply(2, .working); apply(3, .idle)
        try check(waits.count == 1 && commands == ["activities.changed"], "duplicate and stale snapshots do not restart an active timer")
        try check(try ids() == ["agent-finished"], "stable completion activity ID")
        for region: Int32 in [0, 1] {
            let controller = view("agent-finished", region)
            try check(controller != nil, "completion native factory region \(region)")
            if let controller {
                controller.view.frame = NSRect(x: 0, y: 0, width: region == 0 ? 7 : 100, height: 18)
                try render(controller.view, "agent-finished-\(region)")
            }
        }
        try check(view("agent-finished", 2) == nil && view("unknown", 0) == nil, "invalid activity factory requests rejected")
        model.receive(question(session: "not-in-inventory", notify: true)); settle()
        try check(try ids() == ["input-needed", "agent-finished"], "both activities coexist")
        try check(view("input-needed", 1) != nil, "existing input factory remains active")
        apply(4, .working); apply(5, .idle)
        try check(waits.count == 2, "next completion starts a fresh wait")
        waits.removeFirst().resume(); settle()
        try check(model.agentFinished, "cancelled old wait cannot expire retriggered notification")
        commands.removeAll()
        waits.removeFirst().resume(); settle()
        try check(!model.agentFinished && commands == ["activities.changed"], "injected expiry removes completion and publishes")
        try check(try ids() == ["input-needed"], "expiry preserves input activity")
        apply(6, .idle)
        apply(7, .needsInput); apply(8, .idle)
        apply(9, .paused); apply(10, .idle)
        apply(11, .other("compacting")); apply(12, .idle)
        apply(13, .working); apply(14, nil); apply(15, .idle)
        try check(!model.agentFinished && waits.isEmpty, "idle repeats, other transitions, removal and reappearance do not complete")
        apply(16, .working)
        model.connectionLost("test")
        apply(17, .idle)
        model.receiveConnected(ConnectedEvent(client_id: client))
        apply(1, .idle)
        try check(!model.agentFinished, "same-hub reconnect never compares stale pre-disconnect sessions")
        apply(2, .working)
        model.receiveConnected(ConnectedEvent(client_id: UUID()))
        apply(1, .idle)
        try check(!model.agentFinished, "new-hub reconnect establishes a fresh baseline")
        apply(2, .working); apply(3, .idle)
        model.connectionLost("test"); settle()
        try check(!model.agentFinished, "disconnect clears active completion")
        waits.removeFirst().resume(); settle()
        model.receiveConnected(ConnectedEvent(client_id: client))
        apply(1, .working); apply(2, .idle)
        model.clear(); settle()
        waits.removeFirst().resume(); settle()
        model.receiveConnected(ConnectedEvent(client_id: client))
        apply(1, .idle)
        try check(!model.agentFinished && !model.needsAttention, "clear cancels timer and baseline")
        apply(2, .working); apply(3, .idle)
        model.stop()
        waits.removeFirst().resume(); settle()
        apply(4, .working); apply(5, .idle)
        try check(!model.agentFinished && waits.isEmpty && view("agent-finished", 0) == nil, "stop cancels timer and rejects future completions")
    }

    @MainActor static func model() throws {
        let snapshot = try fixture(SessionsSnapshot.self, Fixtures.snapshot)
        let requests = try fixture([InteractionRequestEvent].self, Fixtures.interactionRequests)
        let (q1, q2) = (requests[0].request, requests[1].request)
        var waits: [CheckedContinuation<Void, Never>] = []
        func endWaits() { waits.forEach { $0.resume() }; waits.removeAll(); settle() }
        let transport = FakeTransport()
        let model = AgentMonitorModel(confirmationWait: { await withCheckedContinuation { waits.append($0) } })
        model.transport = transport

        try check(model.selected == nil && !model.canAnswer && !model.submitChoice(0) && !model.needsAttention, "empty model is safe")
        let client = UUID()
        model.receiveConnected(ConnectedEvent(client_id: client))
        model.apply(snapshot)
        requests.forEach(model.receive)
        model.receive(requests[0])
        try check(model.connection == .live(clientID: client), "connected")
        try check(model.questions.map(\.id) == [q2.id, q1.id] && model.selectedID == q1.id, "questions newest first, keyed by request ID, duplicates ignored, first arrival selected")
        try check(model.origin(of: model.questions[1]) == "claude · workstation", "origin joined from the session inventory")
        try check(model.needsAttention, "notify:true question raises attention")

        // Choice: sending, then SSE accepted + delivered arrive before the 202.
        transport.hold = true
        try check(model.submitChoice(1), "choice submitted")
        try check(model.answers[q1.id]?.phase == .sending && !model.canAnswer && !model.submitChoice(0), "sending blocks a second submit")
        settle()
        try check(transport.sent.count == 1 && transport.sent[0].id == q1.id && transport.sent[0].body == AnswerBody(action_id: "pick", payload: .init(choice_id: "stg")), "exact request, action and choice IDs, sent once")
        let r1 = UUID()
        model.receive(ResponseStatusEvent(request_id: q1.id, response_id: r1, status: .accepted))
        model.receive(ResponseStatusEvent(request_id: q1.id, response_id: r1, status: .delivered))
        transport.next = .accepted(responseID: r1); transport.release(); settle()
        try check(model.answers[q1.id]?.phase == .delivered && model.answers[q1.id]?.responseID == r1, "late 202 never moves delivered backwards")
        model.receive(ResponseStatusEvent(request_id: q1.id, response_id: r1, status: .failed))
        try check(model.answers[q1.id]?.phase == .delivered, "settled answer ignores later statuses")

        // Reply: 202, then no status until the wait ends, then a late delivered.
        transport.hold = false
        model.select(q2.id)
        model.setDraft(" \n ")
        try check(!model.canSend && !model.submitReply(), "whitespace-only reply refused")
        model.setDraft("  keep it\n")
        let r2 = UUID(); transport.next = .accepted(responseID: r2)
        try check(model.submitReply(), "reply submitted"); settle()
        try check(transport.sent.last?.body == AnswerBody(action_id: "reply", payload: .init(text: "  keep it\n")), "reply sent exactly as typed")
        try check(model.answers[q2.id]?.phase == .accepted && !model.needsAttention, "202 accepts; answered notify question clears attention")
        endWaits()
        try check(model.answers[q2.id]?.phase == .unconfirmed, "no status before the wait ends: unconfirmed")
        model.receive(ResponseStatusEvent(request_id: q2.id, response_id: UUID(), status: .delivered))
        try check(model.answers[q2.id]?.phase == .unconfirmed, "status for a different response ID ignored")
        model.receive(ResponseStatusEvent(request_id: q2.id, response_id: r2, status: .delivered))
        try check(model.answers[q2.id]?.phase == .delivered, "late delivered upgrades unconfirmed")

        // Every POST outcome.
        let r3 = UUID()
        let outcomes: [(SubmitOutcome, AgentMonitorModel.Answer.Phase)] = [
            (.rejected(status: 409, error: "request no longer pending"), .rejected("HTTP 409: request no longer pending")),
            (.deliveryFailed(responseID: r3), .failed),
            (.unknown("timed out"), .unconfirmed),
        ]
        for (outcome, phase) in outcomes {
            let event = question(session: "not-in-inventory")
            model.receive(event); model.select(event.request.id)
            transport.next = outcome
            model.submitChoice(0); settle()
            try check(model.answers[event.request.id]?.phase == phase, "POST outcome \(outcome) shows \(phase)")
        }

        // Staleness from the inventory.
        let notification = try fixture(NotificationEvent.self, Fixtures.notification)
        model.receive(notification)
        let notified = model.questions.first!
        try check(model.status(of: notified) == .notifyOnly && model.needsAttention, "notification event: alerts, not answerable")
        model.apply(edited(snapshot, revision: 12, [notification.session_id: .working]))
        try check(model.status(of: model.questions.first!) == .notifyOnly, "snapshot with an old revision ignored")
        model.apply(edited(snapshot, revision: 13, [notification.session_id: .working]))
        try check(model.status(of: model.questions.first!) == .closed(.sessionMovedOn) && !model.needsAttention, "session left needs_input: closed, attention cleared")

        let early = question(session: "d450ab28-4e7c-4a1b-b9d6-2c8f3e1a7b65")
        model.receive(early)
        model.apply(edited(snapshot, revision: 14, [notification.session_id: .working]))
        try check(model.status(of: model.questions.first!) == .open, "question that arrives before its needs_input snapshot stays open")
        model.apply(edited(snapshot, revision: 15, ["d450ab28-4e7c-4a1b-b9d6-2c8f3e1a7b65": .needsInput]))
        model.apply(edited(snapshot, revision: 16, ["d450ab28-4e7c-4a1b-b9d6-2c8f3e1a7b65": nil]))
        try check(model.status(of: model.questions.first!) == .closed(.sessionRemoved), "session removed: closed")

        // Withdrawn by the agent: closed at once; unknown or repeated IDs are no-ops.
        let withdrawn = question(session: "not-in-inventory", notify: true)
        model.receive(withdrawn)
        let cancel = try fixture(RequestCancelledEvent.self, #"{"request_id":"\#(withdrawn.request.id.uuidString.lowercased())","session_id":"8f14e45f-ceea-467a-a8a4-9e2d5c1f0b37"}"#)
        model.receive(cancel); model.receive(cancel)
        model.receive(RequestCancelledEvent(request_id: UUID(), session_id: "x"))
        try check(model.status(of: model.questions.first!) == .closed(.withdrawn) && !model.needsAttention, "request_cancelled closes the question and clears attention")

        // Reconnects.
        let pending = question(session: "not-in-inventory")
        model.receive(pending); model.select(pending.request.id)
        transport.next = .accepted(responseID: UUID())
        model.submitChoice(0); settle()
        let open = question(session: "not-in-inventory")
        model.receive(open)
        model.select(open.request.id)
        model.connectionLost("test disconnect")
        try check(!model.canAnswer && !model.submitChoice(0), "stale offline questions cannot be submitted")
        try check(model.answers[pending.request.id]?.phase == .unconfirmed, "disconnect immediately makes accepted answers unconfirmed")
        model.receiveConnected(ConnectedEvent(client_id: client))
        try check(model.answers[pending.request.id]?.phase == .unconfirmed, "reconnect: accepted answers can't get their status any more")
        model.apply(edited(snapshot, revision: 1, [:]))
        try check(model.hosts.count == 3 && model.status(of: model.questions.first!) == .open, "revision resets on connected; same hub keeps questions open")
        model.receiveConnected(ConnectedEvent(client_id: UUID()))
        try check(model.status(of: model.questions.first!) == .closed(.hubRestarted), "new client ID: hub restarted, open questions closed")

        model.stop()
        model.receive(question(session: "x")); model.navigate(.needsInput)
        try check(!model.isAlive && model.transport == nil && model.page == .sessions && !model.needsAttention, "stopped model ignores everything")
        endWaits()
    }

    // MARK: Native pane

    @MainActor static func pane() throws {
        let snapshot = try fixture(SessionsSnapshot.self, Fixtures.snapshot)
        let requests = try fixture([InteractionRequestEvent].self, Fixtures.interactionRequests)
        let transport = FakeTransport()
        // keepFinished 0: a settled question disappears on the next event, which
        // shifts every older question up one position.
        let model = AgentMonitorModel(keepFinished: 0)
        model.transport = transport
        let pane = NeedsInputPane(model: model, compact: false)
        let window = panel(578, 132)
        window.contentView = pane
        window.orderFrontRegardless(); window.makeKey()
        settle()
        try check(find("option-0", in: pane) == nil, "empty pane mounts with nothing to show")

        model.receiveConnected(ConnectedEvent(client_id: UUID()))
        model.apply(snapshot)
        requests.forEach(model.receive)
        settle()
        func optionText(_ index: Int) -> String? { (find("option-\(index)", in: pane) as? OptionRow)?.label.stringValue }
        try check(optionText(0)?.contains("Development") == true, "first question's options rendered")
        let list = pane.questions.documentView!
        try check(list.subviews.count == 2 && abs(pane.questions.frame.width / pane.bounds.width - 0.3) < 0.001, "30% list with one row per question")
        try check(abs(pane.prompt.frame.height - pane.options.frame.height) < 0.01, "prompt and options split 50/50")
        try render(pane, "pane-open")

        // Keyboard: Down then Enter submits the highlighted choice.
        pane.options.focus()
        key(window, 125, "\u{F701}"); key(window, 36, "\r"); settle()
        let r1 = transport.sent.last
        try check(r1?.id == requests[0].request.id && r1?.body.payload.choice_id == "stg", "arrow + Enter submits the highlighted choice")
        try check((find("answer-review", in: pane) as? NSTextField)?.stringValue.contains("Staging") == true, "review shows the submitted answer")
        try render(pane, "pane-accepted")

        // Settle Q1, then a new question prunes it: Q2 moves to Q1's old position.
        if case .accepted(let id) = transport.next {
            model.receive(ResponseStatusEvent(request_id: requests[0].request.id, response_id: id, status: .delivered))
        }
        let newcomer = question(session: "not-in-inventory")
        model.receive(newcomer)
        settle()
        try check(model.questions.map(\.id) == [newcomer.request.id, requests[1].request.id] && model.selectedID == requests[1].request.id, "newcomer on top; pruned selection falls to the question now in its row")
        try check(optionText(0)?.contains("cloudflared-tunnel-token") == true && list.subviews.count == 2, "options rebuilt for the question now at that position, not left stale")

        // Reply via the native editor and Send.
        pane.options.focus()
        key(window, 48, "\t")
        try check(window.firstResponder === pane.reply, "Tab moves into the reply editor")
        key(window, 0, "a"); key(window, 36, "\r"); key(window, 11, "b")
        try check(pane.reply.string == "a\nb" && model.draft == "a\nb", "Return inserts a newline, never submits")
        let send = find("send-reply", in: pane) as! NSButton
        settle()
        try check(send.isEnabled, "Send enabled by a nonblank draft")
        send.performClick(nil); settle()
        try check(transport.sent.last?.body == AnswerBody(action_id: "reply", payload: .init(text: "a\nb")), "Send submits the typed reply")
        try check(!send.isEnabled && pane.reply.isHidden, "answered: editor gone, Send disabled")
        try render(pane, "pane-reply-accepted")

        model.stop(); settle()
        try check(!pane.options.inputEnabled && !pane.reply.isEditable, "stopped model disables the pane")
        window.contentView = nil
    }

    // MARK: Signed bundle through the C ABI

    @MainActor static func bundle() throws {
        guard CommandLine.arguments.count == 2, let bundle = Bundle(path: CommandLine.arguments[1]),
              let binary = bundle.executableURL, let handle = dlopen(binary.path, RTLD_NOW | RTLD_LOCAL) else {
            throw Failure(description: "FAILED: dlopen the signed bundle")
        }
        // Never dlclose a Swift image: its metadata can outlive the views.
        func symbol<T>(_ name: String, _: T.Type) throws -> T {
            guard let pointer = dlsym(handle, name) else { throw Failure(description: "FAILED: missing export \(name)") }
            return unsafeBitCast(pointer, to: T.self)
        }
        typealias Command = @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<CChar>?, Double) -> Void
        typealias Snapshot = @convention(c) (UnsafeMutableRawPointer) -> UnsafePointer<CChar>?
        let create = try symbol("bn_extension_create_v1", (@convention(c) (UnsafeMutableRawPointer?, Command) -> UnsafeMutableRawPointer?).self)
        let destroy = try symbol("bn_extension_destroy_v1", (@convention(c) (UnsafeMutableRawPointer) -> Void).self)
        let update = try symbol("bn_extension_update_v1", (@convention(c) (UnsafeMutableRawPointer, UnsafePointer<UInt8>, Int) -> Void).self)
        let settings = try symbol("bn_extension_settings_v1", (@convention(c) (UnsafeMutableRawPointer) -> UnsafeMutableRawPointer?).self)
        let tabs = try symbol("bn_extension_tabs_v1", Snapshot.self)
        let activities = try symbol("bn_extension_activities_v1", Snapshot.self)
        let tabView = try symbol("bn_extension_tab_view_v2", (@convention(c) (UnsafeMutableRawPointer, UnsafePointer<CChar>, UnsafePointer<CChar>) -> UnsafeMutableRawPointer?).self)
        let activityView = try symbol("bn_extension_activity_view_v1", (@convention(c) (UnsafeMutableRawPointer, UnsafePointer<CChar>, Int32, UnsafePointer<CChar>?) -> UnsafeMutableRawPointer?).self)

        // A hub that cannot exist, for this process only: no Keychain item matches it,
        // so the extension stays offline and never touches the network or saved settings.
        let hubURL = "http://agent-monitor-smoke.invalid"
        UserDefaults.standard.setVolatileDomain(["agentMonitor.hubURL": hubURL], forName: UserDefaults.argumentDomain)
        let instance = create(nil) { _, name, _ in
            if let name { MainActor.assumeIsolated { Smoke.commands.append(String(cString: name)) } }
        }!
        func json(_ pointer: UnsafePointer<CChar>?) -> [String: Any] {
            try! JSONSerialization.jsonObject(with: Data(String(cString: pointer!).utf8)) as! [String: Any]
        }
        func controller(_ pointer: UnsafeMutableRawPointer?) -> NSViewController? {
            pointer.map { Unmanaged<NSViewController>.fromOpaque($0).takeRetainedValue() }
        }
        try check(commands.isEmpty, "create calls nothing back")
        let tab = (json(tabs(instance))["tabs"] as! [[String: Any]])[0]
        try check(tab["id"] as? String == "agents" && tab["presentations"] as? [String] == ["regular", "compact"], "Agents tab in both presentations")
        let bytes = Array("{}".utf8)
        bytes.withUnsafeBufferPointer { update(instance, $0.baseAddress!, $0.count); update(instance, $0.baseAddress!, $0.count) }
        try check(commands == ["presentation.artwork", "presentation.active"], "media opt-out once on first update")
        commands.removeAll()

        // Settings: borrowed controller, same one every time, editable URL field.
        let settingsPointer = settings(instance)!
        try check(settings(instance) == settingsPointer, "settings controller is cached")
        let settingsController = Unmanaged<NSViewController>.fromOpaque(settingsPointer).takeUnretainedValue()
        let settingsWindow = panel(492, settingsController.preferredContentSize.height)
        settingsWindow.contentViewController = settingsController; settingsWindow.orderBack(nil); settle(0.2)
        let fields = descendants(settingsController.view).compactMap { $0 as? NSTextField }.filter(\.isEditable)
        try check(fields.contains { $0.stringValue == hubURL }, "hub URL is an editable field")
        try check(fields.count == 2, "not enrolled: device name field shown too")
        // Offscreen renders have no window background; add one so white text shows.
        settingsController.view.wantsLayer = true
        settingsController.view.layer?.backgroundColor = NSColor(white: 0.14, alpha: 1).cgColor
        try render(settingsController.view, "settings-not-enrolled")
        settingsWindow.contentViewController = nil

        // Nothing waiting: no notch notification.
        try check((json(activities(instance))["activities"] as! [Any]).isEmpty, "no questions, no activity")
        try check("input-needed".withCString { activityView(instance, $0, 0, nil) } == nil, "no activity view without a question")

        // Tabs in both presentations.
        func context(_ mode: String, _ width: Int, _ height: Int) -> String {
            #"{"presentation":"\#(mode)","displayID":null,"contentSize":{"width":\#(width),"height":\#(height)},"future":true}"#
        }
        func mount(_ context: String) -> NSViewController? { controller("agents".withCString { id in context.withCString { tabView(instance, id, $0) } }) }
        for invalid in ["{}", context("unknown", 578, 132), context("regular", 0, 132), context("regular", 578, -1)] {
            try check(mount(invalid) == nil, "invalid tab context rejected: \(invalid)")
        }
        var mounted: [(NSViewController, NSWindow)] = []
        for (mode, width) in [("regular", 578), ("compact", 336)] {
            let view = mount(context(mode, width, 132))!
            let window = panel(CGFloat(width), 132)
            window.contentViewController = view; window.orderFrontRegardless(); window.makeKey(); settle(0.2)
            try check(view.view.identifier?.rawValue == "agents-" + mode, "\(mode) layout")
            // The page lives in the shared model, so pick it explicitly per mount.
            let navigation = descendants(view.view).compactMap { $0 as? NSSegmentedControl }.first!
            func show(_ segment: Int) {
                navigation.selectedSegment = segment
                NSApp.sendAction(navigation.action!, to: navigation.target, from: navigation); settle(0.2)
            }
            show(0)
            try check(find("needs-input", in: view.view) == nil, "\(mode): Sessions shown")
            try render(view.view, "sessions-\(mode)")
            show(1)
            try check(navigation.selectedSegment == 1 && find("needs-input", in: view.view) == nil, "\(mode): no questions shows the placeholder, not the pane")
            try render(view.view, "needs-input-\(mode)")
            mounted.append((view, window))
        }

        destroy(instance)
        settle(0.2)
        // Bundle classes are not this module's classes: inspect through AppKit only.
        let (regular, window) = mounted[0]
        window.makeFirstResponder(regular.view)
        key(window, 125, "\u{F701}"); key(window, 36, "\r"); settle(0.2)
        try check(commands.isEmpty, "views outlive destroy, silent")
        for (_, window) in mounted { window.contentViewController = nil }
    }
}
