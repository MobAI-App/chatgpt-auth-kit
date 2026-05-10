import Foundation
import Network
import os

private let logger = Logger(subsystem: "ChatGPTAuthKit", category: "loopback")

/// Minimal HTTP/1.1 server that listens on `<port>` and resolves the first
/// inbound `GET /auth/callback` with its query parameters. Only handles a
/// single request; call ``stop()`` to release the port early.
///
/// All state is actor-isolated; `NWListener` callbacks hop into the actor via
/// `Task` from a private serial dispatch queue.
public actor LoopbackServer {
    public enum ServerError: Error, LocalizedError, Sendable {
        case listenFailed(String)

        public var errorDescription: String? {
            switch self {
            case .listenFailed(let detail): return "Loopback listen failed: \(detail)"
            }
        }
    }

    private static let queue = DispatchQueue(label: "ChatGPTAuthKit.loopback")

    private let port: NWEndpoint.Port
    private var listeners: [NWListener] = []
    private var readyContinuation: CheckedContinuation<Void, Error>?
    private var callbackContinuation: CheckedContinuation<[String: String], Error>?
    private var pendingResult: Result<[String: String], Error>?
    private var anyReady = false
    private var didFinish = false

    public init(port: UInt16) {
        self.port = NWEndpoint.Port(rawValue: port)!
    }

    /// Starts the listener and resolves once at least one underlying `NWListener`
    /// reaches `.ready`. Tries dual-stack first; falls back to a v4+v6 split if
    /// dual-stack construction fails.
    public func start() async throws {
        guard listeners.isEmpty else { return }
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            self.readyContinuation = cont
            do {
                let dual = try makeListener(version: nil)
                self.listeners = [dual]
                dual.start(queue: Self.queue)
            } catch {
                logger.error("dual-stack listener failed: \(String(describing: error)); falling back to v4+v6")
                do {
                    let v4 = try makeListener(version: .v4)
                    let v6 = try makeListener(version: .v6)
                    self.listeners = [v4, v6]
                    v4.start(queue: Self.queue)
                    v6.start(queue: Self.queue)
                } catch {
                    self.readyContinuation = nil
                    cont.resume(throwing: ServerError.listenFailed(String(describing: error)))
                }
            }
        }
    }

    /// Suspends until the loopback receives a callback, ``stop()`` is called,
    /// or a listener fails. Throws ``CancellationError`` on stop.
    public func waitForCallback() async throws -> [String: String] {
        if let result = pendingResult {
            pendingResult = nil
            return try result.get()
        }
        return try await withCheckedThrowingContinuation { cont in
            self.callbackContinuation = cont
        }
    }

    /// Cancels listeners and resumes any pending continuations with `CancellationError`.
    public func stop() {
        for l in listeners { l.cancel() }
        listeners = []
        if let cont = readyContinuation {
            readyContinuation = nil
            cont.resume(throwing: CancellationError())
        }
        if let cont = callbackContinuation {
            callbackContinuation = nil
            cont.resume(throwing: CancellationError())
        }
        didFinish = true
    }

    // MARK: - Internal

    private func makeListener(version: NWProtocolIP.Options.Version?) throws -> NWListener {
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        if let version, let ipOptions = params.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options {
            ipOptions.version = version
        }
        let listener = try NWListener(using: params, on: self.port)
        listener.newConnectionHandler = { [weak self] conn in
            guard let self else { return }
            Task { await self.handle(connection: conn) }
        }
        listener.stateUpdateHandler = { [weak self] state in
            logger.info("listener state=\(String(describing: state))")
            guard let self else { return }
            Task { await self.onStateChange(state) }
        }
        return listener
    }

    private func onStateChange(_ state: NWListener.State) {
        switch state {
        case .ready:
            if !anyReady {
                anyReady = true
                if let cont = readyContinuation {
                    readyContinuation = nil
                    cont.resume()
                }
            }
        case .failed(let err):
            // Only treat a `.failed` state as terminal if no listener has been
            // ready yet - when one of v4/v6 fails after the other came up, we
            // can keep serving on the working one.
            if !anyReady {
                let wrapped = ServerError.listenFailed(String(describing: err))
                if let cont = readyContinuation {
                    readyContinuation = nil
                    cont.resume(throwing: wrapped)
                } else {
                    finish(.failure(wrapped))
                }
            }
        default:
            break
        }
    }

    private func handle(connection: NWConnection) {
        connection.start(queue: Self.queue)
        readRequest(connection, accumulated: Data())
    }

    private nonisolated func readRequest(_ conn: NWConnection, accumulated: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let error {
                logger.error("receive error: \(String(describing: error))")
                conn.cancel()
                return
            }
            var buf = accumulated
            if let data { buf.append(data) }
            if let terminator = "\r\n\r\n".data(using: .utf8), buf.range(of: terminator) != nil {
                Task { await self.respond(to: conn, request: buf) }
                return
            }
            if isComplete {
                conn.cancel()
                return
            }
            if buf.count >= 64 * 1024 {
                Self.respondAndClose(conn, status: "413 Payload Too Large", body: "Request too large")
                return
            }
            self.readRequest(conn, accumulated: buf)
        }
    }

    private func respond(to conn: NWConnection, request: Data) {
        guard let text = String(data: request, encoding: .utf8),
              let firstLine = text.split(separator: "\r\n").first else {
            Self.respondAndClose(conn, status: "400 Bad Request", body: "Bad request"); return
        }
        let parts = firstLine.split(separator: " ")
        guard parts.count >= 2, parts[0] == "GET" else {
            Self.respondAndClose(conn, status: "405 Method Not Allowed", body: "Method not allowed"); return
        }
        let path = String(parts[1])
        guard path.hasPrefix("/auth/callback") else {
            Self.respondAndClose(conn, status: "404 Not Found", body: "Not found"); return
        }

        let query = Self.parseQuery(path: path)
        let html = """
        <!doctype html><html><head><meta charset="utf-8"><title>Done</title>
        <style>body{font-family:-apple-system,sans-serif;text-align:center;padding:40px;color:#222}h2{color:#10a37f}</style>
        </head><body>
        <h2>Authentication successful</h2>
        <p>You can close this tab and return to the app.</p>
        </body></html>
        """
        Self.respondAndClose(conn, status: "200 OK", body: html, contentType: "text/html; charset=utf-8") { [weak self] in
            guard let self else { return }
            Task { await self.finish(.success(query)) }
        }
    }

    static func parseQuery(path: String) -> [String: String] {
        guard let qIndex = path.firstIndex(of: "?") else { return [:] }
        let queryString = path[path.index(after: qIndex)...]
        var result: [String: String] = [:]
        for pair in queryString.split(separator: "&") {
            let kv = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let key = String(kv[0]).removingPercentEncoding ?? String(kv[0])
            let value = kv.count > 1 ? (String(kv[1]).removingPercentEncoding ?? String(kv[1])) : ""
            result[key] = value
        }
        return result
    }

    /// Sends an HTTP response and gracefully half-closes (writes the FIN) so the
    /// peer reads the body before the socket goes away.
    private static func respondAndClose(
        _ conn: NWConnection,
        status: String,
        body: String,
        contentType: String = "text/plain; charset=utf-8",
        onSent: (@Sendable () -> Void)? = nil
    ) {
        let bodyData = Data(body.utf8)
        var header = ""
        header += "HTTP/1.1 \(status)\r\n"
        header += "Content-Type: \(contentType)\r\n"
        header += "Content-Length: \(bodyData.count)\r\n"
        header += "Connection: close\r\n"
        header += "\r\n"
        var response = Data(header.utf8)
        response.append(bodyData)

        conn.send(content: response, isComplete: false, completion: .contentProcessed { error in
            if let error {
                logger.error("send error: \(String(describing: error))")
                conn.cancel()
                onSent?()
                return
            }
            conn.send(content: nil, isComplete: true, completion: .contentProcessed { _ in
                conn.cancel()
                onSent?()
            })
        })
    }

    private func finish(_ result: Result<[String: String], Error>) {
        guard !didFinish else { return }
        didFinish = true
        for l in listeners { l.cancel() }
        listeners = []
        if let cont = callbackContinuation {
            callbackContinuation = nil
            switch result {
            case .success(let v): cont.resume(returning: v)
            case .failure(let e): cont.resume(throwing: e)
            }
        } else {
            pendingResult = result
        }
    }
}
