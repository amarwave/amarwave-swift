import AVFoundation
import LiveKit

/// What a call hears of the media server.
@MainActor struct MediaNews {
    /// The picture or microphone of somebody changed.
    let media: () -> Void
    let speaking: ([String]) -> Void
    let lost: () -> Void
    let back: () -> Void
    let closed: () -> Void
}

/// What calls use of LiveKit, for one call. The tests use another one.
@MainActor protocol MediaRoom: AnyObject {
    /// Turns on the microphone, or with `front` a camera. Nobody hears or sees it yet.
    func open(front: Bool?) async throws
    func connect(_ pass: CallPass, news: MediaNews) async throws
    /// The others hear and see what is open now. `muted`: nobody hears the first moment.
    func publish(muted: Bool) async throws
    func microphone(_ on: Bool) async throws
    /// Turns the camera off, or on again after `publish`.
    func camera(_ on: Bool) async throws
    func switchCamera(front: Bool) async throws

    /// On an iPhone that showed the call itself, the iPhone turns the sound on and off.
    /// Otherwise LiveKit does.
    func soundBy(phone: Bool)
    /// A headset goes before the loudspeaker, unless `force`.
    func speaker(_ on: Bool, force: Bool)

    /// The permission comes from the media server, a moment after the change to video.
    var mayUseCamera: Bool { get }
    func isMuted(_ user: String) -> Bool
    /// Was the camera of this user ever on?
    func hasCamera(_ user: String) -> Bool
    /// Is it on now?
    func showsCamera(_ user: String) -> Bool
    func picture(_ user: String) -> VideoTrack?
    /// `box` on the screen shows `user` in this size in pixels, or with zero no more.
    func size(_ user: String, box: UUID, _ size: CGSize)
    /// Are the pictures of the others needed?
    func watch(_ on: Bool)
    /// Everything off.
    func close()
}

@MainActor final class LiveKitRoom: MediaRoom {
    private let listener = Listener()
    private let room: Room
    private var audio: LocalAudioTrack?
    private var video: LocalVideoTrack?
    private var closed = false
    /// The microphone is on, but not published. LiveKit turns off only a published one.
    private var early = false
    private var byPhone = false
    private var loud = false
    private var forced = false
    private var boxes: [UUID: (user: String, size: CGSize)] = [:]
    private var watching = true
    private var fitting: Task<Void, Never>?

    init() {
        // Not adaptiveStream: it pauses WebRTC while pictures still arrive, and then a picture
        // sometimes stays empty for the rest of the call. size() and watch() do the same work.
        // AmarWaveCall turns off the camera in the background.
        room = Room(delegate: listener, roomOptions: RoomOptions(
            adaptiveStream: false, dynacast: true, suspendLocalVideoTracksInBackground: false, singlePeerConnection: false
        ))
    }

    func open(front: Bool?) async throws {
        guard let front else {
            audio = await LocalAudioTrack.createTrack()
            return
        }
        let options = CameraCaptureOptions(position: front ? .front : .back, dimensions: .h540_169)
        let track = await LocalVideoTrack.createCameraTrack(options: options)
        try await track.start()
        if closed { try await track.stop() } else { video = track }
    }

