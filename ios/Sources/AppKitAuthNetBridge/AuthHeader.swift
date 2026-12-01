import AppKitAuth
import AppKitNet
import Foundation

/// The `Authorization` header's exact spelling and framing, in one place.
///
/// Public because a host that writes its own interceptor (or asserts on a request in its tests)
/// must use the same strings; two spellings of "Bearer " is how a header silently stops matching
/// a server's case-sensitive middleware.
public enum AuthHeader {
    public static let name = "Authorization"
    public static let bearerPrefix = "Bearer "

    public static func value(forToken token: String) -> String {
        bearerPrefix + token
    }

    /// Extracts the token from an `Authorization` value, tolerating a missing/foreign scheme.
    public static func token(fromValue value: String?) -> String? {
        guard let value else { return nil }
        guard value.hasPrefix(bearerPrefix) else { return nil }
        return String(value.dropFirst(bearerPrefix.count))
    }
}
