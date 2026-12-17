// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import Combine
import Security
import SwiftUI

/// One credential per canonical hub origin. Never saved to defaults or displayed.
enum HubKeychain {
    private static func query(_ hub: URL) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "org.example.boringnotch.agent-monitor",
         kSecAttrAccount as String: hub.absoluteString]
    }
    static func load(_ hub: URL) throws -> String? {
        var q = query(hub)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data, let text = String(data: data, encoding: .utf8) else { throw HubFailure.storage }
        return text
    }
    static func save(_ value: String, hub: URL) throws {
        var q = query(hub)
        q[kSecValueData as String] = Data(value.utf8)
        q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        guard SecItemAdd(q as CFDictionary, nil) == errSecSuccess else { throw HubFailure.storage }
    }
}

@MainActor
final class LiveHub: ObservableObject, AnswerTransport {
    @Published var url: String
    @Published private(set) var message = ""
    @Published private(set) var busy = false
    @Published private(set) var enrolled = false
    private weak var model: AgentMonitorModel?
    private var client: (any HubConnection)?
    private var task: Task<Void, Never>?
    private var enrollment: Task<Void, Never>?
    private var availabilityTask: Task<Void, Error>?
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []
    private var sleeping = false
    private var locked = true
    /// Bumped whenever the stream is replaced, so late events and replies from an
    /// older stream are ignored.
    private var generation = 0
    /// Failed connection attempts since the last `connected`.
    private var failures = 0
    private var stopped = false
    private var authStopped = false
    private var pendingCredential: (URL, String)?
    private let defaults: UserDefaults
    private let loadCredential: (URL) throws -> String?
    private let makeClient: (URL, String?) -> any HubConnection
    private let backoff: (Int) -> Duration
    private var available: Bool { !sleeping && !locked }

    init(model: AgentMonitorModel, defaults: UserDefaults = .standard,
         loadCredential: @escaping (URL) throws -> String? = HubKeychain.load,
         makeClient: @escaping (URL, String?) -> any HubConnection = { HubClient(base: $0, credential: $1) },
         backoff: @escaping (Int) -> Duration = { .seconds(1 << min($0, 5)) },  // 1, 2, 4 … 32 s
         observeSystem: Bool = true) {
        self.model = model
        self.defaults = defaults
        self.loadCredential = loadCredential
        self.makeClient = makeClient
        self.backoff = backoff
        url = defaults.string(forKey: "agentMonitor.hubURL") ?? "http://agents:8080"
        locked = Self.screenLocked()
        if observeSystem {
            observe(NSWorkspace.shared.notificationCenter, NSWorkspace.willSleepNotification) { $0.sleeping = true; $0.reportAvailability() }
            observe(NSWorkspace.shared.notificationCenter, NSWorkspace.didWakeNotification) { $0.didWake() }
            observe(DistributedNotificationCenter.default(), Notification.Name("com.apple.screenIsLocked")) { $0.locked = true; $0.reportAvailability() }
            observe(DistributedNotificationCenter.default(), Notification.Name("com.apple.screenIsUnlocked")) { $0.locked = false; $0.reportAvailability() }
        }
        reconnect()
    }

