// SPDX-License-Identifier: GPL-3.0-only
// Wire types for the agents hub client API (Homelab/agents/docs/client-guide.md,
// src/models/api.go). Property names match the JSON keys exactly so they can be
// checked against the guide by eye. Unknown JSON fields are ignored.
import Foundation

enum HubCapabilities {
    static let notify = 1, history = 2, action = 4
    /// Enrollment bitmap for this extension: notifications, the live session
    /// inventory (needed to notice a question went stale) and answering.
    static let requested = notify | history | action
}

enum HubJSON {
    /// Go encodes time.Time as RFC 3339 with 0–9 fractional digits; the stock
    /// `.iso8601` strategy rejects any fraction, so accept both forms.
    static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let text = try decoder.singleValueContainer().decode(String.self)
            if let date = try? Date(text, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)) { return date }
            if let date = try? Date(text, strategy: Date.ISO8601FormatStyle()) { return date }
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Not an RFC 3339 time: \(text)"))
        }
        return decoder
    }
}

/// `connected` event data: the hub's runtime ID for this client.
struct ConnectedEvent: Decodable, Equatable {
    let client_id: UUID
}

/// `sessions_snapshot` event data. Always replaces the whole inventory.
struct SessionsSnapshot: Decodable, Equatable {
    let revision: UInt64
    let hosts: [HubHost]
}

struct HubHost: Decodable, Equatable {
    let id: String
    let name: String
    let sessions: [HubSession]
}

struct HubSession: Decodable, Equatable {
    enum State: Decodable, Equatable {
        case working, idle, paused, needsInput
        /// A state this build does not know yet. Shown verbatim instead of
        /// failing the whole snapshot.
        case other(String)

        init(from decoder: Decoder) throws {
            let raw = try decoder.singleValueContainer().decode(String.self)
            switch raw {
            case "working": self = .working
            case "idle": self = .idle
            case "paused": self = .paused
            case "needs_input": self = .needsInput
            default: self = .other(raw)
            }
        }

        var label: String {
            switch self {
            case .working: "working"
            case .idle: "idle"
            case .paused: "paused"
            case .needsInput: "needs input"
            case .other(let raw): raw
            }
        }
    }

    let id: String
    let host_id: String
    let agent: String
    let state: State
    let summary: String
    let updated_at: Date
}

/// `interaction_request` event data.
struct InteractionRequestEvent: Decodable, Equatable {
    let request: InteractionRequest
    let notify: Bool
}

struct InteractionRequest: Decodable, Equatable, Identifiable {
    struct Choice: Decodable, Equatable {
        let id: String
        let label: String
    }
    struct Action: Decodable, Equatable {
        struct Params: Decodable, Equatable { let choices: [Choice]? }
        let id: String
        let kind: String
        /// `omitempty` on the hub: absent for actions without parameters.
        let params: Params?
    }
    /// One selectable choice, remembering which `choose` action offered it.
    struct Option: Equatable {
        let actionID: String
        let choice: Choice
    }

    let id: UUID
    let session_id: String
    let prompt: String
    let actions: [Action]

    var options: [Option] {
        actions.filter { $0.kind == "choose" }.flatMap { action in
            (action.params?.choices ?? []).map { Option(actionID: action.id, choice: $0) }
        }
    }
    var replyActionID: String? { actions.first { $0.kind == "reply_text" }?.id }
    /// Choices, plus the reply editor when offered.
    var optionCount: Int { options.count + (replyActionID == nil ? 0 : 1) }
    var title: String {
        prompt.split(separator: "\n", omittingEmptySubsequences: true).first.map(String.init) ?? prompt
    }
}

/// `notification` event data: a summary only, with no actions to answer.
/// A question withdrawn by its agent, e.g. answered in the local harness.
struct RequestCancelledEvent: Decodable, Equatable {
    let request_id: UUID
    let session_id: String
}

struct NotificationEvent: Decodable, Equatable {
    let session_id: String
    let request_id: UUID
    let prompt: String
}

/// `response_status` event data.
struct ResponseStatusEvent: Decodable, Equatable {
    enum Status: String, Decodable { case accepted, delivered, failed }
    let request_id: UUID
    let response_id: UUID
    let status: Status
}

/// Body of POST /requests/{request_id}/responses. Nil payload fields are omitted.
struct AnswerBody: Codable, Equatable {
    struct Payload: Codable, Equatable {
        var choice_id: String? = nil
        var text: String? = nil
    }
    let action_id: String
    let payload: Payload
}
