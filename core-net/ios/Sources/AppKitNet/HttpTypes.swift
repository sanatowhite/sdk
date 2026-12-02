import Foundation

public enum HTTPMethod: String, Equatable, Sendable {
    case get = "GET"
    case post = "POST"
    case put = "PUT"
    case patch = "PATCH"
    case delete = "DELETE"
    case head = "HEAD"
    case options = "OPTIONS"
}

/// A transport-agnostic HTTP request.
///
/// `URLRequest` is deliberately not the public currency of this module: it is a Foundation
/// struct whose API surface has drifted across OS releases, and exposing it would make
/// `AppKitNet`'s public contract depend on Foundation's. Same reasoning as Android
/// `:core-net` keeping OkHttp types out of most signatures.
/// `Sendable`: a request is built in one isolation context and sent from another (build in a
/// view, fire from a `Task`). All stored properties are value types.
public struct HttpRequest: Sendable {
    public var url: URL
    public var method: HTTPMethod
    public var headers: [String: String]
    public var body: Data?
    public var timeout: TimeInterval?
    /// Metrics label, e.g. `"GET /v1/users/{id}"`. **Never** the concrete path — a template
    /// keeps per-endpoint metrics cardinality bounded (the reason Android `:core-net`
    /// reports `routeTemplate` rather than the URL).
    public var routeTemplate: String?

    public init(
        url: URL,
        method: HTTPMethod = .get,
        headers: [String: String] = [:],
        body: Data? = nil,
        timeout: TimeInterval? = nil,
        routeTemplate: String? = nil
    ) {
        self.url = url
        self.method = method
        self.headers = headers
        self.body = body
        self.timeout = timeout
        self.routeTemplate = routeTemplate
    }

    /// Encodes `body` as JSON and sets `Content-Type` unless the caller already did.
    public static func json<T: Encodable>(
        _ url: URL,
        method: HTTPMethod = .post,
        body: T,
        headers: [String: String] = [:],
        routeTemplate: String? = nil,
        encoder: JSONEncoder = JSONEncoder()
    ) throws -> HttpRequest {
        var allHeaders = headers
        let payload = try encoder.encode(body)
        allHeaders["Content-Type"] = allHeaders["Content-Type"] ?? "application/json"
        return HttpRequest(
            url: url,
            method: method,
            headers: allHeaders,
            body: payload,
            routeTemplate: routeTemplate
        )
    }

    var routeLabel: String {
        routeTemplate ?? "\(method.rawValue) \(url.path)"
    }
}

/// `Sendable`: this is what an HTTP call returns, so it necessarily crosses isolation
/// boundaries (a `Task` that fetches, then renders on the main actor). All three fields are
/// value types, so the conformance is structural.
public struct HttpResponse: Sendable {
    public var status: Int
    public var headers: [String: String]
    public var body: Data

    public init(status: Int, headers: [String: String] = [:], body: Data = Data()) {
        self.status = status
        self.headers = headers
        self.body = body
    }

    public var isSuccessful: Bool {
        (200...299).contains(status)
    }

    /// Case-insensitive header lookup — HTTP header names are case-insensitive, but
    /// `HTTPURLResponse.allHeaderFields`'s key casing is not normalized.
    public func header(_ name: String) -> String? {
        headers.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value
    }

    public func decode<T: Decodable>(
        _ type: T.Type,
        decoder: JSONDecoder = JSONDecoder()
    ) throws -> T {
        do {
            return try decoder.decode(type, from: body)
        } catch {
            throw AppError.serialization(error)
        }
    }

    public var bodyString: String? {
        String(data: body, encoding: .utf8)
    }
}
