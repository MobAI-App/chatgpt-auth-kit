import Foundation

/// Streaming client for the Codex Responses API.
///
/// Endpoint: `POST https://chatgpt.com/backend-api/codex/responses`
///
/// Tool calls and vision are intentionally omitted from this initial cut - add
/// them by extending ``Event`` and the SSE switch in `runStream`.
public struct ResponsesClient: Sendable {
    public enum Role: String, Codable, Hashable, Sendable {
        case system, user, assistant
    }

    public struct Message: Hashable, Sendable {
        public let role: Role
        public let content: String
        public init(role: Role, content: String) {
            self.role = role
            self.content = content
        }
    }

    public struct Usage: Hashable, Sendable, Codable {
        public let inputTokens: Int
        public let outputTokens: Int
        public let totalTokens: Int

        enum CodingKeys: String, CodingKey {
            case inputTokens = "input_tokens"
            case outputTokens = "output_tokens"
            case totalTokens = "total_tokens"
        }

        public init(inputTokens: Int, outputTokens: Int, totalTokens: Int) {
            self.inputTokens = inputTokens
            self.outputTokens = outputTokens
            self.totalTokens = totalTokens
        }
    }

    public enum Event: Sendable {
        case delta(String)
        case completed(Usage?)
    }

    public enum APIError: Error, LocalizedError, Sendable {
        case unauthorized
        case rateLimited(retryAfterSeconds: Double?)
        case http(status: Int, body: String)
        case streamParse(String)

        public var errorDescription: String? {
            switch self {
            case .unauthorized:
                return "ChatGPT authentication failed - sign in again."
            case .rateLimited(let retry):
                if let retry { return "Rate limit hit. Retry in \(Int(retry))s." }
                return "Rate limit hit."
            case .http(let status, let body):
                return "ChatGPT API error \(status): \(body)"
            case .streamParse(let detail):
                return "Stream parse failure: \(detail)"
            }
        }
    }

    public struct Configuration: Sendable {
        public var endpoint: URL = URL(string: "https://chatgpt.com/backend-api/codex/responses")!
        public var model: String = "gpt-5.5"
        public var instructionsFallback: String = "Follow the user's instructions."
        public var reasoningEffort: String = "medium"
        public var originator: String = "codex_cli_rs"
        public init() {}
    }

    public var provider: CredentialsProvider
    public var config: Configuration

    public init(provider: CredentialsProvider, config: Configuration = .init()) {
        self.provider = provider
        self.config = config
    }

    /// Convenience init that wraps a single ``Credentials`` value. For long-lived
    /// callers, prefer ``init(provider:config:)`` with a
    /// ``RefreshingCredentialsProvider`` so tokens auto-refresh.
    public init(credentials: Credentials, config: Configuration = .init()) {
        self.init(provider: credentials.asProvider(), config: config)
    }

    /// Streams `Event` values as the model generates text. The stream finishes after
    /// it yields `.completed(_)` (or after a thrown error).
    public func stream(messages: [Message]) -> AsyncThrowingStream<Event, Error> {
        AsyncThrowingStream<Event, Error> { (continuation: AsyncThrowingStream<Event, Error>.Continuation) in
            let task = Task {
                do {
                    try await self.runStream(messages: messages) { event in
                        continuation.yield(event)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Convenience: collect the full text + final usage in one call.
    public func complete(messages: [Message]) async throws -> (text: String, usage: Usage?) {
        var text = ""
        var usage: Usage?
        for try await event in stream(messages: messages) {
            switch event {
            case .delta(let chunk): text.append(chunk)
            case .completed(let u): usage = u
            }
        }
        return (text, usage)
    }

    // MARK: - Wire format

    struct RequestBody: Encodable {
        let model: String
        let store: Bool
        let stream: Bool
        let input: [InputItem]
        let instructions: String
        let reasoning: Reasoning
        let include: [String]

        struct Reasoning: Encodable {
            let effort: String
            let summary: String
        }

        struct InputItem: Encodable {
            let type: String
            let role: String
            let content: [Content]

            struct Content: Encodable {
                let type: String
                let text: String
            }
        }
    }

    struct StreamEvent: Decodable {
        let type: String
        let delta: String?
        let response: ResponseField?

        struct ResponseField: Decodable {
            let usage: Usage?
        }
    }

    // MARK: - Internal

    private func runStream(messages: [Message], yield: @escaping @Sendable (Event) -> Void) async throws {
        let credentials = try await provider.currentCredentials()
        let (instructions, input) = Self.buildInput(messages: messages)
        let body = RequestBody(
            model: config.model,
            store: false,
            stream: true,
            input: input,
            instructions: instructions.isEmpty ? config.instructionsFallback : instructions,
            reasoning: .init(effort: config.reasoningEffort, summary: "auto"),
            include: ["reasoning.encrypted_content"]
        )

        var request = URLRequest(url: config.endpoint)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(credentials.accessToken)", forHTTPHeaderField: "Authorization")
        if !credentials.accountID.isEmpty {
            request.setValue(credentials.accountID, forHTTPHeaderField: "ChatGPT-Account-ID")
        }
        request.setValue("responses=experimental", forHTTPHeaderField: "OpenAI-Beta")
        request.setValue(config.originator, forHTTPHeaderField: "originator")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.httpBody = try JSONEncoder().encode(body)

        let (bytes, response) = try await URLSession.shared.bytes(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw APIError.http(status: -1, body: "no HTTP response")
        }
        switch http.statusCode {
        case 200: break
        case 401: throw APIError.unauthorized
        case 429:
            let retry = http.value(forHTTPHeaderField: "X-Codex-Primary-Reset-After-Seconds")
                .flatMap(Double.init)
            throw APIError.rateLimited(retryAfterSeconds: retry)
        default:
            var errBody = ""
            for try await line in bytes.lines {
                errBody += line + "\n"
                if errBody.count > 4096 { break }
            }
            throw APIError.http(status: http.statusCode, body: errBody)
        }

        let decoder = JSONDecoder()
        for try await line in bytes.lines {
            guard line.hasPrefix("data: ") else { continue }
            let payload = String(line.dropFirst("data: ".count))
            if payload == "[DONE]" { break }
            guard let data = payload.data(using: .utf8),
                  let event = try? decoder.decode(StreamEvent.self, from: data)
            else { continue }

            switch event.type {
            case "response.output_text.delta":
                if let delta = event.delta, !delta.isEmpty {
                    yield(.delta(delta))
                }
            case "response.completed":
                yield(.completed(event.response?.usage))
            default:
                continue
            }
        }
    }

    /// Convert chat-style messages to the Responses-API `(instructions, input[])` form.
    /// System messages collapse into `instructions`; user/assistant become `message` items.
    private static func buildInput(messages: [Message]) -> (String, [RequestBody.InputItem]) {
        var instructions = ""
        var input: [RequestBody.InputItem] = []
        for msg in messages {
            switch msg.role {
            case .system:
                if !instructions.isEmpty { instructions += "\n\n" }
                instructions += msg.content
            case .user:
                input.append(.init(
                    type: "message",
                    role: "user",
                    content: [.init(type: "input_text", text: msg.content)]
                ))
            case .assistant:
                input.append(.init(
                    type: "message",
                    role: "assistant",
                    content: [.init(type: "output_text", text: msg.content)]
                ))
            }
        }
        return (instructions, input)
    }
}
