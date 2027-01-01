// A small imitation of AmarWave, the media server and the iPhone.
@testable import AmarWaveCalls
import Foundation
import LiveKit

let auth = "https://shop.test/call/auth"
let api = "https://amarwave.com/api/v1/calls"

struct Broken: Error {}

@MainActor final class FakeRoom: MediaRoom {
    private let world: World
    var news: MediaNews?
    var at: CallPass?
    /// "microphone" and "camera", as they were opened and as the others get them.
    var opened: [String] = [], published: [String] = []
    var cameras: [Bool] = [], microphones: [Bool] = [], fronts: [Bool] = [], speakers: [[Bool]] = []
    var byPhone: [Bool] = []
    var mutedUsers: [String: Bool] = [:]
    var asked: [String] = [], watched: [Bool] = []
    var closed = false

    init(_ world: World) { self.world = world }

    func open(front: Bool?) async throws {
        if world.broken == (front == nil ? "microphone" : "camera") { throw Broken() }
        opened.append(front == nil ? "microphone" : "camera")
    }

    func connect(_ pass: CallPass, news: MediaNews) async throws {
        at = pass
        self.news = news
        if world.broken == "media server" { throw Broken() }
    }

    func publish(muted: Bool) async throws {
        for what in opened where !published.contains(what) {
            published.append(what)
            if what == "camera" { cameras.append(true) } else { mutedUsers["ali"] = muted }
        }
    }

    func microphone(_ on: Bool) async throws {
        microphones.append(on)
        mutedUsers["ali"] = !on
    }

    func camera(_ on: Bool) async throws { cameras.append(on) }
    func switchCamera(front: Bool) async throws { fronts.append(front) }
    func soundBy(phone: Bool) { byPhone.append(phone) }
    func speaker(_ on: Bool, force: Bool) { speakers.append([on, force]) }
    var mayUseCamera: Bool { true }
    func isMuted(_ user: String) -> Bool { mutedUsers[user] ?? true }
    func hasCamera(_ user: String) -> Bool { user == "ali" && !cameras.isEmpty }
    func showsCamera(_ user: String) -> Bool { hasCamera(user) && cameras.last! }
    func picture(_ user: String) -> VideoTrack? { asked.append(user); return nil }
    func size(_: String, box _: UUID, _: CGSize) {}
    func watch(_ on: Bool) { watched.append(on) }
    func close() { closed = true }
}

@MainActor final class FakeDevice: Device {
    var waits: Answered?
    var api: String?, icon: String?
    var news: DeviceNews!
    var over: [String] = [], rings: [String] = []
    var showsMuted: [Bool] = []
    var allowed: Set<String> = ["microphone", "camera"]
    var hasHeadset = false, isHidden = false
    var seen: (Bool) -> Void = { _ in }
    var started = 0, stopped = 0

    /// Does the iPhone ring by itself? nil: it has not said so yet.
    var canRing: Bool? = false
    var waiting: [@MainActor (Bool) -> Void] = []

    func setRinging(api: String?, icon: String?, news: DeviceNews) { (self.api, self.icon, self.news) = (api, icon, news) }
    func setNames(_: [String: String]) {}
    func takeAnswered() -> Answered? { defer { waits = nil }; return waits }
    func ring(_ call: CallNews, user _: String, done: @escaping @MainActor (Bool) -> Void) {
        rings.append(call.id)
        if let canRing { done(canRing) } else { waiting.append(done) }
    }

    func over(_ id: String, reason: String) { over.append("\(id) \(reason)") }
    func showMuted(_ muted: Bool) { showsMuted.append(muted) }
    func watch(_ seen: @escaping @MainActor (Bool) -> Void) -> () -> Void {
        self.seen = seen
        started += 1
        return { self.stopped += 1 }
    }

    func allow(audio: Bool, video: Bool) async -> Bool {
        (!audio || allowed.contains("microphone")) && (!video || allowed.contains("camera"))
    }
}

typealias Reply = (status: Int, body: Any)

