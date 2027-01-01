// The rules of a call, with a small imitation of AmarWave, the media server and the iPhone.
// Picture and sound are tested in the simulator.
@testable import AmarWave
@testable import AmarWaveCalls
import XCTest

@MainActor final class CallsTests: XCTestCase {
    private func refused(_ text: String, status: Int = 0, line: UInt = #line, _ work: () async throws -> Void) async {
        do {
            try await work()
            XCTFail("not refused: \(text)", line: line)
        } catch {
            XCTAssertTrue(error.localizedDescription.contains(text), error.localizedDescription, line: line)
            XCTAssertEqual((error as? CallsError)?.status, status, line: line)
        }
    }

    func testACallFromTheStartToTheEnd() async throws {
        let x = World()
        let call = try await x.calls.start(["sara"], video: true)
        XCTAssertEqual(x.paths, [auth, api])
        XCTAssertEqual(x.posts[0].body as NSDictionary, ["to": ["sara"], "video": true])
        XCTAssertEqual(x.posts[1].body as NSDictionary, ["auth": "k:sig", "call": "ORDER"])
        XCTAssertEqual(x.posts[0].headers, ["X-Token": "T"])
        XCTAssertEqual(x.posts[1].headers, [:], "headers of the app do not go to AmarWave")
        XCTAssertTrue(x.calls.current === call)
        await x.settle()
        XCTAssertEqual(call.state, .connected)
        XCTAssertEqual(x.room.at, CallPass(url: "wss://media", token: "PASS"))
        XCTAssertEqual(x.room.published, ["microphone", "camera"])
        XCTAssertEqual(x.room.byPhone, [false])

        x.news(both, version: 3)
        x.news(version: 2) // came too late
        XCTAssertEqual(call.people["sara"], .joined)
        await refused("call already") { _ = try await x.calls.start(["nila"]) }

        try await call.hangUp()
        let reason = await call.waitForEnd()
        XCTAssertEqual(reason, "hung up")
        XCTAssertEqual(x.paths.last, "\(api)/c1/leave")
        XCTAssertEqual(x.posts.last!.body as NSDictionary, ["user_id": "ali", "key": "KEY"])
        XCTAssertTrue(x.room.closed && x.calls.current == nil)
        x.news(version: 4, ended: "hung up")
        XCTAssertNil(x.calls.current)
        XCTAssertEqual([x.device.started, x.device.stopped], [1, 1])
        XCTAssertEqual(x.device.over, ["c1 hung up"])
    }

    func testNobodyRingsWhenTheMicrophoneOrCameraDoesNotWork() async {
        for (allowed, broken, text) in [
            (["camera"], "", "microphone is not allowed"), (["microphone"], "", "camera is not allowed"),
            (["microphone", "camera"], "microphone", "microphone does not work"),
            (["microphone", "camera"], "camera", "camera does not work"),
        ] {
            let x = World()
            x.device.allowed = Set(allowed)
            x.broken = broken
            await refused(text) { _ = try await x.calls.start(["sara"], video: true) }
            XCTAssertTrue(x.posts.isEmpty && x.room.closed && x.calls.current == nil)
        }
    }

    func testRefusedByTheOwnServerOrByAmarWave() async {
        let own = World { $0 == auth ? (403, ["message": "sara blocked you"]) : nil }
        await refused("sara blocked you", status: 403) { _ = try await own.calls.start(["sara"]) }
        XCTAssertTrue(own.room.closed)
        let strange = World { _ in (200, [String: Any]()) }
        await refused("authorizeCall") { _ = try await strange.calls.start(["sara"]) }
        let aw = World { $0 == auth ? nil : (409, ["message": "you are in another call"]) }
        await refused("another call", status: 409) { _ = try await aw.calls.start(["sara"]) }
        XCTAssertTrue(aw.room.closed && aw.calls.current == nil)
        let gone = World { _ in throw URLError(.notConnectedToInternet) }
        await refused("cannot be reached") { _ = try await gone.calls.start(["sara"]) }
        let slow = World { _ in throw URLError(.timedOut) }
        await refused("does not answer") { _ = try await slow.calls.start(["sara"]) }
    }

