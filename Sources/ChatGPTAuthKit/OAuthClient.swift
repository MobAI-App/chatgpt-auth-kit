import Foundation

/// PKCE OAuth client for ChatGPT/Codex sign-in. Mirrors Codex CLI's flow:
/// the user authorizes in a browser; the redirect lands on a localhost listener
/// that captures the code; we exchange the code for tokens.
///
/// You typically don't call methods here directly - use ``OAuthFlow`` for the
/// full coordinated dance (URL build → present → listen → exchange).
public enum OAuthClient {
    public static let authEndpoint  = "https://auth.openai.com/oauth/authorize"
    public static let tokenEndpoint = "https://auth.openai.com/oauth/token"
    public static let clientID      = "app_EMoamEEZ73f0CkXaXp7hrann"
    public static let redirectURI   = "http://localhost:1455/auth/callback"
    public static let scopes        = "openid profile email offline_access"
    public static let callbackPort: UInt16 = 1455

    public enum AuthError: Error, LocalizedError, Sendable {
        case stateMismatch
        case oauthError(String, String?)
        case noCode
        case tokenExchangeFailed(Int, String)
        case invalidTokenResponse

        public var errorDescription: String? {
            switch self {
            case .stateMismatch: return "OAuth state mismatch"
            case .oauthError(let code, let desc):
                return "OAuth error: \(code)\(desc.map { " - \($0)" } ?? "")"
            case .noCode: return "Authorization code missing from callback"
            case .tokenExchangeFailed(let status, let body):
                return "Token endpoint returned \(status): \(body)"
            case .invalidTokenResponse: return "Invalid token response"
            }
        }
    }

    private struct TokenResponse: Decodable {
        let accessToken: String
        let refreshToken: String?
        let expiresIn: Int

        enum CodingKeys: String, CodingKey {
            case accessToken = "access_token"
            case refreshToken = "refresh_token"
            case expiresIn = "expires_in"
        }
    }

    /// Builds the authorization URL the user must open in a browser.
    /// Caller must keep `verifier` and `state` for the exchange.
    public static func buildAuthorizationURL(
        originator: String = "codex_cli_rs"
    ) -> (url: URL, verifier: String, state: String) {
        let verifier = PKCE.generateVerifier()
        let challenge = PKCE.challenge(for: verifier)
        let state = PKCE.randomState()

        var components = URLComponents(string: authEndpoint)!
        components.queryItems = [
            URLQueryItem(name: "client_id", value: clientID),
            URLQueryItem(name: "redirect_uri", value: redirectURI),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "scope", value: scopes),
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "code_challenge", value: challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "codex_cli_simplified_flow", value: "true"),
            URLQueryItem(name: "originator", value: originator),
        ]
        return (components.url!, verifier, state)
    }

    /// Exchanges an authorization code for access + refresh tokens.
    public static func exchangeCode(code: String, verifier: String) async throws -> Credentials {
        let body = formEncode([
            "grant_type": "authorization_code",
            "client_id": clientID,
            "code": code,
            "redirect_uri": redirectURI,
            "code_verifier": verifier,
        ])
        let token = try await postToken(body: body)
        return makeCredentials(from: token, fallbackRefresh: nil, fallbackAccountID: nil)
    }

    /// Refreshes an access token using a refresh token. Returns updated credentials.
    public static func refresh(credentials: Credentials) async throws -> Credentials {
        let body = formEncode([
            "grant_type": "refresh_token",
            "client_id": clientID,
            "refresh_token": credentials.refreshToken,
        ])
        let token = try await postToken(body: body)
        return makeCredentials(
            from: token,
            fallbackRefresh: credentials.refreshToken,
            fallbackAccountID: credentials.accountID
        )
    }

    // MARK: - Internal

    private static func postToken(body: Data) async throws -> TokenResponse {
        var request = URLRequest(url: URL(string: tokenEndpoint)!)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = body

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw AuthError.invalidTokenResponse }
        if http.statusCode != 200 {
            let bodyText = String(data: data, encoding: .utf8) ?? "<binary>"
            throw AuthError.tokenExchangeFailed(http.statusCode, bodyText)
        }
        do {
            return try JSONDecoder().decode(TokenResponse.self, from: data)
        } catch {
            throw AuthError.invalidTokenResponse
        }
    }

    private static func makeCredentials(
        from token: TokenResponse,
        fallbackRefresh: String?,
        fallbackAccountID: String?
    ) -> Credentials {
        let refresh = (token.refreshToken?.isEmpty == false ? token.refreshToken : nil)
            ?? fallbackRefresh ?? ""
        let accountID = JWT.extractAccountID(fromAccessToken: token.accessToken)
            ?? fallbackAccountID ?? ""
        return Credentials(
            accessToken: token.accessToken,
            refreshToken: refresh,
            expiresAt: Date().addingTimeInterval(TimeInterval(token.expiresIn)),
            accountID: accountID
        )
    }

    private static func formEncode(_ pairs: [String: String]) -> Data {
        let encoded = pairs.map { k, v in
            let ek = k.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? k
            let ev = v.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? v
            return "\(ek)=\(ev)"
        }.joined(separator: "&")
        return Data(encoded.utf8)
    }
}

/// OAuth credentials returned by ``OAuthClient`` and stored by ``CredentialsStore``.
public struct Credentials: Hashable, Sendable, Codable {
    public var accessToken: String
    public var refreshToken: String
    public var expiresAt: Date
    public var accountID: String

    public init(accessToken: String, refreshToken: String, expiresAt: Date, accountID: String) {
        self.accessToken = accessToken
        self.refreshToken = refreshToken
        self.expiresAt = expiresAt
        self.accountID = accountID
    }

    /// True if the access token is expired or will expire within `buffer` seconds.
    public func isExpired(buffer: TimeInterval = 5 * 60) -> Bool {
        expiresAt.timeIntervalSinceNow <= buffer
    }

    /// Plan tier (`free`/`plus`/`pro`/`team`/`enterprise`/...) extracted from the JWT,
    /// or `nil` if the JWT can't be decoded.
    public var planType: String? { JWT.extractPlanType(fromAccessToken: accessToken) }
}
