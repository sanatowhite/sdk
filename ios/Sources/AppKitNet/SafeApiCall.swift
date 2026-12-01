import AppKitCommon
import Foundation

/// Wraps a throwing async call into an `AppResult` with a classified `AppError`.
///
/// Android `:core-net`'s `safeApiCall` deliberately is **not** `inline`: inlining copies the
/// catch-clauses into every call site's bytecode and freezes the exact set of caught
/// exceptions into consumers' ABI. The Swift version makes the same trade by being an
/// ordinary generic function, and adds one Swift-specific rule:
///
/// **Cancellation is re-thrown, never converted to `.failure`.** A dismissed screen's
/// request must stay cancelled; turning it into a result value is how "I closed the page and
/// it still shows a network error" happens. That is why this function is `throws` even though
/// its own contract never throws anything else.
///
/// Both shapes of cancellation are honoured: `CancellationError`, and the
/// `URLError(.cancelled)` a real `URLSession` call produces when its task is cancelled (see
/// `AppError.isCancellation`). Checking only the first one leaves the case that actually happens
/// in production returning `.failure(.unknown)`.
public func safeApiCall<T>(
    _ block: () async throws -> T
) async throws -> AppResult<T> {
    do {
        return .success(try await block())
    } catch {
        guard !AppError.isCancellation(error) else {
            throw CancellationError()
        }
        return .failure(AppError.classify(error))
    }
}

extension HttpClient {
    /// Convenience: send and decode in one step, without an intermediate `HttpResponse`.
    public func request<T: Decodable>(
        _ request: HttpRequest,
        as type: T.Type,
        decoder: JSONDecoder = JSONDecoder()
    ) async throws -> T {
        let response = try await send(request)
        return try response.decode(type, decoder: decoder)
    }
}
