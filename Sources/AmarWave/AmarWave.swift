import CryptoKit
import Foundation

// MARK: - Cluster map

/// Maps cluster shorthand names to their resolved WebSocket and API endpoints.
///
/// Use `"default"` for the AmarWave cloud.
public let AmarWaveClusterHosts: [String: (wsHost: String, wsPort: Int, wssPort: Int, apiHost: String, apiPort: Int)] = [
    "default": ("amarwave.com",  80,   443, "amarwave.com",  443),
    "local":   ("localhost",     3001, 3001, "localhost",    8000),
    "eu":      ("amarwave.com",  80,   443, "amarwave.com",  443),
    "us":      ("amarwave.com",  80,   443, "amarwave.com",  443),
    "ap1":     ("amarwave.com",  80,   443, "amarwave.com",  443),
    "ap2":     ("amarwave.com",  80,   443, "amarwave.com",  443),
]

// MARK: - Local server

/// True for a host on the developer's own computer or local network: `localhost`, `*.localhost`, `::1`,
/// 127.x.x.x, 10.x.x.x, 172.16.x.x to 172.31.x.x and 192.168.x.x. Looks at the text only, no DNS lookup.
func isLocalHost(_ host: String) -> Bool {
    let h = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
    if h == "localhost" || h.hasSuffix(".localhost") || h == "::1" { return true }
    let parts = h.split(separator: ".", omittingEmptySubsequences: false)
    let ip = parts.compactMap { UInt8($0) }
    guard parts.count == 4, ip.count == 4 else { return false }
    return ip[0] == 127 || ip[0] == 10 || (ip[0] == 172 && (16...31).contains(ip[1])) || (ip[0] == 192 && ip[1] == 168)
}

// MARK: - Configuration

/// Configuration for the AmarWave WebSocket client.
public struct AmarWaveConfiguration {
    /// Named cluster. Automatically resolves `wsHost`, `wsPort`, `wssPort`,
    /// `apiHost`, and `apiPort` — no manual host/port setup needed.
    ///
    /// Built-in values: `"default"`, `"eu"`, `"us"`, `"ap1"`, `"ap2"`.
    /// Explicit `wsHost`/`wsPort` values still take priority over the cluster.
    public var cluster: String

    /// Hostname of the AmarWave WebSocket server.
    /// Leave `nil` (omit) when using `cluster` — resolved automatically.
    public var wsHost: String
    /// Plain-text WebSocket port (used when `useTLS` is false).
    public var wsPort: Int
    /// Secure WebSocket port (used when `useTLS` is true).
    public var wssPort: Int
    /// Whether to connect with `wss://` and TLS.
    ///
    /// Default: `true`. It is `false` by default only for a local server
    /// (`cluster: "local"`, or a `wsHost` of `localhost` or a private network IP address).
    /// iOS blocks plain `ws://` connections, so keep this `true` for the AmarWave cloud.
    public var useTLS: Bool

    /// HTTP API hostname for publishing events. Defaults to `wsHost` when `nil`.
    public var apiHost: String?
    /// HTTP API port. Used by `publish()`.
    public var apiPort: Int
    /// HTTP API trigger path. Default: "/api/v1/trigger".
    public var apiPath: String
    /// WebSocket upgrade path. Default: "/ws".
    public var wsPath: String

    /// Your AmarWave app secret. Enables client-side HMAC auth for
    /// private/presence channels — no `authEndpoint` needed.
    /// ⚠️  Do **not** ship in production apps; use `authEndpoint` instead.
    public var appSecret: String?
    /// URL of your server-side channel authentication endpoint.
    /// Required for private/presence channels when `appSecret` is nil.
    public var authEndpoint: String?
    /// Full address on your server that confirms the user for `signin()`.
    public var userAuthEndpoint: String?
    /// Extra HTTP headers to send with authentication requests.
    public var authHeaders: [String: String]

    /// Seconds of inactivity before sending a ping. Default: 25.
    public var activityTimeout: TimeInterval
    /// Base reconnect delay in seconds (exponential backoff). Default: 1.
    public var reconnectDelay: TimeInterval
    /// Maximum reconnect delay in seconds. Default: 30.
    public var maxReconnectDelay: TimeInterval
    /// Maximum number of reconnect attempts before entering `.failed` state.
    /// 0, the default, never gives up.
    public var maxRetries: Int
    /// Seconds to wait for a pong response before closing. Default: 15.
    public var pongTimeout: TimeInterval
    /// Seconds that connecting may take before it is tried again. Also for one request
    /// to your auth endpoints. Default: 20.
    public var connectTimeout: TimeInterval
    /// Disable usage stats in ping payloads. Default: false.
    public var disableStats: Bool

