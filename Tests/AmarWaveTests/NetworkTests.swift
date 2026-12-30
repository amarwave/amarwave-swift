import Network
import XCTest
@testable import AmarWave

/// A small WebSocket server that can fail in different ways.
private final class SocketServer {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "test-server")
    private let dead: (Int) -> Bool
    private var open: [NWConnection] = []
    private var _tries = 0
    private var _subs: [[String: Any]] = []

    var tries: Int { queue.sync { _tries } }
    var subs: [[String: Any]] { queue.sync { _subs } }
    var port: Int { Int(listener.port?.rawValue ?? 0) }

    /// `dead`: connections that are open but never answer. `webSocket` false: nothing is answered at all.
    init(port: Int = 0, webSocket: Bool = true, dead: @escaping (Int) -> Bool = { _ in false }) throws {
        self.dead = dead
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        if webSocket {
            parameters.defaultProtocolStack.applicationProtocols.insert(NWProtocolWebSocket.Options(), at: 0)
        }
        listener = try NWListener(using: parameters, on: NWEndpoint.Port(rawValue: UInt16(port)) ?? .any)
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { state in
            if case .ready = state { ready.signal() }
        }
        listener.newConnectionHandler = { [weak self] connection in self?.accept(connection, webSocket) }
        listener.start(queue: queue)
        XCTAssertEqual(ready.wait(timeout: .now() + 5), .success)
    }

    private func accept(_ connection: NWConnection, _ webSocket: Bool) {
        _tries += 1
        let n = _tries
        open.append(connection)
        connection.stateUpdateHandler = { [weak self] state in
            guard webSocket, case .ready = state else { return }
            self?.send(connection, "amarwave:connection_established", ["socket_id": "\(n).5"])
            self?.receive(connection, n)
        }
        connection.start(queue: queue)
    }

    private func send(_ connection: NWConnection, _ event: String, _ data: [String: Any], _ more: [String: Any] = [:]) {
        let message = more.merging(["event": event, "data": data]) { $1 }
        let context = NWConnection.ContentContext(identifier: "text", metadata: [NWProtocolWebSocket.Metadata(opcode: .text)])
        connection.send(content: try? JSONSerialization.data(withJSONObject: message), contentContext: context,
                        isComplete: true, completion: .contentProcessed { _ in })
    }

    private func receive(_ connection: NWConnection, _ n: Int) {
        connection.receiveMessage { [weak self] content, _, _, error in
            guard let self, error == nil else { return }
            if let content, !self.dead(n),
               let message = (try? JSONSerialization.jsonObject(with: content)) as? [String: Any],
               let data = message["data"] as? [String: Any] {
                switch message["event"] as? String {
                case "amarwave:ping":
                    self.send(connection, "amarwave:pong", [:])
                case "amarwave:subscribe":
                    self._subs.append(data)
                    self.send(connection, "amarwave_internal:subscription_succeeded", [:],
                              ["channel": data["channel"] ?? "", "id": "\(n)-0"])
                default:
                    break
                }
            }
            if content != nil { self.receive(connection, n) }
        }
    }

    func drop() {
        queue.sync {
            open.forEach { $0.forceCancel() }
            open = []
        }
    }

    func stop() {
        listener.cancel()
        drop()
    }
}

/// The server of the shop, which signs. Nothing leaves this computer.
private final class AuthServer: URLProtocol {
    private static let lock = NSLock()
    private static var _asked = 0
    static var asked: Int {
        get { lock.lock(); defer { lock.unlock() }; return _asked }
        set { lock.lock(); defer { lock.unlock() }; _asked = newValue }
    }

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "auth.example.com" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        Self.asked += 1
        var status = 200
        var body   = #"{"auth":"k:sig"}"#
        switch Self.asked {
        case 1:  status = 503
        case 2:  client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost)); return
        case 3:  body = "<html>" // the login page of a public Wi-Fi
        case 4:  break
        default: status = 403
        }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!,
                            cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

/// A bad network, against a small local server.
final class NetworkTests: XCTestCase {

    private func client(_ server: SocketServer, _ change: (inout AmarWaveConfiguration) -> Void = { _ in }) -> AmarWave {
        var config = AmarWaveConfiguration(wsHost: "127.0.0.1", wsPort: server.port, reconnectDelay: 0.005, maxReconnectDelay: 0.02)
        change(&config)
        let aw = AmarWave(appKey: "k", configuration: config)
        addTeardownBlock {
            aw.disconnect()
            server.stop()
        }
        return aw
    }

