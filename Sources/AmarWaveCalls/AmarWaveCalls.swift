#if os(iOS) || os(macOS)
@_spi(Calls) import AmarWave
import Foundation

/// What calls use of `AmarWave`. The tests use another one.
@MainActor protocol Line: AnyObject {
    var api: String { get }
    var me: String? { get }
    func listen(news: @escaping @MainActor (Any) -> Void, signedIn: @escaping @MainActor () -> Void)
    func setCallToken(_ token: String)
}

/// Everything around the calls. The tests use others.
@MainActor struct Parts {
    let line: any Line
    let device: any Device
    let room: () -> any MediaRoom
    /// Sends JSON, and returns the status and the answer.
    let send: (_ url: URL, _ body: [String: Any], _ headers: [String: String]) async throws -> (Int, Data)
    /// Runs something later. Returns what stops it.
    let after: (TimeInterval, @escaping @MainActor () -> Void) -> () -> Void
}

/// Audio and video calls, for two people or a group.
///
/// The user must be signed in on the AmarWave connection, because the calls come in on the
/// user's own channel. Make it once, when the app starts: in `init()` of your `App`, or in
/// `didFinishLaunchingWithOptions`.
///
/// ```swift
/// aw.signin()
/// let calls = AmarWaveCalls(aw, authEndpoint: URL(string: "https://example.com/call/auth")!)
///
/// calls.onIncoming = { call in showCall(call) }
/// let call = try await calls.start(["karim"], video: true)
/// ```
@MainActor public final class AmarWaveCalls: ObservableObject {
    /// The full address on your server that allows a call. It gets `{to, video, call_id}` and
    /// answers with `authorizeCall()`.
    public let authEndpoint: URL

    /// Extra headers for `authEndpoint`, as for the login of your user. You may change them.
    public var authHeaders: [String: String]

    /// The call that rings or runs in this app.
    @Published public private(set) var current: AmarWaveCall?

    /// Somebody calls. Answer with `accept()` or `reject()`. It also hears of a call that came
    /// before it was set.
    ///
    /// A call that the user answered on the lock screen has the state `connecting` already:
    /// show the call, not the question.
    public var onIncoming: ((AmarWaveCall) -> Void)? {
        didSet { Task { tell() } }
    }

    let parts: Parts
    var device: any Device { parts.device }
    private let rings: Bool
    private var starting = false

    /// News of calls that `start` does not know yet, as an answer can be faster.
    private var early: [CallNews] = []

    /// An incoming call that the app has not heard of yet.
    private var untold: AmarWaveCall?

    /// The iPhone rings for this call, not the app.
    private var held = false

    #if os(iOS)
    /// - Parameters:
    ///   - rings: Ring also while the app is closed or the iPhone is locked. It needs Beams, see
    ///     the guide. `false`: ring only while the app is open.
    ///   - icon: Name of an image in the asset catalog for the iPhone's own screen for calls,
    ///     white on transparent. Without it, the icon of the app.
    public convenience init(
        _ aw: AmarWave, authEndpoint: URL, authHeaders: [String: String] = [:], rings: Bool = true, icon: String? = nil
    ) {
        let parts = Parts(line: ClientLine(aw), device: IPhone(), room: { LiveKitRoom() }, send: sendJSON, after: runLater)
        self.init(parts: parts, authEndpoint: authEndpoint, authHeaders: authHeaders, rings: rings, icon: icon)
    }
    #endif

