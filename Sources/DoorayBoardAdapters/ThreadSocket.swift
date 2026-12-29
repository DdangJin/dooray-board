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
    case messageChanged(MessageChange)
    case renamed(channelId: String, title: String)
    /// A room's or the account's preferences changed.
    case settingsChanged
    case disconnected
    /// An attempt ended before the connection opened. The transport keeps trying.
    case connectFailed
}

package protocol ThreadSocketConnectionTransport: AnyObject, Sendable {
    var httpStatusCode: Int? { get }
    func resume()
    func sendText(_ text: String, completion: @escaping @Sendable ((any Error)?) -> Void)
    func receive(completion: @escaping @Sendable (Result<URLSessionWebSocketTask.Message, any Error>) -> Void)
    func cancel()
}

package protocol ThreadSocketHeartbeatTimer: AnyObject, Sendable {
    func setEventHandler(_ handler: @escaping @Sendable () -> Void)
    func schedule(deadline: DispatchTime, repeating: DispatchTimeInterval?)
    func resume()
    func cancel()
}

package typealias ThreadSocketTransportFactory = @Sendable (
    _ request: URLRequest,
    _ onOpen: @escaping @Sendable () -> Void,
    _ onClose: @escaping @Sendable () -> Void
) -> any ThreadSocketConnectionTransport

