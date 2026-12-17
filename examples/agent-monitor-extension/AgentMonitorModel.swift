// SPDX-License-Identifier: GPL-3.0-only
// Main-actor state for the Agents tab. Hub events come in through receive/apply
// methods named after the SSE events; answers go out through `transport`.
import AppKit
import Combine

/// The one way answers leave this model: LiveHub POSTs /requests/{request_id}/responses.
@MainActor
protocol AnswerTransport: AnyObject {
    func submit(requestID: UUID, body: AnswerBody) async -> SubmitOutcome
}

/// What came back from POST /requests/{request_id}/responses.
enum SubmitOutcome: Equatable {
    /// 202.
    case accepted(responseID: UUID)
    /// 503 "agent delivery unavailable": accepted, then failed for good.
    case deliveryFailed(responseID: UUID)
    /// The hub did not accept it: 400, 401, 403, 404, 409, or 503 auth.
    case rejected(status: Int, error: String)
    /// No usable HTTP answer. It may or may not have been accepted.
    case unknown(String)
}

@MainActor
final class AgentMonitorModel: ObservableObject {
    enum Page { case sessions, needsInput }

    enum Connection: Equatable {
        case connecting
        case live(clientID: UUID)
        case offline(String)
        var label: String {
            switch self {
            case .connecting: "connecting…"
            case .live: "live"
            case .offline: "offline · stale"
            }
        }
    }

    /// Why nobody can answer a question any more, when this device did not answer it.
    enum ClosedReason: Equatable { case sessionMovedOn, sessionRemoved, hubRestarted, withdrawn }

    struct Question: Equatable, Identifiable {
        let request: InteractionRequest
        /// Alert for this one: `interaction_request` with notify:true, or a
        /// `notification` event (which arrives with no actions).
        let notify: Bool
        /// Local arrival time. The wire has no question timestamp.
        let receivedAt: Date
        /// The session has been seen in needs_input since the question arrived.
        var sawNeedsInput = false
        var closed: ClosedReason?
        var id: UUID { request.id }
    }

    struct Answer: Equatable {
        enum Phase: Equatable { case sending, accepted, delivered, failed, rejected(String), unconfirmed }
        let body: AnswerBody
        var phase = Phase.sending
        var responseID: UUID?
        /// Nothing later can change a settled answer. Unconfirmed can still be
        /// upgraded if a late status arrives.
        var isSettled: Bool {
            switch phase {
            case .delivered, .failed, .rejected: true
            case .sending, .accepted, .unconfirmed: false
            }
        }
    }

    /// One status per question, for the list, header and review panel.
    enum Status: Equatable {
        case open, notifyOnly, closed(ClosedReason), answer(Answer.Phase)
        var label: String {
            switch self {
            case .open: "unanswered"
            case .notifyOnly: "notify only"
            case .closed: "closed"
            case .answer(let phase):
                switch phase {
                case .sending: "sending"
                case .accepted: "accepted"
                case .delivered: "delivered"
                case .failed: "failed"
                case .rejected: "rejected"
                case .unconfirmed: "unconfirmed"
                }
            }
        }
    }

    struct SessionRow: Identifiable {
        let id: String
        let host: String
        let name: String
        let agent: String
        let state: HubSession.State
        let updatedAt: Date
    }

    // Lifetime and hub connection. `isAlive` goes false once on destroy.
    @Published private(set) var isAlive = true
    @Published private(set) var connection = Connection.connecting
    private var lastClientID: UUID?

    // sessions_snapshot inventory.
    @Published private(set) var hosts: [HubHost] = []
    private var revision: UInt64?
    // Separate from the visible inventory: stale sessions stay on screen offline,
    // but the first snapshot of each connection only establishes a baseline.
    private var completionBaseline: [String: HubSession.State]?
    @Published private(set) var agentFinished = false
    private var completionTask: Task<Void, Never>?
    private let completionWait: @MainActor () async throws -> Void

    // Questions newest first, keyed everywhere else by request ID.
    @Published private(set) var questions: [Question] = []
    @Published private(set) var answers: [UUID: Answer] = [:]
    @Published private(set) var drafts: [UUID: String] = [:]

