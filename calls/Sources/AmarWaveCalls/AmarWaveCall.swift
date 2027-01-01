import Foundation
import LiveKit

/// Without network for so long, the call is over.
private let giveUpAfter: TimeInterval = 30

/// AmarWave ends a ring after 45 seconds. This is for when that news never arrives.
private let ring: TimeInterval = 55

/// When the iPhone is locked, iOS takes the camera away. It is turned off a moment later,
/// not at the same time.
private let cameraRest: TimeInterval = 1

/// After the media server closed the connection, so long for the news why.
private let why: TimeInterval = 3

/// One call. You get it from `calls.start()` or `calls.onIncoming`.
///
/// SwiftUI draws your screen again with every change:
///
/// ```swift
/// struct CallScreen: View {
///     @ObservedObject var call: AmarWaveCall
///
///     var body: some View {
///         CallView(call: call)
///         Button("Hang up") { Task { try await call.hangUp() } }
///     }
/// }
/// ```
@MainActor public final class AmarWaveCall: ObservableObject, Identifiable {
    public nonisolated let id: String

    /// The user who started the call.
    public nonisolated let from: String

    /// The own user ID.
    public nonisolated let me: String

    /// Is this a video call? A call with sound only can change to video.
    @Published public private(set) var video: Bool
    @Published public private(set) var state: CallState

    /// Everybody who was called, with where they are.
    @Published public private(set) var people: [String: PersonState]

    /// Why the call ended: `hung up`, `rejected`, `busy`, `no answer`, `cancelled`, `missed`,
    /// `ended`, `removed`, `connection lost`, ...
    @Published public private(set) var endReason: String?

    /// The users who speak now.
    @Published public private(set) var speaking: [String] = []

    /// Is the own picture from the front camera? Then `CallVideo` mirrors it.
    @Published public private(set) var frontCamera = true

    /// Does the sound come from the loudspeaker? Without it, from the small speaker at the ear
    /// or a headset.
    @Published public private(set) var speaker = false
    @Published private var background = false

    private let calls: AmarWaveCalls
    private var version: Int
    private var key: String
    private var room: (any MediaRoom)?
    private var cameraWaits = false
    private var rest: (() -> Void)?
    private var stopWatch: (() -> Void)?
    private var timer: (() -> Void)?
    private var accepting = false
    private var waiting: [CheckedContinuation<String, Never>] = []

    /// Muted on the lock screen, maybe before the call is connected.
    private var phoneMuted = false

    /// Answered on the iPhone's own screen for calls, not in the app.
    private var byPhone = false

    init(_ calls: AmarWaveCalls, _ news: CallNews, me: String, state: CallState) {
        self.calls = calls
        self.me = me
        self.state = state
        id = news.id
        from = news.by
        video = news.video
        people = news.people
        version = news.version
        key = news.key
        if state == .incoming { again(ring) { $0.end("missed") } }
    }

    /// Waits until the call is over, and returns `endReason`.
    public func waitForEnd() async -> String {
        if let endReason { return endReason }
        return await withCheckedContinuation { waiting.append($0) }
    }

    // MARK: - Answer and leave

    /// Answer. Asks for the microphone, and the camera in a video call, first.
    public func accept() async throws {
        guard state == .incoming, !accepting else { throw CallsError("This call is not ringing") }
        accepting = true
        defer { accepting = false }
        let room = try await calls.open(video: video)
        do {
            try stillThere() // it may have ended while the iPhone asked for the camera
            let order = try await ask("accept")
            set(.connecting)
            apply(order.call)
            try stillThere()
            guard let pass = order.pass else { throw CallsError("The server gave a strange answer") }
            join(pass, room)
        } catch {
            room.close()
            throw error
        }
    }

    private func stillThere() throws {
        if state == .ended { throw CallsError("This call is over") }
    }

    /// The user has answered already, on the iPhone's own screen for calls.
    func answer() {
        guard !accepting, state == .incoming || room == nil else { return }
        accepting = true
        byPhone = true
        set(.connecting)
        // Behind the lock screen: the camera comes when the user opens the app.
        background = calls.device.isHidden
        cameraWaits = background && video
        Task {
            await connectAnswered()
            accepting = false
        }
    }

    private func connectAnswered() async {
        var room: (any MediaRoom)?
        do {
            room = try await calls.open(video: video && !background)
            try stillThere()
            let order = try await ask("accept")
            apply(order.call)
            try stillThere()
            guard let pass = order.pass, let room else { throw CallsError("The server gave a strange answer") }
            join(pass, room)
        } catch {
            room?.close()
            warn("call: \(error.localizedDescription)")
            let status = (error as? CallsError)?.status ?? 0
            end(status == 409 ? "answered on another device" : status == 410 ? "missed" : "could not connect")
            if status == 0 { _ = try? await ask("reject") } // it is missed when that fails
        }
    }