package typealias ThreadSocketHeartbeatFactory = @Sendable (_ queue: DispatchQueue) -> any ThreadSocketHeartbeatTimer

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

    private final class LiveTransport: ThreadSocketConnectionTransport, @unchecked Sendable {
        let session: URLSession
        let socket: URLSessionWebSocketTask
        var httpStatusCode: Int? { (socket.response as? HTTPURLResponse)?.statusCode }

        init(
            request: URLRequest,
            onOpen: @escaping @Sendable () -> Void,
            onClose: @escaping @Sendable () -> Void
        ) {
            let delegate = Delegate(opened: onOpen, closed: onClose)
            let configuration = URLSessionConfiguration.ephemeral
            configuration.httpShouldSetCookies = false
            configuration.httpCookieStorage = nil
            configuration.urlCredentialStorage = nil
            configuration.urlCache = nil
            let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
            let socket = session.webSocketTask(with: request)
            socket.maximumMessageSize = 1_048_576
            self.session = session
            self.socket = socket
        }

        func resume() { socket.resume() }

        func sendText(_ text: String, completion: @escaping @Sendable ((any Error)?) -> Void) {
            socket.send(.string(text), completionHandler: completion)
        }

        func receive(completion: @escaping @Sendable (Result<URLSessionWebSocketTask.Message, any Error>) -> Void) {
            socket.receive(completionHandler: completion)
        }

        func cancel() {
            // Cancels the socket and all outstanding receive/send calls.
            session.invalidateAndCancel()
        }
    }

    private final class LiveHeartbeatTimer: ThreadSocketHeartbeatTimer, @unchecked Sendable {
        let timer: DispatchSourceTimer

        init(queue: DispatchQueue) {
            self.timer = DispatchSource.makeTimerSource(queue: queue)
        }

        func setEventHandler(_ handler: @escaping @Sendable () -> Void) {
            timer.setEventHandler(handler: handler)
        }

        func schedule(deadline: DispatchTime, repeating: DispatchTimeInterval?) {
            if let repeating {
                timer.schedule(deadline: deadline, repeating: repeating)
            } else {
                timer.schedule(deadline: deadline)
            }
        }

        func resume() { timer.resume() }
        func cancel() { timer.cancel() }
    }

    static let liveTransportFactory: ThreadSocketTransportFactory = { request, onOpen, onClose in
        LiveTransport(request: request, onOpen: onOpen, onClose: onClose)
    }

    static let liveHeartbeatFactory: ThreadSocketHeartbeatFactory = { queue in
        LiveHeartbeatTimer(queue: queue)
    }

    // The transport and its heartbeat belong to a single authorization attempt.
    private final class Connection {
        let memberId: String
        let transport: any ThreadSocketConnectionTransport
        let heartbeat: any ThreadSocketHeartbeatTimer
        var opened = false
        var awaitingPong = false
        var pongCount = 0
        var roomMessageCount = 0

        init(
            memberId: String,
            transport: any ThreadSocketConnectionTransport,
            heartbeat: any ThreadSocketHeartbeatTimer
        ) {
            self.memberId = memberId
            self.transport = transport
            self.heartbeat = heartbeat
        }

        func cancel() {
            heartbeat.cancel()
            transport.cancel()
        }
    }

    // ConsoleLogger publishes its input. Never interpolate socket URLs, errors, frames or close reasons.
    private enum Failure: String {
        case authorization, handshakeTimeout, pongTimeout, send, receive, peerClosed
    }

    private let logger: (any LoggerPort)?
    private let originals: RecentOriginals?
    private let authorize: @Sendable () async -> (request: URLRequest, memberId: String)?
    private let sleep: @Sendable (Duration) async -> Void
    private let transportFactory: ThreadSocketTransportFactory
    private let heartbeatFactory: ThreadSocketHeartbeatFactory
    private let queue = DispatchQueue(label: "io.github.ddangjin.dooray-board.thread-socket", qos: .utility)
    private let queueKey = DispatchSpecificKey<Bool>()
    private var receiver: (@Sendable (ThreadSocketEvent) -> Void)?
    private var pendingAuthorization: Task<Void, Never>?
    private var connection: Connection?
    private var generation: UInt64 = 0
    private var retrySeconds = 1

    init(
        logger: (any LoggerPort)? = nil,
        originals: RecentOriginals? = nil,
        authorize: @escaping @Sendable () async -> (request: URLRequest, memberId: String)?,
        sleep: @escaping @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) },
        transportFactory: @escaping ThreadSocketTransportFactory = ThreadSocket.liveTransportFactory,
        heartbeatFactory: @escaping ThreadSocketHeartbeatFactory = ThreadSocket.liveHeartbeatFactory
    ) {
        self.logger = logger
        self.originals = originals
        self.authorize = authorize
        self.sleep = sleep
        self.transportFactory = transportFactory
        self.heartbeatFactory = heartbeatFactory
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

        let transport = transportFactory(
            request,
            { [weak self] in
                self?.queue.async { [weak self] in self?.markConnected(token: token) }
            },
            { [weak self] in
                self?.queue.async { [weak self] in self?.disconnect(token: token, reason: .peerClosed) }
            }
        )
        let heartbeat = heartbeatFactory(queue)
        connection = Connection(memberId: memberId, transport: transport, heartbeat: heartbeat)
        heartbeat.setEventHandler { [weak self] in self?.heartbeat(token: token) }
        // The first tick also bounds a handshake that never completes.
        heartbeat.schedule(deadline: .now() + .seconds(10), repeating: nil)
        heartbeat.resume()
        transport.resume()
        receive(from: transport, token: token)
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
        connection.transport.sendText(#"{"type":"ping"}"#) { [weak self] error in
            guard error != nil else { return }
            self?.queue.async { [weak self] in self?.disconnect(token: token, reason: .send) }
        }
    }

    private func receive(from transport: any ThreadSocketConnectionTransport, token: UInt64) {
        transport.receive { [weak self] result in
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
        case let .string(text): Self.decode(Data(text.utf8), memberId: connection.memberId, logger: logger, originals: originals)
        case let .data(data): Self.decode(data, memberId: connection.memberId, logger: logger, originals: originals)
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
        receive(from: connection.transport, token: token)
    }

    private func disconnect(token: UInt64, reason: Failure) {
        guard token == generation, let connection else { return }
        self.connection = nil
        let status = connection.transport.httpStatusCode
        connection.cancel()
        retry(reason: reason, status: status, wasOpen: connection.opened)
        if connection.opened { receiver?(.disconnected) }
    }

    private func retry(reason: Failure, status: Int? = nil, wasOpen: Bool = false) {
        logger?.log("thread-socket", wasOpen ? "disconnected" : "connectFailed", level: .warning, fields: [
            "reason": .code(reason.rawValue), "http": .number(status), "retrySeconds": .number(retrySeconds),
        ])
        if !wasOpen { receiver?(.connectFailed) }
        let delay = Duration.seconds(retrySeconds)
        retrySeconds = min(retrySeconds * 2, 60)
        authorize(after: delay)
    }

    private enum Inbound {
        case channelLogCreate, channelLogUpdate, channelLogDelete, channelCreate, channelUpdate
        case threadChannelMemberJoin, threadChannelMemberLeave, channelMemberReadSeqUpdate
        case channelPreferenceUpdate, memberPreferenceUpdate

        init?(normalized: String) {
            switch normalized {
            case "channellogcreate": self = .channelLogCreate
            case "channellogupdate": self = .channelLogUpdate
            case "channellogdelete": self = .channelLogDelete
            case "channelcreate": self = .channelCreate
            case "channelupdate": self = .channelUpdate
            case "threadchannelmemberjoin": self = .threadChannelMemberJoin
            case "threadchannelmemberleave": self = .threadChannelMemberLeave
            case "channelmemberreadsequpdate": self = .channelMemberReadSeqUpdate
            case "channelpreferenceupdate": self = .channelPreferenceUpdate
            case "memberpreferenceupdate": self = .memberPreferenceUpdate
            default: return nil
            }
        }
    }

    static func decode(
        _ data: Data, memberId: String, logger: (any LoggerPort)? = nil, originals: RecentOriginals? = nil,
        languages: [String] = Locale.preferredLanguages
    ) -> (pong: Bool, events: [ThreadSocketEvent]) {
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
        // Account preferences name no room, and either change is answered by one reload.
        if inbound == .channelPreferenceUpdate || inbound == .memberPreferenceUpdate { return (false, [.settingsChanged]) }
        let payload = frame["content"] is NSNull ? frame["contents"] : frame["content"] ?? frame["contents"]
        let events: [ThreadSocketEvent]
        if let row = payload as? [String: Any] {
            guard let event = decodeRow(row, kind: inbound, memberId: memberId, originals: originals, languages: languages) else { return (false, []) }
            events = [event]
        } else if let rows = payload as? [Any] {
            events = rows.compactMap { raw in
                guard let row = raw as? [String: Any] else { return nil }
                return decodeRow(row, kind: inbound, memberId: memberId, originals: originals, languages: languages)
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
                case .connected, .connectFailed, .disconnected, .message, .messageChanged, .renamed, .settingsChanged: break
                }
            }
        }
        return (false, events)
    }

    private static func decodeRow(
        _ row: [String: Any], kind: Inbound, memberId: String, originals: RecentOriginals?, languages: [String]
    ) -> ThreadSocketEvent? {
        guard let channelId = row["channelId"] as? String,
              DoorayDeepLinkResolver.isStrictAsciiDigits(channelId) else { return nil }
        switch kind {
        case .channelLogCreate:
            let seq = DoorayChannelLogEntry.positiveSequence(in: row)
            // The user's own messages are never delivered as notifications.
            if let originals, let seq, row["senderId"] as? String != memberId {
                originals.record(ServerLogContent.localized(row, languages: languages), channelId: channelId, seq: seq)
            }
            // Only a thread's log names a parent room.
            guard let parent = row["parentChannelId"], !(parent is NSNull) else {
                return .message(channelId: channelId, seq: seq)
            }
            guard DoorayDeepLinkResolver.isStrictAsciiDigits(parent as? String) else { return nil }
            return .changed(channelId: channelId, seq: seq)
        case .channelLogUpdate:
            guard let seq = DoorayChannelLogEntry.positiveSequence(in: row), 
                  let text = DoorayChannelLogEntry.editedText(of: ServerLogContent.localized(row, languages: languages)) else { return nil }
            return .messageChanged(MessageChange(channelId: channelId, seq: seq, kind: .edited(text)))
        case .channelLogDelete:
            guard let seq = DoorayChannelLogEntry.positiveSequence(in: row) else { return nil }
            originals?.markDeleted(channelId: channelId, seq: seq)
            return .messageChanged(MessageChange(channelId: channelId, seq: seq, kind: .deleted))
        case .channelUpdate:
            guard let title = (row["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !title.isEmpty else { return nil }
            return .renamed(channelId: channelId, title: title)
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
        case .channelPreferenceUpdate, .memberPreferenceUpdate:
            return .settingsChanged
        }
        return .changed(channelId: channelId)
    }
}
