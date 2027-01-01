import Foundation

/// Where a user is in a call.
public enum PersonState: String, Sendable {
    case ringing
    /// In the call.
    case joined = "in"
    case rejected, busy, missed, left, removed
}

public enum CallState: String, Sendable {
    /// Somebody calls, and you did not answer yet.
    case incoming
    /// You called or answered, picture and sound are being connected.
    case connecting
    /// You are in the call. The others may still ring, see `people`.
    case connected
    /// The network is gone, it comes back by itself.
    case reconnecting
    /// Over, see `endReason`.
    case ended
}

/// An error of a call, with a text for the user of the app. `status` is the HTTP status when
/// a server refused, or else 0.
public struct CallsError: LocalizedError, Equatable, Sendable {
    public let message: String
    public let status: Int
    public var errorDescription: String? { message }

    init(_ message: String, status: Int = 0) {
        self.message = message
        self.status = status
    }
}

/// A call as AmarWave sends it.
struct CallNews {
    let id: String
    let video: Bool
    let by: String
    /// In the order of the names, as JSON has none.
    let people: [String: PersonState]
    let version: Int
    let ended: String?
    let key: String
}

extension CallNews {
    init?(_ json: Any?) {
        guard let o = json as? [String: Any], let id = o["id"] as? String else { return nil }
        self.init(
            id: id,
            video: o["video"] as? Bool ?? false,
            by: o["by"] as? String ?? "",
            people: (o["people"] as? [String: String] ?? [:]).mapValues { PersonState(rawValue: $0) ?? .left },
            version: o["version"] as? Int ?? 0,
            ended: o["ended"] as? String,
            key: o["key"] as? String ?? ""
        )
    }
}

/// The way into the media server.
struct CallPass: Equatable {
    let url: String
    let token: String
}

/// What AmarWave answers.
struct Order {
    let call: CallNews
    let pass: CallPass?
}

/// A call that the user answered on the iPhone's own screen for calls.
struct Answered {
    let user: String
    let call: CallNews
}

func warn(_ text: String) { NSLog("[AmarWave] %@", text) }
