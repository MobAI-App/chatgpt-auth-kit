import Foundation

/// Source-of-truth for the access token used by the API clients
/// (``ResponsesClient``, ``ModelsClient``, ``UsageClient``).
///
/// The default implementation, ``RefreshingCredentialsProvider``, swaps in fresh
/// credentials from ``OAuthClient/refresh(credentials:)`` when the access token
/// is about to expire - and persists the result via ``CredentialsStore``. Build
/// one of those at app start and hand it to every client; never store a bare
/// ``Credentials`` value in long-lived state.
public protocol CredentialsProvider: Sendable {
    /// Returns valid credentials, refreshing them first if they're stale.
    func currentCredentials() async throws -> Credentials
}

extension Credentials {
    /// Wraps these credentials in a non-refreshing ``CredentialsProvider``.
    /// Use only for one-shot calls or tests - production callers should hold a
    /// ``RefreshingCredentialsProvider`` so tokens can't go stale.
    public func asProvider() -> CredentialsProvider {
        StaticCredentialsProvider(credentials: self)
    }
}

struct StaticCredentialsProvider: CredentialsProvider {
    let credentials: Credentials
    func currentCredentials() async throws -> Credentials { credentials }
}

/// Caches credentials and refreshes them via ``OAuthClient/refresh(credentials:)``
/// when ``Credentials/isExpired(buffer:)`` is true. Concurrent callers during a
/// refresh share a single in-flight refresh task. Optionally writes the new
/// credentials back to a ``CredentialsStore`` so they survive app launches.
public actor RefreshingCredentialsProvider: CredentialsProvider {
    public typealias Refresh = @Sendable (Credentials) async throws -> Credentials

    private var credentials: Credentials
    private let store: CredentialsStore?
    private let buffer: TimeInterval
    private let refreshFn: Refresh
    private var refreshTask: Task<Credentials, Error>?

    public init(
        credentials: Credentials,
        store: CredentialsStore? = nil,
        buffer: TimeInterval = 5 * 60,
        refresh: @escaping Refresh = { try await OAuthClient.refresh(credentials: $0) }
    ) {
        self.credentials = credentials
        self.store = store
        self.buffer = buffer
        self.refreshFn = refresh
    }

    public func currentCredentials() async throws -> Credentials {
        if !credentials.isExpired(buffer: buffer) { return credentials }
        if let task = refreshTask { return try await task.value }

        let current = credentials
        let refresh = refreshFn
        let task = Task<Credentials, Error> { try await refresh(current) }
        refreshTask = task

        do {
            let new = try await task.value
            refreshTask = nil
            credentials = new
            try? store?.save(new)
            return new
        } catch {
            refreshTask = nil
            throw error
        }
    }

    /// Replace the cached credentials (e.g. after a fresh sign-in) and persist.
    public func update(_ credentials: Credentials) {
        self.credentials = credentials
        try? store?.save(credentials)
    }
}
