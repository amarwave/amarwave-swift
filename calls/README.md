# AmarWave Calls for iPhone and iPad

Audio and video calls with [AmarWave](https://amarwave.com), for two people or a group, between apps and websites. AmarWave rings the others and carries the picture and sound. For iOS 14 and newer. It needs Xcode 26.

Open your app in the dashboard, then **Calls**, and turn on the switch. Then open **App Keys** and choose what the key of your server allows: audio calls only, or audio and video calls. Your server needs the two addresses of the [calls guide](https://amarwave.com/docs/calls-guide), the same as for a website.

## 1. Install

In Xcode: **File → Add Package Dependencies**, and paste:

```
https://github.com/amarwave/amarwave-swift-calls
```

Add `AmarWaveCalls` to your app. It brings the AmarWave client. Then in `Info.plist`:

```xml
<key>NSCameraUsageDescription</key>
<string>For video calls</string>
<key>NSMicrophoneUsageDescription</key>
<string>For calls</string>
<key>UIBackgroundModes</key>
<array><string>audio</string></array>
```

## 2. Your app

Make the client and the calls once, when the app starts:

```swift
import AmarWave
import AmarWaveCalls
import SwiftUI

@main struct MyApp: App {
    @ObservedObject private var phone = PhoneModel.shared // at once, also without a screen

    var body: some Scene {
        WindowGroup {
            if let call = phone.call {
                CallScreen(call: call)
            } else {
                Button("Call Karim") { phone.start("karim") }
            }
        }
    }
}

@MainActor final class PhoneModel: ObservableObject {
    static let shared = PhoneModel()
    @Published var call: AmarWaveCall?
    let aw: AmarWave
    let calls: AmarWaveCalls

    init() {
        let login = ["Authorization": "Bearer \(token)"] // the login of your user
        aw = AmarWave(appKey: "YOUR_APP_KEY", configuration: AmarWaveConfiguration(
            authHeaders: login, userAuthEndpoint: "https://example.com/broadcasting/user-auth"
        ))
        aw.signin()
        calls = AmarWaveCalls(aw, authEndpoint: URL(string: "https://example.com/call/auth")!, authHeaders: login)
        calls.onIncoming = { [weak self] call in self?.show(call) } // somebody calls me
    }

    func start(_ user: String) {
        Task {
            do {
                show(try await calls.start([user], video: true))
            } catch {
                print(error.localizedDescription) // no camera, not allowed, ...
            }
        }
    }

    func show(_ call: AmarWaveCall) {
        self.call = call
        Task {
            _ = await call.waitForEnd() // the reason
            self.call = nil
        }
    }
}

struct CallScreen: View {
    @ObservedObject var call: AmarWaveCall // draws again when something changes

    var body: some View {
        if call.state == .incoming {
            Text("\(call.from) is calling")
            Button("Answer") { Task { try? await call.accept() } }
            Button("Decline") { Task { try? await call.reject() } }
        } else {
            CallView(call: call)
            Button(call.muted ? "Unmute" : "Mute") {
                Task { try await call.muted ? call.unmute() : call.mute() }
            }
            Button("Hang up") { Task { try await call.hangUp() } }
        }
    }
}
```

In UIKit, put the views into a `UIHostingController`.

## Calls

| | |
|---|---|
| `calls.start(to, video:)` | Call one user or a group. Without `video`, a call with sound only |
| `calls.onIncoming = { call in }` | Somebody calls |
| `calls.current` | The call that rings or runs in this app, or `nil` |
| `calls.askPermissions()` | Ask for the microphone and camera. Do it before the first call |

| One call | |
|---|---|
| `accept()`, `reject()`, `hangUp()` | Answer or leave |
| `mute()`, `unmute()`, `muted` | Own microphone |
| `cameraOn()`, `cameraOff()`, `cameraIsOn` | Own camera |
| `switchCamera()`, `frontCamera` | Front or back camera |
| `setSpeaker(_:)`, `speaker` | Loudspeaker, or the small speaker at the ear. A headset is used by itself |
| `changeToVideo()` | Change an audio call to video. The others turn on their camera with `cameraOn()` |
| `add(_:)` | Ring more people. A call of two becomes a group |
| `muteUser(_:)`, `removeUser(_:)`, `endForAll()` | Only for the user who started the call |
| `id`, `from`, `video`, `state`, `people`, `speaking`, `isMuted(_:)`, `endReason` | What is going on |

`state` is `.incoming`, `.connecting`, `.connected`, `.reconnecting` or `.ended`.

| View | |
|---|---|
| `CallView(call:name:)` | Everybody. `name` turns a user ID into a name |
| `CallVideo(call:userId:fit:)` | The picture of one user, for a design of your own. It is empty while there is no picture |

## In the background

The sound goes on when the user opens another app or locks the iPhone. The camera waits until your app is open again. When the user closes the app, the call ends for them.

## Ringing while the app is closed (beta)

The iPhone rings like a normal phone call, also when it is locked: with the name, Answer and Decline. AmarWave sends the message straight to Apple, without Firebase. You need a paid Apple developer account.

1. Create a key with "Apple Push Notifications service (APNs)" in your Apple account, and add it in the AmarWave dashboard under **Beams**, "Calls on iPhones".
2. In Xcode, under "Signing & Capabilities", add **Push Notifications**, and **Background Modes** with "Audio" and "Voice over IP".
3. Link the iPhone to the user, after `AmarWaveCalls()`:

```swift
let beams = aw.beams(authEndpoint: URL(string: "https://example.com/beams/auth"), authHeaders: login)
try await beams.start(fcmToken: nil) // with a Firebase token in place of nil, it also gets notifications
try await beams.setUser("karim")

calls.setNames(["sara": "Sara Khan"]) // shown when it rings; without it, the user ID
```

Make the client and the calls when the app starts, without waiting for the user, as `PhoneModel.shared` above and not with `@StateObject`: iOS starts your app without a screen when the user answers behind the lock screen.

An answered call comes in `onIncoming` with the state `.connecting`: show the call, not the question. On an iPhone this ringing is also used while your app is open, so your own ring screen is not shown there. Only when iOS cannot ring, as with "Do Not Disturb", the open app gets a call with the state `.incoming` and rings itself. The simulator has no such ringing either.

`icon:` of `AmarWaveCalls` is the name of an image in your asset catalog, white on transparent, and `rings: false` turns the ringing off. When a video call is answered on the lock screen, the camera starts when the user opens your app.

## Good to know

- Without the steps for ringing, a user rings only while your app is open and signed in.
- After 45 seconds the call is missed.
- While your app is open, it plays the ringtone itself.
- On a bad network the call comes back by itself. After 30 seconds without network it ends.
- How many people a call can have depends on your plan.