    func connect(_ pass: CallPass, news: MediaNews) async throws {
        listener.tell = { [weak self] event in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    event(news)
                    self?.fit()
                }
            }
        }
        // Before the sound of the others comes: an iPhone that already plays sound may not find its
        // microphone. Nobody hears it before publish(). With `byPhone` the iPhone has prepared it.
        if !byPhone, !closed, let audio {
            early = true
            try await audio.start()
            if closed { await microphoneOff() }
        }
        if closed { throw CancellationError() }
        try await room.connect(url: pass.url, token: pass.token)
    }

    func publish(muted: Bool) async throws {
        if let audio, !closed, find(nil, .microphone) == nil {
            if muted { try await audio.mute() }
            try await room.localParticipant.publish(audioTrack: audio)
            early = false
            if forced { speaker(loud, force: true) } // the start of the sound has changed it
        }
        if let video, !closed, find(nil, .camera) == nil {
            try await room.localParticipant.publish(videoTrack: video)
        }
    }

    func microphone(_ on: Bool) async throws { try await room.localParticipant.setMicrophone(enabled: on) }
    func camera(_ on: Bool) async throws { try await room.localParticipant.setCamera(enabled: on) }

    func switchCamera(front: Bool) async throws {
        try await (video?.capturer as? CameraCapturer)?.set(cameraPosition: front ? .front : .back)
    }

    func soundBy(phone: Bool) {
        byPhone = phone
        #if os(iOS)
        AudioManager.shared.audioSession.isAutomaticConfigurationEnabled = !phone
        #endif
    }

    func speaker(_ on: Bool, force: Bool) {
        loud = on
        forced = force
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        AudioManager.shared.audioSession.isSpeakerOutputPreferred = on
        if byPhone {
            do {
                try session.setCategory(.playAndRecord, mode: on ? .videoChat : .voiceChat,
                                        options: on ? [.allowBluetooth, .defaultToSpeaker] : [.allowBluetooth])
            } catch {
                warn("sound: \(error)")
            }
        }
        // It fails as long as the sound is off, then publish() does it.
        try? session.overrideOutputAudioPort(force && on ? .speaker : .none)
        #endif
    }

    var mayUseCamera: Bool {
        let sources = room.localParticipant.permissions.canPublishSources
        return sources.isEmpty || sources.contains(Track.Source.camera.rawValue)
    }

    /// Without `user` the own one.
    private func find(_ user: String?, _ source: Track.Source) -> TrackPublication? {
        let me = room.localParticipant
        let person: Participant? = user == nil || me.identity?.stringValue == user
            ? me : room.remoteParticipants[Participant.Identity(from: user!)]
        return person?.trackPublications.values.first { $0.source == source }
    }

    func isMuted(_ user: String) -> Bool { find(user, .microphone)?.isMuted ?? true }
    func hasCamera(_ user: String) -> Bool { find(user, .camera) != nil }
    func showsCamera(_ user: String) -> Bool { find(user, .camera).map { !$0.isMuted } ?? false }
    func picture(_ user: String) -> VideoTrack? { showsCamera(user) ? find(user, .camera)?.track as? VideoTrack : nil }

    func size(_ user: String, box: UUID, _ size: CGSize) {
        boxes[box] = size.width > 0 && size.height > 0 ? (user: user, size: size) : nil
        fit()
    }

    func watch(_ on: Bool) {
        watching = on
        fit()
    }

    /// The media server sends only the pictures that are needed, and no bigger than on the
    /// screen. One change after another.
    private func fit() {
        let before = fitting
        fitting = Task { [weak self] in
            await before?.value
            await self?.fitNow()
        }
    }

    private func fitNow() async {
        for (id, person) in room.remoteParticipants where !closed {
            let camera = person.trackPublications.values.first { $0.source == .camera }
            guard let camera = camera as? RemoteTrackPublication else { continue }
            let sizes = boxes.values.filter { $0.user == id.stringValue }.map(\.size)
            let size = sizes.max { $0.width * $0.height < $1.width * $1.height } ?? CGSize(width: 1, height: 1)
            do {
                // LiveKit sends only what has changed.
                try await camera.set(subscribed: watching)
                guard watching, camera.isSubscribed else { continue }
                try await camera.set(preferredDimensions: Dimensions(width: Int32(size.width.rounded(.up)),
                                                                     height: Int32(size.height.rounded(.up))))
            } catch {
                warn("picture: \(error.localizedDescription)")
            }
        }
    }

    private func microphoneOff() async {
        guard early else { return }
        early = false
        await Task.detached { try? AudioManager.shared.stopLocalRecording() }.value
    }

    func close() {
        guard !closed else { return }
        closed = true
        listener.tell = nil
        let room = room, tracks: [Track?] = [audio, video]
        Task {
            for track in tracks { try? await track?.stop() }
            await microphoneOff()
            await room.disconnect()
        }
    }

    /// LiveKit calls it on a thread of its own.
    private final class Listener: NSObject, RoomDelegate, @unchecked Sendable {
        typealias Event = @MainActor (MediaNews) -> Void
        private let lock = NSLock()
        private var _tell: ((@escaping Event) -> Void)?
        var tell: ((@escaping Event) -> Void)? {
            get { lock.lock(); defer { lock.unlock() }; return _tell }
            set { lock.lock(); defer { lock.unlock() }; _tell = newValue }
        }

        private func media() { tell? { $0.media() } }

        func room(_: Room, didUpdateConnectionState state: ConnectionState, from old: ConnectionState) {
            switch state {
            case .reconnecting: tell? { $0.lost() }
            case .connected where old == .reconnecting: tell? { $0.back() }
            case .disconnected where old != .connecting: tell? { $0.closed() }
            default: break
            }
        }

        func room(_: Room, didUpdateSpeakingParticipants participants: [Participant]) {
            let users = participants.compactMap { $0.identity?.stringValue }
            tell? { $0.speaking(users) }
        }

        func room(_: Room, participantDidConnect _: RemoteParticipant) { media() }
        func room(_: Room, participantDidDisconnect _: RemoteParticipant) { media() }
        func room(_: Room, participant _: LocalParticipant, didPublishTrack _: LocalTrackPublication) { media() }
        func room(_: Room, participant _: RemoteParticipant, didSubscribeTrack _: RemoteTrackPublication) { media() }
        func room(_: Room, participant _: RemoteParticipant, didUnsubscribeTrack _: RemoteTrackPublication) { media() }
        func room(_: Room, participant _: Participant, trackPublication _: TrackPublication, didUpdateIsMuted _: Bool) { media() }
    }
}