    private func wait(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    private func until(_ what: String, line: UInt = #line, _ check: () -> Bool) {
        let end = Date().addingTimeInterval(10)
        while !check() {
            if Date() > end { return XCTFail("timeout: \(what)", line: line) }
            wait(0.005)
        }
    }

    func testComesBackAfterALongOutage() throws {
        let first = try SocketServer()
        let port  = first.port
        let aw    = client(first)
        var tries = 0
        aw.connection.bind(event: "disconnected") { _ in tries += 1 }
        let news = aw.subscribe(to: "news")
        until("subscribed") { news.isSubscribed }
        first.stop()
        until("many tries") { tries > 12 }
        XCTAssertFalse(news.isSubscribed)

        let second = try SocketServer(port: port)
        defer { second.stop() }
        until("subscribed again") { news.isSubscribed }
        XCTAssertEqual(second.subs.count, 1)
        XCTAssertEqual(second.subs.first?["last_event_id"] as? String, "1-0")
        aw.disconnect()
    }

    func testStillGivesUpWithMaxRetries() throws {
        let server = try SocketServer()
        let aw = client(server) { $0.maxRetries = 2 }
        until("connected") { aw.connection.state == .connected }
        server.stop()
        until("failed") { aw.connection.state == .failed }
        wait(0.2)
        XCTAssertEqual(aw.connection.state, .failed)
    }

    func testLeavesADeadConnection() throws {
        let server = try SocketServer(dead: { $0 == 1 })
        let aw = client(server) { $0.activityTimeout = 0.1; $0.pongTimeout = 0.3 }
        until("a second connection") { server.tries == 2 }
        wait(1)
        XCTAssertEqual(server.tries, 2, "the good connection stays")
        XCTAssertEqual(aw.connection.state, .connected)
    }

    func testDoesNotWaitForeverWhileConnecting() throws {
        let server = try SocketServer(webSocket: false)
        let aw = client(server) { $0.connectTimeout = 0.2 }
        until("three tries") { server.tries >= 3 }
        XCTAssertNotEqual(aw.connection.state, .connected)
    }

    func testAsksTheAuthEndpointAgainButNotAfterARefusal() throws {
        URLProtocol.registerClass(AuthServer.self)
        defer { URLProtocol.unregisterClass(AuthServer.self) }
        AuthServer.asked = 0
        let server = try SocketServer()
        let aw = client(server) {
            $0.authEndpoint     = "https://auth.example.com/channel"
            $0.userAuthEndpoint = "https://auth.example.com/user"
        }
        var errors: [String] = []
        let orders = aw.subscribe(to: "private-orders").bind(event: "error") { errors.append($0 as? String ?? "?") }
        until("subscribed") { orders.isSubscribed }
        XCTAssertEqual(AuthServer.asked, 4)
        XCTAssertEqual(errors, ["Auth failed: HTTP 503"])
        XCTAssertEqual(server.subs.first?["auth"] as? String, "k:sig")

        var failed: [String] = []
        aw.user.bind(event: "error") { failed.append($0 as? String ?? "?") }
        aw.signin()
        aw.signin()
        until("refused") { !failed.isEmpty }
        wait(0.2)
        XCTAssertEqual(failed, ["Auth failed: HTTP 403"])
        XCTAssertEqual(AuthServer.asked, 5)
    }

    func testComesBackAtOnce() throws {
        let server = try SocketServer(dead: { $0 == 1 })
        let aw = client(server) {
            $0.reconnectDelay    = 60
            $0.maxReconnectDelay = 60
            $0.pongTimeout       = 0.3
        }
        until("connected") { aw.connection.state == .connected }
        aw.checkConnection()
        until("the dead connection is noticed") { aw.connection.state == .disconnected }

        // The app is opened again
        NotificationCenter.default.post(name: Notification.Name("NSApplicationDidBecomeActiveNotification"), object: nil)
        until("back at once") { aw.connection.state == .connected }
        XCTAssertEqual(server.tries, 2)

        // The network is back
        server.drop()
        until("lost") { aw.connection.state == .disconnected }
        aw.connection.networkChanged(online: false, interface: nil)
        XCTAssertEqual(aw.connection.state, .disconnected)
        aw.connection.networkChanged(online: true, interface: "en0")
        until("back at once") { aw.connection.state == .connected }
        aw.checkConnection() // a working connection stays
        wait(0.6)
        XCTAssertEqual(server.tries, 3)
        XCTAssertEqual(aw.connection.state, .connected)

        aw.disconnect()
        aw.checkConnection()
        NotificationCenter.default.post(name: Notification.Name("NSApplicationDidBecomeActiveNotification"), object: nil)
        wait(0.1)
        XCTAssertEqual(aw.connection.state, .disconnected)
        XCTAssertEqual(server.tries, 3)
    }

    func testDisconnectAndConnectDirectlyAfterEachOther() throws {
        let server = try SocketServer()
        let aw   = client(server)
        let news = aw.subscribe(to: "news")
        until("subscribed") { news.isSubscribed }
        aw.disconnect()
        aw.connect()
        until("subscribed again") { news.isSubscribed }
        server.drop()
        until("one more") { server.tries == 3 && news.isSubscribed }
        wait(0.3)
        XCTAssertEqual(server.tries, 3)
    }

    func testWaitsLongerWithEachTry() {
        let config = AmarWaveConfiguration()
        for (tries, longest) in [(0, 1.0), (1, 2), (3, 8), (10, 30), (100_000, 30)] {
            for _ in 0..<20 {
                let delay = config.delay(tries)
                XCTAssertTrue(delay >= longest / 2 && delay <= longest, "\(tries): \(delay)")
            }
        }
    }
}
