# amarwave-swift

Official Swift SDK for [AmarWave](https://amarwave.io) — native iOS, macOS, watchOS, and tvOS client.

Subscribe to channels, bind to real-time events, and handle presence channels using URLSession WebSocket (iOS 14+ / macOS 11+, zero dependencies).

---

## Requirements

| Platform | Minimum Version |
|----------|----------------|
| iOS      | 14.0           |
| macOS    | 11.0           |
| watchOS  | 7.0            |
| tvOS     | 14.0           |

- Swift 5.9+
- Xcode 15+

---

## Installation

### Swift Package Manager

In Xcode: **File → Add Package Dependencies** and enter:

```
https://github.com/amarwave/amarwave-swift
```

Or add to `Package.swift`:

```swift
dependencies: [
    .package(url: "https://github.com/amarwave/amarwave-swift", from: "1.6.0"),
],
targets: [
    .target(name: "YourApp", dependencies: ["AmarWave"]),
]
```

---

## Quick Start

```swift
import AmarWave

let aw = AmarWave(
    appKey: "your-app-key",
    configuration: AmarWaveConfiguration(cluster: "default")
)

// Subscribe to a public channel
let channel = aw.subscribe(to: "notifications")

channel.bind(event: "new-message") { data in
    if let dict = data as? [String: Any] {
        print("Message:", dict["body"] ?? "")
    }
}
```

---

## Configuration

```swift
let config = AmarWaveConfiguration(
    cluster: "default",         // resolves amarwave.com automatically
    useTLS: true,               // wss:// (this is the default; see Local development)
    authEndpoint: "https://your-api.com/broadcasting/auth",  // for private/presence
    authHeaders: [
        "Authorization": "Bearer \(token)"
    ],
    activityTimeout: 25,        // seconds before sending ping
    reconnectDelay: 1,          // base delay for reconnect (exponential backoff)
    maxReconnectDelay: 30,
    maxRetries: 0,              // never give up (default)
    pongTimeout: 15,
    connectTimeout: 20          // for connecting, and for one request to your auth endpoint
)

let aw = AmarWave(appKey: "your-key", configuration: config)
```

### Local development

TLS (`wss://` and `https://`) is on by default. So this code works the same on `localhost` and in production:

```swift
let aw = AmarWave(appKey: "YOUR_APP_KEY", configuration: AmarWaveConfiguration(cluster: "default"))
```

What counts is the server that you connect to, not where your app runs. TLS is off by default only for a server on your own PC or network:

- `localhost`, and names that end with `.localhost`
- `127.x.x.x` and `::1`
- `10.x.x.x`, `172.16.x.x` to `172.31.x.x` and `192.168.x.x`

```swift
let config = AmarWaveConfiguration(wsHost: "192.168.1.5", wsPort: 3001)
```

For any other server without TLS, also a name like `mypc.local`, set `useTLS: false`. Your own `true` or `false` always wins.

If you set `wsHost` and `apiHost`, both use the same setting, and `wsHost` decides it.

**iOS** has its own rule. Its App Transport Security blocks plain connections, and since iOS 17 also those to IP addresses. Add this to `Info.plist`:

```xml
<key>NSAppTransportSecurity</key>
<dict>
    <key>NSAllowsLocalNetworking</key>
    <true/>
</dict>
```

An app that connects to amarwave.com needs none of this.

---

## Beams: push notifications

Notifications arrive also when the app is closed. They go through your own Firebase project. First upload its key file in the AmarWave dashboard under **Beams**; the [guide](https://amarwave.com/docs/beams-phones) shows each step.

```swift
let aw    = AmarWave(appKey: "YOUR_APP_KEY")
let beams = aw.beams()

// After the user allowed notifications
let token = try await Messaging.messaging().token()
try await beams.start(fcmToken: token)
try await beams.addInterest("news")

// Link the phone to a user. Your server confirms it.
// aw.beams(authEndpoint: URL(string: "https://your-site.com/beams/auth"), authHeaders: ["Authorization": "Bearer \(login)"])
// try await beams.setUser("user-123")
```

Call `start` each time the app starts, and when Firebase gives a new token. Send from your server, never from the app.

### See who opened a notification

The dashboard shows how many people opened each notification when your app tells it:

```swift
// In your UNUserNotificationCenterDelegate
func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
    await beams.opened(response.notification.request.content.userInfo)
}
```

## Connection Events

```swift
aw.connection.bind(event: "connected") { _ in
    print("✅ Connected. Socket ID:", aw.connection.socketId ?? "")
}

aw.connection.bind(event: "disconnected") { _ in
    print("⚠️ Disconnected — will retry")
}

aw.connection.bind(event: "failed") { _ in
    print("❌ Gave up") // only with maxRetries
}

aw.connection.bind(event: "state_change") { data in
    if let change = data as? [String: String] {
        print("State:", change["previous"] ?? "", "→", change["current"] ?? "")
    }
}

// Read state directly
print(aw.connection.state)  // .initialized / .connecting / .connected / .disconnected / .failed
```

---

## Bad network

After a lost connection the package connects again by itself and never gives up. The wait grows from 1 to 30 seconds and is partly random. Then it subscribes again, signs the user in again and gets the events it missed. A dead connection is noticed after about 40 seconds.

It comes back at once when the app is opened again and when the network returns or changes, for example from Wi-Fi to mobile data. `aw.checkConnection()` does the same by hand.

A phone may stop the connection of an app in the background. No package can prevent that. The app gets what it missed when it is opened again; use [Beams](#beams-push-notifications) for messages that must arrive while it is closed.

A channel or `aw.user` gets `error` when your auth endpoint cannot be reached; the package asks again. Only a refusal, such as 403, is final.

---

## Public Channels

```swift
let channel = aw.subscribe(to: "orders")

// Raw handler
channel.bind(event: "placed") { data in
    print(data)
}

// Typed Codable handler
struct Order: Decodable {
    let id: Int
    let total: Double
}

channel.bind(event: "placed", as: Order.self) { order in
    print("Order #\(order.id): $\(order.total)")
}

// Bind all events
channel.bindAll { event, data in
    print("[\(event)]", data)
}

// Unsubscribe
aw.unsubscribe(from: "orders")
```

---

## Private Channels

Private channels (`private-`) require server-side authentication.
Set `authEndpoint` in your configuration — the SDK calls it automatically.

```swift
let config = AmarWaveConfiguration(
    cluster: "default",
    authEndpoint: "https://your-api.com/broadcasting/auth",
    authHeaders: ["Authorization": "Bearer \(userToken)"]
)

let aw = AmarWave(appKey: "your-key", configuration: config)
let privateChannel = aw.subscribe(to: "private-user-\(userId)")

privateChannel.bind(event: "notification") { data in
    print("Private notification:", data)
}
```

**Server-side auth endpoint** (Go example):
```go
func authHandler(w http.ResponseWriter, r *http.Request) {
    socketID    := r.FormValue("socket_id")
    channelName := r.FormValue("channel_name")

    msg := socketID + ":" + channelName
    mac := hmac.New(sha256.New, []byte(appSecret))
    mac.Write([]byte(msg))
    signature := hex.EncodeToString(mac.Sum(nil))

    json.NewEncoder(w).Encode(map[string]string{
        "auth": appKey + ":" + signature,
    })
}
```

---

## Presence Channels

Presence channels (`presence-`) track which users are online.

```swift
let presence = aw.subscribe(to: "presence-lobby") as! AmarWavePresenceChannel

presence.bind(event: "subscribed") { _ in
    print("Members online:", presence.memberCount)
    print("My info:", presence.me ?? [:])
}

presence.bind(event: "member_added") { data in
    print("User joined:", data)
    print("Total members:", presence.memberCount)
}

presence.bind(event: "member_removed") { data in
    print("User left:", data)
}

// Iterate all members
for (userId, info) in presence.members {
    print("User \(userId):", info["name"] ?? "")
}

// To the other members, not through your server
presence.sendClientEvent(event: "typing", data: ["on": true])
presence.bind(event: "client-typing") { data in print(data) }
```

`sendClientEvent` sends to the other members without your server. It works on `private-` and `presence-` channels and gives `false` when you are not subscribed yet.

After a lost connection the package joins your channels again and gets the events it missed. AmarWave keeps about the last 500 events of a channel, for up to 24 hours.

---

## Send to one user

```swift
aw.user.bind(event: "signed_in") { user in print("Signed in", user) }
aw.user.bind(event: "new-order") { order in print(order) }
aw.user.bind(event: "error") { message in print("Sign-in failed:", message) }
aw.signin()
```

The sign-in uses `userAuthEndpoint` in `AmarWaveConfiguration`, a full address on your server, with `authHeaders`. Your server answers with `{"auth": "...", "user_data": "..."}`; the AmarWave server packages make this for you with `authenticateUser`. See [Users](https://amarwave.com/docs/users).

After a reconnect the package signs in again and gets the events it missed. Use `aw.connect()` to come back after your server disconnected the user.

## Online status

Your server gives the IDs of up to 100 users in `watchlist` when it confirms the sign-in. The app first learns who of them is online, then every change.

```swift
aw.user.watchlist
    .onOnline { ids in print("Online:", ids) }
    .onOffline { ids in print("Offline:", ids) }
aw.signin()
```

`aw.user.watchlist.online` has the IDs that are online now. See [Online Status](https://amarwave.com/docs/online-status).

## Live subscriber count

Turn on "Live subscriber count" in the settings of your app.

```swift
let live = aw.subscribe(to: "live-match")
live.bind(event: "subscription_count") { count in print(count, "watching now") }
```

It counts connections and works on all channels except presence channels. See [Live Subscriber Count](https://amarwave.com/docs/live-count).

## Cache channels

Put `cache-` in front of a channel name, or `private-cache-` and `presence-cache-`. AmarWave keeps the last event for 30 minutes, and a new subscriber gets it at once. If there is none, you get `cache_miss`.

```swift
let price = aw.subscribe(to: "cache-price")
price.bind(event: "update") { data in print(data) }
price.bind(event: "cache_miss") { _ in print("No price yet") }
```

---

## Async/Await Pattern

Wrap callbacks in a `CheckedContinuation`:

```swift
func waitForConnection(_ aw: AmarWave) async {
    if aw.connection.state == .connected { return }
    await withCheckedContinuation { continuation in
        aw.connection.bind(event: "connected") { _ in
            continuation.resume()
        }
    }
}

// Usage in a Task
Task {
    await waitForConnection(aw)
    let channel = aw.subscribe(to: "live-scores")
    channel.bind(event: "score-update") { data in
        DispatchQueue.main.async {
            // update UI
        }
    }
}
```

---

## SwiftUI Integration

```swift
import SwiftUI
import AmarWave

class RealTimeViewModel: ObservableObject {
    @Published var messages: [String] = []

    private let aw: AmarWave

    init() {
        aw = AmarWave(
            appKey: "your-key",
            configuration: AmarWaveConfiguration(cluster: "default")
        )

        let channel = aw.subscribe(to: "chat")
        channel.bind(event: "message") { [weak self] data in
            if let dict = data as? [String: Any],
               let body = dict["body"] as? String {
                DispatchQueue.main.async {
                    self?.messages.append(body)
                }
            }
        }
    }

    deinit { aw.disconnect() }
}

struct ChatView: View {
    @StateObject private var vm = RealTimeViewModel()

    var body: some View {
        List(vm.messages, id: \.self) { Text($0) }
    }
}
```

---

## Disconnect

```swift
aw.disconnect()  // closes WebSocket, stops reconnect
```

---

## License

MIT