    /// Resolved API host — uses cluster's apiHost, then falls back to `wsHost`.
    var resolvedApiHost: String { apiHost ?? wsHost }

    /// Resolved HTTP API port.
    var resolvedApiPort: Int { apiHost != nil ? apiPort : apiPort }

    /// Supported environment variables:
    /// - `AMARWAVE_CLUSTER`      Cluster name                (default: "default")
    /// - `AMARWAVE_WS_HOST`       WebSocket hostname override
    /// - `AMARWAVE_WS_PORT`       WebSocket plain-text port override
    /// - `AMARWAVE_WSS_PORT`      WebSocket TLS port override
    /// - `AMARWAVE_WS_TLS`        'true' or 'false'           (default: true; false for a local server)
    /// - `AMARWAVE_WS_PATH`       WebSocket upgrade path       (default: /ws)
    /// - `AMARWAVE_API_HOST`      HTTP API hostname override
    /// - `AMARWAVE_API_PORT`      HTTP API port override
    /// - `AMARWAVE_API_PATH`      HTTP API trigger path        (default: /api/v1/trigger)
    /// - `AMARWAVE_APP_SECRET`    App secret for HMAC auth
    /// - `AMARWAVE_AUTH_ENDPOINT` Channel auth endpoint URL
    /// - `AMARWAVE_USER_AUTH_ENDPOINT` User sign-in endpoint URL
    public init(
        cluster: String = "default",
        wsHost: String? = nil,
        wsPort: Int? = nil,
        wssPort: Int? = nil,
        useTLS: Bool? = nil,
        wsPath: String? = nil,
        apiHost: String? = nil,
        apiPort: Int? = nil,
        apiPath: String? = nil,
        appSecret: String? = nil,
        authEndpoint: String? = nil,
        authHeaders: [String: String] = [:],
        activityTimeout: TimeInterval = 25,
        reconnectDelay: TimeInterval = 1,
        maxReconnectDelay: TimeInterval = 30,
        maxRetries: Int = 0,
        pongTimeout: TimeInterval = 15,
        disableStats: Bool = false,
        userAuthEndpoint: String? = nil,
        connectTimeout: TimeInterval = 20
    ) {
        let env = ProcessInfo.processInfo.environment
        let resolvedCluster = env["AMARWAVE_CLUSTER"] ?? cluster
        let clusterEntry = AmarWaveClusterHosts[resolvedCluster] ?? AmarWaveClusterHosts["default"]!

        self.cluster           = resolvedCluster
        let resolvedWsHost     = wsHost     ?? env["AMARWAVE_WS_HOST"]  ?? clusterEntry.wsHost

        // TLS is on by default: iOS blocks plain ws:// connections, and the AmarWave cloud is served over wss://.
        // It is off by default only for a local server. An explicit `useTLS:` argument, or the
        // AMARWAVE_WS_TLS environment variable, always wins.
        let envTLS: Bool?      = env["AMARWAVE_WS_TLS"].map { $0.lowercased() == "true" }
        let isLocalServer      = resolvedCluster == "local" || isLocalHost(resolvedWsHost)

        self.wsHost            = resolvedWsHost
        self.wsPort            = wsPort     ?? env["AMARWAVE_WS_PORT"].flatMap(Int.init)  ?? clusterEntry.wsPort
        self.wssPort           = wssPort    ?? env["AMARWAVE_WSS_PORT"].flatMap(Int.init) ?? clusterEntry.wssPort
        self.useTLS            = useTLS     ?? envTLS ?? !isLocalServer
        self.wsPath            = wsPath     ?? env["AMARWAVE_WS_PATH"]  ?? "/ws"
        self.apiHost           = apiHost    ?? env["AMARWAVE_API_HOST"]
        self.apiPort           = apiPort    ?? env["AMARWAVE_API_PORT"].flatMap(Int.init) ?? clusterEntry.apiPort
        self.apiPath           = apiPath    ?? env["AMARWAVE_API_PATH"] ?? "/api/v1/trigger"
        self.appSecret         = appSecret  ?? env["AMARWAVE_APP_SECRET"]
        self.authEndpoint      = authEndpoint ?? env["AMARWAVE_AUTH_ENDPOINT"]
        self.authHeaders       = authHeaders
        self.userAuthEndpoint  = userAuthEndpoint ?? env["AMARWAVE_USER_AUTH_ENDPOINT"]
        self.activityTimeout   = activityTimeout
        self.reconnectDelay    = reconnectDelay
        self.maxReconnectDelay = maxReconnectDelay
        self.maxRetries        = maxRetries
        self.pongTimeout       = pongTimeout
        self.disableStats      = disableStats
        self.connectTimeout    = connectTimeout
    }

