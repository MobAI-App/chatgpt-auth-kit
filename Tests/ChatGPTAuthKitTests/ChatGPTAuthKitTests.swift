import XCTest
@testable import ChatGPTAuthKit

final class ChatGPTAuthKitTests: XCTestCase {

    // MARK: - PKCE / Auth URL

    func testPKCEVerifierAndChallengeShape() {
        let v = PKCE.generateVerifier()
        let c = PKCE.challenge(for: v)
        XCTAssertGreaterThanOrEqual(v.count, 43)
        XCTAssertLessThanOrEqual(v.count, 128)
        XCTAssertFalse(v.contains("="))
        XCTAssertFalse(c.contains("="))
        XCTAssertFalse(c.contains("+"))
        XCTAssertFalse(c.contains("/"))
    }

    func testAuthorizationURLContainsRequiredParams() {
        let (url, verifier, state) = OAuthClient.buildAuthorizationURL()
        let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)!
        let q = Dictionary(uniqueKeysWithValues: comps.queryItems!.map { ($0.name, $0.value!) })
        XCTAssertEqual(q["client_id"], OAuthClient.clientID)
        XCTAssertEqual(q["redirect_uri"], OAuthClient.redirectURI)
        XCTAssertEqual(q["response_type"], "code")
        XCTAssertEqual(q["code_challenge_method"], "S256")
        XCTAssertEqual(q["state"], state)
        XCTAssertFalse(verifier.isEmpty)
    }

    // MARK: - Credentials

    func testCredentialsExpiry() {
        let creds = Credentials(
            accessToken: "x", refreshToken: "y",
            expiresAt: Date().addingTimeInterval(60),
            accountID: "z"
        )
        XCTAssertTrue(creds.isExpired(buffer: 120))   // expires in 60s, buffer 120 → expired
        XCTAssertFalse(creds.isExpired(buffer: 30))   // expires in 60s, buffer 30 → fresh
    }

    // MARK: - JWT

    /// Encode a fake JWT payload (header and signature parts are placeholders;
    /// `JWT.decodePayload` only inspects the payload segment).
    private func makeJWT(payload: [String: Any]) throws -> String {
        let json = try JSONSerialization.data(withJSONObject: payload)
        let body = json.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return "header.\(body).sig"
    }

    func testJWTAccountIDFromAuthClaim() throws {
        let token = try makeJWT(payload: [
            "https://api.openai.com/auth": [
                "chatgpt_account_id": "acc_111",
                "chatgpt_plan_type": "plus",
            ],
        ])
        XCTAssertEqual(JWT.extractAccountID(fromAccessToken: token), "acc_111")
        XCTAssertEqual(JWT.extractPlanType(fromAccessToken: token), "plus")
    }

    func testJWTAccountIDFallsBackToTopLevel() throws {
        let token = try makeJWT(payload: [
            "chatgpt_account_id": "acc_222",
            "chatgpt_plan_type": "pro",
        ])
        XCTAssertEqual(JWT.extractAccountID(fromAccessToken: token), "acc_222")
        XCTAssertEqual(JWT.extractPlanType(fromAccessToken: token), "pro")
    }

    func testJWTAccountIDFallsBackToOrganizations() throws {
        let token = try makeJWT(payload: [
            "organizations": [["id": "org_333"]],
        ])
        XCTAssertEqual(JWT.extractAccountID(fromAccessToken: token), "org_333")
        XCTAssertNil(JWT.extractPlanType(fromAccessToken: token))
    }

    func testJWTReturnsNilForMalformedToken() {
        XCTAssertNil(JWT.extractAccountID(fromAccessToken: "not.a.jwt"))
        XCTAssertNil(JWT.extractAccountID(fromAccessToken: "two.parts"))
        XCTAssertNil(JWT.extractAccountID(fromAccessToken: ""))
    }

    // MARK: - Usage parsing

    func testUsageParseFullPayload() throws {
        let raw = """
        {
          "plan_type": "plus",
          "rate_limit": {
            "primary_window":   {"used_percent": 12.5, "limit_window_seconds": 18000,  "reset_at": 9999},
            "secondary_window": {"used_percent": 4,    "limit_window_seconds": 604800, "reset_at": 11111}
          },
          "credits": {"has_credits": true, "unlimited": false, "balance": "9.99"},
          "rate_limit_reached_type": {"kind": "credit_depleted"}
        }
        """
        let s = try UsageClient.parse(Data(raw.utf8))
        XCTAssertEqual(s.planType, "plus")
        XCTAssertEqual(s.primary?.usedPercent, 12.5)
        XCTAssertEqual(s.primary?.windowSeconds, 18000)
        XCTAssertEqual(s.secondary?.usedPercent, 4)
        XCTAssertEqual(s.credits?.balance, "9.99")
        XCTAssertEqual(s.limitReachedKind, "credit_depleted")
    }

    func testUsageParseMissingFieldsDoesNotThrow() throws {
        let raw = #"{"plan_type": "free"}"#
        let s = try UsageClient.parse(Data(raw.utf8))
        XCTAssertEqual(s.planType, "free")
        XCTAssertNil(s.primary)
        XCTAssertNil(s.secondary)
        XCTAssertNil(s.credits)
        XCTAssertNil(s.limitReachedKind)
    }

    func testUsageParseThrowsOnInvalidJSON() {
        XCTAssertThrowsError(try UsageClient.parse(Data("not-json".utf8))) { error in
            guard case UsageClient.UsageError.malformed = error else {
                return XCTFail("expected .malformed, got \(error)")
            }
        }
    }

    // MARK: - LoopbackServer query parsing

    func testLoopbackQueryParse() {
        let q = LoopbackServer.parseQuery(path: "/auth/callback?code=abc&state=xyz")
        XCTAssertEqual(q["code"], "abc")
        XCTAssertEqual(q["state"], "xyz")
    }

    func testLoopbackQueryParsePercentEncoded() {
        let q = LoopbackServer.parseQuery(path: "/auth/callback?error=access_denied&error_description=user%20cancelled")
        XCTAssertEqual(q["error"], "access_denied")
        XCTAssertEqual(q["error_description"], "user cancelled")
    }

    func testLoopbackQueryParseEmpty() {
        XCTAssertTrue(LoopbackServer.parseQuery(path: "/auth/callback").isEmpty)
    }

    // MARK: - RefreshingCredentialsProvider

    func testProviderReturnsCachedCredentialsWhenFresh() async throws {
        let fresh = Credentials(
            accessToken: "ok", refreshToken: "r",
            expiresAt: Date().addingTimeInterval(3600), accountID: "a"
        )
        let provider = RefreshingCredentialsProvider(
            credentials: fresh,
            refresh: { _ in
                XCTFail("refresh should not be called when token is fresh")
                throw CancellationError()
            }
        )
        let creds = try await provider.currentCredentials()
        XCTAssertEqual(creds.accessToken, "ok")
    }

    func testProviderRefreshesWhenExpired() async throws {
        let stale = Credentials(
            accessToken: "old", refreshToken: "r",
            expiresAt: Date().addingTimeInterval(-60), accountID: "a"
        )
        let refreshed = Credentials(
            accessToken: "new", refreshToken: "r2",
            expiresAt: Date().addingTimeInterval(3600), accountID: "a"
        )
        let provider = RefreshingCredentialsProvider(
            credentials: stale,
            refresh: { _ in refreshed }
        )
        let creds = try await provider.currentCredentials()
        XCTAssertEqual(creds.accessToken, "new")
        XCTAssertEqual(creds.refreshToken, "r2")
    }

    func testProviderCoalescesConcurrentRefreshes() async throws {
        let stale = Credentials(
            accessToken: "old", refreshToken: "r",
            expiresAt: Date().addingTimeInterval(-60), accountID: "a"
        )
        let counter = RefreshCounter()
        let provider = RefreshingCredentialsProvider(
            credentials: stale,
            refresh: { _ in
                await counter.bump()
                try await Task.sleep(nanoseconds: 50_000_000)
                return Credentials(
                    accessToken: "new", refreshToken: "r",
                    expiresAt: Date().addingTimeInterval(3600), accountID: "a"
                )
            }
        )

        async let a = provider.currentCredentials()
        async let b = provider.currentCredentials()
        async let c = provider.currentCredentials()
        let results = try await [a, b, c]

        XCTAssertEqual(results.map(\.accessToken), ["new", "new", "new"])
        let count = await counter.count
        XCTAssertEqual(count, 1, "concurrent callers should share a single refresh")
    }

    func testProviderPropagatesRefreshFailure() async throws {
        struct Boom: Error {}
        let stale = Credentials(
            accessToken: "old", refreshToken: "r",
            expiresAt: Date().addingTimeInterval(-60), accountID: "a"
        )
        let provider = RefreshingCredentialsProvider(
            credentials: stale,
            refresh: { _ in throw Boom() }
        )
        do {
            _ = try await provider.currentCredentials()
            XCTFail("expected throw")
        } catch is Boom {
            // expected
        }
    }
}

private actor RefreshCounter {
    private(set) var count = 0
    func bump() { count += 1 }
}
