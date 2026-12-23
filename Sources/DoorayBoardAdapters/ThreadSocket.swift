import DoorayBoardCore
import Foundation

public protocol ThreadEventStreaming: AnyObject, Sendable {
    // Deliver on the transport's queue; consumers should enqueue work on their own queue.
    func start(_ receive: @escaping @Sendable (ThreadSocketEvent) -> Void)
    func stop()
}

public enum ThreadSocketEvent: Equatable, Sendable {
    case connected(memberId: String)
    case changed(channelId: String, seq: Int64? = nil)
    /// A message in an ordinary room.
    case message(channelId: String, seq: Int64? = nil)
    case unfollowed(channelId: String)
    case read(channelId: String, through: Int64)
    case disconnected
}

final class ThreadSocket: ThreadEventStreaming, @unchecked Sendable {
    private final class Delegate: NSObject, URLSessionWebSocketDelegate {
        let opened: @Sendable () -> Void
        let closed: @Sendable () -> Void

        init(opened: @escaping @Sendable () -> Void, closed: @escaping @Sendable () -> Void) {
            self.opened = opened
            self.closed = closed
        }

        func urlSession(
            _ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol _: String?
        ) {
            opened()
        }

        func urlSession(
            _ session: URLSession, webSocketTask: URLSessionWebSocketTask,
            didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?
        ) {
            closed()
        }

        func urlSession(
            _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }
    }

    // The session, socket and its heartbeat belong to a single authorization attempt.
    private final class Connection {
        let memberId: String
        let session: URLSession
        let socket: URLSessionWebSocketTask
        let heartbeat: DispatchSourceTimer
        var opened = false
        var awaitingPong = false
        var pongCount = 0
        var roomMessageCount = 0

        init(memberId: String, session: URLSession, socket: URLSessionWebSocketTask, heartbeat: DispatchSourceTimer) {
            self.memberId = memberId
            self.session = session
            self.socket = socket
            self.heartbeat = heartbeat
        }

        func cancel() {
            heartbeat.cancel()
            // Cancels the socket and all outstanding receive/send calls.
            session.invalidateAndCancel()
        }
    }

    // ConsoleLogger publishes its input. Never interpolate socket URLs, errors, frames or close reasons.
    private enum Failure: String {
        case authorization, handshakeTimeout, pongTimeout, send, receive, peerClosed
    }

    private let logger: (any LoggerPort)?
    private let authorize: @Sendable () async -> (request: URLRequest, memberId: String)?
    private let sleep: @Sendable (Duration) async -> Void
    private let queue = DispatchQueue(label: "io.github.ddangjin.dooray-board.thread-socket", qos: .utility)
    private let queueKey = DispatchSpecificKey<Bool>()
    private var receiver: (@Sendable (ThreadSocketEvent) -> Void)?
    private var pendingAuthorization: Task<Void, Never>?
    private var connection: Connection?
    private var generation: UInt64 = 0
    private var retrySeconds = 1