    /// Seconds before the next try. Doubles with each try. Partly random, so that not everybody
    /// comes back at the same moment.
    func delay(_ tries: Int) -> TimeInterval {
        min(reconnectDelay * pow(2.0, Double(min(tries, 20))), maxReconnectDelay) * Double.random(in: 0.5...1)
    }
}

// MARK: - Connection State

/// The current lifecycle state of the WebSocket connection.
public enum ConnectionState: String, Sendable {
    case initialized
    case connecting
    case connected
    case disconnected
    case failed
}

// MARK: - AmarWave (Main Client)

/// Main AmarWave client. Manages the WebSocket connection and channel subscriptions.
///
/// Example:
/// ```swift
/// let aw = AmarWave(
///     appKey: "your-app-key",
///     appSecret: "your-app-secret",   // optional — enables client-side HMAC
///     configuration: AmarWaveConfiguration(cluster: "default")
/// )
///
/// aw.connection.bind(event: "connected") { _ in
///     print("Connected! Socket ID:", aw.connection.socketId ?? "")
/// }
///
/// let channel = aw.subscribe(to: "public-chat")
/// channel.bind(event: "message") { data in
///     if let dict = data as? [String: Any] { print("Message:", dict) }
/// }
/// ```
public class AmarWave: NSObject {

    /// Exposes connection state and lifecycle events.
    public let connection: AmarWaveConnection

    /// The signed-in user. See `signin()`.
    public let user = AmarWaveUser()

    /// Close code of the server after it disconnected the user.
    static let userDisconnected = 4009

    private var signinWanted = false
    /// The socket ID that a sign-in is running for.
    private var signingIn: String?
    private let appKey: String
    private let config: AmarWaveConfiguration
    private var channels: [String: AmarWaveChannel] = [:]
    private var allBeams: [Beams] = []
    private var callToken: String?
    private let lock = NSLock()

    // MARK: - Init

    /// Create a new AmarWave client and immediately begin connecting.
    ///
    /// - Parameters:
    ///   - appKey: Your AmarWave application key.
    ///   - appSecret: Optional shorthand — enables client-side HMAC auth for
    ///     private/presence channels (same as `configuration.appSecret`).
    ///   - configuration: Full configuration. All fields have sensible defaults.
    public init(
        appKey: String,
        appSecret: String? = nil,
        configuration: AmarWaveConfiguration = AmarWaveConfiguration()
    ) {
        precondition(!appKey.isEmpty, "AmarWave: appKey must not be empty.")
        var cfg = configuration
        if let s = appSecret, cfg.appSecret == nil { cfg.appSecret = s }

        self.appKey     = appKey
        self.config     = cfg
        self.connection = AmarWaveConnection(appKey: appKey, configuration: cfg)
        super.init()

        connection.onMessage = { [weak self] event, channelName, data, id in
            guard let self else { return }
            self.handleMessage(event: event, channelName: channelName, data: data, id: id)
        }
        connection.onReconnected = { [weak self] in
            self?.resubscribeAll()
            self?.signinIfWanted()
        }
        connection.onStateChange = { [weak self] state in
            guard let self, state != .connected else { return }
            self.user.left()
            self.allChannels.forEach { $0.setSubscribed(false) }
        }
        connection.bind(event: "error") { [weak self] data in
            if let message = (data as? [String: Any])?["message"] as? String, message.hasPrefix("user sign-in") {
                self?.user.fire("error", message)
            }
        }
        connection.connect()
    }

    deinit {
        connection.disconnect()
    }

    // MARK: - Public API