    func testEverybodyIsBusy() async throws {
        let x = World { $0 == auth ? nil : (200, ["data": ["call": view(ended: "busy"), "pass": NSNull()]]) }
        let call = try await x.calls.start(["sara"])
        let reason = await call.waitForEnd()
        XCTAssertEqual([call.endReason, reason], ["busy", "busy"])
        XCTAssertTrue(call.state == .ended && x.room.closed && x.calls.current == nil)
    }

    func testAnAnswerThatIsFasterThanTheStart() async throws {
        for ended in [nil, "rejected"] {
            let x = World()
            x.reply = { [unowned x] url in
                if url != auth { x.news(both, version: 2, ended: ended) }
                return nil
            }
            let call = try await x.calls.start(["sara"])
            XCTAssertEqual(call.people["sara"], .joined)
            XCTAssertEqual(call.endReason, ended)
            XCTAssertEqual(x.room.closed, ended != nil)
        }
    }

    func testAnIncomingCall() async throws {
        let x = World(reply: accepted())
        var heard: [AmarWaveCall] = []
        x.calls.onIncoming = { heard.append($0) }
        x.ring()
        let call = try XCTUnwrap(heard.first)
        XCTAssertEqual(call.from, "sara")
        XCTAssertTrue(call.state == .incoming && !call.video && heard.count == 1)
        async let accepting: Void = call.accept()
        await Task.yield()
        await refused("not ringing") { try await call.accept() } // a second press
        try await accepting
        await x.settle()
        XCTAssertEqual(call.state, .connected)
        x.news(["ali": "removed", "sara": "in"], by: "sara", version: 3)
        XCTAssertEqual(call.endReason, "removed")
        XCTAssertTrue(x.room.closed)
    }

    func testAListenerThatComesLater() async {
        let x = World()
        x.ring()
        var heard: AmarWaveCall?
        x.calls.onIncoming = { heard = $0 }
        await x.settle()
        XCTAssertEqual(heard?.state, .incoming)
    }

    func testNobodyAnswersHere() async throws {
        for (people, ended, reason) in [
            (["ali": "missed", "sara": "left"], "cancelled", "missed"),
            (["ali": "missed", "sara": "in", "nila": "in"], nil, "missed"),
            (both, nil, "answered on another device"),
        ] as [([String: String], String?, String)] {
            let x = World()
            x.ring()
            let call = try XCTUnwrap(x.calls.current)
            x.news(people, by: "sara", version: 2, ended: ended)
            XCTAssertEqual(call.endReason, reason)
            XCTAssertNil(x.calls.current)
        }
        let x = World()
        x.ring()
        try await x.calls.current?.reject()
        XCTAssertEqual(x.paths, ["\(api)/c1/reject"])
        x.news(ringing, by: "sara", ended: "ended") // old news rings nobody
        XCTAssertNil(x.calls.current)
    }

    func testTheMicrophoneIsRefusedOnAccept() async throws {
        let x = World()
        x.device.allowed = []
        x.ring()
        let call = try XCTUnwrap(x.calls.current)
        await refused("not allowed") { try await call.accept() }
        XCTAssertEqual(call.state, .incoming, "it still rings")
    }

    func testNoNewsComes() async throws {
        let x = World()
        x.ring()
        let call = try XCTUnwrap(x.calls.current)
        await x.wait(54)
        XCTAssertEqual(call.state, .incoming)
        await x.wait(2)
        XCTAssertEqual(call.endReason, "missed")
    }

