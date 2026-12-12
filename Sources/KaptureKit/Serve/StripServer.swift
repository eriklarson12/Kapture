import Foundation
import Network

public enum StripServerError: Error, Equatable {
    case startFailed(String)
    case noPort
}

extension StripServerError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .startFailed(let detail):
            "Sharing could not start. \(detail) Turn Share off and on again."
        case .noPort:
            "Sharing started without a network port. Turn Share off and on again."
        }
    }
}

/// A small HTTP/1.1 server for handing a strip to a phone: one request per
/// connection, at most `maxConnections` at once, and a connection that stalls
/// before its head is complete is closed after `idleTimeout`.
/// Parsing, routing and the page are tested values elsewhere; this is just the thin socket layer.
@MainActor
public final class StripServer {
    public typealias Handler = @Sendable (HTTPRequest) async -> HTTPResponse

    /// Enough for a crowd round the booth, few enough that the renders they
    /// trigger cannot starve the camera. The next connection gets a 503.
    public static let maxConnections = 8

    /// The port the listener actually got, which is only known once it is up.
    public private(set) var port: UInt16?

    private let handle: Handler
    private let idleTimeout: Duration
    private let loopbackOnly: Bool
    private let connections = ConnectionCount(limit: StripServer.maxConnections)
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "com.eriklarson.kapture.server")

    /// `loopbackOnly` binds 127.0.0.1 rather than every interface, which a
    /// test wants and a phone on the Wi-Fi cannot reach.
    public init(
        idleTimeout: Duration = .seconds(10),
        loopbackOnly: Bool = false,
        handle: @escaping Handler
    ) {
        self.idleTimeout = idleTimeout
        self.loopbackOnly = loopbackOnly
        self.handle = handle
    }

    /// Connections admitted and not yet closed. A turned-away one is not counted.
    var liveConnections: Int { connections.count }

    public var isRunning: Bool { listener != nil }

    /// Starts on an ephemeral port and waits until actually listening. Nothing
    /// to configure or collide with — the QR code doesn't care what the number is.
    @discardableResult
    public func start() async throws -> UInt16 {
        if let port { return port }

        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        let listener: NWListener
        do {
            if loopbackOnly {
                parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
                listener = try NWListener(using: parameters)
            } else {
                listener = try NWListener(using: parameters, on: .any)
            }
        } catch {
            throw StripServerError.startFailed(error.localizedDescription)
        }

        let handle = self.handle
        let queue = self.queue
        let idleTimeout = self.idleTimeout
        let connections = self.connections
        listener.newConnectionHandler = { connection in
            // Counted here, on accept, so a burst cannot all slip in before
            // the first of them is counted.
            let admitted = connections.admit()
            Task {
                await Self.serve(
                    connection,
                    on: queue,
                    idleTimeout: idleTimeout,
                    handle: admitted ? handle : Self.busy
                )
                if admitted { connections.release() }
            }
        }

        do {
            let port: UInt16 = try await withCheckedThrowingContinuation { continuation in
                let gate = Gate(continuation)
                listener.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        if let port = listener.port?.rawValue {
                            gate.finish(.success(port))
                        } else {
                            gate.finish(.failure(StripServerError.noPort))
                        }
                    case .failed(let error), .waiting(let error):
                        gate.finish(
                            .failure(StripServerError.startFailed(error.localizedDescription))
                        )
                    default:
                        break
                    }
                }
                listener.start(queue: queue)
            }
            self.listener = listener
            self.port = port
            return port
        } catch {
            listener.cancel()
            throw error
        }
    }

    public func stop() {
        listener?.cancel()
        listener = nil
        port = nil
    }

    /// A turned-away connection still has its head read before the 503 goes
    /// out: closing on unread bytes can reset the socket and lose the answer.
    private static let busy: Handler = { _ in
        .text(HTTPStatus.serviceUnavailable.reason, status: .serviceUnavailable)
    }

    private static func serve(
        _ connection: NWConnection,
        on queue: DispatchQueue,
        idleTimeout: Duration,
        handle: Handler
    ) async {
        connection.start(queue: queue)
        defer { connection.cancel() }

        // Cancelling the connection ends the pending receive, which ends this
        // loop. Only the head is timed; a slow render is not the phone's fault.
        let deadline = Task {
            try await Task.sleep(for: idleTimeout)
            connection.cancel()
        }
        defer { deadline.cancel() }

        var head = Data()
        while true {
            switch HTTPRequest.parse(head) {
            case .request(let request):
                deadline.cancel()
                await send(answer(to: request, handle: handle), over: connection)
                return
            case .refused(let status):
                deadline.cancel()
                await send(.text(status.reason, status: status), over: connection)
                return
            case .incomplete:
                guard let chunk = await receive(connection) else { return }
                head.append(chunk)
            }
        }
    }

    /// GET and HEAD only. HEAD still runs the handler so its reported length
    /// matches what a GET would actually send.
    private static func answer(to request: HTTPRequest, handle: Handler) async -> HTTPResponse {
        switch request.method {
        case "GET": await handle(request)
        case "HEAD": await handle(request).headOnly()
        default: .text(HTTPStatus.methodNotAllowed.reason, status: .methodNotAllowed)
        }
    }

    private static func receive(_ connection: NWConnection) async -> Data? {
        await withCheckedContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, _, _ in
                continuation.resume(returning: data?.isEmpty == false ? data : nil)
            }
        }
    }

    private static func send(_ response: HTTPResponse, over connection: NWConnection) async {
        await withCheckedContinuation { continuation in
            connection.send(
                content: response.serialize(),
                isComplete: true,
                completion: .contentProcessed { _ in continuation.resume() }
            )
        }
    }
}

/// Resumes a continuation exactly once. `stateUpdateHandler` can report ready
/// then failed, and a continuation resumed twice traps (ADR-009).
private final class Gate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<UInt16, Error>?

    init(_ continuation: CheckedContinuation<UInt16, Error>) {
        self.continuation = continuation
    }

    func finish(_ result: Result<UInt16, Error>) {
        lock.lock()
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.resume(with: result)
    }
}

/// Live connections, counted from the listener's queue and released from
/// wherever a connection's task ends, so it is a lock rather than an actor.
private final class ConnectionCount: @unchecked Sendable {
    private let lock = NSLock()
    private let limit: Int
    private var live = 0

    init(limit: Int) {
        self.limit = limit
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return live
    }

    /// Counts the connection only if it fits; a refused one is never released.
    func admit() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard live < limit else { return false }
        live += 1
        return true
    }

    func release() {
        lock.lock()
        defer { lock.unlock() }
        live -= 1
    }
}
