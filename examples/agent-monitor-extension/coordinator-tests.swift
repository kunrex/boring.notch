// SPDX-License-Identifier: GPL-3.0-only
// LiveHub's connection lifecycle against a scripted connection (no network).
import Foundation

private struct CoordinatorFailure: Error { let message: String }
private func require(_ value: Bool, _ message: String) throws {
    if !value { throw CoordinatorFailure(message: message) }
}

private actor ControlledConnection: HubConnection {
    /// hold: connect and stay open. drop: connect, then end. fail: never connect.
    enum Stream { case hold, drop, fail }
    nonisolated let base: URL
    private let stream: Stream
    private(set) var streams = 0
    private(set) var reports: [Bool] = []
    private(set) var answering = false
    private var answerContinuation: CheckedContinuation<SubmitOutcome, Never>?
    init(_ base: URL, stream: Stream = .hold) { self.base = base; self.stream = stream }
    func availability(_ value: Bool) { reports.append(value) }
    func answer(requestID: UUID, body: AnswerBody) async -> SubmitOutcome {
        answering = true
        return await withCheckedContinuation { answerContinuation = $0 }
    }
    func rejectAnswer() {
        answerContinuation?.resume(returning: .rejected(status: 401, error: "fixture"))
        answerContinuation = nil
    }
    func events(_ receive: @Sendable (HubEvent) async throws -> Void) async throws {
        streams += 1
        if stream == .fail { throw HubFailure.http(503) }
        try await receive(.connected(ConnectedEvent(client_id: UUID())))
        if stream == .drop { throw HubFailure.disconnected }
        try await Task.sleep(for: .seconds(60))
    }
    func stopEvents() {}
    // Lets an in-flight answer still complete after its connection is replaced.
    func cancel() {}
}

@MainActor
private func eventually(_ message: String, _ predicate: () async -> Bool) async throws {
    for _ in 0..<200 {
        if await predicate() { return }
        try await Task.sleep(for: .milliseconds(5))
    }
    throw CoordinatorFailure(message: message)
}

@MainActor
func coordinatorTests() async throws {
    let domain = "AgentMonitorCoordinatorTests." + UUID().uuidString
    let defaults = UserDefaults(suiteName: domain)!
    defer { defaults.removePersistentDomain(forName: domain) }
    let base = URL(string: "http://coordinator.invalid")!
    defaults.set(base.absoluteString, forKey: "agentMonitor.hubURL")
    func hub(_ model: AgentMonitorModel, _ connections: [ControlledConnection], backoff: @escaping (Int) -> Duration = { _ in .milliseconds(1) }) -> LiveHub {
        var connections = connections
        return LiveHub(model: model, defaults: defaults, loadCredential: { _ in "test" },
                       makeClient: { _, _ in connections.count > 1 ? connections.removeFirst() : connections[0] },
                       backoff: backoff, observeSystem: false)
    }

    // A 401 answer from a replaced (or stopped) connection must not disconnect anything.
    for stopInstead in [false, true] {
        let old = ControlledConnection(base), replacement = ControlledConnection(base)
        let model = AgentMonitorModel()
        let live = hub(model, [old, replacement])
        try await eventually("initial connect") { await old.reports.count == 1 }
        let answer = Task { await live.submit(requestID: UUID(), body: AnswerBody(action_id: "reply", payload: .init(text: "test"))) }
        try await eventually("answer started") { await old.answering }
        if stopInstead {
            live.stop()
        } else {
            live.reconnect()
            try await eventually("replacement connected") { await replacement.reports.count == 1 && live.message.hasPrefix("Connected;") }
        }
        let message = live.message
        await old.rejectAnswer()
        _ = await answer.value
        try require(live.message == message, "late 401 from the old connection changed the status")
        if !stopInstead {
            guard case .live = model.connection else { throw CoordinatorFailure(message: "late 401 disconnected the replacement") }
            live.stop()
        }
    }

    // A successful connect resets the backoff, and reconnecting never gives up.
    var delays: [Int] = []
    let dropping = ControlledConnection(base, stream: .drop)
    let droppingModel = AgentMonitorModel()
    let droppingHub = hub(droppingModel, [dropping], backoff: { delays.append($0); return .milliseconds(1) })
    try await eventually("still reconnecting after 10 drops") { await dropping.streams >= 10 }
    try require(delays.allSatisfy { $0 == 0 }, "every connect resets the backoff")
    droppingHub.stop()

    delays = []
    let failing = ControlledConnection(base, stream: .fail)
    let failingModel = AgentMonitorModel()
    let failingHub = hub(failingModel, [failing], backoff: { delays.append($0); return .milliseconds(1) })
    try await eventually("keeps retrying a hub that never connects") { await failing.streams >= 4 }
    try require(Array(delays.prefix(3)) == [0, 1, 2], "each failed attempt backs off further")
    failingHub.stop()

    // Waking replaces the stream, which reconnects and re-reports availability.
    let holding = ControlledConnection(base)
    let holdingModel = AgentMonitorModel()
    let holdingHub = hub(holdingModel, [holding])
    try await eventually("connected") { await holding.reports.count == 1 }
    holdingHub.didWake()
    try await eventually("wake restarts the stream") {
        let (streams, reports) = (await holding.streams, await holding.reports.count)
        return streams == 2 && reports == 2
    }
    holdingHub.stop()

    print("PASS: coordinator: stale 401s ignored, backoff resets on connect, endless retry, restart on wake")
}