    func testABadNetwork() async throws {
        let x = World()
        let call = try await x.calls.start(["sara"])
        await x.settle()
        let media = try XCTUnwrap(x.room.news)
        media.lost()
        XCTAssertEqual(call.state, .reconnecting)
        await x.wait(29)
        media.back()
        await x.wait(60)
        XCTAssertEqual(call.state, .connected)
        media.lost()
        await x.wait(31)
        XCTAssertEqual(call.endReason, "connection lost")
        XCTAssertEqual(x.paths.last, "\(api)/c1/leave")
    }

    func testTheMediaServerCloses() async throws {
        for told in [true, false] {
            let x = World()
            let call = try await x.calls.start(["sara"])
            await x.settle()
            x.room.news?.closed()
            if told { x.news(version: 2, ended: "ended") }
            await x.wait(4)
            XCTAssertEqual(call.endReason, told ? "ended" : "connection lost")
        }
        let x = World()
        x.broken = "media server"
        let call = try await x.calls.start(["sara"])
        await x.settle()
        XCTAssertEqual(call.endReason, "could not connect")
    }

    func testAfterAReconnectToAmarWave() async throws {
        var over = false
        let x = World { url in
            !url.hasSuffix("/state") ? nil : over ? (410, ["message": "this call is over"]) : pass(both, version: 5)
        }
        let call = try await x.calls.start(["sara"])
        x.signedIn()
        await x.settle()
        XCTAssertEqual(call.people["sara"], .joined)
        over = true
        x.signedIn()
        await x.settle()
        XCTAssertEqual(call.endReason, "ended")
    }

    func testNobodyIsSignedIn() async {
        let x = World(me: nil)
        await refused("signin") { _ = try await x.calls.start(["sara"]) }
    }

    func testMuteOthersAddAndEndForAll() async throws {
        let x = World { url in
            url.hasSuffix("/end") ? (200, ["data": ["call": view(version: 9, ended: "ended")]])
                : url.hasSuffix("/remove") ? pass(["ali": "in", "sara": "removed", "nila": "in"], version: 8) : nil
        }
        let call = try await x.calls.start(["sara"])
        await x.settle()
        x.room.mutedUsers["sara"] = false
        try await call.mute()
        XCTAssertEqual([call.muted, call.isMuted("sara")], [true, false])
        try await call.unmute()
        XCTAssertEqual([x.room.microphones, x.device.showsMuted], [[false, true], [true, false]])
        try await call.add(["nila"])
        XCTAssertEqual(x.posts[x.posts.count - 2].body as NSDictionary, ["to": ["nila"], "video": false, "call_id": "c1"])
        try await call.muteUser("sara")
        XCTAssertEqual(x.posts.last!.body as NSDictionary, ["who": "sara", "user_id": "ali", "key": "KEY"])
        try await call.removeUser("sara")
        XCTAssertEqual(call.people["sara"], .removed)
        try await call.endForAll()
        XCTAssertEqual(call.endReason, "ended")
        await refused("not in this call") { try await call.mute() }
    }

    func testInTheBackgroundTheCameraWaits() async throws {
        let x = World()
        let call = try await x.calls.start(["sara"], video: true)
        await x.settle()
        let room = x.room
        _ = call.picture("ali")
        x.device.seen(true)
        _ = call.picture("ali")
        XCTAssertEqual(room.asked, ["ali"], "no picture in the background")
        XCTAssertEqual(room.watched, [false])
        XCTAssertEqual(room.cameras, [true], "not at once")
        await x.wait(2)
        XCTAssertEqual(room.cameras, [true, false])
        x.device.seen(false)
        await x.settle()
        XCTAssertEqual(room.cameras, [true, false, true])
        // Back before it was off: start it again, as iOS has taken it.
        x.device.seen(true)
        x.device.seen(false)
        await x.wait(5)
        XCTAssertEqual(room.cameras, [true, false, true, false, true])
        try await call.cameraOff()
        x.device.seen(true)
        await x.wait(5)
        x.device.seen(false)
        await x.settle()
        XCTAssertEqual(room.cameras.count, 6, "only if it was on")
        try await call.cameraOn()
        x.device.seen(true)
        try await call.hangUp()
        await x.wait(5)
        XCTAssertEqual(room.cameras.count, 7, "the call is over: nothing more to turn off")
    }

