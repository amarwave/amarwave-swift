import Foundation
import Network

// MARK: - AmarWaveConnection

/// Manages the WebSocket lifecycle for an AmarWave client.
///
/// Handles connecting, ping/pong keep-alive, and exponential-backoff reconnects.
/// You typically don't use this class directly — interact with it through
/// `AmarWave.connection` to observe state changes.
///
/// ```swift
/// aw.connection.bind(event: "connected") { _ in
///     print("Socket ID:", aw.connection.socketId ?? "?")
/// }
/// aw.connection.bind(event: "disconnected") { _ in
///     print("Disconnected — retrying…")
/// }
/// ```
public final class AmarWaveConnection: NSObject, URLSessionWebSocketDelegate {

    // MARK: - Public State

    /// Current lifecycle state of the connection.
    public var state: ConnectionState { lock.lock(); defer { lock.unlock() }; return _state }

    /// The socket ID assigned by the server after a successful connection.
    public var socketId: String? { lock.lock(); defer { lock.unlock() }; return _socketId }

    // MARK: - Internal Callbacks (used by AmarWave)

    /// Event, channel, data and the event's ID.
    var onMessage: ((String, String?, Any, String?) -> Void)?
    var onReconnected: (() -> Void)?
    var onStateChange: ((ConnectionState) -> Void)?

    // MARK: - Private

    private let appKey: String
    private let config: AmarWaveConfiguration

    private var webSocketTask: URLSessionWebSocketTask?
    private var urlSession: URLSession?

    private var connectTimer: DispatchWorkItem?
    private var pingTimer: DispatchWorkItem?
    private var pongTimer: DispatchWorkItem?
    private var reconnectTimer: DispatchWorkItem?

    private var _state: ConnectionState = .initialized
    private var _socketId: String?
    private var retryCount: Int = 0
    /// `connect()` was called, and nobody disconnected since.
    private var wanted: Bool = false

    private var pathMonitor: NWPathMonitor?
    private var lastPath: (online: Bool, interface: String?)?
    private var appObservers: [NSObjectProtocol] = []

    private var eventHandlers: [String: [(Any) -> Void]] = [:]
    /// Guards everything above. Never held while a handler runs.
    private let lock = NSLock()

    // MARK: - Init

    init(appKey: String, configuration: AmarWaveConfiguration) {
        self.appKey = appKey
        self.config = configuration
        super.init()
    }

    // MARK: - Public API

    /// Bind a closure to a connection lifecycle event.
    ///
    /// Supported events: `"connected"`, `"disconnected"`, `"connecting"`,
    /// `"failed"`, `"error"`, `"state_change"`.
    ///
    /// - Parameters:
    ///   - event: Event name.
    ///   - handler: Closure called with event-specific data.
    /// - Returns: `self` for chaining.
    @discardableResult
    public func bind(event: String, handler: @escaping (Any) -> Void) -> Self {
        lock.lock()
        eventHandlers[event, default: []].append(handler)
        lock.unlock()
        return self
    }

    /// Remove all handlers for a specific event.
    @discardableResult
    public func unbind(event: String) -> Self {
        lock.lock()
        eventHandlers.removeValue(forKey: event)
        lock.unlock()
        return self
    }

    /// Send a JSON-serialisable dictionary over the WebSocket.
    public func send(_ message: [String: Any]) {
        lock.lock()
        let current = _state == .connected ? webSocketTask : nil
        lock.unlock()
        guard let task = current else { return }
        do {
            let data = try JSONSerialization.data(withJSONObject: message)
            let string = String(decoding: data, as: UTF8.self)
            task.send(.string(string)) { [weak self] error in
                if let error {
                    print("[AmarWave] Send error: \(error.localizedDescription)")
                    self?.fireHandlers(event: "error", data: error)
                }
            }
        } catch {
            print("[AmarWave] JSON serialisation error: \(error)")
        }
    }

    // MARK: - Internal

    func connect() {
        lock.lock()
        guard _state != .connecting, _state != .connected else { lock.unlock(); return }
        wanted = true
        retryCount = 0
        reconnectTimer?.cancel()
        lock.unlock()
        startWatching()
        openSocket()
    }

    func disconnect() {
        stopWatching()
        change(to: .disconnected) {
            wanted = false
            retryCount = 0
            webSocketTask?.cancel(with: .goingAway, reason: nil)
            forgetSocket()
            return true
        }
    }

