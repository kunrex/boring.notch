// SPDX-License-Identifier: GPL-3.0-only
import Foundation

private struct TestFailure: Error { let message: String }
private func check(_ value: Bool, _ message: String) throws {
    guard value else { throw TestFailure(message: message) }
}
private actor Events {
    var values: [HubEvent] = []
    func append(_ event: HubEvent) { values.append(event) }
    var count: Int { values.count }
    func verify() throws {
        try check(values.count == 4, "all complete events received")
        guard case .snapshot(let snapshot) = values[1], case .interaction(let interaction) = values[2],
              case .status(let status) = values[3] else { throw TestFailure(message: "wrong events") }
        try check(snapshot.revision == UInt64.max && snapshot.hosts.isEmpty, "lossless revision")
        try check(interaction.request.prompt == "Café?" && interaction.notify, "fragmented UTF-8")
        try check(status.status == .delivered, "status decoding")
    }
}

@main
struct NetworkTests {
    static func main() async throws {
        try parser()
        let base = URL(string: CommandLine.arguments[1])!
        let registration = HubClient(base: base)
        let token = try await registration.enroll(name: "fixture")
        try check(token == "11111111-1111-4111-8111-111111111111", "enrollment credential")
        await registration.cancel()
        let client = HubClient(base: base, credential: token)
        try await client.availability(true)
        try await client.availability(false)
        let events = Events()
        do { try await client.events { await events.append($0) }; throw TestFailure(message: "EOF should reconnect") }
        catch let failure as TestFailure { throw failure }
        catch { try check(error as? HubFailure == .disconnected, "end of stream reported as a disconnect") }
        try await events.verify()
        let request = UUID(uuidString: "22222222-2222-4222-8222-222222222222")!
        let response = UUID(uuidString: "33333333-3333-4333-8333-333333333333")!
        let body = AnswerBody(action_id: "reply", payload: .init(text: " keep whitespace "))
        let accepted = await client.answer(requestID: request, body: body)
        try check(accepted == .accepted(responseID: response), "202 accepted, not delivered")
        await client.cancel()
        for (credential, code) in [("validation", 400), ("unauthorized", 401), ("forbidden", 403), ("missing", 404), ("conflict", 409), ("authdb", 503)] {
            let client = HubClient(base: base, credential: credential)
            let outcome = await client.answer(requestID: request, body: body)
            guard case .rejected(let status, let error) = outcome else { throw TestFailure(message: "expected rejection \(code)") }
            try check(status == code && !error.contains("private") && !error.contains("secret"), "safe HTTP rejection \(code)")
            await client.cancel()
        }
        let failed = HubClient(base: base, credential: "failed")
        let failure = await failed.answer(requestID: request, body: body)
        try check(failure == .deliveryFailed(responseID: response), "terminal 503 preserves response ID")
        await failed.cancel()
        let uncertain = HubClient(base: base, credential: "uncertain")
        guard case .unknown = await uncertain.answer(requestID: request, body: body) else { throw TestFailure(message: "unrecognized 503 is uncertain") }
        await uncertain.cancel()
        for (credential, expected) in [("unauthorized", HubFailure.http(401)), ("redirect", .http(302))] {
            let client = HubClient(base: base, credential: credential)
            do { try await client.events { _ in }; throw TestFailure(message: "expected stream failure") }
            catch let failure as TestFailure { throw failure }
            catch { try check(error as? HubFailure == expected, "SSE HTTP status") }
            await client.cancel()
        }
        let malformed = HubClient(base: base, credential: "malformed")
        do { try await malformed.events { _ in throw TestFailure(message: "malformed event reached UI") }; throw TestFailure(message: "expected decoding failure") }
        catch let failure as TestFailure { throw failure }
        catch { /* strict decoding */ }
        await malformed.cancel()
        let idle = HubClient(base: base, credential: "idle")
        let idleEvents = Events()
        let stream = Task { try await idle.events { await idleEvents.append($0) } }
        for _ in 0..<100 {
            if await idleEvents.count == 1 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try check(await idleEvents.count == 1, "event delivered incrementally before EOF")
        let start = Date()
        stream.cancel()
        await idle.cancel()
        do { try await stream.value; throw TestFailure(message: "cancellation should stop stream") }
        catch let failure as TestFailure { throw failure }
        catch { try check(Date().timeIntervalSince(start) < 1, "prompt stream cancellation") }
        let recovering = HubClient(base: base, credential: "idle")
        let recoveryEvents = Events()
        let interrupted = Task { try await recovering.events { await recoveryEvents.append($0) } }
        for _ in 0..<100 {
            if await recoveryEvents.count == 1 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try check(await recoveryEvents.count == 1, "recovery stream attached")
        await recovering.stopEvents()
        do { try await interrupted.value; throw TestFailure(message: "stream interruption should fail") }
        catch let failure as TestFailure { throw failure }
        catch { }
        try await recovering.availability(true) // stopping SSE must not poison future reconnect HTTP
        await recovering.cancel()
        // Bytes arrive every 100 ms: an inactivity-only timeout would succeed.
        let slow = HubClient(base: base, credential: "slow-drip", mutationTimeout: 0.4)
        let deadlineStart = Date()
        do {
            try await slow.availability(true)
            throw TestFailure(message: "slow-drip mutation exceeded total deadline")
        } catch let failure as TestFailure { throw failure }
        catch {
            try check((error as? URLError)?.code == .timedOut, "resource deadline reports timeout")
            try check(Date().timeIntervalSince(deadlineStart) < 1.4, "mutation has a total deadline")
        }
        await slow.cancel()
        try await coordinatorTests()
        let (statsData, _) = try await URLSession.shared.data(from: base.appendingPathComponent("stats"))
        let stats = try JSONSerialization.jsonObject(with: statsData) as! [[String: Any]]
        try check(stats.filter { $0["path"] as? String == "/clients/register" }.count == 1, "one enrollment only")
        try check(stats.filter { $0["path"] as? String == "/redirect-target" }.isEmpty, "redirect not followed")
        let answers = stats.filter { ($0["path"] as? String)?.hasSuffix("/responses") == true }
        try check(answers.count == 9, "each answer sent exactly once, no retries")
        print("PASS: HTTP/SSE integration (enrollment, availability, answers, fragmentation, cancellation, auth, redirects)")
    }

    static func parser() throws {
        let connected = "event: connected\ndata: {\"client_id\":\"44444444-4444-4444-8444-444444444444\"}\n\n"
        for newline in ["\n", "\r\n", "\r"] {
            var parser = HubSSEParser()
            var count = 0
            for byte in connected.replacingOccurrences(of: "\n", with: newline).utf8 {
                if let event = try parser.feed(byte) {
                    guard case .connected = event else { throw TestFailure(message: "wrong parsed event") }
                    count += 1
                }
            }
            try check(count == 1, "all SSE line endings")
        }
        var cancelled = HubSSEParser(), withdrawn: HubEvent?
        for byte in "event: request_cancelled\ndata: {\"request_id\":\"44444444-4444-4444-8444-444444444444\",\"session_id\":\"55555555-5555-4555-8555-555555555555\"}\n\n".utf8 {
            if let event = try cancelled.feed(byte) { withdrawn = event }
        }
        guard case .cancelled? = withdrawn else { throw TestFailure(message: "request_cancelled not parsed") }
        for bad in ["event: connected\ndata: {}\n\n", "event: unknown\ndata: {}\n\n",
                    "event: connected\nevent: connected\ndata: {}\n\n", "id: replay\n\n",
                    "event: connected\ndata: {\"client_id\":false}\n\n",
                    "event: connected\ndata: {\"client_id\":\"44444444-4444-4444-8444-444444444444\",\"extra\":1}\n\n"] {
            var parser = HubSSEParser()
            do { for byte in bad.utf8 { _ = try parser.feed(byte) }; throw TestFailure(message: "invalid frame accepted") }
            catch let failure as TestFailure { throw failure }
            catch { /* expected */ }
        }
        var parser = HubSSEParser()
        for byte in connected.dropLast().utf8 { try check(try parser.feed(byte) == nil, "no partial frame dispatch") }
        var invalidUTF8 = HubSSEParser()
        do { _ = try invalidUTF8.feed(255); _ = try invalidUTF8.feed(10); throw TestFailure(message: "invalid UTF8 accepted") }
        catch let failure as TestFailure { throw failure }
        catch { }
        var huge = HubSSEParser()
        do { for _ in 0...HubSSEParser.limit { _ = try huge.feed(65) }; throw TestFailure(message: "unbounded parser") }
        catch let failure as TestFailure { throw failure }
        catch { try check(error as? HubFailure == .tooLarge, "parser memory bound") }
        for invalid in ["https://user:secret@example.com", "http://example.com/path", "http://example.com?token=secret", "file:///tmp/hub", "https://example.com/#fragment"] {
            do { _ = try HubClient.origin(invalid); throw TestFailure(message: "unsafe URL accepted") }
            catch let failure as TestFailure { throw failure }
            catch { }
        }
        print("PASS: strict SSE parser, frame bounds, URL safety")
    }
}
