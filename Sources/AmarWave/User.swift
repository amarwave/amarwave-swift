import Foundation

/// The signed-in user, as `aw.user`. Bind the events here that your server sends to this user.
///
/// - `signed_in`: the server confirmed the user, events can arrive now.
/// - `error`: the sign-in failed.
///
/// ```swift
/// aw.user.bind(event: "new-order") { order in print(order) }
/// aw.signin()
/// ```
public final class AmarWaveUser {

    /// Who is online of the users your server put into the `watchlist`.
    public let watchlist = AmarWaveWatchlist()

    /// ID of the signed-in user. `nil` before the sign-in and when disconnected.
    public var id: String? { lock.lock(); defer { lock.unlock() }; return _id }

    /// Everything your server signed about the user.
    public var data: [String: Any]? { lock.lock(); defer { lock.unlock() }; return _data }

    private var _id: String?
    private var _data: [String: Any]?
    private var _channel: AmarWaveChannel?
    private let events = AmarWaveChannel(name: "user")
    private let lock = NSLock()

    /// Bind a closure to an event. Returns `self` for chaining.
    @discardableResult
    public func bind(event: String, handler: @escaping (Any) -> Void) -> Self {
        events.bind(event: event, handler: handler)
        return self
    }

    /// Bind a `Decodable` typed handler to an event. Returns `self` for chaining.
    @discardableResult
    public func bind<T: Decodable>(event: String, as type: T.Type, handler: @escaping (T) -> Void) -> Self {
        events.bind(event: event, as: type, handler: handler)
        return self
    }

    /// Bind a handler that fires for every event.
    @discardableResult
    public func bindAll(handler: @escaping (_ event: String, _ data: Any) -> Void) -> Self {
        events.bindAll(handler: handler)
        return self
    }

    /// Remove all handlers for an event.
    @discardableResult
    public func unbind(event: String) -> Self {
        events.unbind(event: event)
        return self
    }

    // MARK: - Internal

    init() {}

    /// The channel with the events for this user, when `name` is its name.
    func channel(named name: String) -> AmarWaveChannel? {
        lock.lock(); defer { lock.unlock() }
        return _channel?.name == name ? _channel : nil
    }

    func signedIn(_ user: [String: Any]) -> AmarWaveChannel? {
        guard let id = user["id"] as? String else { return nil }
        lock.lock(); defer { lock.unlock() }
        _id = id
        _data = user
        let name = "#server-to-user-\(id)"
        // Kept over a reconnect, so that missed events arrive.
        if let channel = _channel, channel.name == name { return channel }
        let channel = AmarWaveChannel(name: name)
        channel.bindAll { [weak self] event, data in
            guard let self else { return }
            if event == "subscribed" {
                self.fire("signed_in", self.data ?? [:])
            } else if !event.hasPrefix("amarwave") {
                self.fire(event, data)
            }
        }
        _channel = channel
        return channel
    }

    func left() {
        lock.lock()
        _id = nil
        _data = nil
        let channel = _channel
        lock.unlock()
        channel?.setSubscribed(false)
        watchlist.clear()
    }

    func fire(_ event: String, _ data: Any) {
        events.handleEvent(event, data: data)
    }
}

/// The users that the signed-in user may watch, as `aw.user.watchlist`. Your server gives
/// their IDs in `watchlist` when it confirms the user.
///
/// ```swift
/// aw.user.watchlist.onOnline  { ids in print("online", ids) }
/// aw.user.watchlist.onOffline { ids in print("offline", ids) }
/// ```
public final class AmarWaveWatchlist {

    /// IDs of the watched users that are online now. Empty when disconnected.
    public var online: Set<String> { lock.lock(); defer { lock.unlock() }; return _online }

    private var _online: Set<String> = []
    private var handlers: [String: [([String]) -> Void]] = [:]
    private let lock = NSLock()

    /// These users came online. Also called after the sign-in, for those who are.
    @discardableResult
    public func onOnline(_ handler: @escaping ([String]) -> Void) -> Self { bind("online", handler) }

    /// These users went offline, or were not online at the sign-in.
    @discardableResult
    public func onOffline(_ handler: @escaping ([String]) -> Void) -> Self { bind("offline", handler) }

    // MARK: - Internal

    init() {}

    private func bind(_ name: String, _ handler: @escaping ([String]) -> Void) -> Self {
        lock.lock(); defer { lock.unlock() }
        handlers[name, default: []].append(handler)
        return self
    }

    func changed(_ events: [[String: Any]]) {
        for event in events {
            guard let name = event["name"] as? String, let ids = event["user_ids"] as? [String] else { continue }
            lock.lock()
            if name == "online" { _online.formUnion(ids) } else { _online.subtract(ids) }
            let list = handlers[name] ?? []
            lock.unlock()
            list.forEach { $0(ids) }
        }
    }

    func clear() {
        lock.lock(); defer { lock.unlock() }
        _online = []
    }
}
