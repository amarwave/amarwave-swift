import Foundation

/// What calls hear of the iPhone.
@MainActor struct DeviceNews {
    let answered: () -> Void
    let hangUp: () -> Void
    let mute: (Bool) -> Void
    /// The address of this iPhone for calls.
    let token: (String) -> Void
}

/// What calls use of the iPhone. The tests use another one.
@MainActor protocol Device: AnyObject {
    /// Ring while the app is closed, or not when `api` is nil.
    func setRinging(api: String?, icon: String?, news: DeviceNews)
    func setNames(_ names: [String: String])
    func takeAnswered() -> Answered?

    /// Rings for this call. false: the iPhone cannot, the app must.
    func ring(_ call: CallNews, user: String, done: @escaping @MainActor (Bool) -> Void)
    func over(_ id: String, reason: String)
    /// The iPhone shows that the microphone is off, also on the lock screen.
    func showMuted(_ muted: Bool)

    /// iOS gives no camera to an app that the user does not see.
    var isHidden: Bool { get }
    /// Hears when the user opens or leaves the app. Returns what stops that.
    func watch(_ seen: @escaping @MainActor (_ background: Bool) -> Void) -> () -> Void

    /// Asks the user for the microphone, and for the camera.
    func allow(audio: Bool, video: Bool) async -> Bool
    /// Its user does not want the loudspeaker without asking.
    var hasHeadset: Bool { get }
}

#if os(iOS)
import AmarWaveRinging
import AVFoundation
import UIKit

@MainActor final class IPhone: Device {
    private let ringing = AmarWaveRinging.shared

    func setRinging(api: String?, icon: String?, news: DeviceNews) {
        ringing.tell = { event, body in
            MainActor.assumeIsolated {
                switch event {
                case "AmarWaveCallToken": if api != nil, let token = body as? String { news.token(token) }
                case "AmarWaveCallAnswer": news.answered()
                case "AmarWaveCallMute": news.mute(body as? Bool ?? false)
                case "AmarWaveCallHangUp": news.hangUp()
                default: break
                }
            }
        }
        ringing.setApi(api, texts: icon.map { ["icon": $0] })
        if api != nil, let token = ringing.token { news.token(token) }
    }

    func setNames(_ names: [String: String]) { ringing.setNames(names) }

    func takeAnswered() -> Answered? {
        guard var call = ringing.takeAnswered() as? [String: Any],
              let user = call["user"] as? String, let by = call["by"] as? String else { return nil }
        call["people"] = [by: "in", user: "ringing"]
        return CallNews(call).map { Answered(user: user, call: $0) }
    }

    func ring(_ call: CallNews, user: String, done: @escaping @MainActor (Bool) -> Void) {
        let about: [String: Any] = [
            "id": call.id, "video": call.video, "by": call.by, "user": user, "key": call.key, "version": call.version,
        ]
        ringing.ring(about) { rings in MainActor.assumeIsolated { done(rings) } }
    }

    func over(_ id: String, reason: String) { ringing.over(id, reason: reason) }
    func showMuted(_ muted: Bool) { ringing.setMuted(muted) }

    var isHidden: Bool { UIApplication.shared.applicationState == .background }

    func watch(_ seen: @escaping @MainActor (Bool) -> Void) -> () -> Void {
        let center = NotificationCenter.default
        let watchers = [
            (UIApplication.didBecomeActiveNotification, false), (UIApplication.didEnterBackgroundNotification, true),
        ].map { name, background in
            center.addObserver(forName: name, object: nil, queue: .main) { _ in MainActor.assumeIsolated { seen(background) } }
        }
        return { watchers.forEach(center.removeObserver) }
    }

    func allow(audio: Bool, video: Bool) async -> Bool {
        for (wanted, type) in [(audio, AVMediaType.audio), (video, .video)] where wanted {
            let allowed = await withCheckedContinuation { done in
                AVCaptureDevice.requestAccess(for: type) { done.resume(returning: $0) }
            }
            if !allowed { return false }
        }
        return true
    }

    var hasHeadset: Bool {
        AVAudioSession.sharedInstance().currentRoute.outputs.contains {
            $0.portType != .builtInReceiver && $0.portType != .builtInSpeaker
        }
    }
}
#endif
