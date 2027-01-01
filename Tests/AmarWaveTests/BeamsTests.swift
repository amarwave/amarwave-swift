import XCTest
@_spi(Calls) @testable import AmarWave

/// A small copy of the server. Nothing leaves this computer.
private final class FakeServer: URLProtocol {
    static var devices: [String: [String: Any]] = [:]
    static var next  = 1
    static var calls = 0
    static var reports: [String] = []
    private static let lock = NSLock()

    static func reset() {
        devices = [:]
        next    = 1
        calls   = 0
        reports = []
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        // URLSession turns the body into a stream.
        var body = Data()
        if let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while case let count = stream.read(&buffer, maxLength: buffer.count), count > 0 {
                body.append(buffer, count: count)
            }
            stream.close()
        }
        let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
        Self.lock.lock()
        let (status, answer) = Self.answer(request.url!, json, login: request.value(forHTTPHeaderField: "Authorization"))
        Self.lock.unlock()
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!,
                            cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: try! JSONSerialization.data(withJSONObject: answer))
        client?.urlProtocolDidFinishLoading(self)
    }

    private static func view(_ device: [String: Any]) -> [String: Any] {
        device.filter { ["device_id", "user_id", "interests"].contains($0.key) }
    }

    private static func answer(_ url: URL, _ req: [String: Any], login: String?) -> (Int, [String: Any]) {
        calls += 1
        if url.host == "shop.example.com" {
            guard login == "Bearer ali" else { return (404, [:]) }
            return (200, ["auth": "KEY:signature"])
        }
        if url.path == "/api/v1/beams/browser/reports" {
            reports.append("\(req["report"] ?? "") \(req["event"] ?? "")")
            return (200, [:])
        }
        let parts = url.path.replacingOccurrences(of: "/api/v1/beams/browser/devices", with: "").components(separatedBy: "/")
        if parts.count == 1 {
            var id = req["device_id"] as? String ?? ""
            let known = devices[id] != nil && devices[id]?["token"] as? String == req["token"] as? String
            if !known {
                id = "\(next)"
                next += 1
                devices[id] = ["device_id": id, "token": "secret", "user_id": "", "interests": [String]()]
            }
            devices[id]!["fcm"] = "\(req["platform"] ?? ""):\(req["fcm_token"] ?? "")"
            devices[id]!["voip"] = req["voip_token"]
            var data = view(devices[id]!)
            if !known { data["token"] = "secret" }
            return (200, ["data": data])
        }
        let id = parts[1]
        guard var device = devices[id], device["token"] as? String == req["token"] as? String else {
            return (404, ["message": "device not found"])
        }
        switch parts[2] {
        case "delete":
            devices[id] = nil
            return (200, [:])
        case "user":
            device["user_id"] = req["user_id"] as? String ?? ""
        default:
            let remove = req["remove"] as? [String] ?? []
            device["interests"] = (device["interests"] as? [String] ?? []).filter { !remove.contains($0) } + (req["add"] as? [String] ?? [])
        }
        devices[id] = device
        return (200, ["data": view(device)])
    }
}

final class BeamsTests: XCTestCase {

    private let suite = "amarwave-beams-tests"

    override func setUp() {
        FakeServer.reset()
        UserDefaults().removePersistentDomain(forName: suite)
    }

    private func beams(login: String? = "Bearer ali", auth: String? = "https://shop.example.com/beams/auth") -> Beams {
        let settings = URLSessionConfiguration.ephemeral
        settings.protocolClasses = [FakeServer.self]
        return Beams(
            apiOrigin: "https://amarwave.com", appKey: "KEY", authEndpoint: auth.flatMap { URL(string: $0) },
            authHeaders: login.map { ["Authorization": $0] } ?? [:],
            defaults: UserDefaults(suiteName: suite)!, session: URLSession(configuration: settings)
        )
    }