    /// Subscribe to a channel and return the channel object.
    ///
    /// If the subscription already exists, the existing channel is returned.
    ///
    /// - Parameter channelName: e.g. `"chat-room-1"`, `"private-orders"`,
    ///   or `"presence-lobby"`.
    @discardableResult
    public func subscribe(to channelName: String) -> AmarWaveChannel {
        lock.lock()
        if let existing = channels[channelName] {
            lock.unlock()
            return existing
        }

        let publishFn: AmarWaveChannel.PublishFn = { [weak self] event, data, completion in
            self?.publish(channel: channelName, event: event, data: data, completion: completion)
        }

        let clientEventFn: AmarWaveChannel.ClientEventFn = { [weak self] event, data in
            guard let self, self.connection.state == .connected else { return false }
            self.connection.send(["event": event, "channel": channelName, "data": data])
            return true
        }

        let channel: AmarWaveChannel = channelName.hasPrefix("presence-")
            ? AmarWavePresenceChannel(name: channelName, publish: publishFn, clientEvent: clientEventFn)
            : AmarWaveChannel(name: channelName, publish: publishFn, clientEvent: clientEventFn)

        channels[channelName] = channel
        lock.unlock()

        sendSubscribe(channel: channel)
        return channel
    }

    /// Unsubscribe from a channel and remove it from the client.
    public func unsubscribe(from channelName: String) {
        lock.lock()
        let removed = channels.removeValue(forKey: channelName)
        lock.unlock()

        guard removed != nil else { return }
        connection.send([
            "event": "amarwave:unsubscribe",
            "data": ["channel": channelName],
        ])
    }

    /// Return an existing channel object without subscribing. `nil` if not found.
    public func channel(_ name: String) -> AmarWaveChannel? {
        lock.lock(); defer { lock.unlock() }
        return channels[name]
    }

    /// Say which user is on this connection. Your server at `userAuthEndpoint` confirms it.
    /// After a reconnect it is done again.
    ///
    /// ```swift
    /// aw.user.bind(event: "new-order") { order in print(order) }
    /// aw.signin()
    /// ```
    public func signin() {
        lock.lock()
        signinWanted = true
        lock.unlock()
        if connection.state == .connected, user.id == nil { signinIfWanted() }
    }

    /// Connect again after `disconnect()`, or after your server disconnected this user.
    public func connect() {
        connection.connect()
    }

    /// See now whether the connection still works, and connect again if not. The package does this
    /// by itself when the network changes and when the app is opened again.
    public func checkConnection() {
        connection.check()
    }

    /// Disconnect the WebSocket and stop all reconnect attempts.
    public func disconnect() {
        connection.disconnect()
    }

    /// Publish an event to a channel via the HTTP API.
    ///
    /// - Parameters:
    ///   - channel:    Channel name.
    ///   - event:      Event name subscribers will receive.
    ///   - data:       JSON-serialisable dictionary. Defaults to `[:]`.
    ///   - completion: Called on completion with `true` on success, `false` on error.
    /// - Returns: The underlying `URLSessionDataTask` (already resumed).
    @discardableResult
    public func publish(
        channel: String,
        event: String,
        data: [String: Any] = [:],
        completion: ((Bool) -> Void)? = nil
    ) -> URLSessionDataTask? {
        guard let url = URL(string: apiUrl + config.apiPath) else {
            completion?(false); return nil
        }

        var req        = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")

        let body: [String: Any] = [
            "app_key":    appKey,
            "app_secret": config.appSecret ?? "",
            "channel":    channel,
            "name":       event,
            "data":       data,
        ]
        guard let bodyData = try? JSONSerialization.data(withJSONObject: body) else {
            completion?(false); return nil
        }
        req.httpBody = bodyData

        let task = URLSession.shared.dataTask(with: req) { _, response, error in
            if let error {
                print("[AmarWave] publish error: \(error.localizedDescription)")
                completion?(false); return
            }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            let ok     = (200..<300).contains(status)
            if !ok { print("[AmarWave] publish failed: HTTP \(status)") }
            completion?(ok)
        }
        task.resume()
        return task
    }

    /// Push notifications for this app. Create it once and keep it.
    ///
    /// - Parameters:
    ///   - authEndpoint: Full address on your server that confirms the user. Needed for `setUser`.
    ///   - authHeaders: Extra headers for `authEndpoint`, such as the login token of the user.
    ///   - defaults: Where the device is remembered.
    public func beams(
        authEndpoint: URL? = nil,
        authHeaders: [String: String] = [:],
        defaults: UserDefaults = .standard
    ) -> Beams {
        let beams = Beams(apiOrigin: apiUrl, appKey: appKey, authEndpoint: authEndpoint, authHeaders: authHeaders, defaults: defaults)
        lock.lock()
        allBeams.append(beams)
        let token = callToken
        lock.unlock()
        if let token { Task { await beams.setCallToken(token) } }
        return beams
    }