    init(parts: Parts, authEndpoint: URL, authHeaders: [String: String], rings: Bool, icon: String?) {
        precondition(authEndpoint.scheme?.hasPrefix("http") == true,
                     "AmarWave: authEndpoint must be a full address, as https://example.com/call/auth")
        self.parts = parts
        self.authEndpoint = authEndpoint
        self.authHeaders = authHeaders
        self.rings = rings
        parts.line.listen(
            news: { [weak self] data in
                if let news = CallNews(data) { self?.heard(news) }
            },
            signedIn: { [weak self] in
                guard let call = self?.current else { return }
                Task { await call.refresh() }
            }
        )
        parts.device.setRinging(api: rings ? parts.line.api : nil, icon: icon, news: DeviceNews(
            answered: { [weak self] in self?.answered() },
            // When it fails, AmarWave notices by itself that the user is gone.
            hangUp: { [weak self] in
                guard let call = self?.current else { return }
                Task { try? await call.hangUp() }
            },
            mute: { [weak self] muted in self?.current?.muteByPhone(muted) },
            token: { [line = parts.line] token in line.setCallToken(token) }
        ))
        answered() // the answer may have started this app
    }

    /// The names that the iPhone shows when it rings by itself, by user ID. They are kept on
    /// the iPhone. Call it again when they change.
    public func setNames(_ names: [String: String]) { device.setNames(names) }

    /// Ask for the microphone, and with `video` also for the camera. Do it before the first
    /// call: behind the lock screen nobody can be asked. Returns whether a call is possible.
    public func askPermissions(video: Bool = true) async -> Bool { await device.allow(audio: true, video: video) }

    /// Call one user or a group. Asks for the microphone, and the camera in a video call,
    /// before anybody rings. When everybody is busy, the call is `ended` at once.
    public func start(_ to: [String], video: Bool = false) async throws -> AmarWaveCall {
        guard let me = parts.line.me else { throw CallsError("Sign in first: aw.signin()") }
        guard !starting, current == nil else { throw CallsError("There is a call already") }
        starting = true
        early = []
        defer {
            starting = false
            early = []
        }
        let room = try await open(video: video)
        do {
            let order = try await order(to, video: video)
            let call = AmarWaveCall(self, order.call, me: me, state: .connecting)
            guard order.call.ended == nil, let pass = order.pass else {
                call.end(order.call.ended ?? "ended")
                room.close()
                return call
            }
            current = call
            for news in early where news.id == call.id { call.apply(news) }
            if call.state == .ended { room.close() } else { call.join(pass, room) }
            return call
        } catch {
            room.close()
            throw error
        }
    }

    // MARK: - Inside

    /// A new room with the microphone, and with `video` the camera. Asks the user.
    func open(video: Bool) async throws -> any MediaRoom {
        let room = parts.room()
        do {
            try await turnOn(room, front: nil)
            if video { try await turnOn(room, front: true) }
            return room
        } catch {
            room.close()
            throw error
        }
    }

    /// The microphone, or with `front` a camera.
    func turnOn(_ room: any MediaRoom, front: Bool?) async throws {
        let what = front == nil ? "microphone" : "camera"
        guard await device.allow(audio: front == nil, video: front != nil) else {
            throw CallsError("The \(what) is not allowed for this app.")
        }
        do {
            try await room.open(front: front)
        } catch {
            throw CallsError("The \(what) does not work: \(error.localizedDescription)")
        }
    }

    private func heard(_ news: CallNews) {
        guard let me = parts.line.me else { return }
        if let current, current.id == news.id { return current.apply(news) }
        if starting { early.append(news) }
        // In another call AmarWave does not ring. An old call of this app may still be open here.
        guard news.ended == nil, news.people[me] == .ringing, current == nil else { return }
        let call = AmarWaveCall(self, news, me: me, state: .incoming)
        held = rings
        current = call
        untold = call
        guard held else { return tell() }
        device.ring(news, user: me) { [weak self] rings in
            guard !rings, let self, self.untold === call else { return }
            self.held = false
            self.tell()
        }
    }

    private func tell() {
        guard !held, let call = untold, let onIncoming else { return }
        untold = nil
        onIncoming(call)
    }

