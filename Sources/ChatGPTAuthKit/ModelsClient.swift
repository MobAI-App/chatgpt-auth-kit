import Foundation

/// Fetches the list of models the current ChatGPT-authenticated account can use.
///
/// Endpoint: `GET https://chatgpt.com/backend-api/codex/models?client_version=...`
/// Response shape mirrors `ModelsResponse { models: [ModelInfo] }` from
/// `codex-protocol::openai_models`.
public struct ModelsClient: Sendable {
    public struct Model: Hashable, Sendable, Identifiable {
        public let slug: String
        public let displayName: String?
        public let isDefault: Bool
        public var id: String { slug }
        public init(slug: String, displayName: String?, isDefault: Bool) {
            self.slug = slug
            self.displayName = displayName
            self.isDefault = isDefault
        }
    }

    public enum ModelsError: Swift.Error, LocalizedError, Sendable {
        case unauthorized
        case http(status: Int, body: String)
        case malformed

        public var errorDescription: String? {
            switch self {
            case .unauthorized: return "Token rejected - sign in again."
            case .http(let s, let b): return "Models endpoint returned \(s): \(b)"
            case .malformed: return "Models response was malformed."
            }
        }
    }

    public let provider: CredentialsProvider
    public var endpoint: URL
    public var originator: String

    public init(
        provider: CredentialsProvider,
        clientVersion: String = "ChatGPTAuthKit-1.0",
        originator: String = "codex_cli_rs"
    ) {
        self.provider = provider
        self.originator = originator
        self.endpoint = URL(string: "https://chatgpt.com/backend-api/codex/models?client_version=\(clientVersion)")!
    }

    public init(
        credentials: Credentials,
        clientVersion: String = "ChatGPTAuthKit-1.0",
        originator: String = "codex_cli_rs"
    ) {
        self.init(provider: credentials.asProvider(), clientVersion: clientVersion, originator: originator)
    }

    public func fetch() async throws -> [Model] {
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
        guard let http = response as? HTTPURLResponse else { throw ModelsError.malformed }
        switch http.statusCode {
        case 200: break
        case 401: throw ModelsError.unauthorized
        default:
            throw ModelsError.http(status: http.statusCode, body: String(data: data, encoding: .utf8) ?? "")
        }
        let payload: ModelsPayload
        do {
            payload = try JSONDecoder().decode(ModelsPayload.self, from: data)
        } catch {
            throw ModelsError.malformed
        }
        return payload.models.compactMap { $0.toModel() }
    }

    private struct ModelsPayload: Decodable {
        let models: [RawModel]
    }

    private struct RawModel: Decodable {
        let slug: String?
        let model: String?
        let displayName: String?
        let name: String?
        let isDefault: Bool?

        enum CodingKeys: String, CodingKey {
            case slug, model, name
            case displayName = "display_name"
            case isDefault = "is_default"
        }

        func toModel() -> Model? {
            guard let identifier = (slug?.isEmpty == false ? slug : nil) ?? model, !identifier.isEmpty
            else { return nil }
            return Model(slug: identifier, displayName: displayName ?? name, isDefault: isDefault ?? false)
        }
    }
}
