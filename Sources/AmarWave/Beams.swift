import Foundation

/// What is saved about this device.
public struct BeamsState: Equatable, Sendable {
    public let deviceId: String
    public let userId: String?
    public let interests: [String]
}

/// An error from Beams. `status` is the HTTP status, or 0 when there was no answer.
public struct BeamsError: LocalizedError, Sendable {
    public let message: String
    public let status: Int
    public var errorDescription: String? { message }

    init(_ message: String, status: Int = 0) {
        self.message = message
        self.status  = status
    }
}

/// Push notifications for this app. They arrive also when the app is closed.
/// Firebase gives the token and shows the notification; AmarWave knows who gets it.
///
/// ```swift
/// let beams = aw.beams()
/// try await beams.start(fcmToken: token)
/// try await beams.addInterest("news")
/// ```
public actor Beams {
    private struct Saved: Codable {
        var deviceId: String
        var token: String
        var fcmToken: String
        /// The address of an iPhone for calls.
        var voipToken: String?
        var userId: String?
        var interests: [String]
        var savedAt: Date
    }

    /// Known devices tell the server once a day that they still exist.
    private static let refresh: TimeInterval = 24 * 60 * 60
    /// So long Apple may take to give the address for calls.
    private static let callTokenWait: TimeInterval = 20

    private let apiOrigin: String
    private let appKey: String
    private let authEndpoint: URL?
    private let authHeaders: [String: String]
    private let defaults: UserDefaults
    private let session: URLSession
    private var last: Task<Void, Never>?
    private var voip: String?

    private var storageKey: String { "amarwave-beams:\(appKey)" }

    init(apiOrigin: String, appKey: String, authEndpoint: URL?, authHeaders: [String: String],
         defaults: UserDefaults, session: URLSession = .shared) {
        self.apiOrigin    = apiOrigin
        self.appKey       = appKey
        self.authEndpoint = authEndpoint
        self.authHeaders  = authHeaders
        self.defaults     = defaults
        self.session      = session
    }

    /// The saved state of this device, or `nil` before `start`.
    public var state: BeamsState? {
        load().map { BeamsState(deviceId: $0.deviceId, userId: $0.userId, interests: $0.interests) }
    }

    /// Save this device. Call it each time the app starts, and when Firebase gives a new token.
    ///
    /// An iPhone that only rings for calls needs no Firebase: pass `nil`, after
    /// `AmarWaveCalls()`. With both, this device gets notifications and calls.
    @discardableResult
    public func start(fcmToken: String?) async throws -> BeamsState {
        try await run {
            if (fcmToken ?? "").isEmpty { try await self.waitForCallToken() }
            let saved = await self.load()
            let isNew = await self.isNewCallToken(saved)
            if saved == nil || saved?.fcmToken != fcmToken ?? "" || isNew || Date().timeIntervalSince(saved!.savedAt) >= Beams.refresh {
                _ = try await self.save(saved, fcmToken: fcmToken ?? "")
            }
        }
        return try stateOrThrow()
    }

    /// Follow an interest (a topic such as "news").
    public func addInterest(_ name: String) async throws {
        try await run {
            if try await !self.need().interests.contains(name) {
                try await self.change("interests") { _ in ["add": [name]] }
            }
        }
    }

    /// Stop following an interest.
    public func removeInterest(_ name: String) async throws {
        try await run {
            if try await self.need().interests.contains(name) {
                try await self.change("interests") { _ in ["remove": [name]] }
            }
        }
    }

    /// Link this device to a user. Your server confirms it: `authEndpoint` gets
    /// `{user_id, device_id}` and returns `{auth}`.
    public func setUser(_ userId: String) async throws {
        try await run {
            if try await self.need().userId != userId {
                try await self.change("user") { deviceId in
                    ["user_id": userId, "auth": try await self.sign(userId: userId, deviceId: deviceId)]
                }
            }
        }
    }

    /// Unlink the user, for example when they log out.
    public func clearUser() async throws {
        try await run {
            if try await self.need().userId != nil {
                try await self.change("user") { _ in ["user_id": ""] }
            }
        }
    }

    /// Tell AmarWave that somebody opened a notification, for the report in the dashboard.
    /// Pass `response.notification.request.content.userInfo` of the tap. It never fails, and
    /// does nothing with a notification that is not from AmarWave.
    public nonisolated func opened(_ userInfo: [AnyHashable: Any]) async {
        guard let report = userInfo["amarwave_report"] as? String, !report.isEmpty else { return }
        await sendReport(report)
    }

    /// Stop notifications and forget this device.
    public func stop() async throws {
        try await run {
            guard let saved = await self.load() else { return }
            do {
                _ = try await self.post("/devices/\(saved.deviceId)/delete", ["token": saved.token])
            } catch let error as BeamsError where error.status == 404 {
                // Already gone.
            }
            await self.forget()
        }
    }

    // MARK: - Internal

    /// A new address is also sent without another `start`.
    func setCallToken(_ token: String) async {
        voip = token
        do {
            try await run {
                let saved = await self.load()
                if let saved, await self.isNewCallToken(saved) { _ = try await self.save(saved, fcmToken: saved.fcmToken) }
            }
        } catch {
            print("[AmarWave] This iPhone does not ring while the app is closed: \(error.localizedDescription)")
        }
    }

    private func isNewCallToken(_ saved: Saved?) -> Bool { voip != nil && voip != saved?.voipToken }

    private func waitForCallToken() async throws {
        let end = Date().addingTimeInterval(Beams.callTokenWait)
        while voip == nil {
            guard Date() < end else {
                throw BeamsError("This iPhone got no address for calls. Create AmarWaveCalls first, and see the guide.")
            }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
    }

    private func sendReport(_ report: String) async {
        // Offline: a report is not worth an error.
        _ = try? await post("/reports", ["report": report, "event": "opened"])
    }

    /// One change at a time: an actor alone lets others in while it waits for the server.
    private func run(_ work: @escaping @Sendable () async throws -> Void) async throws {
        let before = last
        let task = Task<Void, Error> {
            await before?.value
            try await work()
        }
        last = Task { _ = try? await task.value }
        try await task.value
    }

    private func save(_ saved: Saved?, fcmToken: String) async throws -> Saved {
        var body: [String: Any] = ["platform": "ios"]
        if !fcmToken.isEmpty { body["fcm_token"] = fcmToken }
        let voipToken = voip ?? saved?.voipToken
        body["voip_token"] = voipToken
        if let saved {
            body["device_id"] = saved.deviceId
            body["token"]     = saved.token
        }
        return try store(try await post("/devices", body), token: saved?.token ?? "", fcmToken: fcmToken, voipToken: voipToken)
    }

    /// Change the device. A device that the server deleted is saved again first.
    private func change(_ what: String, _ body: @Sendable (String) async throws -> [String: Any]) async throws {
        let saved = try need()
        do {
            _ = try await send(what, try await body(saved.deviceId), for: saved)
        } catch let error as BeamsError where error.status == 404 {
            var again = try await save(saved, fcmToken: saved.fcmToken)
            if !saved.interests.isEmpty {
                again = try await send("interests", ["add": saved.interests], for: again)
            }
            _ = try await send(what, try await body(again.deviceId), for: again)
        }
    }

    private func send(_ what: String, _ change: [String: Any], for saved: Saved) async throws -> Saved {
        var body = change
        body["token"] = saved.token
        return try store(try await post("/devices/\(saved.deviceId)/\(what)", body), token: saved.token,
                         fcmToken: saved.fcmToken, voipToken: saved.voipToken)
    }

    private func sign(userId: String, deviceId: String) async throws -> String {
        guard let url = authEndpoint else {
            throw BeamsError("Set authEndpoint in aw.beams() to link a user.")
        }
        let (status, json) = try await request(url, ["user_id": userId, "device_id": deviceId], headers: authHeaders)
        // Without the status: 404 means that AmarWave does not know the device.
        guard (200..<300).contains(status), let auth = json["auth"] as? String, !auth.isEmpty else {
            throw BeamsError("Your server did not confirm the user at \(url) (status \(status)).")
        }
        return auth
    }

    private func post(_ path: String, _ body: [String: Any]) async throws -> [String: Any] {
        guard let url = URL(string: "\(apiOrigin)/api/v1/beams/browser\(path)") else {
            throw BeamsError("\(apiOrigin) is not a valid address.")
        }
        var all = body
        all["app_key"] = appKey
        let (status, json) = try await request(url, all, headers: [:])
        guard (200..<300).contains(status) else {
            throw BeamsError(json["message"] as? String ?? "Request failed (\(status))", status: status)
        }
        return json["data"] as? [String: Any] ?? [:]
    }

    private func request(_ url: URL, _ body: [String: Any], headers: [String: String]) async throws -> (Int, [String: Any]) {
        var req = URLRequest(url: url, timeoutInterval: 15)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        headers.forEach { req.setValue($1, forHTTPHeaderField: $0) }
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        let urlRequest = req
        let urlSession = session
        // Not session.data(for:), which needs iOS 15.
        let (data, response): (Data, URLResponse?) = try await withCheckedThrowingContinuation { done in
            urlSession.dataTask(with: urlRequest) { data, response, error in
                if let error {
                    done.resume(throwing: BeamsError("Could not reach \(url): \(error.localizedDescription)"))
                } else {
                    done.resume(returning: (data ?? Data(), response))
                }
            }.resume()
        }
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        return ((response as? HTTPURLResponse)?.statusCode ?? 0, json ?? [:])
    }

    private func need() throws -> Saved {
        guard let saved = load() else { throw BeamsError("Call start() first.") }
        return saved
    }

    private func stateOrThrow() throws -> BeamsState {
        guard let state else { throw BeamsError("Call start() first.") }
        return state
    }

    private func load() -> Saved? {
        defaults.data(forKey: storageKey).flatMap { try? JSONDecoder().decode(Saved.self, from: $0) }
    }

    private func forget() {
        defaults.removeObject(forKey: storageKey)
    }

    private func store(_ device: [String: Any], token: String, fcmToken: String, voipToken: String?) throws -> Saved {
        guard let id = device["device_id"] as? String else { throw BeamsError("The answer from AmarWave is not complete.") }
        let user  = device["user_id"] as? String ?? ""
        let saved = Saved(
            deviceId: id, token: device["token"] as? String ?? token, fcmToken: fcmToken, voipToken: voipToken,
            userId: user.isEmpty ? nil : user, interests: device["interests"] as? [String] ?? [], savedAt: Date()
        )
        defaults.set(try JSONEncoder().encode(saved), forKey: storageKey)
        return saved
    }
}