    private func assertFails(_ text: String, _ work: () async throws -> Void) async {
        do {
            try await work()
            XCTFail("no error: \(text)")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains(text), error.localizedDescription)
        }
    }

    func testBeamsSavesThePhoneItsInterestsAndItsUser() async throws {
        let first = beams()
        var state = await first.state
        XCTAssertNil(state)
        await assertFails("Call start() first") { try await first.addInterest("news") }

        state = try await first.start(fcmToken: "t1")
        XCTAssertEqual(state, BeamsState(deviceId: "1", userId: nil, interests: []))
        async let a: Void = first.addInterest("news")
        async let b: Void = first.addInterest("news")
        async let c: Void = first.setUser("ali")
        _ = try await (a, b, c)
        try await first.addInterest("sport")
        try await first.removeInterest("sport")
        state = await first.state
        XCTAssertEqual(state, BeamsState(deviceId: "1", userId: "ali", interests: ["news"]))

        // After a restart nothing is asked, and a new Firebase token keeps the device
        let calls = FakeServer.calls
        let again = beams()
        try await again.start(fcmToken: "t1")
        try await again.addInterest("news")
        XCTAssertEqual(FakeServer.calls, calls)
        try await again.start(fcmToken: "t2")
        XCTAssertEqual(FakeServer.devices["1"]?["fcm"] as? String, "ios:t2")
        try await again.clearUser()
        state = await again.state
        XCTAssertEqual(state, BeamsState(deviceId: "1", userId: nil, interests: ["news"]))

        // The server deleted the device
        FakeServer.devices = [:]
        try await again.addInterest("sport")
        state = await again.state
        XCTAssertEqual(state, BeamsState(deviceId: "2", userId: nil, interests: ["news", "sport"]))

        // The customer's server says no. Its 404 must not look like a missing device
        let stranger = beams(login: nil), noServer = beams(auth: nil)
        await assertFails("did not confirm") { try await stranger.setUser("sara") }
        await assertFails("authEndpoint") { try await noServer.setUser("sara") }
        XCTAssertEqual(FakeServer.next, 3)

        try await again.stop()
        state = await again.state
        XCTAssertNil(state)
        XCTAssertTrue(FakeServer.devices.isEmpty)
    }

    func testBeamsReportsWhatWasOpened() async {
        let phone = beams()
        await phone.opened(["url": "/from-somebody-else"])
        await phone.opened(["amarwave_report": "c1", "url": "/inbox"])
        XCTAssertEqual(FakeServer.reports, ["c1 opened"])
    }

    func testAnIPhoneThatOnlyRingsForCallsNeedsNoFirebase() async throws {
        let first = beams()
        async let started = first.start(fcmToken: nil)
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(FakeServer.calls, 0, "waits for Apple")
        await first.setCallToken("aa11")
        let state = try await started
        XCTAssertEqual(state.deviceId, "1")
        XCTAssertEqual(FakeServer.devices["1"]?["fcm"] as? String, "ios:")
        XCTAssertEqual(FakeServer.devices["1"]?["voip"] as? String, "aa11")

        // After a restart nothing is asked. A new address is sent, also without start().
        let calls = FakeServer.calls
        let again = beams()
        await again.setCallToken("aa11")
        try await again.start(fcmToken: nil)
        XCTAssertEqual(FakeServer.calls, calls)
        await again.setCallToken("bb22")
        XCTAssertEqual(FakeServer.devices["1"]?["voip"] as? String, "bb22")
        try await again.start(fcmToken: "fcm")
        XCTAssertEqual(FakeServer.devices["1"]?["fcm"] as? String, "ios:fcm")
        XCTAssertEqual(FakeServer.devices["1"]?["voip"] as? String, "bb22")
        XCTAssertEqual(FakeServer.devices.count, 1)
    }

    func testTheClientPassesTheAddressForCallsToItsBeams() async throws {
        let config = AmarWaveConfiguration(wsHost: "127.0.0.1", wsPort: 9, useTLS: false)
        let aw = AmarWave(appKey: "KEY", configuration: config)
        defer { aw.disconnect() }
        XCTAssertTrue(aw.apiUrl.hasPrefix("http"))
        aw.setCallToken("aa11")
        _ = aw.beams(defaults: UserDefaults(suiteName: suite)!)
    }
}
