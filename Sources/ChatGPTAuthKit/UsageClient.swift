import Foundation

/// Fetches per-account rate-limit / quota status from the Codex backend.
///
/// Endpoint: `GET https://chatgpt.com/backend-api/wham/usage`
/// (`codex-rs/backend-client/src/client.rs`). Response shape mirrors
/// `RateLimitStatusPayload` from `codex-backend-openapi-models`.
public struct UsageClient: Sendable {
    public struct Window: Hashable, Sendable {
        public let usedPercent: Double
        public let windowSeconds: Int
        public let resetAt: Int  // Unix epoch (seconds)
        public init(usedPercent: Double, windowSeconds: Int, resetAt: Int) {
            self.usedPercent = usedPercent
            self.windowSeconds = windowSeconds
            self.resetAt = resetAt
        }
    }

    public struct Credits: Hashable, Sendable {
        public let hasCredits: Bool
        public let unlimited: Bool
        public let balance: String?  // decimal-as-string per the API
        public init(hasCredits: Bool, unlimited: Bool, balance: String?) {
            self.hasCredits = hasCredits
            self.unlimited = unlimited
            self.balance = balance
        }
    }

    public struct Status: Hashable, Sendable {
        public let planType: String?
        public let primary: Window?
        public let secondary: Window?
        public let credits: Credits?
        public let limitReachedKind: String?

        public init(
            planType: String?,
            primary: Window?,
            secondary: Window?,
            credits: Credits?,
            limitReachedKind: String?
        ) {
            self.planType = planType
            self.primary = primary
            self.secondary = secondary
            self.credits = credits
            self.limitReachedKind = limitReachedKind
        }
    }

    public enum UsageError: Swift.Error, LocalizedError, Sendable {
        case unauthorized
        case http(status: Int, body: String)
        case malformed

        public var errorDescription: String? {
            switch self {
            case .unauthorized: return "Token rejected - sign in again."
            case .http(let s, let b): return "Usage endpoint returned \(s): \(b)"
            case .malformed: return "Usage response was malformed."
            }
        }
    }

    public let provider: CredentialsProvider
    public var endpoint: URL = URL(string: "https://chatgpt.com/backend-api/wham/usage")!
    public var originator: String = "codex_cli_rs"

    public init(provider: CredentialsProvider) {
        self.provider = provider
    }

    public init(credentials: Credentials) {
        self.init(provider: credentials.asProvider())
    }

    public func fetch() async throws -> Status {
        let credentials = try await provider.currentCredentials()
        var request = URLRequest(url: endpoint)
        request.httpMethod = "GET"
        request.setValue("Bearer \(credentials.accessToken)", forHTTPHeaderField: "Authorization")
        if !credentials.accountID.isEmpty {
            request.setValue(credentials.accountID, forHTTPHeaderField: "ChatGPT-Account-ID")
        }
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(originator, forHTTPHeaderField: "originator")

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw UsageError.malformed }
        switch http.statusCode {
        case 200: break
        case 401: throw UsageError.unauthorized
        default:
            throw UsageError.http(status: http.statusCode, body: String(data: data, encoding: .utf8) ?? "")
        }
        return try Self.parse(data)
    }

    static func parse(_ data: Data) throws -> Status {
        do {
            let p = try JSONDecoder().decode(Payload.self, from: data)
            return Status(
                planType: p.planType,
                primary: p.rateLimit?.primaryWindow?.toWindow(),
                secondary: p.rateLimit?.secondaryWindow?.toWindow(),
                credits: p.credits?.toCredits(),
                limitReachedKind: p.rateLimitReachedType?.kind
            )
        } catch {
            throw UsageError.malformed
        }
    }

    private struct Payload: Decodable {
        let planType: String?
        let rateLimit: RateLimit?
        let credits: CreditsRaw?
        let rateLimitReachedType: ReachedType?

        enum CodingKeys: String, CodingKey {
            case planType = "plan_type"
            case rateLimit = "rate_limit"
            case credits
            case rateLimitReachedType = "rate_limit_reached_type"
        }

        struct RateLimit: Decodable {
            let primaryWindow: WindowRaw?
            let secondaryWindow: WindowRaw?

            enum CodingKeys: String, CodingKey {
                case primaryWindow = "primary_window"
                case secondaryWindow = "secondary_window"
            }
        }

        struct WindowRaw: Decodable {
            let usedPercent: Double
            let limitWindowSeconds: Int
            let resetAt: Int

            enum CodingKeys: String, CodingKey {
                case usedPercent = "used_percent"
                case limitWindowSeconds = "limit_window_seconds"
                case resetAt = "reset_at"
            }

            func toWindow() -> Window? {
                guard usedPercent >= 0, limitWindowSeconds >= 0 else { return nil }
                return Window(
                    usedPercent: usedPercent,
                    windowSeconds: limitWindowSeconds,
                    resetAt: resetAt
                )
            }
        }

        struct CreditsRaw: Decodable {
            let hasCredits: Bool?
            let unlimited: Bool?
            let balance: String?

            enum CodingKeys: String, CodingKey {
                case hasCredits = "has_credits"
                case unlimited
                case balance
            }

            func toCredits() -> Credits {
                Credits(
                    hasCredits: hasCredits ?? false,
                    unlimited: unlimited ?? false,
                    balance: balance
                )
            }
        }

        struct ReachedType: Decodable {
            let kind: String?
        }
    }
}