    func testTheUserLeavesTheAppWhileItConnects() async throws {
        let x = World()
        let call = try await x.calls.start(["sara"], video: true)
        x.device.seen(true)
        await x.wait(2)
        XCTAssertEqual(call.state, .connected)
        XCTAssertEqual(x.room.cameras, [true, false])
        x.device.seen(false)
        await x.settle()
        XCTAssertEqual(x.room.cameras, [true, false, true])
    }

    func testFrontAndBackCameraAndTheLoudspeaker() async throws {
        let x = World()
        let call = try await x.calls.start(["sara"], video: true)
        await x.settle()
        XCTAssertEqual(x.room.speakers, [[true, false]])
        XCTAssertTrue(call.speaker && call.frontCamera)
        try await call.switchCamera()
        XCTAssertFalse(call.frontCamera)
        XCTAssertEqual(x.room.fronts, [false])
        try call.setSpeaker(false)
        XCTAssertFalse(call.speaker)
        try call.setSpeaker(true)
        XCTAssertTrue(call.speaker)
        XCTAssertEqual(x.room.speakers, [[true, false], [false, false], [true, true]])
        try await call.cameraOff()
        await refused("camera is off") { try await call.switchCamera() }
    }

    func testAnAudioCallThatBecomesAVideoCall() async throws {
        for headset in [false, true] {
            let x = World()
            x.device.hasHeadset = headset
            let call = try await x.calls.start(["sara"])
            await x.settle()
            XCTAssertFalse(call.speaker)
            await refused("changeToVideo") { try await call.cameraOn() }
            x.news(video: true, version: 2)
            XCTAssertEqual([call.video, call.speaker], [true, !headset])
            XCTAssertEqual(x.room.speakers.last, [true, false], "a headset goes before it")
            try await call.cameraOn()
            XCTAssertEqual(x.room.published, ["microphone", "camera"])
        }
    }

    // MARK: - Ringing by the iPhone

    func testTheIPhoneRingsAndTheAppGetsTheAnsweredCall() async throws {
        let x = World(reply: accepted())
        x.device.canRing = true
        var heard: [CallState] = []
        x.calls.onIncoming = { heard.append($0.state) }
        x.ring()
        await x.settle()
        XCTAssertEqual(x.device.rings, ["c1"])
        XCTAssertEqual(heard, [], "no second ringing in the app")
        x.device.waits = answeredCall()
        x.device.news.answered()
        XCTAssertEqual(heard, [.connecting])
        await x.settle()
        let call = try XCTUnwrap(x.calls.current)
        XCTAssertEqual(call.state, .connected)
        XCTAssertEqual(x.room.byPhone, [true])
        x.device.news.mute(true)
        await x.settle()
        XCTAssertEqual([x.room.microphones, x.device.showsMuted], [[false], []], "muted on the lock screen")
        try await call.unmute()
        XCTAssertEqual([x.room.microphones, x.device.showsMuted], [[false, true], [false]])
        x.device.news.hangUp()
        await x.settle()
        XCTAssertEqual(x.device.over, ["c1 hung up"])
    }

    func testTheAppRingsWhenTheIPhoneCannot() async {
        let x = World()
        x.device.canRing = nil
        var heard: [CallState] = []
        x.calls.onIncoming = { heard.append($0.state) }
        x.ring()
        XCTAssertEqual(heard, [])
        x.device.waiting.first?(false)
        XCTAssertEqual(heard, [.incoming])

        let y = World(rings: false)
        y.ring()
        XCTAssertNil(y.device.api)
        XCTAssertTrue(y.device.rings.isEmpty && y.calls.current != nil, "the app rings by itself")
    }