    /// See now whether the connection still works, and connect again if not.
    func check() {
        lock.lock()
        let idle = wanted && webSocketTask == nil
        if idle {
            retryCount = 0
            reconnectTimer?.cancel()
        }
        lock.unlock()
        if idle { openSocket() } else { sendPing() }
    }

    // MARK: - Socket lifecycle

    private func openSocket() {
        let scheme = config.useTLS ? "wss" : "ws"
        let port   = config.useTLS ? config.wssPort : config.wsPort
        let defaultPort = config.useTLS ? 443 : 80
        let portSuffix  = port == defaultPort ? "" : ":\(port)"
        guard let url = URL(string: "\(scheme)://\(config.wsHost)\(portSuffix)\(config.wsPath)?app_key=\(appKey)&members=1") else {
            print("[AmarWave] Invalid WebSocket URL.")
            change(to: .failed) { true }
            return
        }

        var opened: URLSessionWebSocketTask?
        change(to: .connecting) {
            guard wanted, webSocketTask == nil else { return false } // another thread was faster
            let session = URLSession(configuration: .default, delegate: self, delegateQueue: nil)
            let task = session.webSocketTask(with: url)
            urlSession = session
            webSocketTask = task
            opened = task
            connectTimer = after(config.connectTimeout) { connection in
                guard connection.isCurrent(task) else { return }
                print("[AmarWave] Connecting took too long.")
                connection.fireHandlers(event: "error", data: URLError(.timedOut))
                connection.closed(task)
            }
            return true
        }
        guard let task = opened else { return }
        task.resume()
        receiveNext(task)
    }

    private func receiveNext(_ task: URLSessionWebSocketTask) {
        task.receive { [weak self] result in
            // A socket that was given up can still report something later.
            guard let self, self.isCurrent(task) else { return }
            switch result {
            case .failure(let error):
                print("[AmarWave] Receive error: \(error.localizedDescription)")
                self.closed(task)
            case .success(let message):
                self.stopPongTimer() // any message shows that the connection works
                self.resetPingTimer()
                switch message {
                case .string(let text):    self.parseMessage(text, task)
                case .data(let data):      self.parseMessage(String(decoding: data, as: UTF8.self), task)
                @unknown default:          break
                }
                self.receiveNext(task) // recursive — keep reading
            }
        }
    }