    /// The user answered on the iPhone's own screen for calls.
    private func answered() {
        guard let it = device.takeAnswered() else { return }
        // Somebody else uses this iPhone now.
        if let me = parts.line.me, me != it.user { return device.over(it.call.id, reason: "ended") }
        held = false
        if current == nil, !starting {
            current = AmarWaveCall(self, it.call, me: it.user, state: .connecting)
            untold = current
        }
        // In another call: the iPhone must not go on showing this one.
        guard let call = current, call.id == it.call.id else { return device.over(it.call.id, reason: "could not connect") }
        call.answer()
        tell() // after the state has changed: the user is not asked again
    }

    func over(_ call: AmarWaveCall) {
        if current === call {
            current = nil
            if untold === call { untold = nil }
            device.over(call.id, reason: call.endReason ?? "")
        }
    }

    /// Asks the customer's server, then AmarWave rings.
    func order(_ to: [String], video: Bool, callId: String? = nil) async throws -> Order {
        var body: [String: Any] = ["to": to, "video": video]
        body["call_id"] = callId
        let signed = try await send(authEndpoint, body, authHeaders)
        guard let auth = signed["auth"] as? String, let call = signed["call"] as? String else {
            throw CallsError("Your server did not answer with authorizeCall()")
        }
        return try await post("", ["auth": auth, "call": call])
    }

    func post(_ path: String, _ body: [String: Any]) async throws -> Order {
        let address = "\(parts.line.api)/api/v1/calls\(path)"
        guard let url = URL(string: address) else { throw CallsError("\(address) is not a valid address") }
        let data = try await send(url, body, [:])["data"] as? [String: Any]
        guard let call = CallNews(data?["call"]) else { throw CallsError("The server gave a strange answer") }
        let pass = data?["pass"] as? [String: Any]
        guard let url = pass?["url"] as? String, let token = pass?["token"] as? String else { return Order(call: call, pass: nil) }
        return Order(call: call, pass: CallPass(url: url, token: token))
    }

    private func send(_ url: URL, _ body: [String: Any], _ headers: [String: String]) async throws -> [String: Any] {
        let status: Int, data: Data
        do {
            (status, data) = try await parts.send(url, body, headers)
        } catch let error as URLError where error.code == .timedOut {
            throw CallsError("The server does not answer")
        } catch {
            throw CallsError("The server cannot be reached")
        }
        let answer = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        if (200 ..< 300).contains(status) { return answer }
        throw CallsError(answer["message"] as? String ?? answer["error"] as? String ?? "The server answered \(status)", status: status)
    }
}

@MainActor final class ClientLine: Line {
    private let aw: AmarWave
    init(_ aw: AmarWave) { self.aw = aw }

    var api: String { aw.apiUrl }
    var me: String? { aw.user.id }
    func setCallToken(_ token: String) { aw.setCallToken(token) }

    func listen(news: @escaping @MainActor (Any) -> Void, signedIn: @escaping @MainActor () -> Void) {
        aw.user.bind(event: "aw-call") { data in
            DispatchQueue.main.async { MainActor.assumeIsolated { news(data) } }
        }
        aw.user.bind(event: "signed_in") { _ in
            DispatchQueue.main.async { MainActor.assumeIsolated { signedIn() } }
        }
    }
}

@MainActor func sendJSON(_ url: URL, _ body: [String: Any], _ headers: [String: String]) async throws -> (Int, Data) {
    var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
    request.httpMethod = "POST"
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    headers.forEach { request.setValue($1, forHTTPHeaderField: $0) }
    request.httpBody = try JSONSerialization.data(withJSONObject: body)
    let ready = request
    // Not URLSession.data(for:), which needs iOS 15.
    return try await withCheckedThrowingContinuation { done in
        URLSession.shared.dataTask(with: ready) { data, response, error in
            if let error {
                done.resume(throwing: error)
            } else {
                done.resume(returning: ((response as? HTTPURLResponse)?.statusCode ?? 0, data ?? Data()))
            }
        }.resume()
    }
}

@MainActor func runLater(_ seconds: TimeInterval, _ what: @escaping @MainActor () -> Void) -> () -> Void {
    let work = DispatchWorkItem { MainActor.assumeIsolated { what() } }
    DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    return { work.cancel() }
}
#endif