    /// The address of this iPhone for calls. AmarWaveCalls gives it, and Beams sends it.
    @_spi(Calls) public func setCallToken(_ token: String) {
        lock.lock()
        callToken = token
        let all = allBeams
        lock.unlock()
        for beams in all { Task { await beams.setCallToken(token) } }
    }

    /// The address of the AmarWave API that this client uses.
    public var apiUrl: String {
        // Port 443 implies HTTPS regardless of useTLS (cloud cluster resolves apiPort to 443)
        let useTLSForApi = config.useTLS || config.apiPort == 443
        let portSuffix   = config.apiPort == (useTLSForApi ? 443 : 80) ? "" : ":\(config.apiPort)"
        return "\(useTLSForApi ? "https" : "http")://\(config.resolvedApiHost)\(portSuffix)"
    }

    // MARK: - Internal

    private func sendSubscribe(channel: AmarWaveChannel) {
        guard connection.state == .connected else { return }
        let name = channel.name

        if name.hasPrefix("presence-") {
            if let secret = config.appSecret, !secret.isEmpty {
                // Client-side HMAC for presence
                let userId = UUID().uuidString
                let cdMap: [String: Any] = ["user_id": userId, "user_info": [:] as [String: Any]]
                guard let cdData = try? JSONSerialization.data(withJSONObject: cdMap),
                      let cdStr  = String(data: cdData, encoding: .utf8) else { return }
                let sig = hmacSHA256(key: secret, message: "\(connection.socketId ?? ""):\(name):\(cdStr)")
                sendSubscribe(channel: channel, data: ["auth": "\(appKey):\(sig)", "channel_data": cdStr])
            } else {
                authenticateViaEndpoint(channel: channel)
            }
        } else if name.hasPrefix("private-") {
            if let secret = config.appSecret, !secret.isEmpty {
                // Client-side HMAC for private
                let sig = hmacSHA256(key: secret, message: "\(connection.socketId ?? ""):\(name)")
                sendSubscribe(channel: channel, data: ["auth": "\(appKey):\(sig)"])
            } else {
                authenticateViaEndpoint(channel: channel)
            }
        } else {
            sendSubscribe(channel: channel, data: [:])
        }
    }

    private func sendSubscribe(channel: AmarWaveChannel, data: [String: Any]) {
        var data = data
        data["channel"] = channel.name
        // After a reconnect the server first sends what this channel missed.
        if let id = channel.lastEventId { data["last_event_id"] = id }
        if let cd = data["channel_data"] as? String {
            (channel as? AmarWavePresenceChannel)?.setMe(channelData: cd)
        }
        connection.send(["event": "amarwave:subscribe", "data": data])
    }

    private func signinIfWanted() {
        guard let socketId = connection.socketId else { return }
        lock.lock()
        let start = signinWanted && signingIn != socketId
        if start { signingIn = socketId }
        lock.unlock()
        guard start else { return }
        ask(config.userAuthEndpoint, name: "userAuthEndpoint", ["socket_id": socketId], wanted: { true }, failed: { [weak self] message in
            self?.user.fire("error", message)
        }, done: { [weak self] signed in
            guard let self else { return }
            self.lock.lock()
            if self.signingIn == socketId { self.signingIn = nil }
            self.lock.unlock()
            if let signed { self.connection.send(["event": "amarwave:signin", "data": signed]) }
        })
    }

    private func authenticateViaEndpoint(channel: AmarWaveChannel) {
        guard let socketId = connection.socketId else { return }
        ask(config.authEndpoint, name: "authEndpoint", ["socket_id": socketId, "channel_name": channel.name], wanted: { [weak self] in
            self?.channel(channel.name) === channel
        }, failed: { message in
            print("[AmarWave] Auth failed for \(channel.name): \(message)")
            channel.handleEvent("error", data: message)
        }, done: { [weak self] signed in
            if let signed { self?.sendSubscribe(channel: channel, data: signed) }
        })
    }