@MainActor final class World: Line {
    let device = FakeDevice()
    var rooms: [FakeRoom] = []
    var room: FakeRoom { rooms.last! }
    var calls: AmarWaveCalls!
    /// What does not work: microphone, camera or media server.
    var broken = ""
    /// An answer in place of the usual one, or nil.
    var reply: (String) throws -> Reply?
    private(set) var posts: [(url: String, body: [String: Any], headers: [String: String])] = []
    var paths: [String] { posts.map(\.url) }

    // The line to AmarWave.
    let api = "https://amarwave.com"
    var me: String? = "ali"
    private(set) var tokens: [String] = []
    private var hear: (Any) -> Void = { _ in }
    private(set) var signedIn: () -> Void = {}
    func setCallToken(_ token: String) { tokens.append(token) }
    func listen(news: @escaping @MainActor (Any) -> Void, signedIn: @escaping @MainActor () -> Void) {
        (hear, self.signedIn) = (news, signedIn)
    }

    // A clock that only goes on in `wait`.
    private var now: TimeInterval = 0
    private var timers: [Int: (at: TimeInterval, run: @MainActor () -> Void)] = [:]
    private var lastTimer = 0

    init(answered: Answered? = nil, me: String? = "ali", hidden: Bool = false, rings: Bool = true,
         reply: @escaping (String) throws -> Reply? = { _ in nil })
    {
        self.reply = reply
        self.me = me
        device.waits = answered
        device.isHidden = hidden
        let parts = Parts(
            line: self, device: device,
            room: { [unowned self] in
                rooms.append(FakeRoom(self))
                return room
            },
            send: { [unowned self] url, body, headers in
                posts.append((url.absoluteString, body, headers))
                let usual: Reply = url.absoluteString == auth ? (200, ["auth": "k:sig", "call": "ORDER"])
                    : pass(video: rooms.last?.opened.contains("camera") ?? false)
                let (status, answer) = try self.reply(url.absoluteString) ?? usual
                return (status, try JSONSerialization.data(withJSONObject: answer))
            },
            after: { [unowned self] seconds, run in
                lastTimer += 1
                let id = lastTimer
                timers[id] = (now + seconds, run)
                return { [weak self] in self?.timers[id] = nil }
            }
        )
        calls = AmarWaveCalls(parts: parts, authEndpoint: URL(string: auth)!, authHeaders: ["X-Token": "T"], rings: rings, icon: "phone")
    }

    /// Lets everything run that was started.
    func settle() async {
        for _ in 0 ..< 200 { await Task.yield() }
    }

    func wait(_ seconds: TimeInterval) async {
        await settle()
        let end = now + seconds
        while let next = timers.filter({ $0.value.at <= end }).min(by: { $0.value.at < $1.value.at }) {
            now = next.value.at
            timers[next.key] = nil
            next.value.run()
            await settle()
        }
        now = end
    }

    func news(_ people: [String: String] = calling, by: String = "ali", video: Bool = false, version: Int = 1, ended: String? = nil) {
        hear(view(people, by: by, video: video, version: version, ended: ended))
    }

    func ring(video: Bool = false) { news(ringing, by: "sara", video: video) }
}

let calling = ["ali": "in", "sara": "ringing"]
let ringing = ["ali": "ringing", "sara": "in"]
let both = ["ali": "in", "sara": "in"]

func view(_ people: [String: String] = calling, by: String = "ali", video: Bool = false, version: Int = 1,
          ended: String? = nil, id: String = "c1") -> [String: Any]
{
    var call: [String: Any] = ["id": id, "video": video, "by": by, "people": people, "version": version, "key": "KEY"]
    call["ended"] = ended
    return call
}

func pass(_ people: [String: String] = calling, video: Bool = false, version: Int = 1, id: String = "c1") -> Reply {
    (200, ["data": ["call": view(people, video: video, version: version, id: id), "pass": ["url": "wss://media", "token": "PASS"]]])
}

func accepted(video: Bool = false) -> (String) -> Reply? {
    { $0.hasSuffix("/accept") ? pass(both, video: video, version: 2) : nil }
}

func answeredCall(video: Bool = false) -> Answered {
    Answered(user: "ali", call: CallNews(
        id: "c1", video: video, by: "sara", people: ["sara": .joined, "ali": .ringing], version: 1, ended: nil, key: "PUSHKEY"
    ))
}
