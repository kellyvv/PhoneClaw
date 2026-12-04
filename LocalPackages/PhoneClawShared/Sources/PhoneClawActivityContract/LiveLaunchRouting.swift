import Foundation

public enum LiveLaunchRoute: Equatable, Sendable {
    case liveLand
    case voice

    public static let scheme = "phoneclaw"

    public static var liveLandURL: URL {
        URL(string: "\(scheme)://liveland")!
    }

    public static var voiceURL: URL {
        URL(string: "\(scheme)://live?mode=voice")!
    }

    public static func parse(_ url: URL) -> LiveLaunchRoute? {
        guard url.scheme?.lowercased() == scheme else { return nil }

        let host = url.host?.lowercased()
        let path = url.path
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            .lowercased()

        if host == "liveland" || path == "liveland" {
            return .liveLand
        }
        if host == "live" || path == "live" {
            return .voice
        }
        return nil
    }
}

public enum LiveLaunchRequestStore: Sendable {
    private static let pendingLiveLandLaunchKey = "phoneclaw.pendingLiveLandLaunch"
    private static let pendingVoiceLaunchKey = "phoneclaw.pendingLiveVoiceLaunch"

    public static func requestLiveLandLaunch() {
        UserDefaults.standard.set(true, forKey: pendingLiveLandLaunchKey)
    }

    public static func consumeLiveLandLaunchRequest() -> Bool {
        guard UserDefaults.standard.bool(forKey: pendingLiveLandLaunchKey) else {
            return false
        }
        UserDefaults.standard.removeObject(forKey: pendingLiveLandLaunchKey)
        return true
    }

    public static func requestVoiceLaunch() {
        UserDefaults.standard.set(true, forKey: pendingVoiceLaunchKey)
    }

    public static func consumeVoiceLaunchRequest() -> Bool {
        guard UserDefaults.standard.bool(forKey: pendingVoiceLaunchKey) else {
            return false
        }
        UserDefaults.standard.removeObject(forKey: pendingVoiceLaunchKey)
        return true
    }
}