    init(
        logger: (any LoggerPort)? = nil,
        authorize: @escaping @Sendable () async -> (request: URLRequest, memberId: String)?,
        sleep: @escaping @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) }
    ) {
        self.logger = logger
        self.authorize = authorize
        self.sleep = sleep
        queue.setSpecific(key: queueKey, value: true)
    }

    deinit {
        pendingAuthorization?.cancel()
        connection?.cancel()
    }

    func start(_ receive: @escaping @Sendable (ThreadSocketEvent) -> Void) {
        onQueue {
            guard receiver == nil else { return }
            receiver = receive
            retrySeconds = 1
            logger?.log("thread-socket", "connecting")
            authorize(after: .zero)
        }
    }

    func stop() {
        onQueue {
            guard receiver != nil else { return }
            logger?.log("thread-socket", "stopped")
            receiver = nil
            generation &+= 1
            pendingAuthorization?.cancel()
            pendingAuthorization = nil
            connection?.cancel()
            connection = nil
        }
    }

    private func onQueue(_ body: () -> Void) {
        if DispatchQueue.getSpecific(key: queueKey) == true { body() }
        else { queue.sync(execute: body) }
    }

    private func authorize(after delay: Duration) {
        generation &+= 1
        let token = generation
        pendingAuthorization = Task { [weak self, authorize, sleep] in
            if delay != .zero { await sleep(delay) }
            guard !Task.isCancelled else { return }
            let authorization = await authorize()
            guard !Task.isCancelled else { return }
            self?.queue.async { [weak self] in
                self?.connect(authorization, token: token)
            }
        }
    }

    private func connect(_ authorization: (request: URLRequest, memberId: String)?, token: UInt64) {
        guard token == generation, receiver != nil else { return }
        pendingAuthorization = nil
        guard let (request, memberId) = authorization,
              request.url?.scheme?.lowercased() == "wss", request.url?.host?.isEmpty == false,
              DoorayDeepLinkResolver.isStrictAsciiDigits(memberId) else {
            retry(reason: .authorization)
            return
        }

        let delegate = Delegate(
            opened: { [weak self] in
                self?.queue.async { [weak self] in self?.markConnected(token: token) }
            },
            closed: { [weak self] in
                self?.queue.async { [weak self] in self?.disconnect(token: token, reason: .peerClosed) }
            }
        )
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        let socket = session.webSocketTask(with: request)
        socket.maximumMessageSize = 1_048_576
        let heartbeat = DispatchSource.makeTimerSource(queue: queue)
        connection = Connection(memberId: memberId, session: session, socket: socket, heartbeat: heartbeat)
        heartbeat.setEventHandler { [weak self] in self?.heartbeat(token: token) }
        // The first tick also bounds a handshake that never completes.
        heartbeat.schedule(deadline: .now() + .seconds(10))
        heartbeat.resume()
        socket.resume()
        receive(from: socket, token: token)
    }

    private func markConnected(token: UInt64) {
        guard token == generation, let connection, !connection.opened else { return }
        connection.opened = true
        logger?.log("thread-socket", "connected")
        connection.heartbeat.schedule(deadline: .now() + .seconds(10), repeating: .seconds(10))
        receiver?(.connected(memberId: connection.memberId))
    }

    private func heartbeat(token: UInt64) {
        guard token == generation, let connection else { return }
        guard connection.opened, !connection.awaitingPong else {
            disconnect(token: token, reason: connection.opened ? .pongTimeout : .handshakeTimeout)
            return
        }
        connection.awaitingPong = true
        connection.socket.send(.string(#"{"type":"ping"}"#)) { [weak self] error in
            guard error != nil else { return }
            self?.queue.async { [weak self] in self?.disconnect(token: token, reason: .send) }
        }
    }

    private func receive(from socket: URLSessionWebSocketTask, token: UInt64) {
        socket.receive { [weak self] result in
            self?.queue.async { [weak self] in self?.handle(result, token: token) }
        }
    }

    private func handle(_ result: Result<URLSessionWebSocketTask.Message, any Error>, token: UInt64) {
        guard token == generation, let connection else { return }
        guard case let .success(message) = result else {
            disconnect(token: token, reason: .receive)
            return
        }
        markConnected(token: token)
        guard token == generation else { return }
        let decoded = switch message {
        case let .string(text): Self.decode(Data(text.utf8), memberId: connection.memberId, logger: logger)
        case let .data(data): Self.decode(data, memberId: connection.memberId, logger: logger)
        @unknown default: (pong: false, events: [ThreadSocketEvent]())
        }
        if decoded.pong, connection.awaitingPong {
            connection.awaitingPong = false
            connection.pongCount += 1
            if connection.pongCount % 6 == 1 {
                logger?.log("thread-socket", "pong", fields: [
                    "count": .number(connection.pongCount), "roomMessages": .number(connection.roomMessageCount),
                ])
            }
            // Reset only after the server has shown the connection is healthy.
            retrySeconds = 1
        }
        for event in decoded.events {
            guard token == generation else { return }
            if case .message = event { connection.roomMessageCount += 1 }
            receiver?(event)
        }
        guard token == generation else { return }
        receive(from: connection.socket, token: token)
    }

    private func disconnect(token: UInt64, reason: Failure) {
        guard token == generation, let connection else { return }
        self.connection = nil
        let status = (connection.socket.response as? HTTPURLResponse)?.statusCode
        connection.cancel()
        retry(reason: reason, status: status, wasOpen: connection.opened)
        if connection.opened { receiver?(.disconnected) }
    }

    private func retry(reason: Failure, status: Int? = nil, wasOpen: Bool = false) {
        logger?.log("thread-socket", wasOpen ? "disconnected" : "connectFailed", level: .warning, fields: [
            "reason": .code(reason.rawValue), "http": .number(status), "retrySeconds": .number(retrySeconds),
        ])
        let delay = Duration.seconds(retrySeconds)
        retrySeconds = min(retrySeconds * 2, 60)
        authorize(after: delay)
    }

    private enum Inbound {
        case channelLogCreate, channelCreate, threadChannelMemberJoin, threadChannelMemberLeave, channelMemberReadSeqUpdate

        init?(normalized: String) {
            switch normalized {
            case "channellogcreate": self = .channelLogCreate
            case "channelcreate": self = .channelCreate
            case "threadchannelmemberjoin": self = .threadChannelMemberJoin
            case "threadchannelmemberleave": self = .threadChannelMemberLeave
            case "channelmemberreadsequpdate": self = .channelMemberReadSeqUpdate
            default: return nil
            }
        }
    }

    static func decode(_ data: Data, memberId: String, logger: (any LoggerPort)? = nil) -> (pong: Bool, events: [ThreadSocketEvent]) {
        guard let frame = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let type = frame["type"] as? String else { return (false, []) }
        let action: String
        if let rawAction = frame["action"], !(rawAction is NSNull) {
            guard let text = rawAction as? String else { return (false, []) }
            action = text
        } else {
            action = ""
        }
        let kind = type.filter { !$0.isWhitespace }.lowercased() + action.filter { !$0.isWhitespace }.lowercased()
        if kind == "pong" { return (true, []) }
        guard let inbound = Inbound(normalized: kind) else { return (false, []) }
        let payload = frame["content"] is NSNull ? frame["contents"] : frame["content"] ?? frame["contents"]
        let events: [ThreadSocketEvent]
        if let row = payload as? [String: Any] {
            guard let event = decodeRow(row, kind: inbound, memberId: memberId) else { return (false, []) }
            events = [event]
        } else if let rows = payload as? [Any] {
            events = rows.compactMap { raw in
                guard let row = raw as? [String: Any] else { return nil }
                return decodeRow(row, kind: inbound, memberId: memberId)
            }
        } else {
            return (false, [])
        }
        if let logger {
            for event in events {
                switch event {
                case .changed(let id, let seq):
                    let name: StaticString
                    switch inbound {
                    case .channelCreate: name = "channelCreate"
                    case .threadChannelMemberJoin: name = "threadChannelMemberJoin"
                    default: name = "channelLogCreate"
                    }
                    logger.log("thread-socket-rx", name, fields: ["threadId": .id(id), "seq": .number(seq)])
                case .unfollowed(let id):
                    logger.log("thread-socket-rx", "threadChannelMemberLeave", fields: ["threadId": .id(id)])
                case .read(let id, let seq):
                    // Read receipts also arrive for ordinary rooms. Only the watcher knows confirmed thread IDs.
                    logger.log("thread-socket-rx", "channelMemberReadSeqUpdate", fields: [
                        "channelId": .id(id), "readSeq": .number(seq),
                    ])
                // Ordinary rooms are far busier than threads. The heartbeat record carries their count instead.
                case .connected, .disconnected, .message: break
                }
            }
        }
        return (false, events)
    }

    private static func decodeRow(_ row: [String: Any], kind: Inbound, memberId: String) -> ThreadSocketEvent? {
        guard let channelId = row["channelId"] as? String,
              DoorayDeepLinkResolver.isStrictAsciiDigits(channelId) else { return nil }
        switch kind {
        case .channelLogCreate:
            let seq = DoorayChannelLogEntry.wireSequence(row["seq"]).flatMap { $0 == 0 ? nil : $0 }
            // Only a thread's log names a parent room.
            guard let parent = row["parentChannelId"], !(parent is NSNull) else {
                return .message(channelId: channelId, seq: seq)
            }
            guard DoorayDeepLinkResolver.isStrictAsciiDigits(parent as? String) else { return nil }
            return .changed(channelId: channelId, seq: seq)
        case .channelCreate:
            guard row["type"] as? String == "thread" else { return nil }
        case .threadChannelMemberJoin:
            guard let ids = row["memberIds"] as? [Any],
                  ids.contains(where: { $0 as? String == memberId }) else { return nil }
        case .threadChannelMemberLeave:
            guard row["memberId"] as? String == memberId else { return nil }
            return .unfollowed(channelId: channelId)
        case .channelMemberReadSeqUpdate:
            guard row["memberId"] as? String == memberId,
                  let through = DoorayChannelLogEntry.wireSequence(row["readSeq"]) else { return nil }
            return .read(channelId: channelId, through: through)
        }
        return .changed(channelId: channelId)
    }
}
