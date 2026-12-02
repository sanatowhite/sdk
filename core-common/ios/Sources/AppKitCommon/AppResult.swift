import Foundation

/// The generic result wrapper every AppKit capability returns instead of throwing across
/// a public boundary.
///
/// Mirrors Android's `:core-common` `AppResult<T>` deliberately: it is bound to no
/// concrete error source (network, disk, serialization). Each capability module narrows
/// it by putting its own domain error (`AppError`, `AuthError`, `DownloadError`) into
/// `.failure` — those types are defined by their owning module, never promoted here.
///
/// `Error` in `.failure` is `any Error` rather than a generic parameter because Swift's
/// `Result<Success, Failure: Error>` would force every signature to spell out the error
/// type twice and make `map` chain awkward; AppKit keeps the Android ergonomics.
public enum AppResult<Success> {
    case success(Success)
    case failure(any Error)

    /// `nil` for `.failure`. Read-only sugar — prefer `map`/`onSuccess` in pipelines.
    public var value: Success? {
        if case let .success(value) = self { return value }
        return nil
    }

    /// `nil` for `.success`.
    public var error: (any Error)? {
        if case let .failure(error) = self { return error }
        return nil
    }

    public var isSuccess: Bool {
        if case .success = self { return true }
        return false
    }

    /// Re-throws `.failure` — the escape hatch for call sites that genuinely want
    /// `try` (e.g. adapting to an API that throws). Never used inside AppKit itself.
    public func get() throws -> Success {
        switch self {
        case let .success(value): return value
        case let .failure(error): throw error
        }
    }
}

extension AppResult: Equatable where Success: Equatable {
    public static func == (lhs: AppResult<Success>, rhs: AppResult<Success>) -> Bool {
        switch (lhs, rhs) {
        case let (.success(l), .success(r)): return l == r
        case (.failure, .failure): return true
        case _: return false
        }
    }
}

// Conditionally `Sendable` so an `AppResult` can cross an isolation boundary (an in-flight
// `Task<AppResult<…>, Never>`, a `@Sendable` completion) in Swift 6 language mode. This is a
// conformance-only addition: `any Error` already refines `Sendable`, so the `.failure` payload
// needs no annotation and the enum was always value-semantically safe to pass around.
extension AppResult: Sendable where Success: Sendable {}

extension AppResult {
    /// Transforms the success value; a failure passes through **unchanged** (the same
    /// `Error` instance, not re-wrapped) so downstream code still sees the original
    /// domain error type.
    public func map<NewSuccess>(
        _ transform: (Success) -> NewSuccess
    ) -> AppResult<NewSuccess> {
        switch self {
        case let .success(value): return .success(transform(value))
        case let .failure(error): return .failure(error)
        }
    }

    /// Transforms into another `AppResult`, collapsing one level of nesting.
    public func flatMap<NewSuccess>(
        _ transform: (Success) -> AppResult<NewSuccess>
    ) -> AppResult<NewSuccess> {
        switch self {
        case let .success(value): return transform(value)
        case let .failure(error): return .failure(error)
        }
    }

    /// Side effect on success, returning `self` so it can sit mid-chain.
    @discardableResult
    public func onSuccess(_ action: (Success) -> Void) -> AppResult<Success> {
        if case let .success(value) = self { action(value) }
        return self
    }

    /// Side effect on failure, returning `self` so it can sit mid-chain.
    @discardableResult
    public func onFailure(_ action: (any Error) -> Void) -> AppResult<Success> {
        if case let .failure(error) = self { action(error) }
        return self
    }
}
