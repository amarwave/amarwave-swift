// The app of the test in the simulator. It tells server.mjs what happens.
#if DEBUG
@testable import AmarWaveCalls
#else
import AmarWaveCalls
#endif
import AmarWave
import AVFoundation
import LiveKit
import SwiftUI

#if DEBUG
let server = "http://localhost:4500"

@discardableResult func ask(_ path: String, _ body: [String: Any] = [:]) async -> [String: Any] {
    var request = URLRequest(url: URL(string: server + path)!)
    request.httpMethod = "POST"
    request.httpBody = try! JSONSerialization.data(withJSONObject: body)
    guard let (data, _) = try? await URLSession.shared.data(for: request) else { return [:] }
    return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
}

func note(_ text: String) async { await ask("/note", ["note": text]) }
func wait(_ seconds: Double) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9)) }

/// The user is signed in. There is no connection to AmarWave in this test.
@MainActor final class TestLine: Line {
    let api = server
    let me: String? = "ali"
    var hear: (Any) -> Void = { _ in }
    func listen(news: @escaping @MainActor (Any) -> Void, signedIn _: @escaping @MainActor () -> Void) { hear = news }
    func setCallToken(_: String) {}
}

/// Counts the pictures that arrive.
final class Counter: NSObject, VideoRenderer, @unchecked Sendable {
    private let lock = NSLock()
    private var frames = 0
    var count: Int { lock.lock(); defer { lock.unlock() }; return frames }
    @MainActor var isAdaptiveStreamEnabled: Bool { true }
    @MainActor var adaptiveStreamSize: CGSize { CGSize(width: 640, height: 360) }
    func render(frame _: VideoFrame) { lock.lock(); frames += 1; lock.unlock() }
}

@MainActor final class Test: ObservableObject {
    let line = TestLine()
    let calls: AmarWaveCalls
    @Published var shown: AmarWaveCall?

    init() {
        calls = AmarWaveCalls(
            parts: Parts(line: line, device: IPhone(), room: { LiveKitRoom() }, send: sendJSON, after: runLater),
            authEndpoint: URL(string: server + "/auth")!, authHeaders: [:], rings: true, icon: nil
        )
        calls.setNames(["sara": "Sara Khan"])
        calls.onIncoming = { [weak self] call in
            let text = "incoming \(call.id): \(call.state.rawValue)"
            Task { await note(text) }
            self?.show(call)
        }
        Task {
            do { try await run() } catch { await note("FAILED \(error)") }
        }
    }

    func show(_ call: AmarWaveCall) {
        shown = call
        Task {
            var last = call.state
            while last != .ended {
                if call.state != last {
                    last = call.state
                    await note("state \(last.rawValue)")
                }
                await wait(0.05)
            }
        }
        Task {
            let why = await call.waitForEnd()
            await note("ended: \(why)")
            if shown === call { shown = nil }
        }
    }

    @discardableResult func until(_ seconds: Int = 40, _ ok: () -> Bool) async -> Bool {
        for _ in 0 ..< seconds * 10 where !ok() { await wait(0.1) }
        return ok()
    }

    /// Does the picture of sara arrive, and not only the news of it?
    func pictures(_ call: AmarWaveCall) async {
        await until(20) { call.picture("sara") != nil }
        guard let track = call.picture("sara") else { return await note("no picture of sara") }
        let counter = Counter()
        track.add(videoRenderer: counter)
        await until(20) { counter.count > 20 }
        track.remove(videoRenderer: counter)
        await note("pictures of sara: \(counter.count > 20 ? "many" : "\(counter.count)")")
    }

    func run() async throws {
        await note("started, allowed \(await calls.askPermissions(video: false))")
        await note("1. I call")
        let call = try await calls.start(["sara"])
        show(call)
        await until { call.state != .connecting }
        await note("connected: \(call.state.rawValue), loudspeaker \(call.speaker)")
        await pictures(call)
        try await call.mute()
        await note("muted \(call.muted)")
        try await call.unmute()
        await note("muted \(call.muted)")
        try call.setSpeaker(true)
        await note("loudspeaker \(call.speaker)")
        try call.setSpeaker(false)
        await note("loudspeaker \(call.speaker)")
        await note("look") // the runner takes a picture
        await wait(8)
        try await call.hangUp()

        await note("2. sara calls")
        line.hear(["id": "x1", "video": false, "by": "sara", "version": 1, "key": "KEY", "people": ["sara": "in", "ali": "ringing"]] as [String: Any])
        await until { self.shown?.id == "x1" }
        guard let second = calls.current else { return await note("FAILED no second call") }
        try await second.accept()
        await until { second.state != .connecting }
        await note("connected: \(second.state.rawValue)")
        await pictures(second)
        try await second.hangUp()

        await note("3. answered on the lock screen")
        Finger.answer()
        await until { self.calls.current?.id == "x2" }
        guard let third = calls.current else { return await note("FAILED no third call") }
        await until { third.state != .connecting }
        await note("connected: \(third.state.rawValue)")
        await wait(1)
        Finger.hangUp()
        _ = await third.waitForEnd()
        await wait(1)
        await note("done")
    }
}

/// The simulator has no CallKit. This does to our code what CallKit does when the user
/// presses a button, with the sound turned on as CallKit does it.
@MainActor enum Finger {
    static let ringing = (NSClassFromString("AmarWaveRinging") as! NSObject.Type).value(forKey: "shared") as! NSObject

    static func answer() {
        ringing.setValue(NSUUID(), forKey: "_uuid")
        ringing.setValue(["id": "x2", "by": "sara", "user": "ali", "key": "KEY", "video": false, "version": 1, "seconds": 45] as [String: Any], forKey: "_call")
        ringing.setValue(true, forKey: "_answered")
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playAndRecord, mode: .voiceChat)
        try? session.setActive(true)
        ringing.perform(NSSelectorFromString("provider:didActivateAudioSession:"), with: nil, with: session)
    }

    static func hangUp() { ringing.perform(NSSelectorFromString("providerDidReset:"), with: nil) }
}

struct Screen: View {
    @StateObject var test = Test()

    var body: some View {
        if let call = test.shown {
            CallView(call: call) { $0 == "sara" ? "Sara Khan" : "Ali" }
        } else {
            Text("No call")
        }
    }
}
#else
/// As an app uses it, without anything internal.
struct Screen: View {
    @StateObject private var calls = AmarWaveCalls(AmarWave(appKey: "YOUR_APP_KEY"), authEndpoint: URL(string: "https://example.com/call/auth")!)

    var body: some View {
        if let call = calls.current {
            CallView(call: call)
            CallVideo(call: call, userId: call.me, fit: .contain)
            Button("Hang up") { Task { try await call.hangUp() } }
        } else {
            Button("Call") { Task { _ = try await calls.start(["karim"], video: true) } }
        }
    }
}
#endif

@main struct CallTest: App {
    var body: some Scene { WindowGroup { Screen() } }
}