    /// Do not answer.
    public func reject() async throws {
        guard state == .incoming else { return }
        end("rejected")
        try await leave("reject")
    }

    /// Leave the call. It goes on when two others are still in it.
    public func hangUp() async throws {
        if state == .incoming { return try await reject() }
        guard state != .ended else { return }
        end("hung up")
        try await leave("leave")
    }

    private func leave(_ how: String) async throws {
        do {
            _ = try await ask(how)
        } catch let error as CallsError where error.status == 410 {
            // It is over already.
        }
    }

    // MARK: - Microphone and camera

    public func mute() async throws { try await setMicrophone(false) }
    public func unmute() async throws { try await setMicrophone(true) }
    public var muted: Bool { isMuted(me) }

    public func cameraOff() async throws { try await setCamera(false) }

    /// Only in a video call. See `changeToVideo()`.
    public func cameraOn() async throws {
        guard video else { throw CallsError("This is an audio call. Use changeToVideo().") }
        try await setCamera(true)
    }

    public var cameraIsOn: Bool { room?.showsCamera(me) ?? false }

    /// Make this a video call for everybody and turn on the own camera. The others turn on
    /// theirs with `cameraOn()`.
    public func changeToVideo() async throws {
        _ = try need()
        if !video { apply(try await ask("video").call) }
        try await cameraOn()
    }

    private func setMicrophone(_ on: Bool) async throws {
        try await need().microphone(on)
        phoneMuted = !on
        calls.device.showMuted(!on)
        changed()
    }

    func muteByPhone(_ muted: Bool) {
        phoneMuted = muted
        guard state == .connected || state == .reconnecting, let room else { return }
        Task {
            do { try await room.microphone(!muted) } catch { warn("microphone: \(error)") }
            changed()
        }
    }

    private func setCamera(_ on: Bool) async throws {
        let room = try need()
        if !on || room.hasCamera(me) {
            try await room.camera(on)
        } else {
            for _ in 0 ..< 50 where !room.mayUseCamera { try await Task.sleep(nanoseconds: 100_000_000) }
            try await calls.turnOn(room, front: frontCamera)
            try await room.publish(muted: false)
        }
        changed()
    }

    // MARK: - Others

    /// Ring more users. Your server is asked first, as for a new call.
    public func add(_ to: [String]) async throws {
        _ = try need()
        apply(try await calls.order(to, video: video, callId: id).call)
    }

    /// Mute somebody, who can unmute again. Only for the user who started the call.
    public func muteUser(_ userId: String) async throws { _ = try await ask("mute", who: userId) }

    /// Take somebody out of the call, or stop ringing. Only for the user who started the call.
    public func removeUser(_ userId: String) async throws { apply(try await ask("remove", who: userId).call) }

    /// End the call for everybody. Only for the user who started it.
    public func endForAll() async throws { apply(try await ask("end").call) }

    // MARK: - Picture and sound

    /// Is this user connected without sound?
    public func isMuted(_ userId: String) -> Bool { room?.isMuted(userId) ?? true }

    public func setSpeaker(_ on: Bool) throws {
        try need().speaker(on, force: on)
        speaker = on
    }

    /// Change between the front and the back camera.
    public func switchCamera() async throws {
        guard cameraIsOn, let room else { throw CallsError("The camera is off") }
        try await room.switchCamera(front: !frontCamera)
        frontCamera.toggle()
    }

    // MARK: - Inside

    private func changed() { objectWillChange.send() }

    private func need() throws -> any MediaRoom {
        guard let room else { throw CallsError("You are not in this call") }
        return room
    }

    private func ask(_ action: String, who: String? = nil) async throws -> Order {
        var body = ["user_id": me, "key": key]
        body["who"] = who
        return try await calls.post("/\(id)/\(action)", body)
    }

    /// Takes over news of AmarWave. Older news than known is ignored.
    func apply(_ news: CallNews) {
        guard state != .ended, news.version > version || news.ended != nil else { return }
        version = news.version
        if !news.key.isEmpty { key = news.key }
        people = news.people
        let wasVideo = video
        video = news.video
        let mine = people[me]
        if let ended = news.ended {
            return end(state == .incoming && mine == .missed ? "missed" : ended)
        }
        if state == .incoming {
            if mine == .missed { return end("missed") }
            if mine != .ringing, !accepting { return end("answered on another device") }
        } else if mine != .joined, !accepting {
            return end(mine == .removed ? "removed" : "connection lost")
        }
        // Who looks at the iPhone does not hold it to the ear.
        if video, !wasVideo { sound(true) }
    }

