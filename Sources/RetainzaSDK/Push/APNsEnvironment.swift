import Foundation

/// Which service issued a push token. Sent to the server so it never has to
/// guess from the token's shape.
enum PushTokenProvider: String, Sendable {
    /// A Firebase Cloud Messaging registration token (the default, and the
    /// only kind every SDK version before direct APNs registered).
    case fcm
    /// The raw APNs device token, for delivery straight through Apple.
    case apns
}

/// Apple's two push environments. A token from one is unknown to the other:
/// debug builds signed with a development profile get **sandbox** tokens;
/// TestFlight and App Store builds get **production** tokens.
public enum APNsEnvironment: String, Sendable, Equatable {
    case sandbox
    case production

    /// The environment this build was signed for, read from the
    /// `aps-environment` entitlement in the embedded provisioning profile.
    ///
    /// - Simulator: `sandbox`.
    /// - No embedded profile on a device: `production` — App Store builds
    ///   have none.
    /// - A profile without `aps-environment`, or a platform other than iOS:
    ///   `nil`, and the server uses the environment chosen on the APNs
    ///   connection instead.
    ///
    /// Pass an explicit value to `RetainzaPush.handleAPNsToken` if your build
    /// setup makes this wrong.
    public static var current: APNsEnvironment? {
        #if os(iOS) && targetEnvironment(simulator)
        return .sandbox
        #elseif os(iOS)
        guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision") else {
            return .production
        }
        guard let data = try? Data(contentsOf: url) else { return nil }
        return fromProvisioningProfile(data)
        #else
        return nil
        #endif
    }

    /// Read `aps-environment` out of a provisioning profile.
    ///
    /// The profile is a signed CMS blob with the plist embedded as plain XML,
    /// so the value is found by scanning for the key rather than by verifying
    /// the signature — this decides only which of Apple's two hosts to use.
    static func fromProvisioningProfile(_ data: Data) -> APNsEnvironment? {
        guard let text = String(data: data, encoding: .isoLatin1),
              let key = text.range(of: "<key>aps-environment</key>"),
              let open = text.range(of: "<string>", range: key.upperBound..<text.endIndex),
              let close = text.range(of: "</string>", range: open.upperBound..<text.endIndex)
        else { return nil }
        // Only whitespace may sit between the key and its value.
        guard text[key.upperBound..<open.lowerBound].allSatisfy(\.isWhitespace) else { return nil }
        switch text[open.upperBound..<close.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines) {
        case "development": return .sandbox
        case "production": return .production
        default: return nil
        }
    }
}

/// `Data` from `didRegisterForRemoteNotificationsWithDeviceToken` as the hex
/// string APNs expects in its request path.
func apnsHexToken(_ deviceToken: Data) -> String {
    deviceToken.map { String(format: "%02x", $0) }.joined()
}