    func testTheIPhoneStopsRingingWhenItIsOver() async {
        let x = World()
        x.device.canRing = nil
        var heard = 0
        x.calls.onIncoming = { _ in heard += 1 }
        x.ring()
        x.news(both, by: "sara", version: 2)
        x.device.waiting.first?(false)
        await x.settle()
        XCTAssertEqual(x.device.over, ["c1 answered on another device"])
        XCTAssertTrue(heard == 0 && x.calls.current == nil)
    }

    func testTheAnswerStartedTheApp() async throws {
        let x = World(answered: answeredCall(), me: nil, reply: accepted())
        await x.settle()
        let call = try XCTUnwrap(x.calls.current)
        XCTAssertEqual([call.from, call.me], ["sara", "ali"], "also before the user is signed in")
        XCTAssertEqual(call.state, .connected)
        XCTAssertEqual(x.posts.first!.body as NSDictionary, ["user_id": "ali", "key": "PUSHKEY"])
        var heard: AmarWaveCall?
        x.calls.onIncoming = { heard = $0 }
        await x.settle()
        XCTAssertTrue(heard === call)
    }

    func testAnsweredBehindTheLockScreen() async throws {
        let x = World(answered: answeredCall(video: true), hidden: true, reply: accepted(video: true))
        await x.settle()
        let call = try XCTUnwrap(x.calls.current)
        XCTAssertTrue(call.state == .connected && call.video)
        XCTAssertEqual(x.room.published, ["microphone"])
        x.device.isHidden = false
        x.device.seen(false)
        await x.settle()
        XCTAssertEqual(x.room.published, ["microphone", "camera"], "the camera comes when the user opens the app")
        XCTAssertTrue(call.cameraIsOn)
    }

    func testMutedOnTheLockScreenBeforeItIsConnected() async {
        let x = World(answered: answeredCall())
        x.reply = { [unowned x] url in
            x.device.news.mute(true)
            return accepted()(url)
        }
        await x.settle()
        XCTAssertEqual(x.calls.current?.muted, true)
        XCTAssertEqual(x.room.microphones, [], "nobody hears the first moment")
    }

    func testTheAnswerComesTooLate() async {
        for (status, reason) in [(410, "missed"), (409, "answered on another device"), (500, "could not connect")] {
            let x = World(answered: answeredCall()) { _ in (status, [String: Any]()) }
            await x.settle()
            XCTAssertEqual(x.device.over, ["c1 \(reason)"])
            XCTAssertTrue(x.room.closed && x.calls.current == nil)
        }
    }

    func testAnotherUserOrAnotherCall() async throws {
        let x = World(answered: answeredCall(), me: "nila")
        await x.settle()
        XCTAssertEqual(x.device.over, ["c1 ended"])
        XCTAssertTrue(x.posts.isEmpty)
        let y = World { $0 == api ? pass(id: "c9") : nil }
        let call = try await y.calls.start(["sara"])
        await y.settle()
        y.device.waits = answeredCall()
        y.device.news.answered()
        XCTAssertEqual(y.device.over, ["c1 could not connect"])
        XCTAssertEqual(call.state, .connected)
    }

    func testTheAddressForCallsGoesToBeams() {
        let x = World()
        XCTAssertEqual([x.device.api, x.device.icon], ["https://amarwave.com", "phone"])
        x.device.news.token("aa11")
        XCTAssertEqual(x.tokens, ["aa11"])
    }

    /// The same with a real client, which is not connected.
    func testTheEventsOfTheClient() async {
        let aw = AmarWave(appKey: "YOUR_APP_KEY", configuration: AmarWaveConfiguration(wsHost: "127.0.0.1", wsPort: 9, useTLS: false))
        defer { aw.disconnect() }
        let line = ClientLine(aw)
        var heard: [String] = []
        line.listen(news: { heard.append(CallNews($0)?.id ?? "?") }, signedIn: { heard.append("signed in") })
        aw.user.fire("aw-call", view())
        aw.user.fire("signed_in", [String: Any]())
        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(heard, ["c1", "signed in"])
        XCTAssertTrue(line.api.hasPrefix("http"))
    }
}
