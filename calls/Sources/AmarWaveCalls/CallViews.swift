import LiveKit
import SwiftUI

/// The picture of one user in a call, for a design of your own. Without a picture it is
/// empty, so that an avatar behind it can be seen.
@MainActor public struct CallVideo: View {
    public enum Fit: Sendable {
        /// Fills the box, unless more than 30% of the picture would be cut off.
        case auto
        /// Fills the box and cuts the rest off.
        case cover
        /// Shows the whole picture.
        case contain
    }

    @ObservedObject private var call: AmarWaveCall
    private let userId: String
    private let fit: Fit

    public init(call: AmarWaveCall, userId: String, fit: Fit = .auto) {
        self.call = call
        self.userId = userId
        self.fit = fit
    }

    public var body: some View {
        if let track = call.picture(userId) {
            Picture(track: track, fit: fit, mirror: userId == call.me && call.frontCamera) { [weak call, userId] box, size in
                call?.size(userId, box: box, size)
            }
            .id(ObjectIdentifier(track))
        } else {
            Color.clear
        }
    }
}

@MainActor private struct Picture: View {
    let track: VideoTrack
    let fit: CallVideo.Fit
    let mirror: Bool
    /// Tells the call how big the picture is.
    let tell: (UUID, CGSize) -> Void
    @State private var id = UUID()
    @Environment(\.displayScale) private var scale
    /// Knows the size of the picture.
    @StateObject private var size: TrackDelegateObserver

    init(track: VideoTrack, fit: CallVideo.Fit, mirror: Bool, tell: @escaping (UUID, CGSize) -> Void) {
        self.track = track
        self.fit = fit
        self.mirror = mirror
        self.tell = tell
        _size = StateObject(wrappedValue: TrackDelegateObserver(track: track))
    }

    private func covers(_ box: CGSize) -> Bool {
        guard fit == .auto else { return fit == .cover }
        guard box.width > 0, box.height > 0, let picture = size.dimensions, picture.width > 0, picture.height > 0 else { return true }
        let place = box.width / box.height, shape = CGFloat(picture.width) / CGFloat(picture.height)
        return place / shape >= 0.7 && shape / place >= 0.7
    }

    var body: some View {
        GeometryReader { box in
            SwiftUIVideoView(track, layoutMode: covers(box.size) ? .fill : .fit, mirrorMode: mirror ? .mirror : .off)
                .onAppear { told(box.size) }
                .onChange(of: box.size) { told($0) }
                .onDisappear { told(.zero) }
        }
    }

    private func told(_ size: CGSize) { tell(id, CGSize(width: size.width * scale, height: size.height * scale)) }
}

/// Shows everybody in a call: one other person big with your own picture in the corner, or a
/// grid. For a design of your own use `CallVideo`.
@MainActor public struct CallView: View {
    @ObservedObject private var call: AmarWaveCall
    private let name: (String) -> String
    private let gap: CGFloat = 6

    /// - Parameter name: The name to show for a user ID.
    public init(call: AmarWaveCall, name: @escaping (String) -> String = { $0 }) {
        self.call = call
        self.name = name
    }

    public var body: some View {
        let others = call.people.filter { $0.key != call.me && ($0.value == .joined || $0.value == .ringing) }.keys.sorted()
        if others.count == 1 {
            tile(others[0]).overlay(tile(call.me, small: true).frame(width: 96, height: 136).padding(12), alignment: .topTrailing)
        } else {
            // Two in a row from four people on, so that it stays readable on an iPhone.
            let all = others + [call.me], columns = all.count > 3 ? 2 : 1
            VStack(spacing: gap) {
                ForEach(Array(stride(from: 0, to: all.count, by: columns)), id: \.self) { start in
                    HStack(spacing: gap) {
                        ForEach(all[start ..< min(start + columns, all.count)], id: \.self) { tile($0) }
                    }
                }
            }
        }
    }

    private func tile(_ id: String, small: Bool = false) -> some View {
        let label = name(id)
        let note = call.people[id] == .ringing ? " …" : call.isMuted(id) ? " 🔇" : ""
        return ZStack {
            small ? Color(red: 0.22, green: 0.25, blue: 0.32) : Color(red: 0.12, green: 0.16, blue: 0.22)
            Text(label.prefix(1).uppercased()).font(.system(size: small ? 24 : 44))
            CallVideo(call: call, userId: id)
        }
        .overlay(
            Text(label + note).font(.system(size: small ? 11 : 13)).lineLimit(1)
                .padding(.horizontal, 6).padding(.vertical, 2)
                .background(Color.black.opacity(0.65)).padding(6),
            alignment: .bottomLeading
        )
        .foregroundColor(.white)
        .clipped()
        .overlay(Rectangle().strokeBorder(
            call.speaking.contains(id) ? Color(red: 0.06, green: 0.73, blue: 0.51) : .clear, lineWidth: 2
        ))
    }
}