    // Navigation.
    @Published private(set) var page = Page.sessions
    @Published private(set) var selectedID: UUID?
    @Published private(set) var highlight = 0
    /// Window whose Needs input pane should take keyboard focus once mounted.
    weak var optionsFocusWindow: NSWindow?

    var transport: (any AnswerTransport)?
    private let confirmationWait: @MainActor () async throws -> Void
    private let keepFinished: Int
    private var waits: [UUID: Task<Void, Never>] = [:]
    /// Bumped by clear/stop so work started earlier cannot land afterwards.
    private var generation = 0

    /// - confirmationWait: how long an accepted answer may wait for delivered/failed
    ///   before it is shown as unconfirmed.
    /// - keepFinished: answered/closed questions kept for review; older ones are dropped.
    /// - completionWait: how long the completion notification stays visible.
    init(confirmationWait: @escaping @MainActor () async throws -> Void = { try await Task.sleep(for: .seconds(30)) },
         keepFinished: Int = 10,
         completionWait: @escaping @MainActor () async throws -> Void = { try await Task.sleep(for: .seconds(5)) }) {
        self.completionWait = completionWait
        self.confirmationWait = confirmationWait
        self.keepFinished = keepFinished
    }

    // MARK: Derived state

    var sessions: [SessionRow] {
        hosts.flatMap { host in
            host.sessions.map { session in
                SessionRow(id: session.id, host: host.name,
                           name: session.summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? String(session.id.prefix(8)) : session.summary,
                           agent: session.agent, state: session.state, updatedAt: session.updated_at)
            }
        }
    }

    var selected: Question? { questions.first { $0.id == selectedID } }
    var draft: String { selectedID.flatMap { drafts[$0] } ?? "" }

    func status(of question: Question) -> Status {
        if let answer = answers[question.id] { return .answer(answer.phase) }
        if let reason = question.closed { return .closed(reason) }
        return question.request.optionCount == 0 ? .notifyOnly : .open
    }

    /// "agent · host" from the session inventory, or the session ID without one.
    func origin(of question: Question) -> String {
        guard let row = sessions.first(where: { $0.id == question.request.session_id }) else {
            return "session " + question.request.session_id.prefix(8)
        }
        return row.agent + " · " + row.host
    }