    /// The loudspeaker for a video call, the small speaker for an audio call. A headset goes
    /// before both.
    private func sound(_ loud: Bool) {
        guard let room else { return }
        room.speaker(loud, force: false)
        speaker = loud && !calls.device.hasHeadset
    }

    /// The connection to AmarWave is back: ask what happened in between.
    func refresh() async {
        guard state != .ended, !accepting else { return }
        do {
            apply(try await ask("state").call)
        } catch {
            if (error as? CallsError)?.status == 410 { end(state == .incoming ? "missed" : "ended") }
        }
    }

    private func set(_ new: CallState) {
        if state != new, state != .ended { state = new }
    }

    private func again(_ seconds: TimeInterval, _ what: @escaping @MainActor (AmarWaveCall) -> Void) {
        timer?()
        timer = calls.parts.after(seconds) { [weak self] in self.map(what) }
    }

    /// Connects `room`, which has the microphone and the camera already. Does not wait for it.
    func join(_ pass: CallPass, _ room: any MediaRoom) {
        timer?()
        self.room = room
        stopWatch = calls.device.watch { [weak self] in self?.seen($0) }
        if background, !calls.device.isHidden { background = false } // opened before somebody listened
        if background { room.watch(false) }
        room.soundBy(phone: byPhone)
        sound(video)
        Task {
            do {
                try await room.connect(pass, news: news(of: room))
                try await room.publish(muted: phoneMuted)
                guard self.room === room else { return }
                timer?()
                set(.connected)
                if phoneMuted != muted { muteByPhone(phoneMuted) } // pressed in the last moment
                restCamera() // the user left the app while it connected, or opened it
            } catch {
                guard self.room === room else { return }
                warn("call: \(error)")
                giveUp("could not connect")
            }
        }
    }

    private func news(of room: any MediaRoom) -> MediaNews {
        /// Nothing more of a call that is over.
        func ours(_ what: @escaping @MainActor (AmarWaveCall) -> Void) -> () -> Void {
            { [weak self, weak room] in if let self, self.room === room, self.state != .ended { what(self) } }
        }
        return MediaNews(
            media: ours { $0.changed() },
            speaking: { [weak self] in self?.speaking = $0 },
            lost: ours {
                guard $0.state == .connected else { return }
                $0.set(.reconnecting)
                $0.again(giveUpAfter) { $0.giveUp("connection lost") }
            },
            back: ours {
                guard $0.state == .reconnecting else { return }
                $0.timer?()
                $0.set(.connected)
            },
            closed: ours {
                // Before it was connected, connect() fails.
                guard $0.state != .connecting else { return }
                // Mostly the call ended or this user was removed, and AmarWave says so in a moment.
                $0.again(why) { $0.giveUp("connection lost") }
            }
        )
    }

    private func giveUp(_ reason: String) {
        guard state != .ended else { return }
        end(reason)
        Task { try? await ask("leave") } // when it fails, AmarWave notices it by itself
    }

    /// The picture of a user for `CallVideo`, or nil. Nobody sees it in the background.
    func picture(_ userId: String) -> VideoTrack? { background ? nil : room?.picture(userId) }
    func size(_ userId: String, box: UUID, _ size: CGSize) { room?.size(userId, box: box, size) }

    /// iOS allows no camera in the background, and others should not see a frozen picture.
    private func seen(_ inBackground: Bool) {
        guard inBackground != background else { return }
        background = inBackground
        room?.watch(!inBackground)
        restCamera()
    }

    private func restCamera() {
        if state == .connecting { return } // it comes again when connected
        guard background ? cameraIsOn : cameraWaits else { return }
        let early = rest != nil // iOS has taken the camera, but it was not turned off here
        rest?()
        rest = nil
        cameraWaits = background
        if background {
            rest = calls.parts.after(cameraRest) { [weak self] in
                self?.rest = nil
                Task { await self?.camera(false) }
            }
        } else {
            Task {
                if early { await camera(false) }
                await camera(true)
            }
        }
    }

    private func camera(_ on: Bool) async {
        guard let room else { return }
        do {
            if on, !room.hasCamera(me) { try await setCamera(true) } else { try await room.camera(on) }
        } catch {
            warn("camera: \(error.localizedDescription)")
        }
        changed()
    }

    func end(_ reason: String) {
        guard state != .ended else { return }
        timer?()
        rest?()
        let left = room
        room = nil
        stopWatch?()
        stopWatch = nil
        speaking = []
        endReason = reason
        calls.over(self)
        state = .ended
        left?.close()
        waiting.forEach { $0.resume(returning: reason) }
        waiting = []
    }
}