    private func isCurrent(_ task: URLSessionWebSocketTask) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return task === webSocketTask
    }

    /// Changes the state and tells it, when `update` agrees. `update` runs under the lock.
    @discardableResult
    private func change(to new: ConnectionState, _ update: () -> Bool) -> Bool {
        lock.lock()
        guard update() else { lock.unlock(); return false }
        let old = _state
        _state = new
        lock.unlock()
        if new != old {
            onStateChange?(new)
            fireHandlers(event: new.rawValue, data: new.rawValue)
            fireHandlers(event: "state_change", data: ["previous": old.rawValue, "current": new.rawValue])
        }
        return true
    }

    /// Runs `action` later on the main thread.
    private func after(_ seconds: TimeInterval, _ action: @escaping (AmarWaveConnection) -> Void) -> DispatchWorkItem {
        let item = DispatchWorkItem { [weak self] in
            if let self { action(self) }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: item)
        return item
    }

    // MARK: - URLSessionWebSocketDelegate

    public func urlSession(
        _ session: URLSession,
        webSocketTask: URLSessionWebSocketTask,
        didOpenWithProtocol protocol: String?
    ) {
        // Wait for the server's connection_established message
    }

    public func urlSession(
        _ session: URLSession,
        webSocketTask: URLSessionWebSocketTask,
        didCloseWith closeCode: URLSessionWebSocketTask.CloseCode,
        reason: Data?
    ) {
        closed(webSocketTask, code: closeCode.rawValue)
    }

    // MARK: - Message parsing

    private func parseMessage(_ text: String, _ task: URLSessionWebSocketTask) {
        guard let data = text.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let event = json["event"] as? String else { return }

        let rawData = json["data"]
        let channel = json["channel"] as? String

        // Parse nested JSON string (server sends data as a JSON-encoded string)
        let parsedData: Any
        if let dataString = rawData as? String,
           let innerData = dataString.data(using: .utf8),
           let innerJson = try? JSONSerialization.jsonObject(with: innerData) {
            parsedData = innerJson
        } else {
            parsedData = rawData ?? [:]
        }

        switch event {
        case "amarwave:connection_established":
            if let dict = parsedData as? [String: Any],
               let socketId = dict["socket_id"] as? String {
                let connected = change(to: .connected) {
                    guard task === webSocketTask else { return false }
                    _socketId = socketId
                    retryCount = 0
                    connectTimer?.cancel()
                    return true
                }
                if connected { onReconnected?() }   // always resubscribe — covers initial connect and reconnect
            }

        case "amarwave:ping":
            send(["event": "amarwave:pong", "data": [:]])

        case "amarwave:pong":
            break

        case "amarwave:error":
            fireHandlers(event: "error", data: parsedData)

        default:
            onMessage?(event, channel, parsedData, json["id"] as? String)
        }
    }

    // MARK: - Ping / Pong

    /// Restart the one-shot inactivity timer. Called on every received message,
    /// so the timer measures true inactivity, not elapsed time.
    private func resetPingTimer() {
        lock.lock(); defer { lock.unlock() }
        pingTimer?.cancel()
        pingTimer = webSocketTask == nil ? nil : after(config.activityTimeout) { $0.sendPing() }
    }

    private func sendPing() {
        lock.lock()
        guard let task = webSocketTask, _state == .connected, pongTimer == nil else { lock.unlock(); return }
        pongTimer = after(config.pongTimeout) { connection in
            guard connection.isCurrent(task) else { return }
            print("[AmarWave] Pong timeout — reconnecting.")
            connection.closed(task)
        }
        lock.unlock()
        let statsData: [String: Any] = config.disableStats ? ["stats": false] : [:]
        send(["event": "amarwave:ping", "data": statsData])
    }

    private func stopPongTimer() {
        lock.lock(); defer { lock.unlock() }
        pongTimer?.cancel()
        pongTimer = nil
    }

    // MARK: - Reconnect

    /// The connection of `task` ended. Does nothing when that is already known.
    private func closed(_ task: URLSessionWebSocketTask, code: Int = 0) {
        var gaveUp = false
        change(to: .disconnected) {
            guard task === webSocketTask else { return false }
            forgetSocket()
            if code == AmarWave.userDisconnected { wanted = false }
            guard wanted else { return true }
            if config.maxRetries > 0 && retryCount >= config.maxRetries {
                gaveUp = true
            } else {
                let delay = config.delay(retryCount)
                retryCount += 1
                print("[AmarWave] Reconnecting in \(String(format: "%.1f", delay))s (attempt \(retryCount))…")
                reconnectTimer = after(delay) { $0.openSocket() }
            }
            return true
        }
        // Not when a listener called connect() or disconnect() meanwhile.
        if gaveUp { change(to: .failed) { wanted && webSocketTask == nil } }
    }

    /// Under the lock. Does not wait for the other side, which a dead connection never answers.
    private func forgetSocket() {
        [connectTimer, pingTimer, pongTimer, reconnectTimer].forEach { $0?.cancel() }
        pongTimer = nil
        webSocketTask?.cancel()
        webSocketTask = nil
        urlSession?.invalidateAndCancel()
        urlSession = nil
        _socketId = nil
    }

    // MARK: - Network and app

    /// Notices that the network changed or that the app was opened again.
    private func startWatching() {
        lock.lock(); defer { lock.unlock() }
        guard pathMonitor == nil else { return }

        let monitor = NWPathMonitor()
        lastPath = nil
        monitor.pathUpdateHandler = { [weak self] path in
            self?.networkChanged(online: path.status == .satisfied, interface: path.availableInterfaces.first?.name)
        }
        monitor.start(queue: .main)
        pathMonitor = monitor

        // By name, because UIKit and AppKit are not on every platform.
        appObservers = ["UIApplicationWillEnterForegroundNotification", "NSApplicationDidBecomeActiveNotification"].map {
            NotificationCenter.default.addObserver(forName: Notification.Name($0), object: nil, queue: nil) { [weak self] _ in
                self?.check()
            }
        }
    }

    private func stopWatching() {
        lock.lock(); defer { lock.unlock() }
        pathMonitor?.cancel()
        pathMonitor = nil
        appObservers.forEach { NotificationCenter.default.removeObserver($0) }
        appObservers = []
    }

    func networkChanged(online: Bool, interface: String?) {
        lock.lock()
        let last = lastPath
        lastPath = (online, interface)
        lock.unlock()
        // The first report only tells how it is now.
        guard let last, online, !last.online || last.interface != interface else { return }
        check()
    }

    // MARK: - Event firing

    private func fireHandlers(event: String, data: Any) {
        lock.lock()
        let handlers = eventHandlers[event] ?? []
        lock.unlock()
        handlers.forEach { $0(data) }
    }
}