    var canAnswer: Bool {
        guard isAlive, case .live = connection else { return false }
        return selected.map { status(of: $0) == .open } == true
    }
    var canSend: Bool {
        canAnswer && selected?.request.replyActionID != nil && !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    /// A notify question is still waiting on a human. Drives the notch notification.
    var needsAttention: Bool {
        isAlive && questions.contains { question in
            guard question.notify else { return false }
            let status = status(of: question)
            return status == .open || status == .notifyOnly
        }
    }

    // MARK: Hub events

    func receiveConnected(_ event: ConnectedEvent) {
        guard isAlive else { return }
        var updated = questions
        if let lastClientID, lastClientID != event.client_id {
            // A new runtime client ID means the hub restarted and forgot every request.
            for index in updated.indices where updated[index].closed == nil && answers[updated[index].id] == nil {
                updated[index].closed = .hubRestarted
            }
        }
        if updated != questions { questions = updated }
        // Statuses sent while disconnected are never replayed.
        for (id, answer) in answers where answer.phase == .accepted { answers[id]?.phase = .unconfirmed }
        lastClientID = event.client_id
        revision = nil
        resetCompletion()
        connection = .live(clientID: event.client_id)
    }

    func connectionLost(_ reason: String) {
        guard isAlive else { return }
        resetCompletion()
        connection = .offline(reason)
        for (id, answer) in answers where answer.phase == .accepted { answers[id]?.phase = .unconfirmed }
    }

    func apply(_ snapshot: SessionsSnapshot) {
        guard isAlive else { return }
        if let revision, snapshot.revision <= revision { return }
        revision = snapshot.revision
        if case .live = connection {
            let current = snapshot.hosts.flatMap(\.sessions).reduce(into: [String: HubSession.State]()) { $0[$1.id] = $1.state }
            if let baseline = completionBaseline,
               current.contains(where: { $0.value == .idle && baseline[$0.key] == .working }) {
                showCompletion()
            }
            completionBaseline = current
        }
        hosts = snapshot.hosts
        updateLiveness()
    }

    func receive(_ event: InteractionRequestEvent) {
        add(Question(request: event.request, notify: event.notify, receivedAt: Date()))
    }

    /// The agent withdrew the question (answered locally). Unknown IDs are a no-op.
    /// Withdrawal only wins if no answer was accepted, so an unconfirmed one was not.
    func receive(_ event: RequestCancelledEvent) {
        guard let index = questions.firstIndex(where: { $0.id == event.request_id }),
              questions[index].closed == nil else { return }
        questions[index].closed = .withdrawn
        if answers[event.request_id]?.phase == .unconfirmed { answers[event.request_id] = nil }
        prune()
    }

    func receive(_ event: NotificationEvent) {
        let request = InteractionRequest(id: event.request_id, session_id: event.session_id, prompt: event.prompt, actions: [])
        add(Question(request: request, notify: true, receivedAt: Date()))
    }

    func receive(_ event: ResponseStatusEvent) {
        guard isAlive, var answer = answers[event.request_id], !answer.isSettled else { return }
        if let known = answer.responseID, known != event.response_id { return }
        answer.responseID = event.response_id
        switch event.status {
        case .accepted: if answer.phase == .sending { answer.phase = .accepted }
        case .delivered: answer.phase = .delivered
        case .failed: answer.phase = .failed
        }
        answers[event.request_id] = answer
        if answer.phase == .accepted { waitForConfirmation(event.request_id) }
    }

    // MARK: Navigation

    func navigate(_ page: Page) { guard isAlive else { return }; self.page = page }

    func select(_ id: UUID) {
        guard isAlive, id != selectedID, questions.contains(where: { $0.id == id }) else { return }
        selectedID = id
        highlight = 0
    }

    func highlightOption(_ index: Int) {
        guard isAlive, let selected, (0..<selected.request.optionCount).contains(index) else { return }
        highlight = index
    }

    func moveOption(_ delta: Int) {
        guard let selected else { return }
        highlightOption(max(0, min(selected.request.optionCount - 1, highlight + delta)))
    }

    func setDraft(_ text: String) {
        guard canAnswer, let selectedID else { return }
        drafts[selectedID] = text
    }

    // MARK: Answering

    @discardableResult
    func submitChoice(_ index: Int) -> Bool {
        guard canAnswer, let selected, selected.request.options.indices.contains(index) else { return false }
        let option = selected.request.options[index]
        return submit(AnswerBody(action_id: option.actionID, payload: .init(choice_id: option.choice.id)), to: selected.id)
    }

    @discardableResult
    func submitReply() -> Bool {
        guard canSend, let selected, let action = selected.request.replyActionID else { return false }
        return submit(AnswerBody(action_id: action, payload: .init(text: draft)), to: selected.id)
    }

    private func submit(_ body: AnswerBody, to id: UUID) -> Bool {
        guard let transport else { return false }
        // Recorded before the request goes out, so a second click cannot send again.
        answers[id] = Answer(body: body)
        let generation = self.generation
        Task { [weak self] in
            let outcome = await transport.submit(requestID: id, body: body)
            guard let self, self.isAlive, self.generation == generation else { return }
            self.apply(outcome, for: id)
        }
        return true
    }

    private func apply(_ outcome: SubmitOutcome, for id: UUID) {
        guard var answer = answers[id] else { return }
        // HTTP and SSE can arrive in either order; never move an answer backwards.
        switch outcome {
        case .accepted(let responseID):
            answer.responseID = answer.responseID ?? responseID
            if answer.phase == .sending { answer.phase = .accepted }
        case .deliveryFailed(let responseID):
            answer.responseID = answer.responseID ?? responseID
            if !answer.isSettled { answer.phase = .failed }
        case .rejected(let status, let error):
            if answer.phase == .sending { answer.phase = .rejected("HTTP \(status): \(error)") }
        case .unknown:
            if answer.phase == .sending { answer.phase = .unconfirmed }
        }
        answers[id] = answer
        if answer.phase == .accepted { waitForConfirmation(id) }
    }

    private func waitForConfirmation(_ id: UUID) {
        guard waits[id] == nil else { return }
        let generation = self.generation
        waits[id] = Task { [weak self, confirmationWait] in
            do { try await confirmationWait() } catch { return }
            guard let self, !Task.isCancelled, self.generation == generation else { return }
            self.waits[id] = nil
            if self.answers[id]?.phase == .accepted { self.answers[id]?.phase = .unconfirmed }
        }
    }

    private func showCompletion() {
        completionTask?.cancel()
        agentFinished = true
        completionTask = Task { [weak self, completionWait] in
            do { try await completionWait() } catch { return }
            guard let self, !Task.isCancelled else { return }
            self.agentFinished = false
            self.completionTask = nil
        }
    }

    private func resetCompletion() {
        completionTask?.cancel()
        completionTask = nil
        agentFinished = false
        completionBaseline = nil
    }

    // MARK: Lifecycle

    /// Forget everything received so far, as if newly connecting.
    func clear() {
        guard isAlive else { return }
        cancelWork()
        connection = .connecting
        lastClientID = nil
        revision = nil
        hosts = []
        questions = []
        answers = [:]
        drafts = [:]
        selectedID = nil
        highlight = 0
    }

    func stop() {
        cancelWork()
        transport = nil
        isAlive = false
        optionsFocusWindow = nil
    }

    private func cancelWork() {
        resetCompletion()
        generation += 1
        waits.values.forEach { $0.cancel() }
        waits.removeAll()
    }

    // MARK: Question bookkeeping

    private func add(_ question: Question) {
        guard isAlive, !questions.contains(where: { $0.id == question.id }) else { return }
        var question = question
        question.sawNeedsInput = sessionState(question.request.session_id) == .needsInput
        questions.insert(question, at: 0)
        if selectedID == nil { selectedID = question.id; highlight = 0 }
        prune()
    }

    private func sessionState(_ id: String) -> HubSession.State? {
        for host in hosts { if let session = host.sessions.first(where: { $0.id == id }) { return session.state } }
        return nil
    }

    /// Completion and removal cancel questions without a request_cancelled event.
    /// A session seen in needs_input that later leaves it, or disappears, means
    /// the question is over.
    /// A question that arrives before its needs_input snapshot is left alone.
    private func updateLiveness() {
        var updated = questions
        for index in updated.indices where updated[index].closed == nil && answers[updated[index].id] == nil {
            switch sessionState(updated[index].request.session_id) {
            case .needsInput?: updated[index].sawNeedsInput = true
            case nil: if updated[index].sawNeedsInput { updated[index].closed = .sessionRemoved }
            case _?: if updated[index].sawNeedsInput { updated[index].closed = .sessionMovedOn }
            }
        }
        if updated != questions { questions = updated }
        prune()
    }

    private func prune() {
        let finished = questions.filter { question in
            switch status(of: question) {
            case .open, .notifyOnly: false
            case .closed: true
            case .answer: answers[question.id]?.isSettled == true || answers[question.id]?.phase == .unconfirmed
            }
        }
        guard finished.count > keepFinished else { return }
        let dropped = Set(finished.suffix(finished.count - keepFinished).map(\.id))
        let selectedIndex = questions.firstIndex { $0.id == selectedID }
        questions.removeAll { dropped.contains($0.id) }
        for id in dropped { answers[id] = nil; drafts[id] = nil; waits.removeValue(forKey: id)?.cancel() }
        if let selectedID, dropped.contains(selectedID) {
            // Select whichever question now sits where the pruned one was.
            self.selectedID = questions.isEmpty ? nil : questions[min(selectedIndex ?? 0, questions.count - 1)].id
            highlight = 0
        }
    }
}

enum Age {
    static func text(since date: Date, now: Date = Date()) -> String {
        let seconds = max(0, Int(now.timeIntervalSince(date)))
        if seconds < 60 { return "now" }
        if seconds < 3600 { return "\(seconds / 60)m" }
        if seconds < 86_400 { return "\(seconds / 3600)h" }
        return "\(seconds / 86_400)d"
    }
}
