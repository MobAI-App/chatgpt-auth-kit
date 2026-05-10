import Foundation

/// High-level orchestrator for the full OAuth login flow.
///
/// Handles: URL construction → loopback listener startup → URL presentation
/// (via the caller's hook) → callback parsing → token exchange. The caller
/// only needs to: (1) provide a `present(URL)` closure that opens the URL in
/// a Safari view controller / browser, and (2) await the returned credentials.
///
/// Example:
/// ```swift
/// let flow = OAuthFlow()
/// let credentials = try await flow.run { url in
///     await MainActor.run { self.pendingURL = url; self.showSafari = true }
/// } onComplete: {
///     await MainActor.run { self.showSafari = false }
/// }
/// ```
public actor OAuthFlow {
    public enum FlowError: Error, LocalizedError, Sendable {
        case stateMismatch
        case oauthError(String, String?)
        case noCode
        case timedOut
        case server(String)

        public var errorDescription: String? {
            switch self {
            case .stateMismatch: return "OAuth state mismatch - possible CSRF."
            case .oauthError(let code, let desc):
                return "Provider rejected: \(code)\(desc.map { " - \($0)" } ?? "")"
            case .noCode: return "Authorization code missing from callback."
            case .timedOut: return "Login timed out."
            case .server(let detail): return "Loopback server failed: \(detail)"
            }
        }
    }

    public let originator: String
    public let timeout: TimeInterval

    public init(
        originator: String = "codex_cli_rs",
        timeout: TimeInterval = 5 * 60
    ) {
        self.originator = originator
        self.timeout = timeout
    }

    /// Runs the full flow. `present` is called once with the authorization URL -
    /// hook it up to display Safari. `onComplete` fires after the callback lands
    /// (regardless of success/failure) so you can dismiss the browser sheet.
    public func run(
        present: @escaping @Sendable (URL) async -> Void,
        onComplete: @escaping @Sendable () async -> Void = {}
    ) async throws -> Credentials {
        let (url, verifier, state) = OAuthClient.buildAuthorizationURL(originator: originator)
        let server = LoopbackServer(port: OAuthClient.callbackPort)

        do {
            try await server.start()
        } catch {
            throw FlowError.server(error.localizedDescription)
        }

        // Listener is now `.ready` - safe to open Safari.
        await present(url)

        let timeoutTask = Task { [timeout] in
            try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
            // If sleep wasn't cancelled, the callback hasn't arrived in time.
            // Stopping the server resumes `waitForCallback` with `CancellationError`.
            await server.stop()
        }

        let query: [String: String]
        do {
            query = try await server.waitForCallback()
            timeoutTask.cancel()
        } catch is CancellationError {
            // Either the timeout fired or the caller's Task was cancelled.
            // We treat both as a timeout - the user can simply retry.
            await onComplete()
            throw FlowError.timedOut
        } catch {
            timeoutTask.cancel()
            await server.stop()
            await onComplete()
            throw FlowError.server(error.localizedDescription)
        }
        await server.stop()
        await onComplete()

        if let err = query["error"] {
            throw FlowError.oauthError(err, query["error_description"])
        }
        guard query["state"] == state else { throw FlowError.stateMismatch }
        guard let code = query["code"], !code.isEmpty else { throw FlowError.noCode }

        return try await OAuthClient.exchangeCode(code: code, verifier: verifier)
    }
}