    /// Asks the app's own server for a signature. On a bad network it asks again, as long as the
    /// connection is the same and `wanted`. A refusal is final. `failed` hears about the first
    /// problem and about a refusal. `done` is called once, with `nil` when there is no signature.
    private func ask(
        _ endpoint: String?,
        name: String,
        _ body: [String: String],
        tries: Int = 0,
        wanted: @escaping () -> Bool,
        failed: @escaping (String) -> Void,
        done: @escaping ([String: Any]?) -> Void
    ) {
        guard let endpoint, let url = URL(string: endpoint) else {
            failed("\(name) is not configured")
            done(nil)
            return
        }

        var req        = URLRequest(url: url, timeoutInterval: config.connectTimeout)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        for (k, v) in config.authHeaders { req.setValue(v, forHTTPHeaderField: k) }
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)

        URLSession.shared.dataTask(with: req) { [weak self] data, response, error in
            // Connected again meanwhile: the new connection asks by itself.
            guard let self, self.connection.socketId == body["socket_id"], wanted() else { return done(nil) }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            let ok     = (200..<300).contains(status)
            if ok, let data, let signed = try? JSONSerialization.jsonObject(with: data) as? [String: Any], signed["auth"] is String {
                return done(signed)
            }
            let refused = (300..<500).contains(status) && status != 408 && status != 429
            let message = error?.localizedDescription ?? (ok ? "Auth response was invalid" : "Auth failed: HTTP \(status)")
            if tries == 0 || refused { failed(message) }
            if refused { return done(nil) }
            print("[AmarWave] \(message), trying again.")
            DispatchQueue.main.asyncAfter(deadline: .now() + self.config.delay(tries)) { [weak self] in
                guard let self, self.connection.socketId == body["socket_id"], wanted() else { return done(nil) }
                self.ask(endpoint, name: name, body, tries: tries + 1, wanted: wanted, failed: failed, done: done)
            }
        }.resume()
    }

    func handleMessage(event: String, channelName: String?, data: Any, id: String?) {
        if event == "amarwave:signin_success" {
            if let text = (data as? [String: Any])?["user_data"] as? String,
               let signed = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
               let channel = user.signedIn(signed) {
                sendSubscribe(channel: channel)
            }
            return
        }
        if event == "amarwave_internal:watchlist_events" {
            if let events = (data as? [String: Any])?["events"] as? [[String: Any]] { user.watchlist.changed(events) }
            return
        }
        if event == "amarwave:disconnected" {
            // The server closed the connections of this user: do not come back.
            if (data as? [String: Any])?["code"] as? Int == Self.userDisconnected { connection.disconnect() }
            return
        }
        guard let channelName else { return }
        lock.lock()
        let subscribed = channels[channelName]
        lock.unlock()
        let channel = subscribed ?? user.channel(named: channelName)

        switch event {
        case "amarwave_internal:subscription_succeeded":
            channel?.setSubscribed(true)
            if channel?.lastEventId == nil { channel?.lastEventId = id }
            channel?.flushQueue()
            channel?.handleEvent("subscribed", data: data)
            channel?.handleEvent("amarwave_internal:subscription_succeeded", data: data)
        case "amarwave_internal:subscription_count":
            if let count = (data as? [String: Any])?["subscription_count"] as? Int {
                channel?.subscriptionCount = count
                channel?.handleEvent("subscription_count", data: count)
            }
        case "amarwave:cache_miss":
            channel?.handleEvent("cache_miss", data: data)
        case "amarwave_internal:subscription_error":
            channel?.handleEvent("error", data: data)
            channel?.handleEvent("amarwave_internal:subscription_error", data: data)
        case "amarwave_internal:member_added":
            (channel as? AmarWavePresenceChannel)?.handleEvent(event, data: data)
        case "amarwave_internal:member_removed":
            (channel as? AmarWavePresenceChannel)?.handleEvent(event, data: data)
        default:
            if let id { channel?.lastEventId = id }
            channel?.handleEvent(event, data: data)
        }
    }

    private var allChannels: [AmarWaveChannel] {
        lock.lock(); defer { lock.unlock() }
        return Array(channels.values)
    }

    private func resubscribeAll() {
        allChannels.forEach { ch in ch.setSubscribed(false); sendSubscribe(channel: ch) }
    }

    // MARK: - HMAC-SHA256

    private func hmacSHA256(key: String, message: String) -> String {
        let symKey = SymmetricKey(data: Data(key.utf8))
        let mac    = HMAC<SHA256>.authenticationCode(for: Data(message.utf8), using: symKey)
        return mac.map { String(format: "%02hhx", $0) }.joined()
    }
}
