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
    }

    func fire(_ event: String, _ data: Any) {
        events.handleEvent(event, data: data)
    }
}