    private static func screenLocked() -> Bool {
        guard let info = CGSessionCopyCurrentDictionary() as? [String: Any] else { return true }
        return info["CGSSessionScreenIsLocked"] as? Bool ?? false
    }
    private func observe(_ center: NotificationCenter, _ name: Notification.Name, action: @escaping @MainActor @Sendable (LiveHub) -> Void) {
        let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { if let self, !self.stopped { action(self) } }
        }
        observers.append((center, token))
    }

    private func show(_ text: String) {
        message = text
        model?.connectionLost(text)
    }

    /// Full restart from settings: forget everything and connect to `url`.
    func reconnect() {
        guard !stopped, !busy else { return }
        disconnect()
        model?.clear()
        model?.transport = self
        message = ""
        enrolled = false
        authStopped = false
        do {
            let base = try HubClient.origin(url)
            url = base.absoluteString
            defaults.set(url, forKey: "agentMonitor.hubURL")
            guard let credential = try loadCredential(base) else { show("Not enrolled with this hub yet."); return }
            enrolled = true
            client = makeClient(base, credential)
            startStream()
        } catch { show(HubFailure.safe(error)) }
    }

    /// After sleep the stream can be dead without ever erroring (the hub sends no
    /// heartbeat), so replace it. Its `connected` re-reports availability.
    func didWake() {
        sleeping = false
        locked = Self.screenLocked()
        startStream()
    }

    /// (Re)starts the SSE loop on the current client. Retries forever with backoff;
    /// only a rejected credential stops it.
    private func startStream() {
        guard let client, !stopped, !authStopped else { return }
        task?.cancel()
        generation += 1
        failures = 0
        let generation = self.generation
        task = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    try await client.events { [weak self] event in
                        try await self?.receive(event, generation: generation)
                    }
                } catch {
                    guard let self, !Task.isCancelled, generation == self.generation else { return }
                    if self.authStopped || error as? HubFailure == .http(401) {
                        self.authStopped = true
                        self.show(HubFailure.http(401).message)
                        return
                    }
                    self.show(HubFailure.safe(error))
                    let delay = self.backoff(self.failures)
                    self.failures += 1
                    do { try await Task.sleep(for: delay) } catch { return }
                }
            }
        }
    }

    private func receive(_ event: HubEvent, generation: Int) async throws {
        guard !stopped, generation == self.generation, !Task.isCancelled else { throw CancellationError() }
        switch event {
        case .connected(let value):
            failures = 0
            model?.receiveConnected(value)
            locked = Self.screenLocked()
            message = "Connected."
            // Availability has no TTL on the hub, so report it on every connect.
            reportAvailability()
        case .snapshot(let value): model?.apply(value)
        case .notification(let value): model?.receive(value)
        case .interaction(let value): model?.receive(value)
        case .status(let value): model?.receive(value)
        case .cancelled(let value): model?.receive(value)
        }
    }

    private func reportAvailability() {
        guard let client, !stopped, !authStopped, case .live = model?.connection else { return }
        // Reports run in order, so a slow older report can't overwrite a newer one.
        let previous = availabilityTask
        let value = available
        let generation = self.generation
        availabilityTask = Task { [weak self] in
            _ = try? await previous?.value
            try Task.checkCancellation()
            guard let self, !self.stopped, !self.authStopped, generation == self.generation else { throw CancellationError() }
            do {
                try await client.availability(value)
                if generation == self.generation, case .live = self.model?.connection {
                    self.message = value ? "Connected; available." : "Connected; unavailable (locked or asleep)."
                }
            } catch {
                if generation == self.generation {
                    if error as? HubFailure == .http(401) { self.authStopped = true }
                    self.show(HubFailure.safe(error))
                    // Ends this stream; the loop reconnects (or stops on 401).
                    await client.stopEvents()
                }
                throw error
            }
        }
    }

    func enroll(name: String) {
        guard !busy, !stopped else { return }
        let base: URL
        do {
            base = try HubClient.origin(url)
            if let pendingCredential, pendingCredential.0 != base {
                message = "Finish saving the previous hub's credential first."
                return
            }
            guard try loadCredential(base) == nil else { message = "Already enrolled with this hub."; return }
        } catch { message = HubFailure.safe(error); return }
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { message = "Enter a device name."; return }
        disconnect()
        busy = true
        let client = HubClient(base: base)
        enrollment = Task { [weak self] in
            guard let self else { return }
            defer { self.busy = false; Task { await client.cancel() } }
            do {
                // After a Keychain failure the issued credential is still in memory:
                // save that instead of registering a second device.
                let credential: String
                if let pending = self.pendingCredential, pending.0 == base { credential = pending.1 }
                else { credential = try await client.enroll(name: name); self.pendingCredential = (base, credential) }
                try HubKeychain.save(credential, hub: base)
                self.pendingCredential = nil
                guard !self.stopped else { return }
                self.url = base.absoluteString
                self.busy = false
                self.reconnect()
            } catch {
                self.message = HubFailure.safe(error) + (self.pendingCredential == nil
                    ? " The hub may have registered it anyway; check before enrolling again."
                    : " Press Enroll to retry saving the credential.")
            }
        }
    }

    func submit(requestID: UUID, body: AnswerBody) async -> SubmitOutcome {
        guard let client, !stopped else { return .unknown("Not connected.") }
        let generation = self.generation
        let result = await client.answer(requestID: requestID, body: body)
        guard !stopped, generation == self.generation else { return result }
        if case .rejected(status: 401, error: _) = result {
            authStopped = true
            task?.cancel()
            show(HubFailure.http(401).message)
        }
        return result
    }

    private func disconnect() {
        generation += 1
        task?.cancel(); task = nil
        availabilityTask?.cancel(); availabilityTask = nil
        // Closing the stream is enough: the hub only routes to clients that are
        // both available and connected.
        if let client { Task { await client.cancel() } }
        client = nil
    }

    func stop() {
        stopped = true
        enrollment?.cancel()
        disconnect()
        observers.forEach { $0.0.removeObserver($0.1) }; observers.removeAll()
    }
}

@MainActor
struct HubSettings: View {
    @ObservedObject var hub: LiveHub
    @State private var name = "Boring Notch"
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 8) {
                GridRow {
                    Text("Hub URL")
                    // Return applies a changed URL immediately.
                    TextField("http://agents:8080", text: $hub.url)
                        .textFieldStyle(.roundedBorder).labelsHidden()
                        .onSubmit { hub.reconnect() }
                    Button("Reconnect") { hub.reconnect() }
                }
                if !hub.enrolled {
                    GridRow {
                        Text("Device name")
                        TextField("Boring Notch", text: $name).textFieldStyle(.roundedBorder).labelsHidden()
                        Button("Enroll") { hub.enroll(name: name) }
                    }
                }
            }
            if !hub.message.isEmpty {
                Text(hub.message).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            }
        }
        .disabled(hub.busy)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}
